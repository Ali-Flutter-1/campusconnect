// On-device end-to-end encryption test: the real app on Android, against the
// real Supabase project, in a throwaway chat room (never 'global').
//
//   flutter test integration_test/e2ee_app_test.dart \
//     --dart-define-from-file=env.json --dart-define=E2EE_PASSWORD=...
//
// Phone A is the app itself (real UI, real Android Keystore storage), signed in
// as e2ee-test-a@root.edu. Phone B is a second device simulated in the test,
// signed in as e2ee-test-b@root.edu.
import 'dart:convert';
import 'dart:io';

import 'package:connect/bootstrap.dart';
import 'package:connect/core/config/app_config.dart';
import 'package:connect/core/theme/app_theme.dart';
import 'package:connect/features/chat/data/datasources/chat_remote_data_source.dart';
import 'package:connect/features/chat/data/e2ee/chat_cipher.dart';
import 'package:connect/features/chat/data/e2ee/chat_key_manager.dart';
import 'package:connect/features/chat/data/e2ee/key_vault.dart';
import 'package:connect/features/chat/domain/entities/chat_message.dart';
import 'package:connect/features/chat/presentation/pages/chat_page.dart';
import 'package:connect/features/chat/presentation/widgets/reply_quote.dart';
import 'package:connect/injection.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class MemoryVault implements KeyVault {
  final Map<String, String> data = {};
  @override
  Future<String?> read(String key) async => data[key];
  @override
  Future<void> write(String key, String value) async => data[key] = value;
}

