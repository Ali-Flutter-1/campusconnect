import 'dart:async';

import 'package:supabase_flutter/supabase_flutter.dart' hide AuthException;
import 'package:uuid/uuid.dart';

import '../../../../core/error/exceptions.dart';
import '../../domain/entities/chat_change.dart';
import '../../domain/entities/chat_message.dart';
import '../e2ee/chat_cipher.dart';
import '../e2ee/chat_key_manager.dart';
import '../models/chat_message_model.dart';

abstract interface class ChatRemoteDataSource {
  String? get currentUserId;

  /// A page of messages for [room], newest first, decrypted, with their
  /// reactions already merged in. Pass [before] to load the page of messages
  /// older than that timestamp (cursor pagination).
  Future<List<ChatMessage>> getMessages(
    String room, {
    int limit,
    DateTime? before,
  });

  /// Live inserts, edits/soft-deletes and hard deletes in [room], decrypted;
  /// plus a resync whenever new decryption keys arrive.
  Stream<ChatChange> watchMessages(String room);

  /// Live reaction add/remove in [room].
  Stream<ReactionChange> watchReactions(String room);

  /// Encrypts [content] end to end and sends it. Throws
  /// [EncryptionKeyException] while this device has no key for [room].
  Future<void> sendMessage({
    required String room,
    required String content,
    String? replyToId,
  });
  Future<void> editMessage({required String id, required String content});
  Future<void> deleteMessage(String id);
  Future<void> addReaction({required String messageId, required String emoji});
  Future<void> removeReaction({
    required String messageId,
    required String emoji,
  });
}

class ChatRemoteDataSourceImpl implements ChatRemoteDataSource {
  ChatRemoteDataSourceImpl(this._client, this._keys, this._cipher);

  final SupabaseClient _client;
  final ChatKeyManager _keys;
  final ChatCipher _cipher;

  /// Shown in a reply quote whose original this device cannot decrypt.
  static const String _lockedPreview = '🔒 Encrypted message';

  @override
  String? get currentUserId => _client.auth.currentUser?.id;

  @override
  Future<List<ChatMessage>> getMessages(
    String room, {
    int limit = 20,
    DateTime? before,
  }) async {
    // Best effort: pick up keys shared with this device (and share ours) so the
    // page decrypts. Failing here only leaves messages locked.
    try {
      await _keys.sync(room);
    } catch (_) {}
    try {
      var query =
          _client.from('chat_messages').select(ChatMessageModel.columns).eq('room', room);
      if (before != null) {
        query = query.lt('created_at', before.toUtc().toIso8601String());
      }
      // Newest first so cursor pagination ("older than X") is a simple limit.
      final rows =
          await query.order('created_at', ascending: false).limit(limit);
      if (rows.isEmpty) return const [];
      final messages = await Future.wait(rows.map((r) => _decode(r, room)));

      // One extra round trip for the page's reactions beats a per-message query.
      final reactions = await _reactionsFor(
        [for (final m in messages) m.id],
      );
      return [
        for (final m in messages)
          reactions.containsKey(m.id)
              ? m.copyWith(reactions: reactions[m.id])
              : m,
      ];
    } catch (_) {
      throw const ServerException();
    }
  }

  /// message id -> (emoji -> user ids).
  Future<Map<String, Map<String, List<String>>>> _reactionsFor(
    List<String> messageIds,
  ) async {
    final rows = await _client
        .from('chat_reactions')
        .select('message_id, user_id, emoji')
        .inFilter('message_id', messageIds);
    final result = <String, Map<String, List<String>>>{};
    for (final row in rows) {
      final byEmoji = result.putIfAbsent(
        row['message_id'].toString(),
        () => <String, List<String>>{},
      );
      byEmoji
          .putIfAbsent(row['emoji'] as String, () => <String>[])
          .add(row['user_id'].toString());
    }
    return result;
  }

  @override
  Stream<ChatChange> watchMessages(String room) {
    final changes = _channelStream<ChatChange>(
      name: 'public:chat_messages:$room',
      table: 'chat_messages',
      room: room,
      onInsert: (row) async => ChatChange.insert(await _decode(row, room)),
      onUpdate: (row) async => ChatChange.update(await _decode(row, room)),
      onDelete: (row) => row['id'] == null
          ? null
          : ChatChange.delete(row['id'].toString()),
    );
    final rekeyed = _keys.watch(room).map((_) => const ChatChange.resync());
    return _merge([changes, rekeyed]);
  }

  // ---------------------------------------------------------------------------
  // End-to-end encryption

