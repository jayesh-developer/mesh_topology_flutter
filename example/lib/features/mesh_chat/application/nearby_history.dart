import 'dart:convert';

import 'package:mesh_topology_flutter/mesh_topology_flutter.dart';

/// Commands shared by Mesh Chat clients. Only nearby room text can be synced.
class NearbyHistory {
  static const limit = 100;
  static const requestType = 'mesh.chat.history.request.v1';
  static const responseType = 'mesh.chat.history.response.v1';

  static Iterable<MeshMessage> recentRoom(Iterable<MeshMessage> messages) {
    final room =
        messages
            .where(
              (message) =>
                  message.type == MessageType.text && message.isBroadcast,
            )
            .toList()
          ..sort((a, b) {
            final date = b.createdAt.compareTo(a.createdAt);
            return date == 0 ? b.id.compareTo(a.id) : date;
          });
    return room.take(limit);
  }

  static String request(Iterable<MeshMessage> messages, {int? after}) =>
      jsonEncode({
        'kind': requestType,
        'after': ?after,
        'known': [for (final message in recentRoom(messages)) message.id],
      });

  static Iterable<String> responses(
    Iterable<MeshMessage> messages,
    Set<String> known,
    int maxBytes,
  ) sync* {
    final prefix = '{"kind":"$responseType","entries":[';
    const suffix = ']}';
    final batchBytes = maxBytes < 4096 ? maxBytes : 4096;
    var size = prefix.length + suffix.length;
    var entries = <String>[];
    for (final message in recentRoom(messages)) {
      if (known.contains(message.id)) continue;
      final entry = jsonEncode({
        'id': message.id,
        'senderId': message.senderId,
        'senderName': message.senderName,
        'text': message.payload,
        'at': message.createdAt.millisecondsSinceEpoch,
      });
      final bytes = utf8.encode(entry).length;
      if (prefix.length + bytes + suffix.length > maxBytes) continue;
      if (entries.isNotEmpty && size + bytes + 1 > batchBytes) {
        yield '$prefix${entries.join(',')}$suffix';
        entries = [];
        size = prefix.length + suffix.length;
      }
      size += bytes + (entries.isEmpty ? 0 : 1);
      entries.add(entry);
    }
    if (entries.isNotEmpty) yield '$prefix${entries.join(',')}$suffix';
  }

  static MeshMessage? decodeEntry(Object? entry, DateTime now) {
    if (entry is! Map<String, dynamic> || entry.containsKey('targetId')) {
      return null;
    }
    final id = entry['id'];
    final sender = entry['senderId'];
    final name = entry['senderName'];
    final text = entry['text'];
    final at = entry['at'];
    if (id is! String ||
        id.isEmpty ||
        id.length > 128 ||
        sender is! String ||
        sender.isEmpty ||
        sender.length > 128 ||
        name is! String ||
        name.length > 128 ||
        text is! String ||
        text.isEmpty ||
        at is! int ||
        at < 0 ||
        at > now.add(const Duration(hours: 1)).millisecondsSinceEpoch) {
      return null;
    }
    final created = DateTime.fromMillisecondsSinceEpoch(at);
    return MeshMessage(
      id: id,
      senderId: sender,
      senderName: name,
      type: MessageType.text,
      priority: MessagePriority.normal,
      payload: text,
      createdAt: created,
      expiresAt: created,
    );
  }
}
