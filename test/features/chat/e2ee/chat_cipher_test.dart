import 'package:connect/features/chat/data/e2ee/chat_cipher.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final cipher = ChatCipher();

  List<int> msgAad({String id = 'm1', int epoch = 1, String device = 'dA'}) =>
      ChatCipher.messageAad(
        room: 'global',
        epoch: epoch,
        messageId: id,
        senderDeviceId: device,
      );

  group('messages', () {
    test('round-trips text, including emoji and non-Latin scripts', () async {
      final key = cipher.randomKey();
      const text = 'Hello 👋 — مرحبا — 你好';
      final box = await cipher.encryptText(text, roomKey: key, aad: msgAad());

      expect(box.ciphertext, isNot(contains('Hello')));
      expect(
        await cipher.decryptText(box, roomKey: key, aad: msgAad()),
        text,
      );
    });

    test('uses a fresh nonce for every message', () async {
      final key = cipher.randomKey();
      final a = await cipher.encryptText('same', roomKey: key, aad: msgAad());
      final b = await cipher.encryptText('same', roomKey: key, aad: msgAad());

      expect(a.nonce, isNot(b.nonce));
      expect(a.ciphertext, isNot(b.ciphertext));
    });

    test('rejects the wrong room key', () async {
      final box = await cipher.encryptText(
        'secret',
        roomKey: cipher.randomKey(),
        aad: msgAad(),
      );

      expect(
        cipher.decryptText(box, roomKey: cipher.randomKey(), aad: msgAad()),
        throwsA(isA<SecretBoxAuthenticationError>()),
      );
    });

    test('rejects a ciphertext moved to another message, epoch or sender',
        () async {
      final key = cipher.randomKey();
      final box = await cipher.encryptText('hi', roomKey: key, aad: msgAad());

      for (final aad in [
        msgAad(id: 'm2'),
        msgAad(epoch: 2),
        msgAad(device: 'dB'),
      ]) {
        expect(
          cipher.decryptText(box, roomKey: key, aad: aad),
          throwsA(isA<SecretBoxAuthenticationError>()),
        );
      }
    });

    test('rejects a tampered ciphertext', () async {
      final key = cipher.randomKey();
      final box = await cipher.encryptText('pay £5', roomKey: key, aad: msgAad());
      final chars = box.ciphertext.split('');
      chars[2] = chars[2] == 'A' ? 'B' : 'A';
      final tampered = SealedBox(ciphertext: chars.join(), nonce: box.nonce);

      expect(
        cipher.decryptText(tampered, roomKey: key, aad: msgAad()),
        throwsA(isA<SecretBoxAuthenticationError>()),
      );
    });
  });

  group('room key wrapping', () {
    List<int> keyAad({String from = 'dA', String to = 'dB'}) =>
        ChatCipher.roomKeyAad(
          room: 'global',
          epoch: 1,
          senderDeviceId: from,
          recipientDeviceId: to,
        );

    test('only the intended recipient device can unwrap', () async {
      final alice = cipher.randomKey();
      final bob = cipher.randomKey();
      final eve = cipher.randomKey();
      final roomKey = cipher.randomKey();

      final wrapped = await cipher.wrapRoomKey(
        roomKey: roomKey,
        senderSeed: alice,
        recipientPublicKey: await cipher.publicKeyOf(bob),
        aad: keyAad(),
      );

      expect(
        await cipher.unwrapRoomKey(
          wrapped: wrapped,
          recipientSeed: bob,
          senderPublicKey: await cipher.publicKeyOf(alice),
          aad: keyAad(),
        ),
        roomKey,
      );
      expect(
        cipher.unwrapRoomKey(
          wrapped: wrapped,
          recipientSeed: eve,
          senderPublicKey: await cipher.publicKeyOf(alice),
          aad: keyAad(),
        ),
        throwsA(isA<SecretBoxAuthenticationError>()),
      );
    });

    test('rejects a key claiming to come from a different device', () async {
      final alice = cipher.randomKey();
      final bob = cipher.randomKey();
      final mallory = cipher.randomKey();

      // Mallory wraps a key of her choosing for Bob...
      final forged = await cipher.wrapRoomKey(
        roomKey: cipher.randomKey(),
        senderSeed: mallory,
        recipientPublicKey: await cipher.publicKeyOf(bob),
        aad: keyAad(),
      );

      // ...but Bob unwraps against Alice's public key, as the row claims.
      expect(
        cipher.unwrapRoomKey(
          wrapped: forged,
          recipientSeed: bob,
          senderPublicKey: await cipher.publicKeyOf(alice),
          aad: keyAad(),
        ),
        throwsA(isA<SecretBoxAuthenticationError>()),
      );
    });

    test('a device seed always gives the same public key', () async {
      final seed = cipher.randomKey();
      expect(await cipher.publicKeyOf(seed), await cipher.publicKeyOf(seed));
    });
  });
}
