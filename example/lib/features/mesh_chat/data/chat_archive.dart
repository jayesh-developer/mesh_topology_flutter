import 'dart:convert';

import 'package:mesh_topology_flutter/mesh_topology_flutter.dart';
import 'package:sqflite/sqflite.dart';

import '../application/message_receipts.dart';

/// Storage contract for persisted chat history and delivery receipt state.
abstract interface class ChatArchiveStore {
  Future<
    ({
      List<MeshMessage> messages,
      Map<String, MessageDeliveryStatus> statuses,
      Set<String> readAckSent,
      int? cutoff,
    })
  >
  load();

  Future<int> clearNearby(DateTime now);

  Future<void> save(
    Iterable<MeshMessage> messages, {
    Map<String, MessageDeliveryStatus> statuses = const {},
    Set<String> readAckSent = const {},
  });

  Future<void> updateStatuses(Map<String, MessageDeliveryStatus> updates);

  Future<void> markReadAckSent(Iterable<String> messageIds);

  Future<void> close();
}

/// In-memory [ChatArchiveStore] for fast unit and widget tests.
class MemoryChatArchive implements ChatArchiveStore {
  final _messages = <String, MeshMessage>{};
  final _statuses = <String, MessageDeliveryStatus>{};
  final _readAckSent = <String>{};
  int? _cutoff;

  @override
  Future<
    ({
      List<MeshMessage> messages,
      Map<String, MessageDeliveryStatus> statuses,
      Set<String> readAckSent,
      int? cutoff,
    })
  >
  load() async => (
    messages: _messages.values.toList(),
    statuses: Map<String, MessageDeliveryStatus>.from(_statuses),
    readAckSent: Set<String>.from(_readAckSent),
    cutoff: _cutoff,
  );

  @override
  @override
  Future<int> clearNearby(DateTime now) async {
    final current = now.millisecondsSinceEpoch;
    final cutoff = _cutoff != null && _cutoff! > current ? _cutoff! : current;
    _cutoff = cutoff;
    _messages.removeWhere(
      (_, message) => ChatArchive.isCleared(message, cutoff),
    );
    return cutoff;
  }

  @override
  @override
  Future<void> save(
    Iterable<MeshMessage> messages, {
    Map<String, MessageDeliveryStatus> statuses = const {},
    Set<String> readAckSent = const {},
  }) async {
    for (final message in messages) {
      if (ChatArchive.isCleared(message, _cutoff)) continue;
      _messages.putIfAbsent(message.id, () => message);
      _statuses.putIfAbsent(
        message.id,
        () => statuses[message.id] ?? MessageDeliveryStatus.sent,
      );
      if (readAckSent.contains(message.id)) _readAckSent.add(message.id);
    }
  }

  @override
  @override
  Future<void> updateStatuses(
    Map<String, MessageDeliveryStatus> updates,
  ) async {
    for (final entry in updates.entries) {
      final current = _statuses[entry.key] ?? MessageDeliveryStatus.sent;
      if (entry.value.index > current.index) {
        _statuses[entry.key] = entry.value;
      }
    }
  }

  @override
  @override
  Future<void> markReadAckSent(Iterable<String> messageIds) async {
    _readAckSent.addAll(messageIds);
  }

  @override
  @override
  Future<void> close() async {}
}

/// A conversation archive independent of the router's expiring relay queue.
class ChatArchive implements ChatArchiveStore {
  Future<Database>? _db;

  Future<Database> get _database => _db ??= _open();

  static Future<Database> _open() async {
    final directory = await getDatabasesPath();
    return openDatabase(
      '$directory/mesh_chat_archive.db',
      version: 3,
      onCreate: (db, _) async {
        await db.execute(
          'CREATE TABLE chat ('
          'id TEXT PRIMARY KEY, '
          'message TEXT NOT NULL, '
          'status INTEGER NOT NULL DEFAULT 1, '
          'read_ack_sent INTEGER NOT NULL DEFAULT 0'
          ')',
        );
        await _createSettings(db);
      },
      onUpgrade: (db, from, _) async {
        if (from < 2) await _createSettings(db);
        if (from < 3) {
          await db.execute(
            'ALTER TABLE chat ADD COLUMN status INTEGER NOT NULL DEFAULT 1',
          );
          await db.execute(
            'ALTER TABLE chat ADD COLUMN read_ack_sent INTEGER NOT NULL DEFAULT 1',
          );
        }
      },
    );
  }

  static Future<void> _createSettings(Database db) => db.execute(
    'CREATE TABLE chat_settings (name TEXT PRIMARY KEY, value INTEGER NOT NULL)',
  );

