import 'dart:async';
import 'dart:convert';

import 'package:coinlib/coinlib.dart'
    show
        Address,
        ECCompressedPublicKey,
        ECPrivateKey,
        P2TRAddress,
        bytesToHex,
        generateRandomBytes,
        hexToBytes,
        sha256Hash;
import 'package:flutter/foundation.dart';
import 'package:iroh_quic/iroh_quic.dart' show IrohBindException;
import 'package:noosphere_protocol/config.dart' show GroupConfig;
import 'package:noosphere_protocol/domain.dart'
    show
        Expiry,
        GroupTransitionApproval,
        GroupTransitionKeyPlan,
        GroupTransitionProposal,
        Identifier,
        NewDkgDetails,
        thresholdBip86DerivationPath;
import 'package:noosphere_flutter/noosphere_flutter.dart'
    show
        NoosphereRoomInvite,
        NoosphereWorkerException,
        PinnedEndpointMismatchException,
        RoomSnapshot;

import '../models/electrumx_utxo.dart';
import '../models/group_transition.dart';
import '../models/roast_setup.dart';
import '../models/roast_signing_operation.dart';
import '../models/wallet_account.dart';
import '../models/wallet_activity.dart';
import '../models/wallet_network.dart';
import '../models/wallet_transaction.dart';
import '../models/wallet_vault.dart';
import '../services/app_diagnostics.dart';
import '../services/app_logger.dart';
import '../services/electrumx_service.dart';
import '../services/peercoin_network_service.dart';
import '../services/roast/roast_key_service.dart';
import '../services/roast/roast_runtime_manager.dart';
import '../services/wallet_key_service.dart';
import '../services/wallet_transaction_service.dart';
import '../services/wallet_backup_service.dart';
import '../storage/wallet_repository.dart';
import '../storage/roast_storage.dart';
import '../storage/public_feed_store.dart';

// Functional slices stay in this library so they can share private state.
part 'wallet_controller_accounts.dart';
part 'wallet_controller_backup.dart';
part 'wallet_controller_activity.dart';
part 'wallet_controller_roast_events.dart';
part 'wallet_controller_roast_setup.dart';
part 'wallet_controller_group_transitions.dart';
part 'wallet_controller_roast_coordinator.dart';
part 'wallet_controller_transactions.dart';
part 'wallet_controller_signing.dart';
part 'wallet_controller_sync.dart';

enum AccountSyncStatus { unavailable, syncing, synced, offline, stale, error }

enum RoastCoordinatorLocalState {
  switching,
  enrolling,
  connected,
  reconnecting,
  stopped,
  recoveryRequired,
}

enum RoastJoinStage {
  validatingInvitation,
  findingCoordinator,
  recoveringEnrollment,
  savingWallet,
  connectingSigner,
}

class RoastSigningInboxItem({
  required final String setupId,
  required final String walletName,
  required final RoastSigningRequest request,
});

class RoastGroupTransitionCreation({
  required final String transitionId,
  required final String successorSetupId,
  required final List<RoastIssuedInvitation> invitations,
});

final class _PendingRoastSend({
  required final Completer<_RoastSendOutcome> completer,
});

final class _RoastSendOutcome({
  final SignedWalletTransaction? signed,
  final Object? error,
  final StackTrace? stackTrace,
});

final class _RoastPresence({
  required final bool roomEnrolling,
  required final bool connected,
  required final bool signerRunning,
  required final List<String> onlineParticipantIds,
});

typedef WalletNetworkServiceFactory = Future<ElectrumxService?> Function(
  WalletNetwork network,
);

typedef WalletOwnedAddress = ({
  int index,
  String address,
  String derivationPath,
});

final class const WalletBusyFailure() implements Exception {
  @override
  String toString() => 'Another wallet operation is in progress. Try again.';
}

class WalletController extends ChangeNotifier {
  static const _maxActivityEntries = 100;
  static const _maxAnnouncedRoastActions = 512;
  static const _defaultAddressRecoveryLookahead = 20;
  static const _maxAddressRecoveryIndex = 10000;
  static const _initialRoastReconnectDelay = Duration(seconds: 2);
  static const _maxRoastReconnectDelay = Duration(seconds: 30);

