part of 'roast_runtime_manager.dart';

const _roomEnrollmentTimeout = Duration(seconds: 30);

/// Polls the endpoint address until a home relay is selected.
///
/// This deliberately avoids `homeRelayStatus()`: the Rust stream registry is
/// process-wide while Dart stream tokens are allocated per isolate, so a
/// root-isolate stream can collide with a worker-isolate stream and abort the
/// wrong native task. `Endpoint.addr` is a plain synchronous FRB call.
Future<void> _waitForHomeRelay(Endpoint endpoint) async {
  if (endpoint.addr.relayUrls.isNotEmpty) return;
  final completer = Completer<void>();
  final timer = Timer.periodic(const Duration(milliseconds: 500), (_) {
    if (endpoint.isClosed) {
      completer.completeError(
        StateError(
          'The Iroh endpoint closed before a home relay was selected.',
        ),
      );
    } else if (endpoint.addr.relayUrls.isNotEmpty) {
      completer.complete();
    }
  });
  try {
    await completer.future.timeout(_roomEnrollmentTimeout);
  } finally {
    timer.cancel();
  }
}

extension _RoastRoomRuntime on RoastRuntimeManager {
  Future<RoastRoomCreation> _createRoom(
    RoastSetup setup, {
    Future<void> Function(RoastRoomCreation room)? beforeInvitations,
  }) async {
    if (setup.role != RoastSetupRole.host || !setup.isFinalized) {
      throw StateError('Only a host with a complete roster can create a room.');
    }
    final setupId = setup.id;
    final scope = RoastRuntimeManager._roastScope(setupId);
    AppLogger.info(
      '$scope Creating room for '
      '${setup.participantCount} participants (threshold ${setup.threshold})',
    );
    _setups[setupId] = setup;
    final server = await _ensureRoomServer(setup);
    AppLogger.info(
      '${RoastRuntimeManager._irohScope(setupId)} Waiting for coordinator discovery',
    );
    await _waitForHomeRelay(server.endpoint);
    final rooms = server.rooms!;
    final roomId = setup.groupId;
    late RoomSnapshot room;
    try {
      room = await rooms.getRoom(roomId);
    } on RoomException catch (error) {
      if (error.code != RoomFailureCode.unknownRoom) rethrow;
      room = await rooms.createRoom(
        roomId: roomId,
        expectedParticipants: setup.participantCount,
        threshold: setup.threshold,
      );
    }
    if (room.lifecycle != RoomLifecycle.enrolling ||
        room.expectedParticipants != setup.participantCount ||
        room.threshold != setup.threshold) {
      throw StateError('The saved invitation room does not match this setup.');
    }
    final rosterKeys = {
      for (final signer in setup.participants) signer.publicKeyHex,
    };
    final enrolledKeys = {
      for (final signer in room.participants) signer.publicKey.hex,
    };
    if (!rosterKeys.containsAll(enrolledKeys) ||
        room.invites.any(
          (invite) =>
              !rosterKeys.contains(invite.expectedParticipantPublicKey.hex),
        )) {
      throw StateError('The saved invitation room has an unexpected signer.');
    }
    for (final invite in room.invites.where(
      (invite) => invite.status == RoomInviteStatus.pending,
    )) {
      await rooms.revokeRoomInvite(roomId: roomId, inviteId: invite.inviteId);
    }
    final address = server.address;
    final coordinator = RoastRuntimeManager._coordinator(address);
    final coordinatorEndpointId = address.id.asBytes();
    RoastRoomCreation roomCreation(List<NoosphereRoomInvite> invites) =>
        RoastRoomCreation(
          invites: invites,
          coordinatorEndpointId: coordinatorEndpointId,
          coordinatorId: coordinator.id,
          coordinatorRelayUrls: coordinator.relayUrls,
          coordinatorIpAddrs: coordinator.ipAddrs,
        );
    await beforeInvitations?.call(roomCreation(const []));
    final privateKey = ECPrivateKey.fromHex(
      setup.localParticipantPrivateKeyHex,
    );
    final issued = <NoosphereRoomInvite>[];
    for (final participant in setup.participants) {
      if (enrolledKeys.contains(participant.publicKeyHex)) continue;
      final invite = await rooms.issueRoomInvite(
        roomId: roomId,
        expectedParticipantPublicKey: ECCompressedPublicKey.fromHex(
          participant.publicKeyHex,
        ),
        expiresAt: DateTime.now().toUtc().add(const Duration(days: 7)),
      );
      if (participant.cardId == setup.localCardId) {
        // The new endpoint may not have discoverable addresses yet. The host
        // can enroll directly through the room state machine it owns.
        await RoomEnrollmentClient(rooms)
            .joinRoom(invite, (_) async => privateKey);
      } else {
        issued.add(
          NoosphereRoomInvite(
            prefix: sygnatureRoomInvitePrefix,
            invite: invite,
          ),
        );
      }
    }
    AppLogger.info(
      '$scope Room created; issued ${issued.length} participant-bound invites',
    );
    if (issued.isNotEmpty &&
        identical(_roomServers[setupId], server) &&
        !server.isClosed) {
      _emitSnapshotValues(setupId, _enrollingRoomSnapshot(coordinator));
    }
    return roomCreation(issued);
  }

