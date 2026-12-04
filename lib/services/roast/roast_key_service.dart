import 'package:coinlib/coinlib.dart'
    show
        Address,
        Output,
        P2PKH,
        P2PKHAddress,
        P2SH,
        P2SHAddress,
        P2TR,
        P2TRAddress,
        bytesEqual,
        bytesToHex,
        generateRandomBytes,
        hexToBytes;
import 'package:noosphere_flutter/noosphere_flutter.dart';

import '../../models/roast_setup.dart';
import '../../models/wallet_network.dart';
import '../peercoin_network_service.dart';

class RoastParticipantMaterial({
  required final String cardId,
  required final String privateKeyHex,
  required final String publicKeyHex,
});

class RoastDerivedAddress({
  required final List<int> path,
  required final String pathLabel,
  required final String address,
  required final String internalKeyHex,
});

class RoastKeyService {
  const RoastKeyService();

  RoastParticipantMaterial generateParticipant() {
    final key = ECPrivateKey.generate();
    return RoastParticipantMaterial(
      cardId: bytesToHex(generateRandomBytes(16)),
      privateKeyHex: bytesToHex(key.data),
      publicKeyHex: ECCompressedPublicKey.fromPubkey(key.pubkey).hex,
    );
  }

  String newSetupId() => bytesToHex(generateRandomBytes(16));

  String normalizeParticipantPublicKey(String value) {
    final publicKeyHex = value.trim();
    if (publicKeyHex.length != 66 ||
        !(publicKeyHex.startsWith('02') || publicKeyHex.startsWith('03'))) {
      throw const FormatException(
        'Enter a compressed signer public key (66 hex characters starting '
        'with 02 or 03), not a Peercoin address.',
      );
    }
    try {
      return ECCompressedPublicKey.fromHex(publicKeyHex).hex;
    } on Object {
      throw const FormatException('The signer public key is invalid.');
    }
  }

  String participantCardFromPublicKey({
    required String name,
    required String publicKeyHex,
  }) {
    final participantName = name.trim();
    if (participantName.isEmpty) {
      throw const FormatException('Enter a name for this signer.');
    }
    return RoastExchangeCodec.encodeParticipantCard(
      cardId: newSetupId(),
      name: participantName,
      publicKeyHex: normalizeParticipantPublicKey(publicKeyHex),
    );
  }

  List<RoastParticipant> finalizeRoster(
    RoastSetup setup,
    List<String> encodedCards,
  ) {
    final cards = <({String cardId, String name, String publicKeyHex})>[
      (
        cardId: setup.localCardId,
        name: setup.participants.single.name,
        publicKeyHex: setup.participants.single.publicKeyHex,
      ),
      for (final encoded in encodedCards)
        RoastExchangeCodec.decodeParticipantCard(encoded),
    ];
    if (cards.length != setup.participantCount) {
      throw ArgumentError(
        'Expected ${setup.participantCount} participant cards.',
      );
    }
    if (cards.map((item) => item.cardId).toSet().length != cards.length ||
        cards.map((item) => item.publicKeyHex).toSet().length != cards.length) {
      throw ArgumentError('Participant cards must be unique.');
    }
    final canonicalCards = [
      for (final card in cards)
        (
          cardId: card.cardId,
          name: card.name,
          publicKeyHex: ECCompressedPublicKey.fromHex(card.publicKeyHex).hex,
        ),
    ]..sort((a, b) => a.publicKeyHex.compareTo(b.publicKeyHex));
    final participants = [
      for (var i = 0; i < canonicalCards.length; i++)
        RoastParticipant(
          cardId: canonicalCards[i].cardId,
          name: canonicalCards[i].name.trim(),
          identifierHex: Identifier.fromUint16(i + 1).toString(),
          publicKeyHex: canonicalCards[i].publicKeyHex,
        ),
    ];
    validateRoster(
      participants: participants,
      participantCount: setup.participantCount,
      threshold: setup.threshold,
      hostParticipantId: participants
          .singleWhere((participant) => participant.cardId == setup.localCardId)
          .identifierHex,
    );
    return participants;
  }

