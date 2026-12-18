// Live test of key rotation after a real account deletion. Two phases, with the
// account deleted in the Supabase dashboard in between:
//
//   E2EE_PHASE=setup  flutter test test_live/e2ee_rotation_test.dart
//   (delete e2ee-test-revoke@root.edu in Authentication -> Users)
//   E2EE_PHASE=verify flutter test test_live/e2ee_rotation_test.dart
//
// Needs env: E2EE_URL, E2EE_KEY, E2EE_PASSWORD, E2EE_STATE_DIR (a folder kept
// between the phases: it holds each test device's keys, like a phone would).
import 'dart:convert';
import 'dart:io';

import 'package:connect/features/chat/data/datasources/chat_remote_data_source.dart';
import 'package:connect/features/chat/data/e2ee/chat_cipher.dart';
import 'package:connect/features/chat/data/e2ee/chat_key_manager.dart';
import 'package:connect/features/chat/data/e2ee/key_vault.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

/// A device's key storage, kept in a file so it survives between phases.
class FileVault implements KeyVault {
  FileVault(this.file);
  final File file;

  Map<String, dynamic> _all() =>
      file.existsSync() ? jsonDecode(file.readAsStringSync()) : {};

  @override
  Future<String?> read(String key) async => _all()[key] as String?;

  @override
  Future<void> write(String key, String value) async =>
      file.writeAsStringSync(jsonEncode({..._all(), key: value}));
}

class Phone {
  Phone(this.client, this.vault) {
    keys = SupabaseChatKeyManager(client, vault, cipher);
    chat = ChatRemoteDataSourceImpl(client, keys, cipher);
  }
  final SupabaseClient client;
  final FileVault vault;
  final cipher = ChatCipher();
  late final SupabaseChatKeyManager keys;
  late final ChatRemoteDataSourceImpl chat;
  String get uid => client.auth.currentUser!.id;
}

