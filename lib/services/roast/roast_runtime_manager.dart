import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:coinlib/coinlib.dart'
    show TaprootKeySignDetails, bytesEqual, bytesToHex, hexToBytes;
import 'package:flutter/foundation.dart' show listEquals;
import 'package:iroh_quic/iroh_quic.dart' show Endpoint, IrohAcceptException;
import 'package:noosphere_flutter/noosphere_flutter.dart';
import 'package:noosphere_server/noosphere_server.dart'
    show
        PublicFeedCategory,
        PublicFeedConfig,
        PublicFeedId,
        RoomException,
        RoomFailureCode;

import '../../models/roast_setup.dart';
import '../../storage/roast_storage.dart';
import '../../storage/public_feed_store.dart';
import '../app_diagnostics.dart';
import '../app_logger.dart';
import 'roast_runtime.dart';
import 'roast_signing_request_state.dart';
import '../wallet_transaction_service.dart';

export 'roast_runtime.dart';

part 'roast_runtime_rooms.dart';
part 'roast_runtime_dkg.dart';
part 'roast_runtime_signing_mapper.dart';

typedef WalletSeedProvider = FutureOr<Uint8List> Function();

/// Backoff for restarting a room coordinator whose serve loop exited
/// unexpectedly. A coordinator that served stably for a minute earns a fresh
/// budget (see `_serveRoomServer`).
const List<Duration> _roomServerRestartBackoff = [
  Duration(seconds: 2),
  Duration(seconds: 10),
  Duration(seconds: 30),
];

const Duration _roomServerStableAfter = Duration(minutes: 1);