const _password = String.fromEnvironment('E2EE_PASSWORD');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  /// Pumps frames until [done] holds, failing after [timeout].
  Future<void> waitFor(
    WidgetTester tester,
    bool Function() done, {
    required String what,
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final end = DateTime.now().add(timeout);
    while (!done()) {
      if (DateTime.now().isAfter(end)) fail('Timed out waiting for: $what');
      await Future<void>.delayed(const Duration(milliseconds: 250));
      await tester.pump();
    }
  }

  /// Polls [read] until it returns a non-null value.
  Future<T> eventually<T>(
    WidgetTester tester,
    Future<T?> Function() read, {
    required String what,
    Duration timeout = const Duration(seconds: 40),
  }) async {
    final end = DateTime.now().add(timeout);
    while (true) {
      final value = await read();
      if (value != null) return value;
      if (DateTime.now().isAfter(end)) fail('Timed out waiting for: $what');
      await Future<void>.delayed(const Duration(seconds: 1));
      await tester.pump();
    }
  }

  testWidgets('end-to-end encrypted chat on a real Android device',
      (tester) async {
    expect(_password, isNotEmpty, reason: 'pass --dart-define=E2EE_PASSWORD');
    final room = 'e2ee-device-${DateTime.now().millisecondsSinceEpoch}';
    const first = 'Hello from the emulator';
    const edited = 'Hello from the emulator (edited)';
    const reply = 'Reply from phone B';

    // ---- Phone A: the real app ------------------------------------------------
    await bootstrap();
    final app = Supabase.instance.client;
    await app.auth.signInWithPassword(
      email: 'e2ee-test-a@root.edu',
      password: _password,
    );
    final aUid = app.auth.currentUser!.id;

    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.light,
      home: ChatPage(room: room),
    ));
    await waitFor(
      tester,
      () => find.text('No messages yet').evaluate().isNotEmpty,
      what: 'empty chat to load',
    );
    expect(find.text('End-to-end encrypted'), findsOneWidget);

    // 1. Send from the UI; the clock clears once the server accepted it.
    await tester.enterText(find.byType(TextField), first);
    await tester.tap(find.byIcon(LucideIcons.send));
    await waitFor(
      tester,
      () =>
          find.text(first).evaluate().isNotEmpty &&
          find.byIcon(LucideIcons.clock).evaluate().isEmpty,
      what: 'message sent',
    );

    // 2. The database holds only ciphertext.
    final rows = await app
        .from('chat_messages')
        .select('content, ciphertext, nonce, key_epoch, sender_device_id')
        .eq('room', room);
    expect(rows, hasLength(1));
    expect(rows.single['content'], '');
    expect(rows.single['ciphertext'], isNotNull);
    expect(rows.single['ciphertext'], isNot(contains('Hello')));
    expect(
      utf8.decode(base64Decode(rows.single['ciphertext'] as String),
          allowMalformed: true),
      isNot(contains('Hello')),
    );

    // 3. The private key is in Android secure storage, encrypted at rest, and
    //    its public half is what the server has.
    final stored = await const FlutterSecureStorage()
        .read(key: 'chat_e2ee.$aUid.device');
    expect(stored, isNotNull);
    final device = jsonDecode(stored!) as Map<String, dynamic>;
    final seed = device['seed'] as String;
    final serverDevice = await app
        .from('chat_devices')
        .select('user_id, public_key')
        .eq('id', device['id'] as String)
        .single();
    expect(serverDevice['user_id'], aUid);
    expect(
      serverDevice['public_key'],
      await ChatCipher().publicKeyOf(base64Decode(seed)),
    );
    final prefs = Directory('/data/data/com.example.connect/shared_prefs');
    expect(prefs.existsSync(), isTrue);
    for (final file in prefs.listSync().whereType<File>()) {
      expect(
        file.readAsStringSync().contains(seed),
        isFalse,
        reason: '${file.path} holds the private key in plain text',
      );
    }

    // ---- Phone B: a second device -------------------------------------------
    final bClient = SupabaseClient(
      AppConfig.supabaseUrl,
      AppConfig.supabaseAnonKey,
      authOptions: const AuthClientOptions(authFlowType: AuthFlowType.implicit),
    );
    await bClient.auth.signInWithPassword(
      email: 'e2ee-test-b@root.edu',
      password: _password,
    );
    final bCipher = ChatCipher();
    final bKeys = SupabaseChatKeyManager(bClient, MemoryVault(), bCipher);
    final b = ChatRemoteDataSourceImpl(bClient, bKeys, bCipher);

    Future<ChatMessage?> bSees(String text) async {
      await bKeys.sync(room, force: true); // only receives; never shares to A
      final messages = await b.getMessages(room);
      for (final m in messages) {
        if (m.content == text && !m.locked) return m;
      }
      return null;
    }

    // 4. B registers. The app notices over realtime and shares the room key
    //    with B on its own; B then decrypts A's message.
    await bKeys.deviceId();
    final seen = await eventually(
      tester,
      () => bSees(first),
      what: 'phone B to receive the key from the app and decrypt',
    );
    expect(seen.encrypted, isTrue);
    expect(seen.senderId, aUid);

    // 5. B replies; the app shows it decrypted, live.
    await b.sendMessage(room: room, content: reply, replyToId: seen.id);
    await waitFor(
      tester,
      () => find.text(reply).evaluate().isNotEmpty,
      what: "phone B's reply to appear in the app",
    );

    // 6. Message details report the encryption.
    await tester.longPress(find.text(reply));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Details'));
    await tester.pumpAndSettle();
    expect(find.text('Encryption'), findsOneWidget);
    expect(find.text('End-to-end encrypted'), findsNWidgets(2)); // + header
    await tester.tapAt(const Offset(20, 20)); // dismiss the sheet
    await tester.pumpAndSettle();

    // 7. Edit from the UI; B reads the re-encrypted text.
    // B's reply quotes the same text; press A's own bubble, not the quote.
    final ownBubble = find.byElementPredicate(
      (e) =>
          e.widget is Text &&
          (e.widget as Text).data == first &&
          e.findAncestorWidgetOfExactType<ReplyQuote>() == null,
    );
    expect(ownBubble, findsOneWidget);
    await tester.longPress(ownBubble);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), edited);
    await tester.tap(find.byIcon(LucideIcons.check));
    await tester.pump();
    await eventually(
      tester,
      () => bSees(edited),
      what: 'phone B to read the edit',
    );

    // 8. The device identity survives an app restart: a fresh key manager on
    //    the same secure storage resumes the same device.
    Future<int> aDeviceCount() async =>
        (await app.from('chat_devices').select('id').eq('user_id', aUid))
            .length;
    final devicesBefore = await aDeviceCount();
    final restarted = SupabaseChatKeyManager(
      app,
      const SecureKeyVault(),
      ChatCipher(),
    );
    expect(
      await restarted.deviceId(),
      await getIt<ChatKeyManager>().deviceId(),
    );
    expect(await aDeviceCount(), devicesBefore, reason: 'restart re-registered');

    await bClient.dispose();
  });
}
