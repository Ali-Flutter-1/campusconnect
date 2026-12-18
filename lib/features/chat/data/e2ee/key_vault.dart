import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Where a device keeps its private key and the room keys it has unwrapped.
abstract interface class KeyVault {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
}

/// [KeyVault] on Android secure storage: values are encrypted with a key held
/// in the Android Keystore, so they cannot be read off the device's storage.
/// (Auto Backup is disabled in the manifest so they are never copied off it.)
class SecureKeyVault implements KeyVault {
  const SecureKeyVault([this._storage = const FlutterSecureStorage()]);

  final FlutterSecureStorage _storage;

  @override
  Future<String?> read(String key) => _storage.read(key: key);

  @override
  Future<void> write(String key, String value) =>
      _storage.write(key: key, value: value);
}
