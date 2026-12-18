import 'dart:async';
import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:supabase_flutter/supabase_flutter.dart' hide AuthException;
import 'package:uuid/uuid.dart';

import '../../../../core/error/exceptions.dart';
import 'chat_cipher.dart';
import 'key_vault.dart';

/// The room key of one epoch.
class RoomKey {
  const RoomKey(this.epoch, this.bytes);

  final int epoch;
  final List<int> bytes;
}

/// Owns this device's keys and keeps its copy of each room's keys current.
///
/// Key flow (see migration 0014 for the tables):
/// 1. On first use the device makes an X25519 key pair, keeps the private seed
///    in secure storage and publishes the public key to `chat_devices`.
/// 2. The first device to open a room creates epoch 1 and its random room key.
/// 3. Any device holding a room key wraps it for every registered device that
///    lacks it, so a new device receives the key (and the room's history) as
///    soon as any member's app is open.
/// 4. When a device is removed the server flags the latest epoch; the next
///    device holding that key opens a new epoch, so the removed device cannot
///    read anything sent afterwards.
abstract interface class ChatKeyManager {
  /// This device's id, registering the device on first use.
  Future<String> deviceId();

  /// Brings this device's keys for [room] up to date: receives keys shared
  /// with it, creates or rotates the room key when needed, and shares the keys
  /// it holds with devices that lack them. Throttled unless [force]. Returns
  /// whether this device's set of usable keys changed.
  Future<bool> sync(String room, {bool force = false});

  /// The key to encrypt with: the room's latest epoch. Throws
  /// [EncryptionKeyException] if this device has not been given it yet.
  Future<RoomKey> currentKey(String room);

  /// The key of [epoch] in [room], or null if this device does not hold it.
  Future<List<int>?> keyFor(String room, int epoch);

  /// The user who owns device [deviceId], or null if no such device exists.
  Future<String?> ownerOf(String deviceId);

  /// Emits whenever new keys for [room] become usable on this device.
  Stream<void> watch(String room);
}

class SupabaseChatKeyManager implements ChatKeyManager {
  SupabaseChatKeyManager(this._client, this._vault, this._cipher);

  final SupabaseClient _client;
  final KeyVault _vault;
  final ChatCipher _cipher;

  /// How often an ordinary [sync] really runs.
  static const _syncInterval = Duration(seconds: 30);

  /// How often a missing key may trigger a refresh.
  static const _missInterval = Duration(seconds: 3);

  /// An epoch nobody holds a key for after this long is abandoned (its creator
  /// failed between creating it and sharing it) and replaced.
  static const _orphanAge = Duration(minutes: 2);

  // State for the signed-in user; reset when the user changes.
  String? _uid;
  Future<_Device>? _device;
  final Map<String, Map<int, List<int>>> _keys = {};
  final Map<String, int> _latest = {};
  final Map<String, _Peer> _peers = {};
  DateTime? _peersLoadedAt;
  final Map<String, DateTime> _lastSync = {};
  final Map<String, Future<bool>> _inflight = {};
  final Set<String> _again = {};

  String get _deviceSlot => 'chat_e2ee.$_uid.device';
  String get _keysSlot => 'chat_e2ee.$_uid.room_keys';

  // ---------------------------------------------------------------------------
  // Public API

  @override
  Future<String> deviceId() async => (await _ensureDevice()).id;

  @override
  Future<bool> sync(String room, {bool force = false}) =>
      _request(room, minGap: force ? Duration.zero : _syncInterval);

  @override
  Future<RoomKey> currentKey(String room) async {
    await sync(room);
    var key = _latestKey(room);
    if (key == null) {
      await sync(room, force: true);
      key = _latestKey(room);
    }
    if (key == null) throw const EncryptionKeyException();
    return key;
  }

  @override
  Future<List<int>?> keyFor(String room, int epoch) async {
    await _ensureDevice();
    final held = _keys[room]?[epoch];
    if (held != null) return held;
    await _request(room, minGap: _missInterval);
    return _keys[room]?[epoch];
  }

  @override
  Future<String?> ownerOf(String deviceId) async {
    if (!_peers.containsKey(deviceId)) {
      final loaded = _peersLoadedAt;
      if (loaded == null ||
          DateTime.now().difference(loaded) > _missInterval) {
        await _loadPeers();
      }
    }
    return _peers[deviceId]?.userId;
  }

