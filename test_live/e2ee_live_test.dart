// Live end-to-end encryption test against the real Supabase project.
// Run: flutter test test_live/e2ee_live_test.dart
// Needs env: E2EE_URL, E2EE_KEY, E2EE_PASSWORD. Uses its own chat room, never
// 'global'.
import 'dart:async';
import 'dart:io';

import 'package:connect/features/chat/data/datasources/chat_remote_data_source.dart';
import 'package:connect/features/chat/data/e2ee/chat_cipher.dart';
import 'package:connect/features/chat/data/e2ee/chat_key_manager.dart';
import 'package:connect/features/chat/data/e2ee/key_vault.dart';
import 'package:connect/features/chat/domain/entities/chat_change.dart';
import 'package:connect/features/chat/domain/entities/chat_message.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class MemoryVault implements KeyVault {
  final Map<String, String> data = {};
  @override
  Future<String?> read(String key) async => data[key];
  @override
  Future<void> write(String key, String value) async => data[key] = value;
}

class Phone {
  Phone(this.name, this.client) {
    keys = SupabaseChatKeyManager(client, vault, cipher);
    chat = ChatRemoteDataSourceImpl(client, keys, cipher);
  }
  final String name;
  final SupabaseClient client;
  final vault = MemoryVault();
  final cipher = ChatCipher();
  late final SupabaseChatKeyManager keys;
  late final ChatRemoteDataSourceImpl chat;

  String get uid => client.auth.currentUser!.id;
}

