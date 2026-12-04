part of 'electrumx_service.dart';

class _ElectrumxClient({
  required final Uri server,
  required final PeercoinElectrumxNetwork electrumNetwork,
  required final ElectrumxConnector connector,
  required final Duration timeout,
  required final Duration keepAliveInterval,
}) {
  static const _subscribeScriptHashMethod = 'blockchain.scripthash.subscribe';
  static const _subscribeHeadersMethod = 'blockchain.headers.subscribe';

  ElectrumxConnection? _connection;
  StreamSubscription<dynamic>? _subscription;
  Timer? _keepAliveTimer;
  final Map<int, Completer<Object?>> _pending = {};
  final Map<String, StreamController<String?>> _subscriptions = {};
  StreamController<int>? _headerSubscription;
  final Map<String, Future<Transaction>> _transactions = {};
  final Map<int, Future<DateTime>> _blockTimes = {};
  int? _tipHeight;
  int _nextId = 0;
  bool _usable = false;
  bool _closed = false;
  Future<void>? _closing;
  Future<void>? _checkingConnection;

  bool get isUsable => _usable;

  Future<void> connect() async {
    if (_usable) return;

    final connection = await connector(server)
        .then((connection) {
          if (_closed) {
            unawaited(_finishCleanup(connection.close));
            throw const ElectrumxException('ElectrumX client closed.');
          }
          return connection;
        })
        .timeout(timeout);
    _connection = connection;
    _subscription = connection.stream.listen(
      _handleIncomingMessage,
      onError: (Object error, StackTrace stackTrace) =>
          _handleTransportFailure(error, stackTrace),
      onDone: () => _handleTransportFailure(
        ElectrumxException('Connection closed by $server.'),
        StackTrace.current,
      ),
    );

    final version = await _request<Object?>('server.version', [
      'sygnature',
      electrumNetwork.requiredProtocol,
    ]);
    if (!_supportsRequiredProtocol(version)) {
      throw ElectrumxException(
        'Server $server did not negotiate Electrum protocol '
        '${electrumNetwork.requiredProtocol}.',
      );
    }

    final features = await _request<Object?>('server.features', const []);
    if (features is! Map ||
        features['genesis_hash'] != electrumNetwork.genesisHash ||
        (features['hash_function'] ?? 'sha256') != 'sha256') {
      throw ElectrumxException(
        'Server $server reported an incompatible network.',
      );
    }
    if (_closed) {
      throw const ElectrumxException('ElectrumX client closed.');
    }
    _usable = true;
    if (keepAliveInterval > Duration.zero) {
      _keepAliveTimer = Timer.periodic(
        keepAliveInterval,
        (_) => unawaited(checkConnection()),
      );
    }
  }

  Future<List<ElectrumxUtxo>> fetchUtxos(String address) =>
      _fetchUtxos(address, _reversedHex(sha256Hash(_walletScript(address))));

  Future<List<ElectrumxUtxo>> _fetchUtxos(
    String address,
    String scriptHash,
  ) async {
    final entries = await _request<List>('blockchain.scripthash.listunspent', [
      scriptHash,
    ]);
    return entries
        .map((entry) => ElectrumxUtxo.fromJson(address: address, value: entry))
        .toList(growable: false);
  }

  Future<PeercoinElectrumxUtxoSnapshot> fetchSnapshot(String address) async {
    final walletScript = _walletScript(address);
    final scriptHash = _reversedHex(sha256Hash(walletScript));
    return PeercoinElectrumxUtxoSnapshot(
      address: address,
      utxos: await _fetchUtxos(address, scriptHash),
      history: await _fetchHistory(scriptHash, walletScript),
    );
  }

  Future<Stream<String?>> subscribeScriptHash(String scriptHash) async {
    final existing = _subscriptions[scriptHash];
    if (existing != null) return existing.stream;

    late final StreamController<String?> controller;
    controller = StreamController<String?>.broadcast(
      onCancel: () {
        if (identical(_subscriptions[scriptHash], controller)) {
          _subscriptions.remove(scriptHash);
        }
      },
    );
    _subscriptions[scriptHash] = controller;

    try {
      final initialStatus = await _request<String?>(
        _subscribeScriptHashMethod,
        [scriptHash],
      );
      Timer.run(() {
        if (!controller.isClosed) controller.add(initialStatus);
      });
    } catch (_) {
      if (identical(_subscriptions[scriptHash], controller)) {
        _subscriptions.remove(scriptHash);
      }
      unawaited(controller.close());
      rethrow;
    }

    return controller.stream;
  }

  Future<Stream<int>> subscribeHeaders() async {
    final existing = _headerSubscription;
    if (existing != null) return existing.stream;

    late final StreamController<int> controller;
    controller = StreamController<int>.broadcast(
      onCancel: () {
        if (identical(_headerSubscription, controller)) {
          _headerSubscription = null;
        }
      },
    );
    _headerSubscription = controller;
    try {
      _tipHeight = _parseHeaderHeight(
        await _request<Object?>(_subscribeHeadersMethod, const []),
      );
      return controller.stream;
    } catch (_) {
      if (identical(_headerSubscription, controller)) {
        _headerSubscription = null;
      }
      await controller.close();
      rethrow;
    }
  }

  int _parseHeaderHeight(Object? value) {
    if (value is! Map || value['height'] is! int) {
      throw const FormatException('Invalid ElectrumX header notification.');
    }
    final height = value['height'] as int;
    if (height < 0) {
      throw const FormatException('Invalid ElectrumX header height.');
    }
    return height;
  }

  Future<String> broadcastTransaction(String rawTransactionHex) async {
    final transactionHex = rawTransactionHex.trim();
    if (transactionHex.isEmpty) {
      throw ArgumentError.value(
        rawTransactionHex,
        'rawTransactionHex',
        'Cannot broadcast an empty transaction.',
      );
    }

    return _request<String>('blockchain.transaction.broadcast', [
      transactionHex,
    ]);
  }

  Future<List<ElectrumxTransactionHistoryEntry>> _fetchHistory(
    String scriptHash,
    Uint8List walletScript,
  ) async {
    final result = await _request<List>('blockchain.scripthash.get_history', [
      scriptHash,
    ]);
    final history = result
        .map(ElectrumxTransactionHistoryEntry.fromJson)
        .toList(growable: false);
    const batchSize = 8;
    final enriched = <ElectrumxTransactionHistoryEntry>[];
    for (var offset = 0; offset < history.length; offset += batchSize) {
      final end = (offset + batchSize).clamp(0, history.length);
      enriched.addAll(
        await Future.wait([
          for (final entry in history.sublist(offset, end))
            _enrichHistoryEntry(walletScript, entry),
        ]),
      );
    }
    return enriched;
  }

  Future<ElectrumxTransactionHistoryEntry> _enrichHistoryEntry(
    Uint8List walletScript,
    ElectrumxTransactionHistoryEntry entry,
  ) async {
    try {
      final transaction = await _fetchTransaction(entry.transactionId);
      final inputOutpoints = <String>[];
      var allInputsResolved = true;
      var totalInputSats = 0;
      var walletInputSats = 0;
      for (final input in transaction.inputs) {
        final outpoint = input.prevOut;
        if (outpoint.coinbase) continue;
        final previousId = _reversedHex(outpoint.hash);
        inputOutpoints.add('$previousId:${outpoint.n}');
        try {
          final previous = await _fetchTransaction(previousId);
          final output = previous.outputs[outpoint.n];
          final value = output.value.toInt();
          totalInputSats += value;
          if (bytesEqual(output.scriptPubKey, walletScript)) {
            walletInputSats += value;
          }
        } on Object {
          allInputsResolved = false;
        }
      }

      var receivedSats = 0;
      var totalOutputSats = 0;
      final outputs = <ElectrumxTransactionOutput>[];
      for (final output in transaction.outputs) {
        final value = output.value.toInt();
        totalOutputSats += value;
        if (bytesEqual(output.scriptPubKey, walletScript)) {
          receivedSats += value;
        } else {
          outputs.add((value: value, address: _addressForOutput(output)));
        }
      }
      final fee = allInputsResolved && !transaction.isCoinBase
          ? totalInputSats - totalOutputSats
          : -1;
      DateTime? timestamp;
      if (entry.height > 0) {
        try {
          timestamp = await _fetchBlockTime(entry.height);
        } on Object catch (error, stackTrace) {
          AppLogger.warn(
            'Unable to load ElectrumX block time at height ${entry.height}.',
            error: error,
            stackTrace: stackTrace,
          );
        }
      }
      final tipHeight = _tipHeight;
      return ElectrumxTransactionHistoryEntry(
        transactionId: entry.transactionId,
        height: entry.height,
        confirmations:
            entry.height > 0 && tipHeight != null && tipHeight >= entry.height
            ? tipHeight - entry.height + 1
            : null,
        timestamp: timestamp,
        netSats: allInputsResolved ? receivedSats - walletInputSats : null,
        feeSats: fee >= 0 ? fee : null,
        outputs: List.unmodifiable(outputs),
        inputOutpoints: List.unmodifiable(inputOutpoints),
      );
    } on Object catch (error, stackTrace) {
      AppLogger.warn(
        'Unable to load ElectrumX transaction details for '
        '${entry.transactionId}.',
        error: error,
        stackTrace: stackTrace,
      );
      return entry;
    }
  }

  Uint8List _walletScript(String address) => Address.fromString(
    address,
    electrumNetwork.network,
  ).program.script.compiled;

  Future<Transaction> _fetchTransaction(String transactionId) =>
      _cached(_transactions, transactionId, () async {
        final result = await _request<String>('blockchain.transaction.get', [
          transactionId,
          false,
        ]);
        final transaction = Transaction.fromHex(result);
        if (transaction.txid.toLowerCase() != transactionId.toLowerCase()) {
          throw const FormatException(
            'ElectrumX returned the wrong transaction.',
          );
        }
        return transaction;
      });

  Future<DateTime> _fetchBlockTime(int height) =>
      _cached(_blockTimes, height, () async {
        final result = await _request<String>('blockchain.block.header', [
          height,
        ]);
        final header = hexToBytes(result);
        if (header.length < 72) {
          throw const FormatException('ElectrumX block header is too short.');
        }
        final seconds = ByteData.sublistView(
          header,
          68,
          72,
        ).getUint32(0, Endian.little);
        return DateTime.fromMillisecondsSinceEpoch(
          seconds * Duration.millisecondsPerSecond,
          isUtc: true,
        );
      });

  Future<V> _cached<K, V>(
    Map<K, Future<V>> cache,
    K key,
    Future<V> Function() load,
  ) async {
    final loading = cache[key] ??= load();
    try {
      return await loading;
    } catch (_) {
      if (identical(cache[key], loading)) cache.remove(key);
      rethrow;
    }
  }

  String? _addressForOutput(Output output) {
    final program = output.program;
    final network = electrumNetwork.network;
    return switch (program) {
      P2PKH() => P2PKHAddress.fromHash(
        program.pkHash,
        version: network.p2pkhPrefix,
      ).toString(),
      P2SH() => P2SHAddress.fromHash(
        program.scriptHash,
        version: network.p2shPrefix,
      ).toString(),
      P2WPKH() => P2WPKHAddress.fromHash(
        program.data,
        hrp: network.bech32Hrp,
      ).toString(),
      P2WSH() => P2WSHAddress.fromHash(
        program.data,
        hrp: network.bech32Hrp,
      ).toString(),
      P2TR() => P2TRAddress.fromTweakedKeyX(
        program.data,
        hrp: network.bech32Hrp,
      ).toString(),
      P2Witness() => UnknownWitnessAddress(
        program.data,
        version: program.version,
        hrp: network.bech32Hrp,
      ).toString(),
      _ => null,
    };
  }

  Future<void> close([
    Object error = const ElectrumxException('ElectrumX client closed.'),
    StackTrace? stackTrace,
  ]) => _closing ??= _close(error, stackTrace);

  Future<void> _close(Object error, StackTrace? stackTrace) async {
    _closed = true;
    _usable = false;
    _keepAliveTimer?.cancel();
    _keepAliveTimer = null;
    final subscription = _subscription;
    _subscription = null;
    final connection = _connection;
    _connection = null;
    // Notify listeners before transport cleanup, which may stall while offline.
    _failPending(error, stackTrace);
    await Future.wait([
      if (subscription != null) _finishCleanup(subscription.cancel),
      if (connection != null) _finishCleanup(connection.close),
    ]);
  }

  Future<void> _finishCleanup(Future<void> Function() cleanup) async {
    try {
      await cleanup().timeout(timeout);
    } catch (error, stackTrace) {
      AppLogger.warn(
        'ElectrumX cleanup failed for '
        '${PeercoinElectrumxService._diagnosticEndpoint(server)}; '
        'continuing recovery.',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  Future<T> _request<T>(String method, List<Object?> params) async {
    final connection = _connection;
    if (connection == null) {
      throw const ElectrumxException('ElectrumX client is not connected.');
    }

    final id = _nextId++;
    final completer = Completer<Object?>();
    _pending[id] = completer;
    try {
      connection.send(
        jsonEncode({
          'jsonrpc': '2.0',
          'id': id,
          'method': method,
          'params': params,
        }),
      );
    } catch (error, stackTrace) {
      _pending.remove(id);
      _handleTransportFailure(error, stackTrace);
      rethrow;
    }

    final result = await completer.future.timeout(
      timeout,
      onTimeout: () {
        _pending.remove(id);
        final error = TimeoutException(
          'ElectrumX $method request $id timed out on $server.',
          timeout,
        );
        _handleTransportFailure(error, StackTrace.current);
        throw error;
      },
    );
    if (result is T) return result;
    throw FormatException('Invalid ElectrumX $method response.');
  }

  void _handleIncomingMessage(dynamic message) {
    try {
      _handleMessage(message);
    } catch (error, stackTrace) {
      _handleTransportFailure(
        ElectrumxException(
          'Invalid response received from $server.',
          cause: error,
        ),
        stackTrace,
      );
    }
  }

  void _handleMessage(dynamic message) {
    final decoded = switch (message) {
      String() => jsonDecode(message),
      List<int>() => jsonDecode(utf8.decode(message)),
      _ => throw const FormatException('Invalid ElectrumX message type.'),
    };

    if (decoded is! Map) {
      throw const FormatException('Invalid ElectrumX JSON-RPC response.');
    }

    switch (decoded['method']) {
      case _subscribeScriptHashMethod:
        if (decoded['params'] case [final scriptHash, final status]) {
          if (scriptHash is! String || (status != null && status is! String)) {
            throw const FormatException(
              'Invalid ElectrumX scripthash notification.',
            );
          }
          final controller = _subscriptions[scriptHash];
          if (controller != null && !controller.isClosed) {
            controller.add(status as String?);
          }
        }
      case _subscribeHeadersMethod:
        final params = decoded['params'];
        if (params is! List || params.length != 1) {
          throw const FormatException('Invalid ElectrumX header notification.');
        }
        final height = _parseHeaderHeight(params.single);
        _tipHeight = height;
        final controller = _headerSubscription;
        if (controller != null && !controller.isClosed) {
          controller.add(height);
        }
      default:
        _completeRequest(decoded);
    }
  }

  void _completeRequest(Map decoded) {
    final id = decoded['id'];
    if (id is! int) return;
    final completer = _pending.remove(id);
    if (completer == null || completer.isCompleted) return;

    final error = decoded['error'];
    switch (error) {
      case null:
        completer.complete(decoded['result']);
      case {'code': final int code, 'message': final String message}:
        completer.completeError(
          ElectrumxRpcException(code, message, data: error['data']),
        );
      default:
        completer.completeError(
          const FormatException('Invalid ElectrumX JSON-RPC error response.'),
        );
    }
  }

  bool _supportsRequiredProtocol(Object? response) {
    final required = electrumNetwork.requiredProtocol;
    return switch (response) {
      [_, final String negotiated, ...] =>
        negotiated == required || negotiated.startsWith('$required.'),
      _ => false,
    };
  }

  Future<void> checkConnection() =>
      _checkingConnection ??= _sendKeepAlive().whenComplete(() {
        _checkingConnection = null;
      });

  Future<void> _sendKeepAlive() async {
    if (!_usable) return;
    try {
      await _request<Object?>('server.ping', const []);
    } catch (error, stackTrace) {
      if (!_usable) return;
      _handleTransportFailure(
        ElectrumxException(
          'ElectrumX keepalive failed for $server.',
          cause: error,
        ),
        stackTrace,
      );
    }
  }

  void _handleTransportFailure(Object error, StackTrace stackTrace) {
    if (!_closed) unawaited(close(error, stackTrace));
  }

  void _failPending(Object error, [StackTrace? stackTrace]) {
    for (final completer in _pending.values) {
      if (!completer.isCompleted) {
        completer.completeError(error, stackTrace);
      }
    }
    _pending.clear();
    for (final controller in _subscriptions.values) {
      if (!controller.isClosed) {
        controller.addError(error, stackTrace);
        controller.close();
      }
    }
    _subscriptions.clear();
    final headerSubscription = _headerSubscription;
    _headerSubscription = null;
    if (headerSubscription != null && !headerSubscription.isClosed) {
      headerSubscription.addError(error, stackTrace);
      headerSubscription.close();
    }
  }
}