  /// A message row (from a query or a realtime payload), decrypted.
  Future<ChatMessage> _decode(Map<String, dynamic> row, String room) async {
    final message = ChatMessageModel.fromJson(row);

    var preview = message.replyTo;
    final parent = row['reply_to'];
    if (preview != null &&
        parent is Map<String, dynamic> &&
        parent['ciphertext'] != null) {
      preview = ReplyPreview(
        id: preview.id,
        senderName: preview.senderName,
        content: await _open(parent, room) ?? _lockedPreview,
        deleted: preview.deleted,
      );
    }

    if (!message.encrypted) return message.copyWith(replyTo: preview);
    final plaintext = await _open(row, room);
    return message.copyWith(
      content: plaintext ?? '',
      locked: plaintext == null,
      replyTo: preview,
    );
  }

  /// The plaintext of an encrypted [row], or null when this device cannot
  /// read it: no key for its epoch yet, or it fails authentication.
  Future<String?> _open(Map<String, dynamic> row, String room) async {
    final ciphertext = row['ciphertext'] as String?;
    final nonce = row['nonce'] as String?;
    final epoch = row['key_epoch'] as int?;
    final deviceId = row['sender_device_id'] as String?;
    if (ciphertext == null ||
        nonce == null ||
        epoch == null ||
        deviceId == null) {
      return null;
    }
    try {
      final key = await _keys.keyFor(room, epoch);
      if (key == null) return null;

      // The sending device must belong to the stated sender. (When an account
      // is deleted its devices go and its messages' sender_id is nulled, so
      // both sides are null and the message still opens.)
      final senderId = row['sender_id'] as String?;
      final owner = await _keys.ownerOf(deviceId);
      if (owner != senderId) return null;

      return await _cipher.decryptText(
        SealedBox(ciphertext: ciphertext, nonce: nonce),
        roomKey: key,
        aad: ChatCipher.messageAad(
          room: room,
          epoch: epoch,
          messageId: row['id'].toString(),
          senderDeviceId: deviceId,
        ),
      );
    } catch (_) {
      return null;
    }
  }

  /// Runs [write] with this device's id and the room's current key. If the
  /// server says the key is stale (another device rotated it), catches up and
  /// tries once more.
  Future<void> _encrypted(
    String room,
    Future<void> Function(RoomKey key, String deviceId) write,
  ) async {
    try {
      final deviceId = await _keys.deviceId();
      try {
        await write(await _keys.currentKey(room), deviceId);
      } on PostgrestException catch (e) {
        if (!e.message.contains('stale chat key epoch')) rethrow;
        await _keys.sync(room, force: true);
        await write(await _keys.currentKey(room), deviceId);
      }
    } on EncryptionKeyException {
      rethrow;
    } on AuthException {
      rethrow;
    } catch (_) {
      throw const ServerException();
    }
  }

  Future<SealedBox> _seal(
    String plaintext, {
    required String room,
    required String messageId,
    required RoomKey key,
    required String deviceId,
  }) =>
      _cipher.encryptText(
        plaintext,
        roomKey: key.bytes,
        aad: ChatCipher.messageAad(
          room: room,
          epoch: key.epoch,
          messageId: messageId,
          senderDeviceId: deviceId,
        ),
      );

  /// One stream of everything [sources] emit.
  static Stream<T> _merge<T>(List<Stream<T>> sources) {
    final subs = <StreamSubscription<T>>[];
    late final StreamController<T> controller;
    controller = StreamController<T>(
      onListen: () {
        for (final source in sources) {
          subs.add(source.listen(
            controller.add,
            onError: controller.addError,
          ));
        }
      },
      onCancel: () => Future.wait([for (final s in subs) s.cancel()]),
    );
    return controller.stream;
  }

  @override
  Stream<ReactionChange> watchReactions(String room) {
    ReactionChange? map(Map<String, dynamic> row, {required bool added}) {
      final messageId = row['message_id'];
      final userId = row['user_id'];
      final emoji = row['emoji'];
      if (messageId == null || userId == null || emoji == null) return null;
      return ReactionChange(
        messageId: messageId.toString(),
        userId: userId.toString(),
        emoji: emoji as String,
        added: added,
      );
    }

    return _channelStream<ReactionChange>(
      name: 'public:chat_reactions:$room',
      table: 'chat_reactions',
      room: room,
      onInsert: (row) => map(row, added: true),
      onDelete: (row) => map(row, added: false),
    );
  }

