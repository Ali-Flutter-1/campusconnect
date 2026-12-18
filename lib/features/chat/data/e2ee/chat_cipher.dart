import 'dart:convert';

import 'package:cryptography/cryptography.dart';

/// An AES-GCM result as stored in Supabase: base64 of ciphertext‖tag, and the
/// base64 nonce.
class SealedBox {
  const SealedBox({required this.ciphertext, required this.nonce});

  final String ciphertext;
  final String nonce;
}

/// The cryptographic primitives behind end-to-end encrypted chat. Pure: no
/// storage, no network, so it can be unit-tested directly.
///
/// - Each device has an X25519 key pair, kept as its 32-byte seed.
/// - Each room epoch has a random 256-bit room key.
/// - A room key is wrapped for a device with AES-256-GCM under a key-encryption
///   key derived by HKDF-SHA256 from the X25519 shared secret of the sending
///   and receiving devices. Either side can derive it; nobody else can.
/// - Messages are AES-256-GCM under the room key, with the room, epoch, message
///   id and sending device bound in as authenticated data, so the server cannot
///   move a ciphertext to another row, room or sender without detection.
class ChatCipher {
  ChatCipher();

  static const int _tagLength = 16;
  static final List<int> _kekSalt = utf8.encode('connect.chat.kek.v1');

  final X25519 _x25519 = X25519();
  final AesGcm _aes = AesGcm.with256bits();
  final Hkdf _hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);

  /// 32 random bytes: a device seed or a room key.
  List<int> randomKey() => SecretKeyData.random(length: 32).bytes;

  /// The base64 X25519 public key of the device whose seed is [seed].
  Future<String> publicKeyOf(List<int> seed) async {
    final pair = await _x25519.newKeyPairFromSeed(seed);
    final public = await pair.extractPublicKey();
    return base64Encode(public.bytes);
  }

  /// Wraps [roomKey] from the device with [senderSeed] to the device whose
  /// public key is [recipientPublicKey].
  Future<SealedBox> wrapRoomKey({
    required List<int> roomKey,
    required List<int> senderSeed,
    required String recipientPublicKey,
    required List<int> aad,
  }) async {
    final kek = await _kek(senderSeed, recipientPublicKey);
    return _seal(roomKey, kek, aad);
  }

  /// Unwraps a room key sent by the device whose public key is
  /// [senderPublicKey]. Throws [SecretBoxAuthenticationError] if it was not
  /// wrapped by that device for this one, or was altered.
  Future<List<int>> unwrapRoomKey({
    required SealedBox wrapped,
    required List<int> recipientSeed,
    required String senderPublicKey,
    required List<int> aad,
  }) async {
    final kek = await _kek(recipientSeed, senderPublicKey);
    return _open(wrapped, kek, aad);
  }

  Future<SealedBox> encryptText(
    String plaintext, {
    required List<int> roomKey,
    required List<int> aad,
  }) =>
      _seal(utf8.encode(plaintext), SecretKey(roomKey), aad);

  /// Throws [SecretBoxAuthenticationError] on a wrong key or any tampering.
  Future<String> decryptText(
    SealedBox box, {
    required List<int> roomKey,
    required List<int> aad,
  }) async =>
      utf8.decode(await _open(box, SecretKey(roomKey), aad));

  /// Authenticated data for a message.
  static List<int> messageAad({
    required String room,
    required int epoch,
    required String messageId,
    required String senderDeviceId,
  }) =>
      utf8.encode(
        'connect.chat.msg.v1\n$room\n$epoch\n$messageId\n$senderDeviceId',
      );

  /// Authenticated data for a wrapped room key.
  static List<int> roomKeyAad({
    required String room,
    required int epoch,
    required String senderDeviceId,
    required String recipientDeviceId,
  }) =>
      utf8.encode(
        'connect.chat.key.v1\n$room\n$epoch\n$senderDeviceId\n$recipientDeviceId',
      );

  Future<SecretKey> _kek(List<int> ownSeed, String remotePublicKey) async {
    final pair = await _x25519.newKeyPairFromSeed(ownSeed);
    final shared = await _x25519.sharedSecretKey(
      keyPair: pair,
      remotePublicKey: SimplePublicKey(
        base64Decode(remotePublicKey),
        type: KeyPairType.x25519,
      ),
    );
    return _hkdf.deriveKey(secretKey: shared, nonce: _kekSalt);
  }

  Future<SealedBox> _seal(List<int> clear, SecretKey key, List<int> aad) async {
    final box = await _aes.encrypt(clear, secretKey: key, aad: aad);
    return SealedBox(
      ciphertext: base64Encode([...box.cipherText, ...box.mac.bytes]),
      nonce: base64Encode(box.nonce),
    );
  }

  Future<List<int>> _open(SealedBox sealed, SecretKey key, List<int> aad) {
    final bytes = base64Decode(sealed.ciphertext);
    if (bytes.length < _tagLength) {
      throw SecretBoxAuthenticationError();
    }
    final split = bytes.length - _tagLength;
    return _aes.decrypt(
      SecretBox(
        bytes.sublist(0, split),
        nonce: base64Decode(sealed.nonce),
        mac: Mac(bytes.sublist(split)),
      ),
      secretKey: key,
      aad: aad,
    );
  }
}
