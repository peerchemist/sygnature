import 'dart:typed_data';

import 'package:coinlib/coinlib.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sygnature_ng/models/electrumx_utxo.dart';
import 'package:sygnature_ng/models/wallet_network.dart';
import 'package:sygnature_ng/models/wallet_transaction.dart';
import 'package:sygnature_ng/services/peercoin_network_service.dart';
import 'package:sygnature_ng/services/roast/roast_key_service.dart';
import 'package:sygnature_ng/services/roast/roast_runtime.dart';
import 'package:sygnature_ng/services/wallet_transaction_service.dart';
import 'package:sygnature_ng/services/wallet_key_service.dart';

import 'fixtures/peercoin_taproot_transaction_fixture.dart';

void main() {
  const service = CoinlibWalletTransactionService();
  final sourceKeyHex = '${List.filled(63, '0').join()}1';
  late ECPrivateKey sourceKey;
  late ECPrivateKey destinationKey;
  late String sourceAddress;
  late String destinationAddress;

  WalletTransactionPreview prepareSingle({
    required String accountId,
    required WalletNetwork network,
    required String sourceAddress,
    required List<ElectrumxUtxo> availableUtxos,
    required WalletSendRequest request,
  }) => service.prepare(
    accountId: accountId,
    network: network,
    sourceAddress: sourceAddress,
    availableUtxos: availableUtxos,
    request: request,
    ownedAddressPaths: {sourceAddress: 'receive-path'},
    changeAddress: sourceAddress,
    changeDerivationPath: 'receive-path',
    changeAddressIndex: 0,
  );

  SignedWalletTransaction signSingle(
    WalletNetwork network,
    WalletTransactionPreview preview,
    String privateKeyHex,
  ) => service.sign(
    network: network,
    preview: preview,
    privateKeysByAddress: {
      for (final utxo in preview.selectedUtxos)
        utxo.address: hexToBytes(privateKeyHex),
    },
  );

  setUpAll(() async {
    await loadCoinlib();
    sourceKey = ECPrivateKey.fromHex(sourceKeyHex);
    destinationKey = ECPrivateKey.fromHex('${List.filled(63, '0').join()}2');
    sourceAddress = P2TRAddress.fromTweakedKey(
      sourceKey.pubkey,
      hrp: Network.mainnet.bech32Hrp,
    ).toString();
    destinationAddress = P2TRAddress.fromTweakedKey(
      destinationKey.pubkey,
      hrp: Network.mainnet.bech32Hrp,
    ).toString();
  });

  test('prepares and signs a Taproot key-path spend', () {
    final preview = prepareSingle(
      accountId: 'wallet-0',
      network: PeercoinNetworks.mainnet,
      sourceAddress: sourceAddress,
      availableUtxos: [
        ElectrumxUtxo(
          address: sourceAddress,
          txHash: List.filled(64, 'a').join(),
          txPos: 1,
          height: 100,
          value: 2000000,
        ),
      ],
      request: WalletSendRequest(
        destinationAddress: destinationAddress,
        amountSats: 1000000,
        feeRateSatsPerKb: Network.mainnet.feePerKb.toInt(),
        signingMessage: 'Quarterly hosting bill',
      ),
    );

    expect(preview.selectedUtxos, hasLength(1));
    expect(preview.amountSats, 1000000);
    expect(preview.signingMessage, 'Quarterly hosting bill');
    expect(
      preview.feeSats,
      greaterThanOrEqualTo(Network.mainnet.minFee.toInt()),
    );
    expect(preview.changeSats, 2000000 - preview.amountSats - preview.feeSats);

    final signed = signSingle(PeercoinNetworks.mainnet, preview, sourceKeyHex);
    final transaction = Transaction.fromHex(signed.rawTransactionHex);

    expect(transaction.complete, isTrue);
    expect(transaction.txid, signed.transactionId);
    expect(transaction.inputs, hasLength(1));
    expect(transaction.outputs, hasLength(2));
    expect(
      transaction.outputs.any(
        (output) => bytesEqual(
          output.scriptPubKey,
          Address.fromString(
            sourceAddress,
            Network.mainnet,
          ).program.script.compiled,
        ),
      ),
      isTrue,
    );
  });

  test('rejects destination addresses from another network', () {
    final testnetAddresses = [
      P2TRAddress.fromTweakedKey(
        destinationKey.pubkey,
        hrp: Network.testnet.bech32Hrp,
      ),
      P2PKHAddress.fromPublicKey(
        destinationKey.pubkey,
        version: Network.testnet.p2pkhPrefix,
      ),
      P2SHAddress.fromRedeemScript(
        P2PKH.fromPublicKey(destinationKey.pubkey).script,
        version: Network.testnet.p2shPrefix,
      ),
    ];

    for (final testnetAddress in testnetAddresses) {
      expect(
        () => prepareSingle(
          accountId: 'wallet-0',
          network: PeercoinNetworks.mainnet,
          sourceAddress: sourceAddress,
          availableUtxos: const [],
          request: WalletSendRequest(
            destinationAddress: testnetAddress.toString(),
            amountSats: 1000000,
            feeRateSatsPerKb: 10000,
          ),
        ),
        throwsA(isA<InvalidDestinationAddress>()),
      );
    }
  });

  test('sends Taproot funds to P2PKH and P2SH addresses', () {
    final destinations = [
      P2PKHAddress.fromPublicKey(
        destinationKey.pubkey,
        version: Network.mainnet.p2pkhPrefix,
      ),
      P2SHAddress.fromRedeemScript(
        P2PKH.fromPublicKey(destinationKey.pubkey).script,
        version: Network.mainnet.p2shPrefix,
      ),
    ];

    for (final destination in destinations) {
      final preview = prepareSingle(
        accountId: 'wallet-0',
        network: PeercoinNetworks.mainnet,
        sourceAddress: sourceAddress,
        availableUtxos: [
          ElectrumxUtxo(
            address: sourceAddress,
            txHash: List.filled(64, 'e').join(),
            txPos: 0,
            height: 100,
            value: 2000000,
          ),
        ],
        request: WalletSendRequest(
          destinationAddress: destination.toString(),
          amountSats: 1000000,
          feeRateSatsPerKb: Network.mainnet.feePerKb.toInt(),
        ),
      );
      final signed = signSingle(
        PeercoinNetworks.mainnet,
        preview,
        sourceKeyHex,
      );
      final transaction = Transaction.fromHex(signed.rawTransactionHex);

      expect(transaction.complete, isTrue);
      expect(
        transaction.outputs.any(
          (output) => bytesEqual(
            output.scriptPubKey,
            destination.program.script.compiled,
          ),
        ),
        isTrue,
      );
    }
  });

  test('formats P2PKH and P2SH outputs for ROAST review', () {
    const keyService = RoastKeyService();
    final destinations = [
      P2PKHAddress.fromPublicKey(
        destinationKey.pubkey,
        version: Network.mainnet.p2pkhPrefix,
      ),
      P2SHAddress.fromRedeemScript(
        P2PKH.fromPublicKey(destinationKey.pubkey).script,
        version: Network.mainnet.p2shPrefix,
      ),
    ];

    for (final destination in destinations) {
      final scriptHex = bytesToHex(destination.program.script.compiled);
      expect(
        keyService.addressForScript(PeercoinNetworks.mainnet, scriptHex),
        destination.toString(),
      );
    }
  });

  test('assembles and verifies externally produced threshold signatures', () {
    final taproot = Taproot(internalKey: sourceKey.pubkey);
    final thresholdAddress = P2TRAddress.fromTaproot(
      taproot,
      hrp: Network.mainnet.bech32Hrp,
    ).toString();
    final preview = prepareSingle(
      accountId: 'shared-wallet-0',
      network: PeercoinNetworks.mainnet,
      sourceAddress: thresholdAddress,
      availableUtxos: [
        ElectrumxUtxo(
          address: thresholdAddress,
          txHash: List.filled(64, 'd').join(),
          txPos: 0,
          height: 100,
          value: 2000000,
        ),
      ],
      request: WalletSendRequest(
        destinationAddress: destinationAddress,
        amountSats: 1000000,
        feeRateSatsPerKb: Network.mainnet.feePerKb.toInt(),
      ),
    );
    final unsigned = service.prepareThresholdSigning(
      network: PeercoinNetworks.mainnet,
      preview: preview,
    );
    final restored = ThresholdWalletTransaction.fromJson(unsigned.toJson());
    expect(
      bytesToHex(restored.transaction.toBytes()),
      bytesToHex(unsigned.transaction.toBytes()),
    );
    expect(
      restored.signatureHashes.map(bytesToHex),
      unsigned.signatureHashes.map(bytesToHex),
    );
    final tweakedPrivateKey = taproot.tweakPrivateKey(sourceKey);
    final signatures = [
      for (final hash in unsigned.signatureHashes)
        SchnorrSignature.sign(tweakedPrivateKey, hash).data,
    ];

    final signed = service.completeThresholdSigning(
      transaction: restored,
      signatures: signatures,
      expectedInternalKeysHex: [sourceKey.pubkey.hex],
    );

    expect(Transaction.fromHex(signed.rawTransactionHex).complete, isTrue);
    expect(
      () => service.completeThresholdSigning(
        transaction: unsigned,
        signatures: [SchnorrSignature.sign(destinationKey, Uint8List(32)).data],
        expectedInternalKeysHex: [sourceKey.pubkey.hex],
      ),
      throwsA(isA<WalletTransactionRejected>()),
    );
  });

  test('matches the deterministic Taproot transaction fixture', () {
    final internalKey = ECPrivateKey.fromHex(fixtureInternalPrivateKeyHex);
    final taproot = Taproot(internalKey: internalKey.pubkey);
    final spendKey = taproot.tweakPrivateKey(internalKey);
    final destinationKey = ECPrivateKey.fromHex(
      fixtureDestinationPrivateKeyHex,
    );

    expect(internalKey.pubkey.hex, fixtureInternalPublicKeyHex);
    expect(bytesToHex(spendKey.data), fixtureSpendPrivateKeyHex);
    expect(
      P2TRAddress.fromTaproot(
        taproot,
        hrp: Network.mainnet.bech32Hrp,
      ).toString(),
      fixtureSourceAddress,
    );
    expect(
      P2TRAddress.fromTweakedKey(
        destinationKey.pubkey,
        hrp: Network.mainnet.bech32Hrp,
      ).toString(),
      fixtureDestinationAddress,
    );

    final preview = prepareSingle(
      accountId: 'fixture-wallet',
      network: PeercoinNetworks.mainnet,
      sourceAddress: fixtureSourceAddress,
      availableUtxos: const [
        ElectrumxUtxo(
          address: fixtureSourceAddress,
          txHash: fixtureUtxoTransactionId,
          txPos: fixtureUtxoIndex,
          height: 100,
          value: fixtureUtxoValue,
        ),
      ],
      request: const WalletSendRequest(
        destinationAddress: fixtureDestinationAddress,
        amountSats: 0,
        feeRateSatsPerKb: fixtureFeeRate,
        maximum: true,
      ),
    );

    expect(preview.amountSats, fixtureAmount);
    expect(preview.feeSats, fixtureFee);
    expect(preview.changeSats, fixtureChange);

    final unsigned = service.prepareThresholdSigning(
      network: PeercoinNetworks.mainnet,
      preview: preview,
    );
    expect(
      bytesToHex(unsigned.transaction.toBytes()),
      fixtureUnsignedTransactionHex,
    );
    expect(
      bytesToHex(unsigned.signatureHashes.single),
      fixtureSignatureHashHex,
    );

    final signature = SchnorrSignature.sign(
      spendKey,
      unsigned.signatureHashes.single,
    );
    expect(bytesToHex(signature.data), fixtureSignatureHex);

    final thresholdSigned = service.completeThresholdSigning(
      transaction: unsigned,
      signatures: [signature.data],
      expectedInternalKeysHex: [fixtureInternalPublicKeyHex],
    );
    expect(thresholdSigned.rawTransactionHex, fixtureSignedTransactionHex);
    expect(thresholdSigned.transactionId, fixtureTransactionId);

    final locallySigned = signSingle(
      PeercoinNetworks.mainnet,
      preview,
      fixtureSpendPrivateKeyHex,
    );
    expect(locallySigned.rawTransactionHex, fixtureSignedTransactionHex);
    expect(locallySigned.transactionId, fixtureTransactionId);
  });

  test('maximum spend deducts the fee and creates no change', () {
    final preview = prepareSingle(
      accountId: 'wallet-0',
      network: PeercoinNetworks.mainnet,
      sourceAddress: sourceAddress,
      availableUtxos: [
        ElectrumxUtxo(
          address: sourceAddress,
          txHash: List.filled(64, 'c').join(),
          txPos: 0,
          height: 100,
          value: 40000,
        ),
        ElectrumxUtxo(
          address: sourceAddress,
          txHash: List.filled(64, 'c').join(),
          txPos: 1,
          height: 100,
          value: 60000,
        ),
      ],
      request: WalletSendRequest(
        destinationAddress: destinationAddress,
        amountSats: 0,
        feeRateSatsPerKb: Network.mainnet.feePerKb.toInt(),
        maximum: true,
      ),
    );

    expect(preview.changeSats, 0);
    expect(preview.amountSats + preview.feeSats, 100000);
    expect(preview.selectedUtxos.map((utxo) => utxo.txPos), [0, 1]);
    final signed = signSingle(PeercoinNetworks.mainnet, preview, sourceKeyHex);
    expect(
      Transaction.fromHex(signed.rawTransactionHex).inputs
          .map((input) => input.prevOut.n),
      [0, 1],
    );
  });

  test('rejects amounts that do not leave enough value for the fee', () {
    expect(
      () => prepareSingle(
        accountId: 'wallet-0',
        network: PeercoinNetworks.mainnet,
        sourceAddress: sourceAddress,
        availableUtxos: [
          ElectrumxUtxo(
            address: sourceAddress,
            txHash: List.filled(64, 'b').join(),
            txPos: 0,
            height: 100,
            value: 1000000,
          ),
        ],
        request: WalletSendRequest(
          destinationAddress: destinationAddress,
          amountSats: 1000000,
          feeRateSatsPerKb: 10000,
        ),
      ),
      throwsA(isA<WalletInsufficientFunds>()),
    );
  });

  test(
    'signs mixed-index inputs and sends change to an explicit successor',
    () {
      final keyService = CoinlibWalletKeyService();
      final seed = Uint8List.fromList(List.generate(64, (index) => index));
      final keys = [
        for (var index = 0; index < 3; index++)
          keyService.deriveSpendKey(
            network: PeercoinNetworks.mainnet,
            rootSeed: seed,
            accountIndex: 0,
            addressIndex: index,
          ),
      ];
      addTearDown(() {
        seed.fillRange(0, seed.length, 0);
        for (final key in keys) {
          key.fillRange(0, key.length, 0);
        }
      });
      final firstKey = ECPrivateKey(keys[0]);
      final secondKey = ECPrivateKey(keys[1]);
      final changeKey = ECPrivateKey(keys[2]);
      String addressFor(ECPrivateKey key) => P2TRAddress.fromTweakedKey(
        key.pubkey,
        hrp: Network.mainnet.bech32Hrp,
      ).toString();
      final firstAddress = addressFor(firstKey);
      final secondAddress = addressFor(secondKey);
      final changeAddress = addressFor(changeKey);
      final preview = service.prepare(
        accountId: 'wallet-0',
        network: PeercoinNetworks.mainnet,
        sourceAddress: firstAddress,
        availableUtxos: [
          ElectrumxUtxo(
            address: firstAddress,
            txHash: List.filled(64, '1').join(),
            txPos: 0,
            height: 10,
            value: 600000,
          ),
          ElectrumxUtxo(
            address: secondAddress,
            txHash: List.filled(64, '2').join(),
            txPos: 1,
            height: 11,
            value: 600000,
          ),
        ],
        request: WalletSendRequest(
          destinationAddress: destinationAddress,
          amountSats: 1000000,
          feeRateSatsPerKb: Network.mainnet.feePerKb.toInt(),
          useNewChangeAddress: true,
        ),
        ownedAddressPaths: {
          firstAddress: "m/86'/6'/0'/0/0",
          secondAddress: "m/86'/6'/0'/0/1",
        },
        changeAddress: changeAddress,
        changeDerivationPath: "m/86'/6'/0'/0/2",
        changeAddressIndex: 2,
      );

      expect(preview.selectedUtxos, hasLength(2));
      expect(preview.changeAddress, changeAddress);
      expect(preview.changeAddressIndex, 2);
      final signed = service.sign(
        network: PeercoinNetworks.mainnet,
        preview: preview,
        privateKeysByAddress: {firstAddress: keys[0], secondAddress: keys[1]},
      );
      final transaction = Transaction.fromHex(signed.rawTransactionHex);

      expect(transaction.complete, isTrue);
      final previousOutputs = [
        for (final utxo in preview.selectedUtxos)
          Output.fromAddress(
            BigInt.from(utxo.value),
            Address.fromString(utxo.address, Network.mainnet),
          ),
      ];
      final publicKeys = {
        firstAddress: firstKey.pubkey,
        secondAddress: secondKey.pubkey,
      };
      for (var index = 0; index < transaction.inputs.length; index++) {
        final input = transaction.inputs[index] as TaprootKeyInput;
        expect(
          input.insig!.signature.verify(
            publicKeys[preview.selectedUtxos[index].address]!,
            TaprootSignatureHasher(
              TaprootKeySignDetails(
                tx: transaction,
                inputN: index,
                prevOuts: previousOutputs,
              ),
            ).hash,
          ),
          isTrue,
        );
      }
      expect(
        transaction.outputs.any(
          (output) => bytesEqual(
            output.scriptPubKey,
            Address.fromString(
              changeAddress,
              Network.mainnet,
            ).program.script.compiled,
          ),
        ),
        isTrue,
      );
    },
  );

  test('round trips authenticated ROAST change metadata', () {
    final encoded = encodeRoastTransactionRequestMetadata(
      RoastTransactionRequestMetadata(
        message: 'Check the invoice',
        addressSchemeVersion: 1,
        accountIndex: 4,
        changeOutputIndex: 1,
        changeDerivationPath: const [0, 6, 4, 0, 0, 7],
      ),
    );
    final decoded = decodeRoastTransactionRequestMetadata(encoded)!;

    expect(decoded.message, 'Check the invoice');
    expect(decoded.addressSchemeVersion, 1);
    expect(decoded.accountIndex, 4);
    expect(decoded.changeOutputIndex, 1);
    expect(decoded.changeDerivationPath, [0, 6, 4, 0, 0, 7]);
    expect(decodeRoastTransactionRequestMetadata('ordinary note'), isNull);
  });
}