  /// Subscribes to `public.[table]` filtered to [room] and maps each postgres
  /// change through the handler for its event, skipping ones that map to null
  /// (a DELETE payload without a replica identity, say). Handlers may be async
  /// (decryption); changes are still delivered in the order they arrived.
  Stream<T> _channelStream<T>({
    required String name,
    required String table,
    required String room,
    FutureOr<T?> Function(Map<String, dynamic> row)? onInsert,
    FutureOr<T?> Function(Map<String, dynamic> row)? onUpdate,
    FutureOr<T?> Function(Map<String, dynamic> row)? onDelete,
  }) {
    late final RealtimeChannel channel;
    late final StreamController<T> controller;
    Future<void> queue = Future.value();

    controller = StreamController<T>(
      onListen: () {
        channel = _client.channel(name);
        final filter = PostgresChangeFilter(
          type: PostgresChangeFilterType.eq,
          column: 'room',
          value: room,
        );
        void listen(
          PostgresChangeEvent event,
          FutureOr<T?> Function(Map<String, dynamic>) handler,
          Map<String, dynamic> Function(PostgresChangePayload) pick,
        ) {
          channel.onPostgresChanges(
            event: event,
            schema: 'public',
            table: table,
            filter: filter,
            callback: (payload) {
              final row = pick(payload);
              queue = queue.then((_) async {
                try {
                  final mapped = await handler(row);
                  if (mapped != null && !controller.isClosed) {
                    controller.add(mapped);
                  }
                } catch (_) {
                  // One undecodable change must not stall the rest.
                }
              });
            },
          );
        }

        if (onInsert != null) {
          listen(PostgresChangeEvent.insert, onInsert, (p) => p.newRecord);
        }
        if (onUpdate != null) {
          listen(PostgresChangeEvent.update, onUpdate, (p) => p.newRecord);
        }
        if (onDelete != null) {
          listen(PostgresChangeEvent.delete, onDelete, (p) => p.oldRecord);
        }
        channel.subscribe();
      },
      onCancel: () => _client.removeChannel(channel),
    );

    return controller.stream;
  }

  @override
  Future<void> sendMessage({
    required String room,
    required String content,
    String? replyToId,
  }) async {
    final user = _client.auth.currentUser;
    if (user == null) throw const AuthException();
    // The id is chosen here so it can be bound into the ciphertext.
    final id = const Uuid().v4();
    await _encrypted(room, (key, deviceId) async {
      final box = await _seal(
        content,
        room: room,
        messageId: id,
        key: key,
        deviceId: deviceId,
      );
      // sender_name is derived server-side by trg_chat_sender_name; the server
      // stores only the ciphertext (content is forced to '').
      await _client.from('chat_messages').insert({
        'id': id,
        'sender_id': user.id,
        'content': '',
        'ciphertext': box.ciphertext,
        'nonce': box.nonce,
        'key_epoch': key.epoch,
        'sender_device_id': deviceId,
        'room': room,
        'reply_to_id': ?replyToId,
      });
    });
  }

  @override
  Future<void> editMessage({
    required String id,
    required String content,
  }) async {
    if (_client.auth.currentUser == null) throw const AuthException();
    final String room;
    try {
      final row = await _client
          .from('chat_messages')
          .select('room')
          .eq('id', id)
          .single();
      room = row['room'] as String;
    } catch (_) {
      throw const ServerException();
    }
    await _encrypted(room, (key, deviceId) async {
      final box = await _seal(
        content,
        room: room,
        messageId: id,
        key: key,
        deviceId: deviceId,
      );
      await _client.from('chat_messages').update({
        'ciphertext': box.ciphertext,
        'nonce': box.nonce,
        'key_epoch': key.epoch,
        'sender_device_id': deviceId,
      }).eq('id', id);
    });
  }

  @override
  Future<void> deleteMessage(String id) async {
    if (_client.auth.currentUser == null) throw const AuthException();
    try {
      // Soft delete: the row stays so replies keep their anchor.
      await _client.from('chat_messages').update({
        'deleted_at': DateTime.now().toUtc().toIso8601String(),
      }).eq('id', id);
    } catch (_) {
      throw const ServerException();
    }
  }

  @override
  Future<void> addReaction({
    required String messageId,
    required String emoji,
  }) async {
    final user = _client.auth.currentUser;
    if (user == null) throw const AuthException();
    try {
      await _client.from('chat_reactions').upsert(
        {'message_id': messageId, 'user_id': user.id, 'emoji': emoji},
        onConflict: 'message_id,user_id,emoji',
      );
    } catch (_) {
      throw const ServerException();
    }
  }

  @override
  Future<void> removeReaction({
    required String messageId,
    required String emoji,
  }) async {
    final user = _client.auth.currentUser;
    if (user == null) throw const AuthException();
    try {
      await _client
          .from('chat_reactions')
          .delete()
          .eq('message_id', messageId)
          .eq('user_id', user.id)
          .eq('emoji', emoji);
    } catch (_) {
      throw const ServerException();
    }
  }
}