  /// Exponential backoff for automatic ROAST reconnect attempts, capped at
  /// [_maxRoastReconnectDelay]. Tests can inject [roastReconnectBackoff].
  static Duration defaultRoastReconnectDelay(int attempt) {
    final multiplier = 1 << (attempt > 4 ? 4 : attempt);
    final retryMilliseconds =
        _initialRoastReconnectDelay.inMilliseconds * multiplier;
    final maxMilliseconds = _maxRoastReconnectDelay.inMilliseconds;
    return Duration(
      milliseconds: retryMilliseconds < maxMilliseconds
          ? retryMilliseconds
          : maxMilliseconds,
    );
  }

  WalletController(
    this._repository, {
    this.networkServiceFactory,
    this.onCoinsReceived,
    this.publicFeedStore,
    this.onRoastSigningRequest,
    this.onDkgRequest,
    this.onRoastGroupCreated,
    WalletKeyService? keyService,
    WalletTransactionService? transactionService,
    RoastRuntime? roastRuntime,
    RoastKeyService? roastKeyService,
    RoastSigningOperationRepository? roastSigningOperations,
    List<WalletNetwork>? supportedNetworks,
    WalletBackupService? backupService,
    List<Duration>? roastReconnectBackoff,
  }) : _keyService = keyService ?? CoinlibWalletKeyService(),
       _transactionService =
           transactionService ?? const CoinlibWalletTransactionService(),
       // ignore: prefer_initializing_formals
       _roastRuntime = roastRuntime,
       _roastKeyService = roastKeyService ?? const RoastKeyService(),
       // ignore: prefer_initializing_formals
       _backupService = backupService,
       _roastSigningOperations =
           roastSigningOperations ?? MemoryRoastSigningOperationRepository(),
       roastReconnectBackoff = roastReconnectBackoff == null
           ? null
           : List.unmodifiable(roastReconnectBackoff),
       supportedNetworks = List.unmodifiable(
         supportedNetworks ?? PeercoinNetworks.values,
       ) {
    if (this.supportedNetworks.isEmpty) {
      throw ArgumentError.value(
        supportedNetworks,
        'supportedNetworks',
        'At least one blockchain network must be configured.',
      );
    }
  }

  final Future<PublicFeedStore>? publicFeedStore;
  final WalletRepository _repository;
  final WalletBackupService? _backupService;
  final WalletNetworkServiceFactory? networkServiceFactory;
  final VoidCallback? onCoinsReceived;
  final VoidCallback? onRoastSigningRequest;
  final VoidCallback? onDkgRequest;
  final VoidCallback? onRoastGroupCreated;
  final WalletKeyService _keyService;
  final WalletTransactionService _transactionService;
  final RoastRuntime? _roastRuntime;
  final RoastKeyService _roastKeyService;
  final RoastSigningOperationRepository _roastSigningOperations;
  final List<Duration>? roastReconnectBackoff;
  final List<WalletNetwork> supportedNetworks;
  final Map<String, ElectrumxService> _networkServices = {};
  WalletVault? _vault;
  Future<void> _vaultMutations = Future.value();
  bool _vaultNeedsReload = false;
  String? _selectedAccountId;
  bool _busy = false;
  bool _backupInProgress = false;
  bool _disposed = false;
  int _syncGeneration = 0;
  final Map<String, StreamSubscription<PeercoinElectrumxUtxoSnapshot>>
  _syncSubscriptions = {};
  final Map<String, DateTime> _lastSuccessfulSyncByAddress = {};
  Future<void>? _syncCancellation;
  final Map<String, List<ElectrumxUtxo>> _utxosByAddress = {};
  final Map<String, bool> _observedAddressUsage = {};
  final Map<String, Object> _syncErrorsByAddress = {};
  final Set<String> _syncingAddresses = {};
  final Map<String, int> _addressScanUpperIndexByAccount = {};
  final Map<
    String,
    ({
      String identity,
      String? addressParentKey,
      List<WalletOwnedAddress> addresses,
    })
  >
  _addressDerivationCache = {};
  final Set<String> _broadcastingTransactionIds = {};
  final Set<String> _broadcastedTransactionIds = {};
  bool _sending = false;
  StreamSubscription<RoastRuntimeEvent>? _roastEvents;
  Future<void> _roastEventQueue = Future.value();
  Future<void> _utxoReconciliationQueue = Future.value();
  final Set<String> _roastOperations = {};
  final Map<String, RoastJoinStage> _roastJoinStages = {};
  final Map<String, Future<void>> _roastStarts = {};
  final Map<String, Timer> _roastReconnectTimers = {};
  final Map<String, int> _roastReconnectAttempts = {};
  final Set<String> _roastCoordinatorSwitches = {};
  final Map<String, RoastCoordinatorSwitchFailure> _roastCoordinatorRecovery =
      {};
  final Map<String, RoastSigningInboxItem> _roastSigningRequests = {};
  final Map<String, _PendingRoastSend> _pendingRoastSends = {};
  final Map<String, RoastSigningOperation> _storedRoastSigningOperations = {};
  final Map<String, Completer<RoastSignedMessage>> _pendingRoastMessages = {};
  final Map<String, RoastSigningProgress> _pendingRoastMessageProgress = {};
  final Set<String> _cancellingRoastRequests = {};
  final Map<String, RoastSignedMessage> _completedRoastMessages = {};
  final Map<String, _RoastPresence> _roastPresence = {};
  final Set<String> _announcedRoastActions = {};