  Future<RoomSnapshot> _joinRoom(
    RoastSetup setup,
    NoosphereRoomInvite link,
  ) async {
    final scope = RoastRuntimeManager._roastScope(setup.id);
    AppLogger.info('$scope Validating room invite');
    final invite = link.invite;
    if (invite.expectedParticipantPublicKey.hex !=
        setup.localParticipant.publicKeyHex) {
      throw const FormatException(
        'The room invite is bound to another participant key.',
      );
    }
    final privateKey = ECPrivateKey.fromHex(
      setup.localParticipantPrivateKeyHex,
    );
    invite.requirePrivateKey(privateKey);
    final coordinatorId = EndpointId.fromBytes(invite.coordinatorEndpointId);
    late final IrohRoomEnrollmentApi api;
    final elapsed = Stopwatch()..start();
    Object? transportError;
    try {
      api = await IrohRoomEnrollmentApi.connect(
        IrohClientTransportConfig(
          bootstrapAddress: EndpointAddr(coordinatorId),
          pinnedServerId: coordinatorId,
          connectTimeout: _roomEnrollmentTimeout,
          authTimeout: _roomEnrollmentTimeout,
          rpcTimeout: _roomEnrollmentTimeout,
        ),
      );
    } on Object catch (error, stackTrace) {
      transportError = error;
      Error.throwWithStackTrace(
        RoastEnrollmentFailure(
          kind: RoastEnrollmentFailureKind.coordinatorConnection,
          cause: error,
        ),
        stackTrace,
      );
    } finally {
      unawaited(
        AppDiagnostics.recordRoastConnection(
          stage: 'enrollmentTransport',
          elapsed: elapsed.elapsed,
          succeeded: transportError == null,
          error: transportError,
        ),
      );
    }

    late final RoomSnapshot room;
    try {
      try {
        room = await RoomEnrollmentClient(api)
            .joinRoom(invite, (_) async => privateKey);
      } finally {
        await api.close();
      }
    } on Object catch (error, stackTrace) {
      final failure = switch (error) {
        RoomEnrollmentProtocolException(:final code) => RoastEnrollmentFailure(
          kind: RoastEnrollmentFailureKind.rejected,
          cause: error,
          roomFailureCode: code,
        ),
        _ => RoastEnrollmentFailure(
          kind: switch (error) {
            TimeoutException() => RoastEnrollmentFailureKind.timeout,
            FormatException() => RoastEnrollmentFailureKind.malformedResponse,
            _ => RoastEnrollmentFailureKind.connection,
          },
          cause: error,
        ),
      };
      Error.throwWithStackTrace(failure, stackTrace);
    }
    AppLogger.info('$scope Room enrollment completed');
    if (room.roomId != invite.roomId ||
        !bytesEqual(room.coordinatorEndpointId, invite.coordinatorEndpointId) ||
        room.participants.isEmpty) {
      throw const FormatException(
        'The enrollment response does not match the room invitation.',
      );
    }
    return room;
  }

  RoastRuntimeSnapshot _enrollingRoomSnapshot(
    RoastCoordinatorAddress coordinator,
  ) => RoastRuntimeSnapshot(
    roomEnrolling: true,
    connected: false,
    signerRunning: false,
    onlineParticipantIds: const [],
    coordinatorId: coordinator.id,
    coordinatorRelayUrls: coordinator.relayUrls,
    coordinatorIpAddrs: coordinator.ipAddrs,
    groupKeyHex: null,
    pendingDkgProposalHex: null,
  );

