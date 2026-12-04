import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:coinlib/coinlib.dart';
import 'package:flutter/foundation.dart' show kReleaseMode;
import 'package:flutter/widgets.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../models/electrumx_utxo.dart';
import 'app_logger.dart';
import 'peercoin_network_service.dart';

part 'electrumx_client.dart';

const allowInsecureElectrumxEndpoints =
    !kReleaseMode && bool.fromEnvironment('SYGNATURE_ALLOW_INSECURE_ELECTRUM');

class const PeercoinElectrumxNetwork({
  required final PeercoinNetworkPreset preset,
  required final String genesisHash,
  required final String requiredProtocol,
  required final List<Uri> servers,
}) {
  Network get network => preset.network;
}

abstract final class PeercoinElectrumxNetworks {
  static final mainnet = PeercoinElectrumxNetwork(
    preset: PeercoinNetworks.mainnet,
    genesisHash:
        '0000000032fe677166d54963b62a4677d8957e87c508eaa4fd7eb1c880cd27e3',
    requiredProtocol: '1.4',
    servers: List<Uri>.unmodifiable([
      Uri.parse('wss://electrum.peercoinexplorer.net:50004'),
      Uri.parse('wss://allingas.peercoinexplorer.net:50004'),
    ]),
  );

  static final testnet = PeercoinElectrumxNetwork(
    preset: PeercoinNetworks.testnet,
    genesisHash:
        '00000001f757bb737f6596503e17cd17b0658ce630cc727c0cca81aec47c9f06',
    requiredProtocol: '1.4',
    servers: List<Uri>.unmodifiable([
      Uri.parse('wss://testnet-electrum.peercoinexplorer.net:50009'),
      Uri.parse('wss://allingas.peercoinexplorer.net:50009'),
    ]),
  );

  static final values = List<PeercoinElectrumxNetwork>.unmodifiable([
    mainnet,
    testnet,
  ]);

  static PeercoinElectrumxNetwork forPreset(PeercoinNetworkPreset preset) {
    for (final network in values) {
      if (network.preset.id == preset.id) return network;
    }
    throw ArgumentError.value(preset.id, 'preset', 'Unknown Peercoin network.');
  }
}

class const ElectrumxException(final String message, {final Object? cause})
    implements Exception {
  @override
  String toString() => 'ElectrumxException: $message';
}

final class const ElectrumxRpcException(
  final int code,
  super.message, {
  final Object? data,
}) extends ElectrumxException;

class const PeercoinElectrumxUtxoSnapshot({
  required final String address,
  required final List<ElectrumxUtxo> utxos,
  final List<ElectrumxTransactionHistoryEntry> history = const [],
});

typedef ElectrumxConnector = Future<ElectrumxConnection> Function(Uri uri);

abstract interface class ElectrumxConnection {
  Stream<dynamic> get stream;

  void send(String message);

  Future<void> close();
}

abstract interface class ElectrumxService {
  Stream<PeercoinElectrumxUtxoSnapshot> watchUtxosForAddresses(
    Iterable<String> addresses,
  );

  Future<List<ElectrumxUtxo>> fetchUtxos(String address);

  Future<String> broadcastTransaction(String rawTransactionHex);

  Future<void> close();
}

class WebSocketElectrumxConnection._(final WebSocketChannel _channel)
    implements ElectrumxConnection {
  static Future<WebSocketElectrumxConnection> connect(Uri uri) async {
    final endpoint = PeercoinElectrumxService._diagnosticEndpoint(uri);
    AppLogger.info('Connecting to ElectrumX websocket: $endpoint');
    final channel = WebSocketChannel.connect(uri);
    await channel.ready;
    AppLogger.info('ElectrumX websocket connected: $endpoint');
    return WebSocketElectrumxConnection._(channel);
  }

  @override
  Stream<dynamic> get stream => _channel.stream;

  @override
  void send(String message) => _channel.sink.add(message);

  @override
  Future<void> close() => _channel.sink.close();
}