  void _notifyListeners() {
    if (!_disposed) notifyListeners();
  }

  Future<T> _queueVaultMutation<T>(Future<T> Function() operation) {
    final result = _vaultMutations.then((_) => operation());
    // Report failure to the caller while allowing later mutations to proceed.
    _vaultMutations = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return result;
  }

  Future<void> _updateVault(
    WalletVault? Function(WalletVault? current) update, {
    bool updateSelection = false,
  }) => _queueVaultMutation(() async {
    if (_vaultNeedsReload) {
      _vault = await _repository.load();
      _selectedAccountId =
          _vault?.selectedAccountId ?? accounts.firstOrNull?.id;
      _vaultNeedsReload = false;
      _notifyListeners();
    }
    final current = _vault;
    final next = update(current);
    if (identical(current, next)) return;
    try {
      if (next == null) {
        await _repository.delete();
      } else {
        await _repository.save(next);
      }
    } catch (_) {
      // A failed write may have committed. Reconcile before another mutation.
      _vaultNeedsReload = true;
      rethrow;
    }
    _vault = next;
    if (updateSelection) _selectedAccountId = next?.selectedAccountId;
    _notifyListeners();
  });

  @override
  void dispose() {
    _disposed = true;
    _syncGeneration++;
    for (final timer in _roastReconnectTimers.values) {
      timer.cancel();
    }
    _roastReconnectTimers.clear();
    _roastReconnectAttempts.clear();
    unawaited(_roastEvents?.cancel());
    final roastRuntime = _roastRuntime;
    if (roastRuntime != null) unawaited(roastRuntime.close());
    for (final pending in _pendingRoastSends.values) {
      if (!pending.completer.isCompleted) {
        pending.completer.complete(
          _RoastSendOutcome(
            error: const WalletSigningFailure(
              WalletSigningFailureKind.interrupted,
              'ROAST signer stopped.',
            ),
          ),
        );
      }
    }
    _pendingRoastSends.clear();
    for (final pending in _pendingRoastMessages.values) {
      if (!pending.isCompleted) {
        pending.completeError(
          const WalletSigningFailure(
            WalletSigningFailureKind.interrupted,
            'ROAST signer stopped.',
          ),
        );
      }
    }
    _pendingRoastMessages.clear();
    _pendingRoastMessageProgress.clear();
    _completedRoastMessages.clear();
    _storedRoastSigningOperations.clear();
    _addressDerivationCache.clear();
    _roastPresence.clear();
    for (final subscription in _syncSubscriptions.values) {
      unawaited(subscription.cancel());
    }
    _syncSubscriptions.clear();
    for (final service in _networkServices.values) {
      unawaited(service.close());
    }
    _networkServices.clear();
    super.dispose();
  }
}