  @override
  Stream<void> watch(String room) {
    late final StreamController<void> controller;
    RealtimeChannel? channel;
    var cancelled = false;

    Future<void> poke() async {
      try {
        if (await sync(room, force: true) && !controller.isClosed) {
          controller.add(null);
        }
      } catch (_) {
        // Offline or signed out: the next event or chat open retries.
      }
    }

    controller = StreamController<void>(
      onListen: () async {
        final String id;
        try {
          id = await deviceId();
        } catch (_) {
          return;
        }
        if (cancelled) return;
        final ch = _client.channel('e2ee:$room:$id');
        // A key was shared with this device.
        ch.onPostgresChanges(
          event: PostgresChangeEvent.insert,
          schema: 'public',
          table: 'chat_room_keys',
          filter: PostgresChangeFilter(
            type: PostgresChangeFilterType.eq,
            column: 'recipient_device_id',
            value: id,
          ),
          callback: (_) => poke(),
        );
        // A new device joined: share our keys with it.
        ch.onPostgresChanges(
          event: PostgresChangeEvent.insert,
          schema: 'public',
          table: 'chat_devices',
          callback: (_) => poke(),
        );
        // A new epoch, or a rotation request.
        ch.onPostgresChanges(
          event: PostgresChangeEvent.all,
          schema: 'public',
          table: 'chat_room_epochs',
          filter: PostgresChangeFilter(
            type: PostgresChangeFilterType.eq,
            column: 'room',
            value: room,
          ),
          callback: (_) => poke(),
        );
        // Catch up on anything that happened before the channel was open.
        ch.subscribe((status, _) {
          if (status == RealtimeSubscribeStatus.subscribed) poke();
        });
        channel = ch;
      },
      onCancel: () async {
        cancelled = true;
        final ch = channel;
        if (ch != null) await _client.removeChannel(ch);
      },
    );
    return controller.stream;
  }

  // ---------------------------------------------------------------------------
  // Device

  /// The signed-in user's id; resets all state when it changes.
  String _currentUser() {
    final uid = _client.auth.currentUser?.id;
    if (uid == null) throw const AuthException();
    if (uid != _uid) {
      _uid = uid;
      _device = null;
      _keys.clear();
      _latest.clear();
      _lastSync.clear();
      _again.clear();
    }
    return uid;
  }

  Future<_Device> _ensureDevice() {
    final uid = _currentUser();
    final pending = _device ??= _loadDevice(uid);
    // A failure (e.g. offline) must not stick: let the next call try again.
    pending.catchError((Object _) {
      if (identical(_device, pending)) _device = null;
      return _Device.none;
    });
    return pending;
  }

  Future<_Device> _loadDevice(String uid) async {
    final List<int> seed;
    final String id;
    final raw = await _vault.read(_deviceSlot);
    if (raw != null) {
      final stored = jsonDecode(raw) as Map<String, dynamic>;
      id = stored['id'] as String;
      seed = base64Decode(stored['seed'] as String);
    } else {
      id = const Uuid().v4();
      seed = _cipher.randomKey();
      // Save before publishing, so a published key always has its private half.
      await _vault.write(
        _deviceSlot,
        jsonEncode({'id': id, 'seed': base64Encode(seed)}),
      );
    }
    final device = _Device(id, seed, await _cipher.publicKeyOf(seed));

    final keysRaw = await _vault.read(_keysSlot);
    if (keysRaw != null) {
      final stored = jsonDecode(keysRaw) as Map<String, dynamic>;
      for (final room in stored.entries) {
        _keys[room.key] = {
          for (final e in (room.value as Map<String, dynamic>).entries)
            int.parse(e.key): base64Decode(e.value as String),
        };
      }
    }

    final existing = await _client
        .from('chat_devices')
        .select('id')
        .eq('id', device.id)
        .maybeSingle();
    if (existing == null) {
      await _client.from('chat_devices').insert({
        'id': device.id,
        'user_id': uid,
        'public_key': device.publicKey,
      });
    }
    return device;
  }