  Future<IrohServer> _ensureRoomServer(RoastSetup setup) async {
    final existing = _roomServers[setup.id];
    if (existing != null) return existing;
    AppLogger.info(
      '${RoastRuntimeManager._irohScope(setup.id)} Starting room coordinator',
    );
    await _initializeNative();
    final persistence = await _persistenceFactory.open();
    final secretKey = await _irohSecretKey(setup);
    final rooms = await RoomManager.open(
      coordinatorEndpointId: secretKey.publicKey.asBytes(),
      persistence: persistence.roomPersistence(setup.id),
    );
    final publicFeed = await _publicFeedConfig(setup.groupId);
    final server = await IrohServer.start(
      IrohConfig(
        server: ServerConfig(
          group: RoastRuntimeManager._bootstrapGroup(setup.groupId),
        ),
        roomPublicFeeds: {setup.groupId: ?publicFeed},
        authTimeout: _roomEnrollmentTimeout,
        rpcTimeout: _roomEnrollmentTimeout,
        maxStreamsPerConnection: defaultServerMaxStreamsPerConnection,
      ),
      secretKey: secretKey,
      persistence: persistence.serverPersistence(setup.id),
      rooms: rooms,
      onError: (error, stackTrace) {
        AppLogger.warn(
          '${RoastRuntimeManager._irohScope(setup.id)} An incoming '
          'coordinator connection failed',
          error: error,
          stackTrace: stackTrace,
        );
        if (error is IrohAcceptException) {
          unawaited(
            AppDiagnostics.record(
              AppDiagnosticEvent.roastFailure,
              error: error,
              details: {'operation': 'incomingHandshake'},
            ),
          );
        }
      },
    );
    _roomServers[setup.id] = server;
    await _configureFeed(setup.groupId, server.address, hosted: true);
    unawaited(_serveRoomServer(setup.id, server));
    _roomSubscriptions[setup.id] = rooms.snapshots.listen(
      (room) => _onRoomSnapshot(setup.id, room),
      onError: (Object error) => _emitRoomFailure(setup.id, error),
    );
    for (final room in await rooms.getRooms()) {
      _onRoomSnapshot(setup.id, room);
    }
    AppLogger.info(
      '${RoastRuntimeManager._irohScope(setup.id)} Room coordinator started',
    );
    return server;
  }

  Future<void> _serveRoomServer(String setupId, IrohServer server) async {
    final startedAt = DateTime.now();
    Object? failure;
    StackTrace? failureStackTrace;
    try {
      await server.serve();
    } catch (error, stackTrace) {
      failure = error;
      failureStackTrace = stackTrace;
    }
    if (!identical(_roomServers[setupId], server)) return;
    _roomServers.remove(setupId);
    await _roomSubscriptions.remove(setupId)?.cancel();
    try {
      await server.close();
    } on Object catch (error, stackTrace) {
      failure ??= error;
      failureStackTrace ??= stackTrace;
    }
    // A coordinator that served stably earns a fresh restart budget.
    if (DateTime.now().difference(startedAt) >= _roomServerStableAfter) {
      _roomServerRestartAttempts.remove(setupId);
    }
    final coordinatorFailure =
        failure ?? StateError('Room coordinator stopped serving.');
    _emitRoomFailure(
      setupId,
      coordinatorFailure,
      stackTrace: failureStackTrace,
      message:
          'The ROAST coordinator disconnected from the Iroh network. '
          'Reconnect to restart it.',
    );
    unawaited(
      AppDiagnostics.record(
        AppDiagnosticEvent.roastCoordinatorDisconnected,
        error: coordinatorFailure,
        details: {
          'setupId': RoastRuntimeManager._shortId(setupId),
          'servedForSeconds': DateTime.now().difference(startedAt).inSeconds,
        },
      ),
    );
    _scheduleRoomServerRestart(setupId);
  }

  /// Restarts the room coordinator after an unexpected serve-loop exit.
  ///
  /// Intentional stops never reach this: stopSetup/close remove the setup and
  /// the server from the maps before closing, so `_serveRoomServer` returns
  /// early. The delayed restart re-checks the guards when it fires, so a stop
  /// or backup pause that happens during the backoff cancels it implicitly.
  void _scheduleRoomServerRestart(String setupId) {
    final setup = _setups[setupId];
    if (setup == null ||
        _backupPaused ||
        _events.isClosed ||
        setup.role != RoastSetupRole.host ||
        !setup.usesRoomEnrollment) {
      return;
    }
    final attempt = _roomServerRestartAttempts[setupId] ?? 0;
    if (attempt >= _roomServerRestartBackoff.length) {
      AppLogger.warn(
        '${RoastRuntimeManager._irohScope(setupId)} Room coordinator restart '
        'attempts exhausted; reconnect manually',
      );
      return;
    }
    final delay = _roomServerRestartBackoff[attempt];
    _roomServerRestartAttempts[setupId] = attempt + 1;
    AppLogger.warn(
      '${RoastRuntimeManager._irohScope(setupId)} Restarting room coordinator '
      'in ${delay.inSeconds}s (attempt ${attempt + 1})',
    );
    unawaited(_restartRoomServerAfter(setupId, delay));
  }