  static MeshMessage _decode(Map<String, Object?> row) => MeshMessage.fromJson(
    jsonDecode(row['message']! as String) as Map<String, dynamic>,
  );

  static MessageDeliveryStatus _decodeStatus(Object? raw) {
    final index = raw is int ? raw : MessageDeliveryStatus.sent.index;
    if (index < 0 || index >= MessageDeliveryStatus.values.length) {
      return MessageDeliveryStatus.sent;
    }
    return MessageDeliveryStatus.values[index];
  }

  static bool isCleared(MeshMessage message, int? cutoff) =>
      cutoff != null &&
      message.type == MessageType.text &&
      message.isBroadcast &&
      message.createdAt.millisecondsSinceEpoch <= cutoff;

  static Future<int?> _readCutoff(DatabaseExecutor db) async {
    final rows = await db.query(
      'chat_settings',
      columns: ['value'],
      where: 'name = ?',
      whereArgs: ['nearby_cleared_at'],
    );
    return rows.firstOrNull?['value'] as int?;
  }

  @override
  Future<
    ({
      List<MeshMessage> messages,
      Map<String, MessageDeliveryStatus> statuses,
      Set<String> readAckSent,
      int? cutoff,
    })
  >
  load() async {
    final db = await _database;
    final rows = await db.query(
      'chat',
      columns: ['id', 'message', 'status', 'read_ack_sent'],
    );
    final messages = <MeshMessage>[];
    final statuses = <String, MessageDeliveryStatus>{};
    final readAckSent = <String>{};
    for (final row in rows) {
      final msg = _decode(row);
      messages.add(msg);
      statuses[msg.id] = _decodeStatus(row['status']);
      if (row['read_ack_sent'] == 1) readAckSent.add(msg.id);
    }
    return (
      messages: messages,
      statuses: statuses,
      readAckSent: readAckSent,
      cutoff: await _readCutoff(db),
    );
  }

  @override
  Future<int> clearNearby(DateTime now) async {
    return (await _database).transaction((txn) async {
      final previous = await _readCutoff(txn);
      final current = now.millisecondsSinceEpoch;
      final cutoff = previous != null && previous > current
          ? previous
          : current;
      final batch = txn.batch();
      for (final row in await txn.query('chat')) {
        if (isCleared(_decode(row), cutoff)) {
          batch.delete('chat', where: 'id = ?', whereArgs: [row['id']]);
        }
      }
      batch.insert('chat_settings', {
        'name': 'nearby_cleared_at',
        'value': cutoff,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      await batch.commit(noResult: true);
      return cutoff;
    });
  }

  @override
  Future<void> save(
    Iterable<MeshMessage> messages, {
    Map<String, MessageDeliveryStatus> statuses = const {},
    Set<String> readAckSent = const {},
  }) async {
    await (await _database).transaction((txn) async {
      final cutoff = await _readCutoff(txn);
      final batch = txn.batch();
      for (final message in messages) {
        if (isCleared(message, cutoff)) continue;
        final status = statuses[message.id] ?? MessageDeliveryStatus.sent;
        batch.insert('chat', {
          'id': message.id,
          'message': jsonEncode(message.toJson()),
          'status': status.index,
          'read_ack_sent': readAckSent.contains(message.id) ? 1 : 0,
        }, conflictAlgorithm: ConflictAlgorithm.ignore);
      }
      await batch.commit(noResult: true);
    });
  }

  @override
  Future<void> updateStatuses(
    Map<String, MessageDeliveryStatus> updates,
  ) async {
    if (updates.isEmpty) return;
    await (await _database).transaction((txn) async {
      final batch = txn.batch();
      for (final entry in updates.entries) {
        batch.update(
          'chat',
          {'status': entry.value.index},
          where: 'id = ? AND status < ?',
          whereArgs: [entry.key, entry.value.index],
        );
      }
      await batch.commit(noResult: true);
    });
  }

  @override
  Future<void> markReadAckSent(Iterable<String> messageIds) async {
    final ids = messageIds.toList(growable: false);
    if (ids.isEmpty) return;
    await (await _database).transaction((txn) async {
      final batch = txn.batch();
      for (final id in ids) {
        batch.update(
          'chat',
          {'read_ack_sent': 1},
          where: 'id = ?',
          whereArgs: [id],
        );
      }
      await batch.commit(noResult: true);
    });
  }

  @override
  Future<void> close() async {
    final opening = _db;
    if (opening == null) return;
    final Database database;
    try {
      database = await opening;
    } catch (_) {
      return;
    }
    await database.close();
  }
}