  void validateRoster({
    required List<RoastParticipant> participants,
    required int participantCount,
    required int threshold,
    required String hostParticipantId,
  }) {
    if (threshold < 2 ||
        threshold > participantCount ||
        participants.length != participantCount) {
      throw const FormatException('The ROAST roster has an invalid policy.');
    }
    if (participants.any(
      (participant) =>
          participant.cardId.trim().isEmpty ||
          participant.name.trim().isEmpty ||
          participant.identifierHex.trim().isEmpty,
    )) {
      throw const FormatException('The ROAST roster is incomplete.');
    }
    if (participants.map((item) => item.cardId).toSet().length !=
            participants.length ||
        participants.map((item) => item.identifierHex).toSet().length !=
            participants.length ||
        participants.map((item) => item.publicKeyHex).toSet().length !=
            participants.length) {
      throw const FormatException(
        'ROAST participant identifiers and keys must be unique.',
      );
    }
    for (final participant in participants) {
      Identifier.fromHex(participant.identifierHex);
      ECCompressedPublicKey.fromHex(participant.publicKeyHex);
    }
    if (!participants.any(
      (participant) => participant.identifierHex == hostParticipantId,
    )) {
      throw const FormatException('The ROAST host is not in the roster.');
    }
  }

  String groupFingerprint(RoastSetup setup) => bytesToHex(
    GroupConfig(
      id: setup.groupId,
      participants: {
        for (final participant in setup.participants)
          Identifier.fromHex(participant.identifierHex):
              ECCompressedPublicKey.fromHex(participant.publicKeyHex),
      },
    ).fingerprint,
  );

  void validateRoomInvite(RoastSetup draft, NoosphereRoomInvite link) {
    final invite = link.invite;
    if (!invite.expiresAt.isAfter(DateTime.now().toUtc())) {
      throw const FormatException('The ROAST invitation has expired.');
    }
    final privateKey = ECPrivateKey.fromHex(
      draft.localParticipantPrivateKeyHex,
    );
    if (invite.expectedParticipantPublicKey.hex !=
        draft.localParticipant.publicKeyHex) {
      throw const FormatException(
        'This room invitation is bound to another participant key.',
      );
    }
    invite.requirePrivateKey(privateKey);
  }

  RoastSetup applyRoomEnrollment(
    RoastSetup draft,
    RoomInvite invite,
    RoomSnapshot enrollment,
  ) {
    if (enrollment.lifecycle == RoomLifecycle.closed) {
      throw const FormatException('The enrollment room is closed.');
    }
    if (enrollment.roomId != invite.roomId ||
        !bytesEqual(
          enrollment.coordinatorEndpointId,
          invite.coordinatorEndpointId,
        )) {
      throw const FormatException(
        'The enrollment response does not match the room invitation.',
      );
    }
    if (enrollment.threshold != draft.threshold ||
        enrollment.expectedParticipants != draft.participantCount) {
      throw const FormatException(
        'The room signing policy does not match this wallet draft.',
      );
    }
    final publicKeys =
        enrollment.invites
            .map((invite) => invite.expectedParticipantPublicKey.hex)
            .toSet()
            .toList()
          ..sort();
    if (publicKeys.length != enrollment.expectedParticipants ||
        enrollment.participants.isEmpty ||
        !publicKeys.contains(draft.localParticipant.publicKeyHex) ||
        enrollment.participants.any(
          (participant) => !publicKeys.contains(participant.publicKey.hex),
        )) {
      throw const FormatException('The enrolled room roster is incomplete.');
    }
    // The host enrolls locally before remote invitations are returned. A
    // frozen room sorts participants by public key, so list order no longer
    // identifies the host; the durable enrollment time still does.
    final firstEnrolledAt = enrollment.participants
        .map((participant) => participant.enrolledAt)
        .reduce((first, next) => next.isBefore(first) ? next : first);
    final firstParticipants = enrollment.participants
        .where(
          (participant) =>
              participant.enrolledAt.isAtSameMomentAs(firstEnrolledAt),
        )
        .toList();
    if (firstParticipants.length != 1) {
      throw const FormatException('The room host identity is ambiguous.');
    }
    final hostParticipantPublicKeyHex = firstParticipants.single.publicKey.hex;
    final participants = [
      for (var index = 0; index < publicKeys.length; index++)
        if (publicKeys[index] == draft.localParticipant.publicKeyHex)
          RoastParticipant(
            cardId: draft.localParticipant.cardId,
            name: draft.localParticipant.name,
            identifierHex: Identifier.fromUint16(index + 1).toString(),
            publicKeyHex: publicKeys[index],
          )
        else
          RoastParticipant(
            cardId: '${invite.roomId}:${publicKeys[index]}',
            name: publicKeys[index] == hostParticipantPublicKeyHex
                ? 'Coordinator'
                : 'Signer ${index + 1}',
            identifierHex: Identifier.fromUint16(index + 1).toString(),
            publicKeyHex: publicKeys[index],
          ),
    ];
    final hostParticipantId = participants
        .singleWhere(
          (participant) =>
              participant.publicKeyHex == hostParticipantPublicKeyHex,
        )
        .identifierHex;
    validateRoster(
      participants: participants,
      participantCount: enrollment.expectedParticipants,
      threshold: enrollment.threshold,
      hostParticipantId: hostParticipantId,
    );
    var setup = RoastSetup(
      id: draft.id,
      groupId: invite.roomId,
      name: draft.name,
      role: RoastSetupRole.member,
      status: RoastSetupStatus.ready,
      threshold: enrollment.threshold,
      participantCount: enrollment.expectedParticipants,
      blockchainId: draft.blockchainId,
      networkId: draft.networkId,
      localCardId: draft.localCardId,
      localParticipantPrivateKeyHex: draft.localParticipantPrivateKeyHex,
      participants: participants,
      keyName: roastKeyName(invite.roomId),
      createdAt: draft.createdAt,
      irohIdentityIndex: draft.irohIdentityIndex,
      usesRoomEnrollment: true,
      hostParticipantId: hostParticipantId,
      coordinatorId: PublicKey.fromBytes(enrollment.coordinatorEndpointId)
          .toZ32(),
    );
    setup = setup.copyWith(groupFingerprintHex: groupFingerprint(setup));
    return setup;
  }