class PeercoinElectrumxService
    with WidgetsBindingObserver
    implements ElectrumxService {
  PeercoinElectrumxService({
    required this.electrumNetwork,
    this.connector = WebSocketElectrumxConnection.connect,
    this.timeout = _defaultTimeout,
    this.reconnectDelay = _defaultReconnectDelay,
    this.keepAliveInterval = _defaultKeepAliveInterval,
    Uri? preferredServer,
  }) : preferredServer = preferredServer ?? electrumNetwork.servers.first {
    if (!_isSupportedEndpoint(this.preferredServer)) {
      throw ArgumentError.value(
        this.preferredServer,
        'preferredServer',
        _endpointRequirement,
      );
    }
    WidgetsBinding.instance.addObserver(this);
  }

  final PeercoinElectrumxNetwork electrumNetwork;
  final ElectrumxConnector connector;
  final Duration timeout;
  final Duration reconnectDelay;
  final Duration keepAliveInterval;
  final Uri preferredServer;
  _ElectrumxClient? _persistentClient;
  Future<_ElectrumxClient>? _persistentClientFuture;
  bool _closed = false;

  static const _settingsBoxName = 'sygnature_electrumx_settings';
  static const _defaultTimeout = Duration(seconds: 12);
  static const _defaultReconnectDelay = Duration(seconds: 5);
  static const _defaultKeepAliveInterval = Duration(seconds: 30);

  factory PeercoinElectrumxService.forPreset(
    PeercoinNetworkPreset preset, {
    ElectrumxConnector connector = WebSocketElectrumxConnection.connect,
    Duration timeout = _defaultTimeout,
    Duration reconnectDelay = _defaultReconnectDelay,
    Duration keepAliveInterval = _defaultKeepAliveInterval,
    Uri? preferredServer,
  }) => PeercoinElectrumxService(
    electrumNetwork: PeercoinElectrumxNetworks.forPreset(preset),
    connector: connector,
    timeout: timeout,
    reconnectDelay: reconnectDelay,
    keepAliveInterval: keepAliveInterval,
    preferredServer: preferredServer,
  );

  static Future<PeercoinElectrumxService> createForPreset(
    PeercoinNetworkPreset preset, {
    ElectrumxConnector connector = WebSocketElectrumxConnection.connect,
    Duration timeout = _defaultTimeout,
    Duration reconnectDelay = _defaultReconnectDelay,
    Duration keepAliveInterval = _defaultKeepAliveInterval,
  }) async => PeercoinElectrumxService.forPreset(
    preset,
    connector: connector,
    timeout: timeout,
    reconnectDelay: reconnectDelay,
    keepAliveInterval: keepAliveInterval,
    preferredServer: await selectedBackend(preset),
  );

  @override
  Future<List<ElectrumxUtxo>> fetchUtxos(String address) =>
      _tryServers((client) => client.fetchUtxos(address));

  @override
  Future<String> broadcastTransaction(String rawTransactionHex) =>
      _tryServers((client) => client.broadcastTransaction(rawTransactionHex));

  Stream<List<ElectrumxUtxo>> watchUtxos(String address) =>
      watchUtxosForAddresses([address]).map((snapshot) => snapshot.utxos);

  @override
  Stream<PeercoinElectrumxUtxoSnapshot> watchUtxosForAddresses(
    Iterable<String> addresses,
  ) async* {
    final uniqueAddresses = addresses.map((address) => address.trim()).toSet()
      ..remove('');
    if (uniqueAddresses.isEmpty) return;

    while (!_closed) {
      yield* _watchUtxosUntilFailure(uniqueAddresses);
      if (_closed) return;
      if (reconnectDelay > Duration.zero) {
        await Future<void>.delayed(reconnectDelay);
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && !_closed) {
      unawaited(_persistentClient?.checkConnection());
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    WidgetsBinding.instance.removeObserver(this);
    final pendingClient = _persistentClientFuture;
    _persistentClientFuture = null;
    final client = _persistentClient;
    _persistentClient = null;
    await client?.close();
    if (pendingClient != null) {
      try {
        final connectedClient = await pendingClient;
        await connectedClient.close();
      } catch (_) {
        // The pending connection already failed; there is nothing to close.
      }
    }
  }

  static Future<Uri> selectedBackend(PeercoinNetworkPreset preset) async {
    final fallback = defaultBackend(preset);
    final box = await _openSettingsBox();
    if (box.get(_backendKey(preset)) case final String stored) {
      final uri = Uri.tryParse(stored);
      if (uri != null && _isSupportedEndpoint(uri)) return uri;
    }
    return fallback;
  }

  static Uri defaultBackend(PeercoinNetworkPreset preset) =>
      PeercoinElectrumxNetworks.forPreset(preset).servers.first;

  static Uri parseEndpoint(String value) {
    final endpoint = Uri.tryParse(value.trim());
    if (endpoint == null || !_isSupportedEndpoint(endpoint)) {
      throw const FormatException(
        'Use a secure WebSocket endpoint beginning with wss://.',
      );
    }
    return endpoint;
  }

  static Future<void> testEndpoint(
    PeercoinNetworkPreset preset,
    Uri endpoint,
  ) async {
    if (!_isSupportedEndpoint(endpoint)) {
      throw ArgumentError.value(endpoint, 'endpoint', _endpointRequirement);
    }
    final client = _ElectrumxClient(
      server: endpoint,
      electrumNetwork: PeercoinElectrumxNetworks.forPreset(preset),
      connector: WebSocketElectrumxConnection.connect,
      timeout: _defaultTimeout,
      keepAliveInterval: Duration.zero,
    );
    try {
      await client.connect();
    } finally {
      await client.close();
    }
  }

  static Future<void> setSelectedBackend(
    PeercoinNetworkPreset preset,
    Uri backend,
  ) async {
    if (!_isSupportedEndpoint(backend)) {
      throw ArgumentError.value(backend, 'backend', _endpointRequirement);
    }

    final box = await _openSettingsBox();
    await box.put(_backendKey(preset), backend.toString());
    await box.flush();
  }

  Stream<PeercoinElectrumxUtxoSnapshot> _watchUtxosUntilFailure(
    Set<String> addresses,
  ) => Stream.multi((output) {
    final subscriptions = <StreamSubscription<PeercoinElectrumxUtxoSnapshot>>[];
    Future<void>? stopping;

    Future<void> stop({Object? error, StackTrace? stackTrace}) =>
        stopping ??= Future<void>(() async {
          if (error != null) output.addError(error, stackTrace);
          await Future.wait(subscriptions.map((item) => item.cancel()));
          // Do not wait for the consumer to receive done: its cancellation can
          // itself be waiting for this stop future.
          unawaited(output.close());
        });

    void fail(Object error, StackTrace stackTrace) {
      if (stopping != null) return;
      AppLogger.warn(
        'watchUtxosForAddresses stream failed for '
        '${addresses.length} address(es). Reconnecting...',
        error: error,
        stackTrace: stackTrace,
      );
      unawaited(stop(error: error, stackTrace: stackTrace));
    }

    Future<void> start() async {
      try {
        final client = await _getPersistentClient();
        final headerStream = await client.subscribeHeaders();
        final headerSubscription = headerStream
            .asyncExpand((_) async* {
              for (final address in addresses) {
                yield await client.fetchSnapshot(address);
              }
            })
            .listen(output.add, onError: fail);
        subscriptions.add(headerSubscription);
        for (final address in addresses) {
          if (stopping != null) return;
          final statusStream = await client.subscribeScriptHash(
            scriptHashForAddress(address, electrumNetwork.network),
          );
          if (stopping != null) {
            await statusStream.listen(null).cancel();
            return;
          }
          final subscription = statusStream
              .asyncMap<PeercoinElectrumxUtxoSnapshot>((status) async {
                if (status != null) return client.fetchSnapshot(address);
                return PeercoinElectrumxUtxoSnapshot(
                  address: address,
                  utxos: const [],
                );
              })
              .listen(
                output.add,
                onError: fail,
                onDone: () => _closed
                    ? unawaited(stop())
                    : fail(
                        const ElectrumxException(
                          'ElectrumX status subscription closed.',
                        ),
                        StackTrace.current,
                      ),
              );
          subscriptions.add(subscription);
        }
      } catch (error, stackTrace) {
        fail(error, stackTrace);
      }
    }

    output.onCancel = () => stop();
    unawaited(start());
  });

  Future<_ElectrumxClient> _getPersistentClient() async {
    _checkOpen();
    final current = _persistentClient;
    if (current != null && current.isUsable) {
      // Refresh must not reuse a socket that only appears connected after sleep.
      await current.checkConnection();
      _checkOpen();
      if (current.isUsable) return current;
    }
    final pending = _persistentClientFuture;
    if (pending != null) return pending;
    final future = _connectPersistentClient();
    _persistentClientFuture = future;
    try {
      return await future;
    } finally {
      if (identical(_persistentClientFuture, future)) {
        _persistentClientFuture = null;
      }
    }
  }

  Future<_ElectrumxClient> _connectPersistentClient() async {
    await _persistentClient?.close();
    _persistentClient = null;
    return _tryServers(
      (client) => _persistentClient = client,
      persistent: true,
    );
  }

  Future<T> _tryServers<T>(
    FutureOr<T> Function(_ElectrumxClient client) action, {
    bool persistent = false,
  }) async {
    _checkOpen();
    final failures = <String>[];
    Object? lastError;
    ElectrumxRpcException? rpcError;
    for (final server in _orderedServers) {
      if (persistent) _checkOpen();
      final endpoint = _diagnosticEndpoint(server);
      AppLogger.debug(
        'Trying ElectrumX server=$endpoint network=${electrumNetwork.preset.id}',
      );
      final client = _ElectrumxClient(
        server: server,
        electrumNetwork: electrumNetwork,
        connector: connector,
        timeout: timeout,
        keepAliveInterval: persistent ? keepAliveInterval : Duration.zero,
      );
      var retained = false;
      try {
        await client.connect();
        if (persistent) _checkOpen();
        final result = await action(client);
        retained = persistent;
        if (!persistent) {
          AppLogger.info('ElectrumX action succeeded via $endpoint');
        }
        return result;
      } catch (error, stackTrace) {
        lastError = error;
        if (error is ElectrumxRpcException) {
          rpcError ??= error;
        }
        AppLogger.warn(
          'ElectrumX attempt failed via $endpoint',
          error: error,
          stackTrace: stackTrace,
        );
        failures.add('$endpoint (${error.runtimeType})');
      } finally {
        if (!retained) await client.close();
      }
    }

    final details = failures.join('; ');
    AppLogger.error(
      'All ElectrumX servers failed for network=${electrumNetwork.preset.id}: $details',
    );
    throw ElectrumxException(
      'All ElectrumX servers failed: $details',
      cause: persistent ? null : rpcError ?? lastError,
    );
  }

  void _checkOpen() {
    if (_closed) throw const ElectrumxException('ElectrumX service is closed.');
  }

  static String scriptHashForAddress(String address, Network network) {
    final script = Address.fromString(address, network).program.script.compiled;
    return _reversedHex(sha256Hash(script));
  }

  static Future<Box<dynamic>> _openSettingsBox() =>
      Hive.openBox<dynamic>(_settingsBoxName);

  static String _backendKey(PeercoinNetworkPreset preset) =>
      '${preset.id}:backend';

  static const _endpointRequirement =
      'ElectrumX endpoint must use wss:// and include a host.';

  static bool _isSupportedEndpoint(Uri endpoint) =>
      (endpoint.scheme == 'wss' ||
          (allowInsecureElectrumxEndpoints && endpoint.scheme == 'ws')) &&
      endpoint.host.isNotEmpty;

  static String _diagnosticEndpoint(Uri endpoint) {
    final port = endpoint.hasPort ? ':${endpoint.port}' : '';
    return '${endpoint.scheme}://${endpoint.host}$port';
  }

  Iterable<Uri> get _orderedServers sync* {
    yield preferredServer;
    for (final server in electrumNetwork.servers) {
      if (server != preferredServer) yield server;
    }
  }
}

String _reversedHex(Uint8List bytes) =>
    bytesToHex(Uint8List.fromList(bytes.reversed.toList()));