void main() {
  final url = Platform.environment['E2EE_URL']!;
  final anonKey = Platform.environment['E2EE_KEY']!;
  final password = Platform.environment['E2EE_PASSWORD']!;
  final room = 'e2ee-test-${DateTime.now().millisecondsSinceEpoch}';

  late Phone a;
  late Phone b;

  Future<Phone> login(String name, String email) async {
    final client = SupabaseClient(
      url,
      anonKey,
      authOptions: const AuthClientOptions(authFlowType: AuthFlowType.implicit),
    );
    try {
      await client.auth.signInWithPassword(email: email, password: password);
    } on AuthException {
      final res = await client.auth.signUp(
        email: email,
        password: password,
        data: {'full_name': 'E2EE Test $name'},
      );
      await client.from('profiles').upsert({
        'id': res.user!.id,
        'email': email,
        'full_name': 'E2EE Test $name',
        'role': 'student',
      }, ignoreDuplicates: true);
    }
    return Phone(name, client);
  }

  Future<Map<String, dynamic>> rawRow(Phone p, String id) => p.client
      .from('chat_messages')
      .select('id, content, ciphertext, nonce, key_epoch, sender_device_id')
      .eq('id', id)
      .single();

  Future<ChatMessage> find(Phone p, bool Function(ChatMessage) test) async {
    final messages = await p.chat.getMessages(room, limit: 50);
    return messages.firstWhere(test);
  }

  setUpAll(() async {
    a = await login('A', 'e2ee-test-a@root.edu');
    b = await login('B', 'e2ee-test-b@root.edu');
    // ignore: avoid_print
    print('room: $room');
  });

  tearDownAll(() async {
    await a.client.dispose();
    await b.client.dispose();
  });

  test('1. first device creates the room key (epoch 1)', () async {
    await a.keys.sync(room, force: true);
    final epochs = await a.client
        .from('chat_room_epochs')
        .select('epoch')
        .eq('room', room);
    expect(epochs, [
      {'epoch': 1}
    ]);
    final key = await a.keys.currentKey(room);
    expect(key.epoch, 1);
    expect(key.bytes, hasLength(32));
  });

  test('2. sent message is stored as ciphertext only', () async {
    await a.chat.sendMessage(room: room, content: 'secret hello from A');
    final mine = await find(a, (m) => m.content == 'secret hello from A');
    expect(mine.encrypted, isTrue);

    final row = await rawRow(a, mine.id);
    expect(row['content'], '');
    expect(row['ciphertext'], isNotNull);
    expect(row['ciphertext'], isNot(contains('secret')));
    expect(row['key_epoch'], 1);
  });

  test('3. a new device cannot read before the key is shared', () async {
    final seen = await find(b, (m) => m.senderId == a.uid);
    expect(seen.locked, isTrue);
    expect(seen.content, '');
    await expectLater(
      b.chat.sendMessage(room: room, content: 'too early'),
      throwsA(anything),
    );
  });

  test('4. after A shares the key, B decrypts A\'s message', () async {
    await a.keys.sync(room, force: true); // A sees B's device, wraps for it
    await b.keys.sync(room, force: true);
    final seen = await find(b, (m) => m.senderId == a.uid);
    expect(seen.locked, isFalse);
    expect(seen.content, 'secret hello from A');
  });

  test('5. B replies; A decrypts the reply and its quote', () async {
    final original = await find(b, (m) => m.content == 'secret hello from A');
    await b.chat.sendMessage(
      room: room,
      content: 'reply from B',
      replyToId: original.id,
    );
    final reply = await find(a, (m) => m.content == 'reply from B');
    expect(reply.senderId, b.uid);
    expect(reply.replyTo?.content, 'secret hello from A');
  });

  test('6. an edit is re-encrypted and B reads the new text', () async {
    final mine = await find(a, (m) => m.content == 'secret hello from A');
    await a.chat.editMessage(id: mine.id, content: 'edited secret from A');
    final seen = await find(b, (m) => m.id == mine.id);
    expect(seen.content, 'edited secret from A');
    expect(seen.isEdited, isTrue);
    expect((await rawRow(b, mine.id))['content'], '');
  });

  test('7. realtime delivers new messages to B already decrypted', () async {
    final received = Completer<ChatMessage>();
    final sub = b.chat.watchMessages(room).listen((c) {
      if (c.kind == ChatChangeKind.insert &&
          c.message!.content == 'live message' &&
          !received.isCompleted) {
        received.complete(c.message);
      }
    });
    await Future<void>.delayed(const Duration(seconds: 8)); // let it subscribe
    await a.chat.sendMessage(room: room, content: 'live message');
    final message = await received.future.timeout(const Duration(seconds: 15));
    expect(message.locked, isFalse);
    await sub.cancel();
  });

  group('8. the server refuses', () {
    Future<String> errorOf(Future<Object?> f) async {
      try {
        await f;
        return 'no error';
      } on PostgrestException catch (e) {
        return e.message;
      }
    }

    test('plaintext messages', () async {
      final err = await errorOf(a.client.from('chat_messages').insert({
        'sender_id': a.uid,
        'room': room,
        'content': 'plaintext attempt',
      }));
      expect(err, contains('must be end-to-end encrypted'));
    });

    test('a plaintext edit (content stays empty)', () async {
      final mine = await find(a, (m) => m.content == 'live message');
      await a.client
          .from('chat_messages')
          .update({'content': 'sneaky plaintext'}).eq('id', mine.id);
      expect((await rawRow(a, mine.id))['content'], '');
      expect((await find(b, (m) => m.id == mine.id)).content, 'live message');
    });

    test('a message claiming to come from another user\'s device', () async {
      final aDevice = await a.keys.deviceId();
      final err = await errorOf(b.client.from('chat_messages').insert({
        'sender_id': b.uid,
        'room': room,
        'content': '',
        'ciphertext': 'AAAA',
        'nonce': 'AAAA',
        'key_epoch': 1,
        'sender_device_id': aDevice,
      }));
      expect(err, contains('unknown sender device'));
    });

    test('a message under an old or unknown key epoch', () async {
      final err = await errorOf(b.client.from('chat_messages').insert({
        'sender_id': b.uid,
        'room': room,
        'content': '',
        'ciphertext': 'AAAA',
        'nonce': 'AAAA',
        'key_epoch': 99,
        'sender_device_id': await b.keys.deviceId(),
      }));
      expect(err, contains('stale chat key epoch'));
    });

    test('deleting or changing a device key (and a blocked delete does not '
        'rotate the room key)', () async {
      Future<int> epochCount() async => (await a.client
              .from('chat_room_epochs')
              .select('epoch')
              .eq('room', room))
          .length;
      final before = await epochCount();
      final id = await b.keys.deviceId();
      await b.client.from('chat_devices').delete().eq('id', id);
      await a.keys.sync(room, force: true);
      expect(await epochCount(), before, reason: 'no-op delete rotated key');
      await b.client
          .from('chat_devices')
          .update({'public_key': 'evil'}).eq('id', id);
      final row = await b.client
          .from('chat_devices')
          .select('public_key')
          .eq('id', id)
          .single();
      expect(row['public_key'], isNot('evil'));
    });
  });

  test('9. a ciphertext copied into another row does not decrypt', () async {
    // B copies A's valid ciphertext into a new row of its own. The server
    // accepts the shape, but the id/device are bound into the ciphertext.
    await a.chat.sendMessage(room: room, content: 'copy source');
    final original = await find(a, (m) => m.content == 'copy source');
    final raw = await rawRow(a, original.id);
    final copyId = await b.client
        .from('chat_messages')
        .insert({
          'sender_id': b.uid,
          'room': room,
          'content': '',
          'ciphertext': raw['ciphertext'],
          'nonce': raw['nonce'],
          'key_epoch': raw['key_epoch'],
          'sender_device_id': await b.keys.deviceId(),
        })
        .select('id')
        .single();
    final seen = await find(a, (m) => m.id == copyId['id']);
    expect(seen.locked, isTrue);
    expect(seen.content, '');
  });

  test('10. a third device (B reinstalls) gets the key automatically',
      () async {
    final b2 = Phone('B2', b.client); // same user, fresh key storage
    await b2.keys.sync(room, force: true); // registers the new device
    await b.keys.sync(room, force: true); // B's old install shares with it
    // In the app, B2's realtime listener triggers this as the key arrives.
    await b2.keys.sync(room, force: true);
    final seen = await find(b2, (m) => m.content == 'reply from B');
    expect(seen.locked, isFalse);
  });

  test('11. soft delete wipes the ciphertext', () async {
    final mine = await find(a, (m) => m.content == 'live message');
    await a.chat.deleteMessage(mine.id);
    final row = await rawRow(a, mine.id);
    expect(row['ciphertext'], isNull);
    expect(row['content'], '');
  });
}