  Future<void> _saveKeys() => _vault.write(
        _keysSlot,
        jsonEncode({
          for (final room in _keys.entries)
            room.key: {
              for (final e in room.value.entries)
                e.key.toString(): base64Encode(e.value),
            },
        }),
      );

  // ---------------------------------------------------------------------------
  // Sync

  RoomKey? _latestKey(String room) {
    final epoch = _latest[room];
    final bytes = epoch == null ? null : _keys[room]?[epoch];
    return bytes == null ? null : RoomKey(epoch!, bytes);
  }

  /// Runs a sync of [room] unless one ran within [minGap]. Concurrent callers
  /// share one run; a forced request during a run schedules one more.
  Future<bool> _request(String room, {required Duration minGap}) async {
    _currentUser();
    final running = _inflight[room];
    if (running != null) {
      if (minGap == Duration.zero) _again.add(room);
      return running;
    }
    final last = _lastSync[room];
    if (last != null && DateTime.now().difference(last) < minGap) return false;

    final run = _runSync(room);
    _inflight[room] = run;
    try {
      return await run;
    } finally {
      if (identical(_inflight[room], run)) _inflight.remove(room);
    }
  }

  Future<bool> _runSync(String room) async {
    var changed = false;
    do {
      _again.remove(room);
      changed = await _syncOnce(room) || changed;
      _lastSync[room] = DateTime.now();
    } while (_again.contains(room));
    return changed;
  }

  Future<bool> _syncOnce(String room) async {
    final me = await _ensureDevice();
    final before = _fingerprint(room);

    await _loadPeers();
    var epochs = await _loadEpochs(room);
    if (epochs.isEmpty) {
      await _openEpoch(room, 1, me);
      epochs = await _loadEpochs(room);
    }
    await _receiveKeys(room, me);
    var shared = await _sharedIndex(room);

    if (epochs.isNotEmpty) {
      final latest = epochs.first;
      final held = _keys[room]?.containsKey(latest.epoch) ?? false;
      final orphaned = !held &&
          (shared[latest.epoch]?.isEmpty ?? true) &&
          DateTime.now().difference(latest.createdAt) > _orphanAge;
      if ((latest.needsRotation && held) || orphaned) {
        if (await _openEpoch(room, latest.epoch + 1, me)) {
          epochs = await _loadEpochs(room);
          shared = await _sharedIndex(room);
        }
      }
      _latest[room] = epochs.first.epoch;
    }

    await _shareMissing(
      room,
      me,
      epochs: {for (final e in epochs) e.epoch},
      shared: shared,
    );
    return _fingerprint(room) != before;
  }

  String _fingerprint(String room) {
    final held = (_keys[room]?.keys.toList() ?? <int>[])..sort();
    return '${_latest[room]}|${held.join(',')}';
  }

  Future<void> _loadPeers() async {
    final rows = await _client
        .from('chat_devices')
        .select('id, user_id, public_key');
    _peers
      ..clear()
      ..addAll({
        for (final r in rows)
          r['id'] as String: _Peer(
            r['id'] as String,
            r['user_id'] as String,
            r['public_key'] as String,
          ),
      });
    _peersLoadedAt = DateTime.now();
  }

  Future<List<_Epoch>> _loadEpochs(String room) async {
    final rows = await _client
        .from('chat_room_epochs')
        .select('epoch, needs_rotation, created_at')
        .eq('room', room)
        .order('epoch', ascending: false);
    return [
      for (final r in rows)
        _Epoch(
          r['epoch'] as int,
          r['needs_rotation'] as bool? ?? false,
          DateTime.tryParse(r['created_at'] as String? ?? '') ?? DateTime.now(),
        ),
    ];
  }

  /// Creates epoch [epoch] of [room] with a fresh key. False if another device
  /// got there first (or the epoch is no longer next).
  Future<bool> _openEpoch(String room, int epoch, _Device me) async {
    final key = _cipher.randomKey();
    try {
      await _client.from('chat_room_epochs').insert({
        'room': room,
        'epoch': epoch,
        'created_by': me.id,
      });
    } on PostgrestException {
      return false;
    }
    _keys.putIfAbsent(room, () => {})[epoch] = key;
    await _saveKeys();
    // Wrap for ourselves straight away, so the epoch is visibly held and is
    // never mistaken for an abandoned one.
    await _insertWrapped([await _wrapFor(room, epoch, key, me, _self(me))]);
    return true;
  }