final class RoastRuntimeManager(
  RoastPersistenceFactory persistenceFactory, {
  required WalletSeedProvider getWalletSeed,
  final Future<PublicFeedStore>? publicFeedStore,
  Future<void> Function() initializeNative = NoosphereFlutter.initialize,
  Future<NoosphereWorker> Function() startWorker = NoosphereWorker.start,
  Duration signingSyncInterval = const Duration(minutes: 1),
}) implements RoastRuntime, RoastCoordinatorRuntime {
  final RoastPersistenceFactory _persistenceFactory = persistenceFactory;
  final WalletSeedProvider _getWalletSeed = getWalletSeed;
  final Future<void> Function() _initializeNative = initializeNative;
  final Future<NoosphereWorker> Function() _startWorker = startWorker;
  final Duration _signingSyncInterval = signingSyncInterval;
  final StreamController<RoastRuntimeEvent> _events =
      StreamController<RoastRuntimeEvent>.broadcast();
  final Map<String, Map<String, WorkerDkgStatus>> _dkgProposals = {};
  final Map<String, RoastSigningRequestState> _signingStates = {};
  final Map<String, RoastSetup> _setups = {};
  final Map<String, String> _emittedGroupKeys = {};
  final Set<String> _serverSetups = {};
  final Set<String> _signerSetups = {};
  // Ownership differs from health: failed starts/switches can leave roles that
  // still need an acknowledged stop even when no signer reports running.
  final Set<String> _workerSetups = {};
  final Map<String, Future<RoastRuntimeSnapshot>> _setupStarts = {};
  final Map<String, RoastCoordinatorAddress> _signerCoordinators = {};
  final Map<String, IrohServer> _roomServers = {};
  final Map<String, StreamSubscription<RoomSnapshot>> _roomSubscriptions = {};
  final Set<String> _freezingRooms = {};
  final Set<String> _synchronizingDkgSetups = {};
  final Map<String, Uint8List> _approvedDkgDetailsBySetup = {};
  final Map<String, Timer> _keyReadinessTimers = {};
  final Map<String, Timer> _signingSyncTimers = {};
  final Map<String, Stopwatch> _signerRecoveryTimes = {};
  final Map<String, int> _roomServerRestartAttempts = {};
  final Map<String, Future<void>> _refreshes = {};
  final Set<String> _refreshAgain = {};
  NoosphereWorker? _worker;
  Future<NoosphereWorker>? _workerStarting;
  StreamSubscription<NoosphereWorkerEvent>? _workerEvents;
  final Set<Future<void>> _backgroundTasks = {};
  bool _backupPaused = false;

  static String _scope(String subsystem, String setupId) =>
      '[$subsystem ${_shortId(setupId)}]';

  static String _irohScope(String setupId) => _scope('IROH', setupId);
  static String _noosphereScope(String setupId) => _scope('NOOSPHERE', setupId);
  static String _roastScope(String setupId) => _scope('ROAST', setupId);

  static String _shortId(String value) =>
      value.length <= 8 ? value : value.substring(0, 8);

  // Noosphere 0.7.0 delivers worker failures as messages. Export only known
  // categories, since a protocol error can include remote-controlled text.
  static String? _signerConnectionReason(String message) => switch (message) {
    'Operation timed out.' => 'timeout',
    'Noosphere operation failed (IrohConnectException).' =>
      'coordinatorUnreachable',
    'Noosphere operation failed (IrohConnectionException).' ||
    'Noosphere operation failed (IrohStreamException).' =>
      'connectionInterrupted',
    'Noosphere operation failed (PinnedEndpointMismatchException).' =>
      'coordinatorIdentityMismatch',
    'Iroh protocol error: UnknownIrohGroupException' => 'walletUnavailable',
    _ when message.startsWith('Iroh protocol error: ') => 'protocolError',
    _ => null,
  };

  @override
  Stream<RoastRuntimeEvent> get events => _events.stream;

  Future<NoosphereWorker> _ensureWorker() async {
    await _initializeNative();
    final existing = _worker;
    if (existing != null && !existing.isClosed) return existing;
    return _workerStarting ??= _openWorker().whenComplete(() {
      _workerStarting = null;
    });
  }

  Future<NoosphereWorker> _openWorker() async {
    AppLogger.info('[NOOSPHERE] Starting worker');
    await _workerEvents?.cancel();
    _workerEvents = null;
    final worker = await _startWorker();
    _clearWorkerSetupState();
    _cancelTimers(_keyReadinessTimers);
    _cancelTimers(_signingSyncTimers);
    _worker = worker;
    _workerEvents = worker.events.listen(
      _onWorkerEvent,
      onError: (Object error, StackTrace stackTrace) {
        AppLogger.error(
          '[NOOSPHERE] Worker stream failed',
          error: error,
          stackTrace: stackTrace,
        );
        if (!_events.isClosed) {
          _events.addError(StateError('The ROAST worker stream failed.'));
        }
      },
    );
    AppLogger.info('[NOOSPHERE] Worker started');
    return worker;
  }

  @override
  Future<RoastRuntimeSnapshot> startSetup(
    RoastSetup setup, {
    bool reconnect = false,
  }) async {
    if (setup.requiresBackupReconciliation) {
      throw StateError(
        'Restored group requires reconciliation with live participants.',
      );
    }
    final scope = _roastScope(setup.id);
    AppLogger.info(
      '$scope Starting setup (${setup.role.name}, '
      '${setup.participantCount} participants, threshold ${setup.threshold})',
    );
    try {
      final snapshot = await _startSetup(setup, reconnect: reconnect);
      AppLogger.info(
        '$scope Setup state: connected=${snapshot.connected}, '
        'signerRunning=${snapshot.signerRunning}, '
        'online=${snapshot.onlineParticipantIds.length}',
      );
      return snapshot;
    } catch (error, stackTrace) {
      AppLogger.error(
        '$scope Setup failed to start',
        error: error,
        stackTrace: stackTrace,
      );
      rethrow;
    }
  }

  Future<RoastRuntimeSnapshot> _startSetup(
    RoastSetup setup, {
    bool publishDkgs = true,
    bool reconnect = false,
  }) {
    if (_backupPaused) {
      return Future.error(StateError('ROAST is paused for wallet backup.'));
    }
    return _setupStarts[setup.id] ??=
        _startSetupNow(
          setup,
          publishDkgs: publishDkgs,
          reconnect: reconnect,
        ).whenComplete(() {
          _setupStarts.remove(setup.id);
        });
  }

  Future<RoastRuntimeSnapshot> _startSetupNow(
    RoastSetup setup, {
    required bool publishDkgs,
    required bool reconnect,
  }) async {
    if (!setup.isFinalized) {
      throw StateError('Finalize the participant roster before connecting.');
    }
    _setups[setup.id] = setup;
    final persistence = await _persistenceFactory.open();
    final group = _group(setup);
    final fingerprint = bytesToHex(group.fingerprint);
    if (setup.groupFingerprintHex case final expected?
        when expected != fingerprint) {
      throw StateError('The stored ROAST group fingerprint does not match.');
    }

    RoastCoordinatorAddress? roomCoordinator;
    if (setup.role == RoastSetupRole.host && setup.usesRoomEnrollment) {
      final server = await _ensureRoomServer(setup);
      final room = await server.getRoom(setup.groupId);
      roomCoordinator = _coordinator(server.address);
      if (room.lifecycle != RoomLifecycle.frozen) {
        AppLogger.info(
          '${_roastScope(setup.id)} Room is waiting for enrolled participants',
        );
        return _enrollingRoomSnapshot(roomCoordinator);
      }
    }
    final worker = await _ensureWorker();
    final serverCoordinator = await _startEmbeddedCoordinator(
      worker,
      setup,
      group,
      persistence,
    );
    final embeddedCoordinator = roomCoordinator ?? serverCoordinator;
    final savedCoordinator = _savedCoordinator(setup);
    final coordinator = setup.role == RoastSetupRole.host
        ? embeddedCoordinator ?? savedCoordinator
        : savedCoordinator ?? embeddedCoordinator;
    if (coordinator == null) {
      throw StateError('The coordinator did not publish an Iroh identity.');
    }
    final address = _endpointAddress(coordinator);
    await _configureFeed(
      setup.groupId,
      address,
      hosted: setup.role == RoastSetupRole.host,
    );
    _signerCoordinators[setup.id] = coordinator;
    final privateKey = ECPrivateKey.fromHex(
      setup.localParticipantPrivateKeyHex,
    );
    final snapshot = await _startSigner(
      worker,
      setup,
      ClientNodeOptions(
        clientConfig: ClientConfig(
          group: group,
          id: Identifier.fromHex(setup.localParticipant.identifierHex),
        ),
        bootstrapAddress: address,
        pinnedServerId: address.id,
        storage: persistence.clientStorage(setup.id),
        getPrivateKey: (_) async => privateKey,
        persistDkgSecret: persistence.dkgSecretStorage(setup.id).write,
      ),
      reconnect: reconnect,
    );
    final reconciled = await _reconcileDkgSecrets(worker, setup, snapshot);
    final signerStarted = _signerSetups.add(setup.id);
    if (reconciled.connected && reconciled.signerRunning) {
      if (signerStarted) _signingStates[setup.id]?.replay();
      _startSigningSync(setup.id);
    }
    AppLogger.info('${_irohScope(setup.id)} Signer transport connected');
    return _snapshot(reconciled, setup, publishDkgs: publishDkgs);
  }

  Future<RoastCoordinatorAddress?> _startEmbeddedCoordinator(
    NoosphereWorker worker,
    RoastSetup setup,
    GroupConfig group,
    RoastPersistence persistence,
  ) async {
    final NoosphereWorkerSnapshot snapshot;
    if (_serverSetups.contains(setup.id)) {
      snapshot = await worker.snapshot(setup.id);
    } else if (setup.role == RoastSetupRole.host && !setup.usesRoomEnrollment) {
      snapshot = await _startWorkerSetup(
        worker,
        setupId: setup.id,
        server: EmbeddedServerOptions(
          serverConfig: ServerConfig(
            group: group,
            publicFeed: await _publicFeedConfig(setup.groupId),
          ),
          getIrohSecretKey: () => _irohSecretKey(setup),
          serverPersistence: persistence.serverPersistence(setup.id),
        ),
      );
      _serverSetups.add(setup.id);
      AppLogger.info('${_irohScope(setup.id)} Coordinator started');
    } else {
      return null;
    }
    final coordinator = snapshot.coordinator;
    return coordinator == null
        ? null
        : RoastCoordinatorAddress(
            id: coordinator.id,
            relayUrls: coordinator.relayUrls,
            ipAddrs: coordinator.ipAddrs,
          );
  }

  Future<NoosphereWorkerSnapshot> _startSigner(
    NoosphereWorker worker,
    RoastSetup setup,
    ClientNodeOptions options, {
    required bool reconnect,
  }) async {
    final startingSigner = reconnect || !_signerSetups.contains(setup.id);
    final elapsed = Stopwatch()..start();
    try {
      if (reconnect && _workerSetups.contains(setup.id)) {
        _signerRecoveryTimes.remove(setup.id);
        _signingState(setup.id).invalidateSnapshots();
        await worker.lockSigner(setup.id);
        _signerSetups.remove(setup.id);
        if (!_serverSetups.contains(setup.id)) _workerSetups.remove(setup.id);
      }
      final snapshot = _signerSetups.contains(setup.id)
          ? await worker.snapshot(setup.id)
          : await _startWorkerSetup(worker, setupId: setup.id, client: options);
      if (startingSigner) {
        unawaited(
          AppDiagnostics.recordRoastConnection(
            stage: 'signerStartup',
            elapsed: elapsed.elapsed,
            succeeded: snapshot.connected && snapshot.signerRunning,
          ),
        );
      }
      return snapshot;
    } on Object catch (error) {
      final workerError = error is NoosphereWorkerException ? error : null;
      final reason = workerError == null
          ? null
          : _signerConnectionReason(workerError.message);
      unawaited(
        AppDiagnostics.recordRoastConnection(
          stage: 'signerStartup',
          elapsed: elapsed.elapsed,
          succeeded: false,
          error: error,
          reason: reason,
        ),
      );
      unawaited(
        AppDiagnostics.record(
          AppDiagnosticEvent.roastFailure,
          error: error,
          details: {
            'operation': 'connection',
            'workerOperation': 'signerStartup',
            'workerCode': ?workerError?.code,
            'reason': ?reason,
          },
        ),
      );
      rethrow;
    }
  }

  Future<NoosphereWorkerSnapshot> _startWorkerSetup(
    NoosphereWorker worker, {
    required String setupId,
    EmbeddedServerOptions? server,
    ClientNodeOptions? client,
  }) async {
    try {
      final snapshot = await worker.startSetup(
        setupId: setupId,
        server: server,
        client: client,
      );
      _workerSetups.add(setupId);
      return snapshot;
    } on NoosphereWorkerException catch (error) {
      // These are the documented failures where startup has retained roles.
      if (error.code == 'start_result_too_large' ||
          error.code == 'startup_cleanup_failed') {
        _workerSetups.add(setupId);
      }
      rethrow;
    }
  }

  @override
  Future<RoastRuntimeSnapshot> switchCoordinator(
    RoastSetup setup, {
    required RoastCoordinatorAddress newCoordinator,
    required Future<void> Function(RoastCoordinatorAddress address) persist,
  }) async {
    final worker = await _ensureWorker();
    if (!_signerSetups.contains(setup.id)) {
      throw StateError('The ROAST signer is not running.');
    }
    try {
      final address = _endpointAddress(newCoordinator);
      final snapshot = await worker.switchCoordinator(
        setup.id,
        newCoordinator: address,
        persist: (_) async {
          await persist(newCoordinator);
          _rememberCoordinator(setup, newCoordinator);
        },
      );
      await _configureFeed(setup.groupId, address, hosted: false);
      _signerSetups.add(setup.id);
      return await _snapshot(snapshot, _setups[setup.id] ?? setup);
    } on NoosphereWorkerException catch (error, stackTrace) {
      _signerSetups.remove(setup.id);
      Error.throwWithStackTrace(
        RoastCoordinatorSwitchFailure(
          kind: switch (error.code) {
            'pending_signing_operations' =>
              RoastCoordinatorSwitchFailureKind.pendingSigningOperations,
            'host_state' ||
            'host_timeout' ||
            'host_argument' ||
            'host_failure' => RoastCoordinatorSwitchFailureKind.persistence,
            _ => RoastCoordinatorSwitchFailureKind.connection,
          },
          code: error.code,
          cause: error,
        ),
        stackTrace,
      );
    }
  }

  @override
  Future<RoastRuntimeSnapshot> updateCoordinatorAddress(
    RoastSetup setup,
    RoastCoordinatorAddress coordinator,
  ) async {
    final worker = await _ensureWorker();
    if (!_signerSetups.contains(setup.id)) {
      throw StateError('The ROAST signer is not running.');
    }
    final address = _endpointAddress(coordinator);
    await worker.updateSignerAddress(setup.id, address);
    await _configureFeed(setup.groupId, address, hosted: false);
    _rememberCoordinator(setup, coordinator);
    return _snapshot(await worker.snapshot(setup.id), _setups[setup.id]!);
  }

  void _rememberCoordinator(
    RoastSetup setup,
    RoastCoordinatorAddress coordinator,
  ) {
    _signerCoordinators[setup.id] = coordinator;
    _setups[setup.id] = setup.copyWith(
      coordinatorId: coordinator.id,
      coordinatorRelayUrls: coordinator.relayUrls,
      coordinatorIpAddrs: coordinator.ipAddrs,
    );
  }

  @override
  Future<RoastRoomCreation> createRoom(
    RoastSetup setup, {
    Future<void> Function(RoastRoomCreation room)? beforeInvitations,
  }) => _createRoom(setup, beforeInvitations: beforeInvitations);

  @override
  Future<RoomSnapshot> joinRoom(RoastSetup setup, NoosphereRoomInvite invite) =>
      _joinRoom(setup, invite);

  static RoastCoordinatorAddress _coordinator(EndpointAddr address) =>
      RoastCoordinatorAddress(
        id: address.id.toZ32(),
        relayUrls: List.unmodifiable(
          address.relayUrls.map((relay) => relay.value),
        ),
        ipAddrs: address.ipAddrs,
      );

  static EndpointAddr _endpointAddress(RoastCoordinatorAddress address) =>
      EndpointAddr(
        PublicKey.fromZ32(address.id),
        relayUrls: [
          for (final value in address.relayUrls) RelayUrl.parse(value),
        ],
        ipAddrs: address.ipAddrs,
      );

  Future<PublicFeedConfig?> _publicFeedConfig(String groupId) async {
    final id = await (await publicFeedStore)?.enabledHostId(groupId);
    return id == null
        ? null
        : PublicFeedConfig(
            feedId: PublicFeedId(id),
            maxEntries: 10000,
            maxAge: const Duration(days: 30),
          );
  }

  Future<void> _configureFeed(
    String groupId,
    EndpointAddr address, {
    required bool hosted,
  }) async {
    try {
      final store = await publicFeedStore;
      if (store == null) return;
      final String id;
      if (hosted) {
        final hostId = await store.enabledHostId(groupId);
        if (hostId == null || !await store.hostPollingEnabled(groupId)) return;
        id = hostId;
      } else {
        id = await publicFeedIdForGroup(groupId);
      }
      await store.bindFeedFromSetup(
        groupId: groupId,
        address: base64UrlEncode(address.encode()),
        pin: address.id.toZ32(),
        feedId: id,
      );
    } on Object {
      // Notification bookkeeping is best effort.
      AppLogger.warn('Unable to save public feed notification settings.');
    }
  }

  @override
  Future<void> requestDkg(
    RoastSetup setup, {
    NewDkgDetails? approvedDetails,
    GroupTransitionKeyPlan? transitionKeyPlan,
  }) => _requestDkg(
    setup,
    approvedDetails: approvedDetails,
    transitionKeyPlan: transitionKeyPlan,
  );

  @override
  Future<void> acceptDkg(String setupId, String proposalHex) =>
      _acceptDkg(setupId, proposalHex);

  @override
  Future<void> rejectDkg(String setupId, String proposalHex) =>
      _rejectDkg(setupId, proposalHex);

  @override
  RoastSigningProposal createTransactionSigningProposal(
    RoastSetup setup,
    ThresholdWalletTransaction transaction,
    List<List<int>> derivationPaths, {
    required int accountIndex,
    int? changeOutputIndex,
    List<int>? changeDerivationPath,
    String message = '',
    Duration timeout = defaultRoastSigningRequestTimeout,
  }) {
    _validateSigningRequestTimeout(timeout);
    final groupKeyHex = setup.groupKeyHex;
    if (groupKeyHex == null) {
      throw StateError('The shared key is not available.');
    }
    if (derivationPaths.length != transaction.signatureHashes.length) {
      throw ArgumentError.value(
        derivationPaths,
        'derivationPaths',
        'Every transaction input must have a derivation path.',
      );
    }
    if (utf8.encode(message).length > maxRoastTransactionSigningMessageBytes) {
      throw ArgumentError.value(
        message,
        'message',
        'Transaction request message is too large.',
      );
    }
    final authenticatedMessage = encodeRoastTransactionRequestMetadata(
      RoastTransactionRequestMetadata(
        message: message,
        addressSchemeVersion: 1,
        accountIndex: accountIndex,
        changeOutputIndex: changeOutputIndex,
        changeDerivationPath: changeDerivationPath,
      ),
    );
    if (utf8.encode(authenticatedMessage).length >
        maxRoastSigningMessageBytes) {
      throw ArgumentError.value(
        message,
        'message',
        'Transaction request metadata is too large.',
      );
    }
    final details = SignaturesRequestDetails(
      requiredSigs: [
        for (final (index, hash) in transaction.signatureHashes.indexed)
          SingleSignatureDetails(
            signDetails: SignDetails.keySpend(message: hash),
            groupKey: ECCompressedPublicKey.fromHex(groupKeyHex),
            hdDerivation: derivationPaths[index],
          ),
      ],
      metadata: TaprootTransactionSignatureMetadata(
        transaction: transaction.transaction,
        signDetails: transaction.signDetails,
      ),
      expiry: Expiry(timeout),
      message: authenticatedMessage,
    );
    return _signingProposal(details);
  }

  @override
  RoastSigningProposal createMessageSigningProposal(
    RoastSetup setup,
    String text, {
    String message = '',
    Duration timeout = defaultRoastSigningRequestTimeout,
  }) {
    _validateSigningRequestTimeout(timeout);
    final groupKeyHex = setup.groupKeyHex;
    if (groupKeyHex == null) {
      throw StateError('The shared key is not available.');
    }
    return _signingProposal(
      SignaturesRequestDetails.forMessage(
        text: text,
        groupKey: ECCompressedPublicKey.fromHex(groupKeyHex),
        expiry: Expiry(timeout),
        message: message,
      ),
    );
  }

  static RoastSigningProposal _signingProposal(
    SignaturesRequestDetails details,
  ) {
    final proposalBytes = details.toBytes();
    final persistedDetails = SignaturesRequestDetails.fromBytes(proposalBytes);
    return RoastSigningProposal(
      idHex: bytesToHex(persistedDetails.id.toBytes()),
      proposalHex: bytesToHex(proposalBytes),
      expiry: persistedDetails.expiry.time,
    );
  }

  static void _validateSigningRequestTimeout(Duration timeout) {
    if (timeout.inMicroseconds <= 0 ||
        timeout > maxRoastSigningRequestTimeout) {
      throw ArgumentError.value(
        timeout,
        'timeout',
        'Must be greater than zero and no more than 24 hours.',
      );
    }
  }

  @override
  Future<void> requestSignatures(
    RoastSetup setup,
    RoastSigningProposal proposal,
  ) async {
    final details = SignaturesRequestDetails.fromHex(proposal.proposalHex);
    if (bytesToHex(details.id.toBytes()) != proposal.idHex ||
        details.expiry.time != proposal.expiry ||
        details.requiredSigs.any(
          (signature) => signature.groupKey.hex != setup.groupKeyHex,
        )) {
      throw StateError('The persisted ROAST signing proposal is invalid.');
    }
    AppLogger.info(
      '${_roastScope(setup.id)} Requesting signatures '
      '${_shortId(proposal.idHex)}',
    );
    PublicFeedStore? feedStore;
    String? suppressionToken;
    try {
      feedStore = await publicFeedStore;
      suppressionToken = await feedStore?.suppressNextLocalRequest(
        groupId: setup.groupId,
        category: PublicFeedCategory.signing,
        expiresAt: proposal.expiry,
      );
    } on Object {
      AppLogger.warn('Unable to suppress the local signing notification.');
    }
    try {
      await (await _ensureWorker()).requestSignatures(setup.id, details);
    } on Object {
      if (feedStore != null && suppressionToken != null) {
        try {
          await feedStore.cancelLocalRequestSuppression(
            setup.groupId,
            suppressionToken,
          );
        } on Object {
          AppLogger.warn('Unable to clear the local notification filter.');
        }
      }
      rethrow;
    }
  }

  @override
  Future<void> acceptSignatures(String setupId, String requestIdHex) async {
    final request = _waitingSigningRequest(setupId, requestIdHex);
    AppLogger.info(
      '${_roastScope(setupId)} Accepting signing request '
      '${_shortId(requestIdHex)}',
    );
    await (await _ensureWorker()).acceptSignatures(setupId, request);
  }

  @override
  Future<void> rejectSignatures(String setupId, String requestIdHex) async {
    final request = _waitingSigningRequest(setupId, requestIdHex);
    AppLogger.info(
      '${_roastScope(setupId)} Rejecting signing request '
      '${_shortId(requestIdHex)}',
    );
    await (await _ensureWorker()).rejectSignatures(setupId, request);
  }

  WorkerSigningRequest _waitingSigningRequest(String setupId, String id) {
    if (_signingStates[setupId]?[id] case final request?
        when request.status == 'waiting') {
      return request;
    }
    throw StateError('The signing request is no longer available.');
  }

  @override
  Future<RoastSigningCancellationResult> cancelSignatures(
    String setupId,
    String requestIdHex,
  ) async {
    final request = SignaturesRequestId.fromBytes(hexToBytes(requestIdHex));
    AppLogger.info(
      '${_roastScope(setupId)} Cancelling signing request '
      '${_shortId(requestIdHex)}',
    );
    final result = await (await _ensureWorker()).cancelSignaturesRequest(
      setupId,
      request,
    );
    return switch (result) {
      CancelSignaturesRequestResult.cancelled =>
        RoastSigningCancellationResult.cancelled,
      CancelSignaturesRequestResult.alreadyCancelled =>
        RoastSigningCancellationResult.alreadyCancelled,
      CancelSignaturesRequestResult.alreadyCompleted =>
        RoastSigningCancellationResult.alreadyCompleted,
      CancelSignaturesRequestResult.alreadyTerminal =>
        RoastSigningCancellationResult.alreadyTerminal,
      CancelSignaturesRequestResult.notFound =>
        RoastSigningCancellationResult.notFound,
    };
  }

  @override
  Future<void> stopSetup(String setupId) async {
    AppLogger.info('${_roastScope(setupId)} Stopping setup');
    _keyReadinessTimers.remove(setupId)?.cancel();
    _roomServerRestartAttempts.remove(setupId);
    // A background connection may still be creating roles. Let it settle
    // before stopping them; otherwise it could restart a signer mid-backup.
    try {
      await _setupStarts[setupId];
    } catch (_) {
      // Retained partial starts are recorded in _workerSetups for cleanup.
    }
    _keyReadinessTimers.remove(setupId)?.cancel();
    _signingSyncTimers.remove(setupId)?.cancel();
    _signerRecoveryTimes.remove(setupId);
    _setups.remove(setupId);
    _emittedGroupKeys.remove(setupId);
    _signerCoordinators.remove(setupId);
    _dkgProposals.remove(setupId);
    _signingStates.remove(setupId);
    _refreshAgain.remove(setupId);
    await _roomSubscriptions.remove(setupId)?.cancel();
    await _roomServers.remove(setupId)?.close();
    _freezingRooms.remove(setupId);
    final worker = _worker;
    if (worker != null && !worker.isClosed && _workerSetups.contains(setupId)) {
      await worker.stopSetup(setupId);
    }
    // Only release ownership after the worker acknowledges shutdown. A failed
    // stop must be retried, not mistaken for an already-stopped setup.
    _workerSetups.remove(setupId);
    _serverSetups.remove(setupId);
    _signerSetups.remove(setupId);
    await _refreshes[setupId];
    AppLogger.info('${_roastScope(setupId)} Setup stopped');
  }

  void _runBackground(Future<void> task) {
    late final Future<void> pending;
    pending = task.whenComplete(() {
      _backgroundTasks.remove(pending);
    });
    _backgroundTasks.add(pending);
    unawaited(pending);
  }

  Future<void> _drainBackgroundTasks() async {
    while (_backgroundTasks.isNotEmpty) {
      await Future.wait(_backgroundTasks.toList());
    }
  }

  @override
  Future<T> withPausedForBackup<T>(Future<T> Function() snapshot) async {
    if (_backupPaused || _events.isClosed) {
      throw StateError('ROAST runtime cannot be paused for backup.');
    }
    _backupPaused = true;
    final restart = <RoastSetup>[];
    try {
      _cancelTimers(_keyReadinessTimers);
      // Starts already underway may still register roles. New starts and
      // timer retries are blocked until the snapshot is complete.
      for (final starting in _setupStarts.values.toList()) {
        try {
          await starting;
        } catch (_) {
          // stopSetup also cleans up retained roles from failed starts.
        }
      }
      await _workerStarting;
      await _drainBackgroundTasks();
      final setupIds = {
        ..._setups.keys,
        ..._workerSetups,
        ..._roomServers.keys,
      };
      for (final setupId in setupIds) {
        final setup = _setups[setupId];
        // Failed earlier stops can retain worker roles even after their
        // active configuration was removed. Those still require an ACK.
        await stopSetup(setupId);
        if (setup != null) restart.add(setup);
      }
      // Do not use close() as a substitute for acknowledged role shutdown:
      // the dependency may force-kill a worker when graceful close fails.
      await _worker?.close();
      await _workerEvents?.cancel();
      _workerEvents = null;
      _worker = null;
      await _drainBackgroundTasks();
      return await snapshot();
    } finally {
      _backupPaused = false;
      for (final setup in restart) {
        if (_events.isClosed || setup.requiresBackupReconciliation) continue;
        try {
          final resumed = await _startSetup(setup);
          _emitSnapshotValues(setup.id, resumed);
        } catch (error) {
          // A reconnect failure must not mask an export error or discard a
          // valid encrypted file. Report it separately without secret data.
          if (!_events.isClosed) {
            _events.add(
              RoastRuntimeFailureEvent(
                setup.id,
                message:
                    'ROAST reconnect after backup failed (${error.runtimeType}). Reconnect this group manually.',
                interrupted: true,
                operation: RoastRuntimeOperation.connection,
              ),
            );
          }
        }
      }
    }
  }

  @override
  Future<void> deleteSetup(String setupId) async {
    await stopSetup(setupId);
    await _persistenceFactory.deleteSetupData(setupId);
    AppLogger.info('${_roastScope(setupId)} Setup data deleted');
  }

  void _onWorkerEvent(NoosphereWorkerEvent event) {
    if (_events.isClosed) return;
    final setup = _setups[event.setupId];
    if (setup == null) {
      final detail = switch (event) {
        WorkerFailureEvent() =>
          ' operation=${event.operation} interrupted=${event.interrupted}',
        _ => '',
      };
      AppLogger.warn(
        '${_noosphereScope(event.setupId)} Dropping worker event for an '
        'unknown setup (${event.runtimeType}$detail)',
      );
      return;
    }
    switch (event) {
      case WorkerSnapshotEvent():
        if (!_synchronizingDkgSetups.contains(event.setupId)) {
          _rememberDkgs(event.snapshot);
        }
        _signingState(event.setupId).applySnapshot(event.snapshot);
        _emitSnapshot(event.snapshot);
        _runBackground(_rememberExpectedKeySafely(event.snapshot));
      case WorkerDkgEvent():
        _onDkgEvent(event);
      case WorkerKeyUpdatedEvent():
        AppLogger.info('${_roastScope(event.setupId)} Group key updated');
        _runBackground(_deleteDkgSecret(event.setupId, event.key.name));
        _runBackground(_refresh(event.setupId));
      case WorkerFailureEvent():
        _onWorkerFailure(event, setup);
      case WorkerParticipantEvent():
        AppLogger.info(
          '${_irohScope(event.setupId)} Participant is '
          '${event.online ? 'online' : 'offline'}',
        );
        _runBackground(_refresh(event.setupId));
      case WorkerSessionReplacedEvent():
        final recoveryTime = _signerRecoveryTimes.remove(event.setupId);
        if (recoveryTime != null) {
          unawaited(
            AppDiagnostics.recordRoastConnection(
              stage: 'signerRecovery',
              elapsed: recoveryTime.elapsed,
              succeeded: true,
            ),
          );
        }
        final signingState = _signingState(event.setupId);
        signingState.invalidateSnapshots();
        // The worker delivers the new session's snapshot before this event.
        signingState.replay();
        AppLogger.warn(
          '${_noosphereScope(event.setupId)} Worker session replaced',
        );
        _startSigningSync(event.setupId);
        _runBackground(_refresh(event.setupId));
      case WorkerSigningRequestEvent():
        AppLogger.info(
          '${_roastScope(event.setupId)} Signing request '
          '${_shortId(bytesToHex(event.request.id))} '
          'status=${event.request.status}, '
          'stage=${event.request.progress.stage}, '
          'contributors=${event.request.progress.contributingParticipants.length}/'
          '${event.request.progress.threshold}',
        );
        _signingState(event.setupId).receive(event.request);
      case WorkerSignaturesCancelledEvent():
        _signingState(event.setupId)
            .cancel(bytesToHex(event.requestId), event.expiresAt);
      case WorkerSigningResultEvent():
        final requestIdHex = bytesToHex(event.requestId);
        _signingState(event.setupId).complete(requestIdHex);
        AppLogger.info(
          '${_roastScope(event.setupId)} Signing completed for '
          '${_shortId(requestIdHex)}; '
          '${event.signatures.length} signatures',
        );
        _runBackground(_persistAndEmitSigningResult(event, requestIdHex));
    }
  }

  void _onWorkerFailure(WorkerFailureEvent event, RoastSetup setup) {
    _signingState(event.setupId).invalidateSnapshots();
    if (event.operation == 'serve') _serverSetups.remove(event.setupId);
    final signerRetrying =
        event.operation == 'reconnect' ||
        event.operation == 'session' &&
            (setup.role == RoastSetupRole.member || setup.usesRoomEnrollment);
    final recoveryTime = signerRetrying
        ? _signerRecoveryTimes.putIfAbsent(
            event.setupId,
            () => Stopwatch()..start(),
          )
        : null;
    final operation = switch (event.operation) {
      'signatures' => RoastRuntimeOperation.signatures,
      'dkg' => RoastRuntimeOperation.dkg,
      'reconnect' ||
      'session' ||
      'serverAddress' ||
      'serve' => RoastRuntimeOperation.connection,
      'worker' => RoastRuntimeOperation.worker,
      _ => RoastRuntimeOperation.unknown,
    };
    final connectionReason =
        event.operation == 'session' || event.operation == 'reconnect'
        ? _signerConnectionReason(event.message)
        : null;
    final message = switch (operation) {
      RoastRuntimeOperation.signatures => 'The ROAST signing operation failed.',
      RoastRuntimeOperation.dkg => 'The ROAST key creation operation failed.',
      RoastRuntimeOperation.connection
          when event.operation == 'serve' ||
              event.operation == 'serverAddress' =>
        'The ROAST coordinator disconnected from the Iroh network. '
            'Reconnect to restart it.',
      RoastRuntimeOperation.connection when event.operation == 'reconnect' =>
        switch (connectionReason) {
          'timeout' => 'Reconnecting to the coordinator timed out. Retrying automatically.',
          'coordinatorUnreachable' =>
            'Could not reach the coordinator over Iroh. Check that both '
                'devices are online. Retrying automatically.',
          'coordinatorIdentityMismatch' =>
            'The coordinator identity does not match the saved identity. '
                'Verify the coordinator with the host.',
          'walletUnavailable' =>
            'The coordinator responded, but this shared wallet is not '
                'available there. Check that enrollment is complete.',
          'protocolError' =>
            'The coordinator connection did not complete the ROAST login. '
                'Check that the coordinator is serving this wallet.',
          _ => 'Could not restore the signer session. Retrying automatically.',
        },
      RoastRuntimeOperation.connection =>
        'The Iroh connection was interrupted during the signer session. '
            'Trying to reconnect.',
      RoastRuntimeOperation.worker when event.interrupted =>
        'The ROAST service stopped. Restart Sygnature to reconnect.',
      RoastRuntimeOperation.worker => 'The ROAST worker failed.',
      _ => 'The ROAST operation failed.',
    };
    AppLogger.error(
      '${_noosphereScope(event.setupId)} Worker ${operation.name} '
      'operation failed',
    );
    unawaited(
      AppDiagnostics.record(
        AppDiagnosticEvent.roastFailure,
        details: {
          'operation': operation.name,
          'workerOperation': event.operation,
          'interrupted': event.interrupted,
          'reason': ?connectionReason,
          'recoveryElapsedMilliseconds': ?recoveryTime?.elapsedMilliseconds,
        },
      ),
    );
    _events.add(
      RoastRuntimeFailureEvent(
        event.setupId,
        message: message,
        interrupted: event.interrupted,
        operation: operation,
        signerRetrying: signerRetrying,
      ),
    );
    _runBackground(_refresh(event.setupId));
  }

  Future<void> _persistAndEmitSigningResult(
    WorkerSigningResultEvent event,
    String requestIdHex,
  ) async {
    final setup = _setups[event.setupId];
    try {
      if (event.decodeProposal().metadata is MessageSignatureMetadata) {
        final signed = event.toSignedMessage();
        if (!_events.isClosed) {
          _events.add(
            RoastRuntimeMessageSigningResultEvent(
              event.setupId,
              requestIdHex: requestIdHex,
              creator: event.creator,
              signedMessage: RoastSignedMessage(
                text: signed.text,
                publicKeyHex: signed.publicKey.xhex,
                signatureHex: bytesToHex(signed.signature.data),
                encoded: signed.toJsonString(),
              ),
            ),
          );
        }
        return;
      }
      final proposalHex = bytesToHex(event.proposalBytes);
      if (setup != null &&
          event.creator == setup.localParticipant.identifierHex) {
        await _persistenceFactory.recordSigningResult(
          '${event.setupId}:$requestIdHex',
          proposalHex: proposalHex,
          signaturesHex: [
            for (final signature in event.signatures) bytesToHex(signature),
          ],
        );
      }
      if (!_events.isClosed) {
        _events.add(
          RoastRuntimeSigningResultEvent(
            event.setupId,
            requestIdHex: requestIdHex,
            proposalHex: proposalHex,
            signatures: event.signatures,
            creator: event.creator,
            request: _mapCompletedSigningRequest(event),
          ),
        );
      }
    } catch (error, stackTrace) {
      AppLogger.error(
        '${_roastScope(event.setupId)} Failed to process signing result '
        '${_shortId(requestIdHex)}',
        error: error,
        stackTrace: stackTrace,
      );
      if (!_events.isClosed) {
        _events.add(
          RoastRuntimeFailureEvent(
            event.setupId,
            message: 'Unable to process completed ROAST signatures.',
            interrupted: false,
            operation: RoastRuntimeOperation.signingPersistence,
            requestIdHex: requestIdHex,
          ),
        );
      }
    }
  }

  void _startSigningSync(String setupId) {
    _signingSyncTimers.remove(setupId)?.cancel();
    final timer = Timer.periodic(
      _signingSyncInterval,
      (timer) => _runBackground(_syncSigningRequests(setupId, timer)),
    );
    _signingSyncTimers[setupId] = timer;
    _runBackground(_syncSigningRequests(setupId, timer));
  }

  Future<void> _syncSigningRequests(String setupId, Timer timer) async {
    if (_backupPaused) return;
    final worker = _worker;
    if (worker == null || worker.isClosed) {
      timer.cancel();
      return;
    }
    try {
      // Noosphere publishes recovered requests and cancellations on the
      // existing worker event stream after reconciling the session.
      if (!await worker.syncSigningRequests(setupId)) {
        // The coordinator does not support catch-up. Try again on reconnect.
        timer.cancel();
      }
    } on Object catch (error, stackTrace) {
      if (!timer.isActive) return;
      AppLogger.warn(
        '${_roastScope(setupId)} Unable to catch up on signing requests',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  static void _cancelTimers(Map<String, Timer> timers) {
    for (final timer in timers.values) {
      timer.cancel();
    }
    timers.clear();
  }

  Future<void> _refresh(String setupId) {
    final pending = _refreshes[setupId];
    if (pending != null) {
      _refreshAgain.add(setupId);
      return pending;
    }
    return _refreshes[setupId] = _refreshUntilCurrent(setupId).whenComplete(() {
      _refreshes.remove(setupId);
    });
  }

  Future<void> _refreshUntilCurrent(String setupId) async {
    do {
      _refreshAgain.remove(setupId);
      await _refreshSnapshot(setupId);
    } while (_refreshAgain.contains(setupId) && _setups.containsKey(setupId));
    _refreshAgain.remove(setupId);
  }

  Future<void> _refreshSnapshot(String setupId) async {
    final worker = _worker;
    final setup = _setups[setupId];
    if (worker == null || worker.isClosed || setup == null) return;
    bool isCurrent() =>
        !_events.isClosed &&
        identical(worker, _worker) &&
        identical(setup, _setups[setupId]);

    final signingState = _signingState(setupId);
    final signingRevision = signingState.revision;
    try {
      var snapshot = await worker.snapshot(setupId);
      if (!isCurrent()) return;
      snapshot = await _reconcileDkgSecrets(worker, setup, snapshot);
      if (!isCurrent()) return;
      if (!signingState.applySnapshot(
        snapshot,
        expectedRevision: signingRevision,
      )) {
        _refreshAgain.add(setupId);
        return;
      }
      _rememberDkgs(snapshot);
      _emitSnapshot(snapshot);
      await _rememberExpectedKeySafely(snapshot);
    } on Object catch (error, stackTrace) {
      if (!isCurrent()) return;
      AppLogger.error(
        '${_roastScope(setupId)} Unable to refresh worker state',
        error: error,
        stackTrace: stackTrace,
      );
      _events.add(
        RoastRuntimeFailureEvent(
          setupId,
          message: 'Unable to refresh ROAST state.',
          interrupted: true,
          operation: RoastRuntimeOperation.refresh,
        ),
      );
    }
  }

  Future<void> _rememberExpectedKeySafely(
    NoosphereWorkerSnapshot snapshot,
  ) async {
    try {
      await _rememberExpectedKey(snapshot);
    } on Object catch (error, stackTrace) {
      AppLogger.error(
        '${_roastScope(snapshot.setupId)} Unable to verify key readiness',
        error: error,
        stackTrace: stackTrace,
      );
      _emitKeyReadinessFailure(
        snapshot.setupId,
        'Unable to verify ROAST key readiness.',
      );
    }
  }

  Future<void> _rememberExpectedKey(NoosphereWorkerSnapshot snapshot) async {
    final setup = _setups[snapshot.setupId];
    if (setup == null) return;
    final keys = _matchingKeys(snapshot, setup);
    if (keys.length > 1) {
      _emitKeyReadinessFailure(
        setup.id,
        'Multiple local ROAST keys use the expected key name.',
      );
      return;
    }
    final key = keys.singleOrNull;
    if (key == null || _emittedGroupKeys[setup.id] == key.groupKeyHex) return;
    if (!await _isKeyReady(setup, key)) return;
    if (_events.isClosed || !identical(setup, _setups[setup.id])) return;
    _keyReadinessTimers.remove(setup.id)?.cancel();
    _emittedGroupKeys[setup.id] = key.groupKeyHex;
    AppLogger.info('${_roastScope(setup.id)} Group key is ready');
    _events.add(
      RoastRuntimeKeyEvent(
        setup.id,
        groupKeyHex: key.groupKeyHex,
        keyName: key.name,
        description: key.description,
      ),
    );
    _signingStates[setup.id]?.replay();
  }

  void _emitKeyReadinessFailure(String setupId, String message) {
    if (_events.isClosed) return;
    _events.add(
      RoastRuntimeFailureEvent(
        setupId,
        message: message,
        interrupted: true,
        operation: RoastRuntimeOperation.keyReadiness,
      ),
    );
  }

  static List<WorkerKeyInfo> _matchingKeys(
    NoosphereWorkerSnapshot snapshot,
    RoastSetup setup,
  ) {
    final description = roastKeyDescription(setup);
    return [
      for (final key in snapshot.keys)
        if (key.name == setup.keyName && key.description == description) key,
    ];
  }

  Future<bool> _isKeyReady(RoastSetup setup, WorkerKeyInfo workerKey) async {
    final persistence = await _persistenceFactory.open();
    final keys = (await persistence.clientStorage(setup.id).loadState()).keys;
    final matching = [
      for (final key in keys)
        if (key.name == workerKey.name &&
            key.description == workerKey.description &&
            key.groupKey.hex == workerKey.groupKeyHex)
          key,
    ];
    if (matching.length > 1) {
      throw StateError('Multiple persisted ROAST keys match this setup.');
    }
    final ready =
        (matching.singleOrNull?.acceptedAcks ?? 0) >= setup.participantCount;
    if (!ready) _scheduleKeyReadinessPoll(setup.id);
    return ready;
  }

  void _scheduleKeyReadinessPoll(String setupId) {
    if (_backupPaused) return;
    _keyReadinessTimers[setupId] ??= Timer.periodic(
      const Duration(milliseconds: 500),
      (_) => _runBackground(_refresh(setupId)),
    );
  }

  RoastSigningRequestState _signingState(String setupId) =>
      _signingStates.putIfAbsent(
        setupId,
        () => RoastSigningRequestState(
          setupId,
          emit: _events.add,
          mapRequest: (request, id) => _mapSigningRequest(request, idHex: id),
        ),
      );

  void _emitSnapshot(NoosphereWorkerSnapshot snapshot) {
    if (!snapshot.connected || !snapshot.signerRunning) {
      _signingSyncTimers.remove(snapshot.setupId)?.cancel();
    }
    final setup = _setups[snapshot.setupId];
    if (!snapshot.connected &&
        snapshot.signerRunning &&
        setup != null &&
        (setup.role == RoastSetupRole.member || setup.usesRoomEnrollment)) {
      _signerRecoveryTimes.putIfAbsent(
        snapshot.setupId,
        () => Stopwatch()..start(),
      );
    }
    final coordinator = _selectedCoordinator(snapshot.setupId);
    _events.add(
      RoastRuntimeSnapshotEvent(
        snapshot.setupId,
        connected: snapshot.connected,
        signerRunning: snapshot.signerRunning,
        onlineParticipantIds: snapshot.onlineParticipants,
        coordinatorId: coordinator?.id,
        coordinatorRelayUrls: coordinator?.relayUrls ?? const [],
        coordinatorIpAddrs: coordinator?.ipAddrs ?? const [],
      ),
    );
  }

  Future<RoastRuntimeSnapshot> _snapshot(
    NoosphereWorkerSnapshot snapshot,
    RoastSetup setup, {
    bool publishDkgs = true,
  }) async {
    if (publishDkgs) _rememberDkgs(snapshot);
    // The worker publishes signer startup and replacement on its event
    // stream. Applying the command reply here could overwrite a live update.
    final coordinator = _selectedCoordinator(snapshot.setupId);
    final matchingKeys = _matchingKeys(snapshot, setup);
    if (matchingKeys.length > 1) {
      throw StateError('Multiple local ROAST keys use the expected key name.');
    }
    final matchingDkgs = snapshot.dkgs
        .where((status) => _dkgMatchesSetup(status, setup))
        .toList(growable: false);
    final matchingKey = matchingKeys.firstOrNull;
    final readyGroupKey =
        matchingKey != null && await _isKeyReady(setup, matchingKey)
        ? matchingKey.groupKeyHex
        : null;
    final matchingDkg = matchingDkgs.firstOrNull;
    return RoastRuntimeSnapshot(
      connected: snapshot.connected,
      signerRunning: snapshot.signerRunning,
      onlineParticipantIds: snapshot.onlineParticipants,
      coordinatorId: coordinator?.id,
      coordinatorRelayUrls: coordinator?.relayUrls ?? const [],
      coordinatorIpAddrs: coordinator?.ipAddrs ?? const [],
      groupKeyHex: readyGroupKey,
      pendingDkgProposalHex: matchingDkg == null
          ? null
          : bytesToHex(matchingDkg.proposalBytes),
      pendingDkgStage: matchingDkg?.stage,
      pendingDkgCompletedParticipantIds:
          matchingDkg?.completedParticipants ?? const [],
      pendingDkgName: matchingDkg?.name,
      pendingDkgThreshold: matchingDkg?.threshold,
      pendingDkgCreator: matchingDkg?.creator,
      pendingDkgExpiry: matchingDkg?.expiry,
    );
  }

  RoastCoordinatorAddress? _selectedCoordinator(String setupId) =>
      _signerCoordinators[setupId] ?? _savedCoordinator(_setups[setupId]);

  static RoastCoordinatorAddress? _savedCoordinator(RoastSetup? setup) {
    if (setup == null || setup.coordinatorId == null) return null;
    return RoastCoordinatorAddress(
      id: setup.coordinatorId!,
      relayUrls: setup.coordinatorRelayUrls,
      ipAddrs: setup.coordinatorIpAddrs,
    );
  }

  static GroupConfig _group(RoastSetup setup) => GroupConfig(
    id: setup.groupId,
    participants: {
      for (final participant in setup.participants)
        Identifier.fromHex(participant.identifierHex):
            ECCompressedPublicKey.fromHex(participant.publicKeyHex),
    },
  );

  Future<SecretKey> _irohSecretKey(RoastSetup setup) async {
    final seed = await _getWalletSeed();
    try {
      return deriveIrohSecretKeyFromBip39Seed(
        seed,
        index: setup.irohIdentityIndex,
      );
    } finally {
      seed.fillRange(0, seed.length, 0);
    }
  }

  static GroupConfig _bootstrapGroup(String roomId) => GroupConfig(
    id: '$roomId:enrollment-bootstrap',
    participants: {
      for (var index = 1; index <= 2; index++)
        Identifier.fromUint16(index): ECCompressedPublicKey.fromPubkey(
          ECPrivateKey.generate().pubkey,
        ),
    },
  );

  void _clearWorkerSetupState() {
    _serverSetups.clear();
    _signerSetups.clear();
    _workerSetups.clear();
    _dkgProposals.clear();
    _signerRecoveryTimes.clear();
  }

  @override
  Future<void> close() async {
    AppLogger.info('[NOOSPHERE] Closing runtime');
    _cancelTimers(_signingSyncTimers);
    await _workerEvents?.cancel();
    _workerEvents = null;
    await _worker?.close();
    _worker = null;
    _clearWorkerSetupState();
    _setups.clear();
    _emittedGroupKeys.clear();
    _signerCoordinators.clear();
    _signingStates.clear();
    _refreshAgain.clear();
    for (final subscription in _roomSubscriptions.values) {
      await subscription.cancel();
    }
    _roomSubscriptions.clear();
    final roomServers = _roomServers.values.toList(growable: false);
    _roomServers.clear();
    for (final server in roomServers) {
      await server.close();
    }
    _freezingRooms.clear();
    _cancelTimers(_keyReadinessTimers);
    _roomServerRestartAttempts.clear();
    await _events.close();
    AppLogger.info('[NOOSPHERE] Runtime closed');
  }
}