  Future<void> _restartRoomServerAfter(String setupId, Duration delay) async {
    await Future<void>.delayed(delay);
    final setup = _setups[setupId];
    if (setup == null || _backupPaused || _events.isClosed) return;
    try {
      final server = await _ensureRoomServer(setup);
      await _waitForHomeRelay(server.endpoint);
      AppLogger.info(
        '${RoastRuntimeManager._irohScope(setupId)} Room coordinator restarted',
      );
      // Surface recovery even while the room is still enrolling. There is no
      // worker signer to refresh until the room freezes, so invite-stage
      // coordinators need an explicit pending snapshot here.
      final snapshot = await _startSetup(setup);
      _emitSnapshotValues(setupId, snapshot);
    } catch (error, stackTrace) {
      AppLogger.error(
        '${RoastRuntimeManager._irohScope(setupId)} Room coordinator restart '
        'failed',
        error: error,
        stackTrace: stackTrace,
      );
      _emitRoomFailure(
        setupId,
        error,
        stackTrace: stackTrace,
        message:
            'The ROAST coordinator could not be restarted automatically. '
            'Reconnect to restart it.',
      );
      _scheduleRoomServerRestart(setupId);
    }
  }

  void _onRoomSnapshot(String setupId, RoomSnapshot room) {
    _emitRoomEnrollmentValues(setupId, room);
    if (room.lifecycle != RoomLifecycle.enrolling ||
        !room.isFull ||
        !_freezingRooms.add(setupId)) {
      return;
    }
    AppLogger.info(
      '${RoastRuntimeManager._roastScope(setupId)} Room is full; freezing roster',
    );
    _runBackground(_freezeRoomAndStartSigner(setupId));
  }

  void _emitRoomEnrollmentValues(String setupId, RoomSnapshot room) {
    if (_events.isClosed) return;
    _events.add(
      RoastRuntimeEnrollmentEvent(
        setupId,
        invitations: [
          for (final invite in room.invites)
            RoastRuntimeInvitationEnrollment(
              participantPublicKeyHex: invite.expectedParticipantPublicKey.hex,
              status: switch (invite.status) {
                RoomInviteStatus.pending => RoastInvitationServerStatus.pending,
                RoomInviteStatus.used => RoastInvitationServerStatus.used,
                RoomInviteStatus.revoked => RoastInvitationServerStatus.revoked,
                RoomInviteStatus.expired => RoastInvitationServerStatus.expired,
              },
              usedAt: invite.usedAt,
            ),
        ],
        participants: [
          for (final participant in room.participants)
            RoastRuntimeParticipantEnrollment(
              participantPublicKeyHex: participant.publicKey.hex,
              enrolledAt: participant.enrolledAt,
            ),
        ],
      ),
    );
  }

  Future<void> _freezeRoomAndStartSigner(String setupId) async {
    try {
      final setup = _setups[setupId];
      final server = _roomServers[setupId];
      if (setup == null || server == null) return;
      final frozen = await server.freezeRoom(setup.groupId);
      final expected = RoastRuntimeManager._group(setup);
      if (!bytesEqual(frozen.groupFingerprint!, expected.fingerprint)) {
        throw StateError('The frozen room roster does not match the setup.');
      }
      AppLogger.info(
        '${RoastRuntimeManager._roastScope(setupId)} Room roster frozen and verified',
      );
      final snapshot = await startSetup(setup);
      _emitSnapshotValues(setupId, snapshot);
    } catch (error, stackTrace) {
      _emitRoomFailure(setupId, error, stackTrace: stackTrace);
    } finally {
      _freezingRooms.remove(setupId);
    }
  }

  void _emitRoomFailure(
    String setupId,
    Object error, {
    StackTrace? stackTrace,
    String message = 'The ROAST room operation failed.',
  }) {
    AppLogger.error(
      '${RoastRuntimeManager._roastScope(setupId)} Room operation failed',
      error: error,
      stackTrace: stackTrace,
    );
    unawaited(
      AppDiagnostics.record(
        AppDiagnosticEvent.roastFailure,
        error: error,
        details: {'operation': 'room', 'message': message},
      ),
    );
    if (_events.isClosed) return;
    _events.add(
      RoastRuntimeFailureEvent(
        setupId,
        message: message,
        interrupted: true,
        operation: RoastRuntimeOperation.room,
      ),
    );
  }

  void _emitSnapshotValues(String setupId, RoastRuntimeSnapshot snapshot) {
    if (_events.isClosed) return;
    _events.add(
      RoastRuntimeSnapshotEvent(
        setupId,
        roomEnrolling: snapshot.roomEnrolling,
        connected: snapshot.connected,
        signerRunning: snapshot.signerRunning,
        onlineParticipantIds: snapshot.onlineParticipantIds,
        coordinatorId: snapshot.coordinatorId,
        coordinatorRelayUrls: snapshot.coordinatorRelayUrls,
        coordinatorIpAddrs: snapshot.coordinatorIpAddrs,
      ),
    );
  }
}