  /// Unwraps any key shared with this device that it does not hold yet.
  Future<void> _receiveKeys(String room, _Device me) async {
    final rows = await _client
        .from('chat_room_keys')
        .select('epoch, sender_device_id, wrapped_key, nonce')
        .eq('room', room)
        .eq('recipient_device_id', me.id);
    final held = _keys.putIfAbsent(room, () => {});
    var added = false;
    for (final r in rows) {
      final epoch = r['epoch'] as int;
      if (held.containsKey(epoch)) continue;
      final senderId = r['sender_device_id'] as String;
      final sender = _peers[senderId];
      if (sender == null) continue;
      try {
        held[epoch] = await _cipher.unwrapRoomKey(
          wrapped: SealedBox(
            ciphertext: r['wrapped_key'] as String,
            nonce: r['nonce'] as String,
          ),
          recipientSeed: me.seed,
          senderPublicKey: sender.publicKey,
          aad: ChatCipher.roomKeyAad(
            room: room,
            epoch: epoch,
            senderDeviceId: senderId,
            recipientDeviceId: me.id,
          ),
        );
        added = true;
      } on SecretBoxAuthenticationError {
        // Not genuinely from that device to this one: ignore it.
      }
    }
    if (added) await _saveKeys();
  }

  /// epoch -> devices that already have that epoch's key.
  Future<Map<int, Set<String>>> _sharedIndex(String room) async {
    final rows = await _client
        .from('chat_room_keys')
        .select('epoch, recipient_device_id')
        .eq('room', room);
    final index = <int, Set<String>>{};
    for (final r in rows) {
      index
          .putIfAbsent(r['epoch'] as int, () => <String>{})
          .add(r['recipient_device_id'] as String);
    }
    return index;
  }

  /// Wraps every key this device holds for every device that lacks it.
  Future<void> _shareMissing(
    String room,
    _Device me, {
    required Set<int> epochs,
    required Map<int, Set<String>> shared,
  }) async {
    final held = _keys[room];
    if (held == null || held.isEmpty) return;
    final rows = <Map<String, dynamic>>[];
    for (final entry in held.entries) {
      if (!epochs.contains(entry.key)) continue;
      final have = shared[entry.key] ?? const <String>{};
      for (final peer in _peers.values) {
        if (have.contains(peer.id)) continue;
        rows.add(await _wrapFor(room, entry.key, entry.value, me, peer));
      }
    }
    await _insertWrapped(rows);
  }

  Future<Map<String, dynamic>> _wrapFor(
    String room,
    int epoch,
    List<int> key,
    _Device me,
    _Peer to,
  ) async {
    final box = await _cipher.wrapRoomKey(
      roomKey: key,
      senderSeed: me.seed,
      recipientPublicKey: to.publicKey,
      aad: ChatCipher.roomKeyAad(
        room: room,
        epoch: epoch,
        senderDeviceId: me.id,
        recipientDeviceId: to.id,
      ),
    );
    return {
      'room': room,
      'epoch': epoch,
      'recipient_device_id': to.id,
      'sender_device_id': me.id,
      'wrapped_key': box.ciphertext,
      'nonce': box.nonce,
    };
  }

  Future<void> _insertWrapped(List<Map<String, dynamic>> rows) async {
    if (rows.isEmpty) return;
    await _client.from('chat_room_keys').upsert(
          rows,
          onConflict: 'room,epoch,recipient_device_id',
          ignoreDuplicates: true,
        );
  }

  _Peer _self(_Device me) => _Peer(me.id, _uid!, me.publicKey);
}

class _Device {
  const _Device(this.id, this.seed, this.publicKey);

  static const none = _Device('', <int>[], '');

  final String id;
  final List<int> seed;
  final String publicKey;
}

class _Peer {
  const _Peer(this.id, this.userId, this.publicKey);

  final String id;
  final String userId;
  final String publicKey;
}

class _Epoch {
  const _Epoch(this.epoch, this.needsRotation, this.createdAt);

  final int epoch;
  final bool needsRotation;
  final DateTime createdAt;
}