  RoastDerivedAddress deriveAddress({
    required String groupKeyHex,
    required int threshold,
    required WalletNetwork network,
    required int accountIndex,
    String? pathLabel,
  }) {
    final preset = PeercoinNetworks.fromWalletNetwork(network);
    final path = pathLabel == null
        ? thresholdBip86DerivationPath(
            coinType: preset.coinType,
            account: accountIndex,
          )
        : _parsePathLabel(pathLabel);
    if (path.isEmpty) {
      throw const FormatException('Invalid ROAST derivation path.');
    }
    final info = deriveThresholdGroupKey(
      groupKey: ECCompressedPublicKey.fromHex(groupKeyHex),
      threshold: threshold,
      path: path,
    );
    final address = P2TRAddress.fromTaproot(
      Taproot(internalKey: info.groupKey),
      hrp: preset.network.bech32Hrp,
    ).toString();
    return RoastDerivedAddress(
      path: path,
      pathLabel: 'R/${path.join('/')}',
      address: address,
      internalKeyHex: info.groupKey.hex,
    );
  }

  static List<int> _parsePathLabel(String label) {
    final components = label.split('/');
    if (components.length < 2 || components.first != 'R') {
      throw const FormatException('Invalid ROAST derivation path.');
    }
    try {
      return List.unmodifiable(components.skip(1).map(int.parse));
    } on FormatException {
      throw const FormatException('Invalid ROAST derivation path.');
    }
  }

  String scriptHexForAddress(WalletNetwork network, String address) {
    final preset = PeercoinNetworks.fromWalletNetwork(network);
    return bytesToHex(
      Address.fromString(address, preset.network).program.script.compiled,
    );
  }

  String addressForScript(WalletNetwork network, String scriptHex) {
    final preset = PeercoinNetworks.fromWalletNetwork(network);
    final program = Output.fromScriptBytes(
      BigInt.zero,
      hexToBytes(scriptHex),
    ).program;
    return switch (program) {
      P2TR() => P2TRAddress.fromTweakedKeyX(
        program.data,
        hrp: preset.network.bech32Hrp,
      ).toString(),
      P2PKH() => P2PKHAddress.fromHash(
        program.pkHash,
        version: preset.network.p2pkhPrefix,
      ).toString(),
      P2SH() => P2SHAddress.fromHash(
        program.scriptHash,
        version: preset.network.p2shPrefix,
      ).toString(),
      _ => 'Unsupported output script',
    };
  }
}