void main() {
  final env = Platform.environment;
  final phase = env['E2EE_PHASE'];
  final stateDir = Directory(env['E2EE_STATE_DIR']!)..createSync(recursive: true);
  final stateFile = File('${stateDir.path}/rotation_state.json');
  const before = 'sent before R was removed';
  const after = 'sent after R was removed';

  SupabaseClient client() => SupabaseClient(
        env['E2EE_URL']!,
        env['E2EE_KEY']!,
        authOptions:
            const AuthClientOptions(authFlowType: AuthFlowType.implicit),
      );

  Future<SupabaseClient> login(String email, {bool create = false}) async {
    final c = client();
    try {
      await c.auth.signInWithPassword(email: email, password: env['E2EE_PASSWORD']!);
    } on AuthException {
      if (!create) rethrow;
      final res = await c.auth.signUp(email: email, password: env['E2EE_PASSWORD']!);
      await c.from('profiles').upsert(
        {'id': res.user!.id, 'email': email, 'full_name': 'E2EE Revoke Test', 'role': 'student'},
        ignoreDuplicates: true,
      );
    }
    return c;
  }

  Future<Phone> phone(String name, String email, {bool create = false}) async =>
      Phone(await login(email, create: create),
          FileVault(File('${stateDir.path}/vault_$name.json')));

  Future<String?> readable(Phone p, String room, String text) async {
    final messages = await p.chat.getMessages(room, limit: 50);
    for (final m in messages) {
      if (m.content == text && !m.locked) return m.content;
    }
    return null;
  }

  test('setup: A, B and R share epoch 1 of a fresh room', () async {
    final room = 'e2ee-rotation-${DateTime.now().millisecondsSinceEpoch}';
    final a = await phone('a', 'e2ee-test-a@root.edu');
    final b = await phone('b', 'e2ee-test-b@root.edu');
    final r = await phone('r', 'e2ee-test-revoke@root.edu', create: true);

    await a.keys.sync(room, force: true); // creates epoch 1
    await b.keys.deviceId();
    await r.keys.deviceId();
    await a.keys.sync(room, force: true); // shares with B and R
    await b.keys.sync(room, force: true);
    await r.keys.sync(room, force: true);

    await a.chat.sendMessage(room: room, content: before);
    expect(await readable(b, room, before), before);
    expect(await readable(r, room, before), before);
    expect((await r.keys.currentKey(room)).epoch, 1);

    stateFile.writeAsStringSync(jsonEncode({
      'room': room,
      'r_uid': r.uid,
      'r_device': await r.keys.deviceId(),
    }));
    // ignore: avoid_print
    print('READY. Now delete e2ee-test-revoke@root.edu (uid ${r.uid}) '
        'in Supabase -> Authentication -> Users. Room: $room');
  }, skip: phase != 'setup');

  test('verify: deleting R rotates the key and locks R out of new messages',
      () async {
    final state = jsonDecode(stateFile.readAsStringSync()) as Map<String, dynamic>;
    final room = state['room'] as String;
    final rDevice = state['r_device'] as String;
    final a = await phone('a', 'e2ee-test-a@root.edu');
    final b = await phone('b', 'e2ee-test-b@root.edu');

    // R's account and device are really gone.
    await expectLater(
      login('e2ee-test-revoke@root.edu'),
      throwsA(isA<AuthException>()),
    );
    expect(
      await a.client.from('chat_devices').select('id').eq('id', rDevice).maybeSingle(),
      isNull,
    );

    // The server flagged the room's key for rotation.
    var epochs = await a.client
        .from('chat_room_epochs')
        .select('epoch, needs_rotation')
        .eq('room', room)
        .order('epoch', ascending: true);
    // Epoch 1 was the latest when R went, so it carries the rotation flag.
    expect(epochs.first, {'epoch': 1, 'needs_rotation': true});

    // A (still holding epoch 1) opens epoch 2 and shares it.
    await a.keys.sync(room, force: true);
    epochs = await a.client
        .from('chat_room_epochs')
        .select('epoch, needs_rotation')
        .eq('room', room)
        .order('epoch', ascending: true);
    expect(epochs.map((e) => e['epoch']), [1, 2]);
    expect(epochs.last['needs_rotation'], isFalse);
    expect((await a.keys.currentKey(room)).epoch, 2);

    final recipients = (await a.client
            .from('chat_room_keys')
            .select('recipient_device_id')
            .eq('room', room)
            .eq('epoch', 2))
        .map((r) => r['recipient_device_id'])
        .toSet();
    expect(recipients, contains(await a.keys.deviceId()));
    expect(recipients, contains(await b.keys.deviceId()));
    expect(recipients, isNot(contains(rDevice)));

    // New messages use epoch 2; B (still a member) reads them.
    await b.keys.sync(room, force: true);
    expect((await b.keys.currentKey(room)).epoch, 2);
    await a.chat.sendMessage(room: room, content: after);
    expect(await readable(b, room, after), after);
    final row = await a.client
        .from('chat_messages')
        .select('id, ciphertext, nonce, key_epoch, sender_device_id')
        .eq('room', room)
        .eq('key_epoch', 2)
        .limit(1)
        .single();

    // R's phone still has what it had: epoch 1 only.
    final rStored = jsonDecode(File('${stateDir.path}/vault_r.json')
        .readAsStringSync()) as Map<String, dynamic>;
    final rKeys = jsonDecode(rStored['chat_e2ee.${state['r_uid']}.room_keys'] as String)
        as Map<String, dynamic>;
    final rRoomKeys = rKeys[room] as Map<String, dynamic>;
    expect(rRoomKeys.keys, ['1'], reason: 'R must never get epoch 2');
    final rEpoch1 = base64Decode(rRoomKeys['1'] as String);

    // With it, the new message cannot be decrypted, under any epoch label.
    final cipher = ChatCipher();
    for (final epoch in [1, 2]) {
      await expectLater(
        cipher.decryptText(
          SealedBox(
            ciphertext: row['ciphertext'] as String,
            nonce: row['nonce'] as String,
          ),
          roomKey: rEpoch1,
          aad: ChatCipher.messageAad(
            room: room,
            epoch: epoch,
            messageId: row['id'] as String,
            senderDeviceId: row['sender_device_id'] as String,
          ),
        ),
        throwsA(isA<SecretBoxAuthenticationError>()),
      );
    }

    // History stays readable for members.
    expect(await readable(b, room, before), before);
  }, skip: phase != 'verify');
}
