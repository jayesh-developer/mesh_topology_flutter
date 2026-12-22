import 'dart:convert';

import 'package:mesh_topology_flutter/mesh_topology_flutter.dart';
import 'package:flutter_mesh_network_example/features/mesh_chat/application/nearby_history.dart';
import 'package:flutter_mesh_network_example/features/mesh_chat/data/chat_archive.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final now = DateTime.utc(2026, 12, 10);
  final oldDate = now.subtract(const Duration(days: 7));

  MeshMessage message(String id, {String? target, String text = 'Hello'}) =>
      MeshMessage(
        id: id,
        senderId: 'sender',
        senderName: 'Sender',
        targetId: target,
        type: MessageType.text,
        priority: MessagePriority.normal,
        payload: text,
        createdAt: oldDate,
        expiresAt: oldDate,
      );

  test(
    'nearby catch-up restores expired room text without sharing direct text',
    () {
      final packets = NearbyHistory.responses(
        [
          message('old'),
          message('known'),
          message('private', target: 'recipient'),
        ],
        {'known'},
        512,
      ).toList();

      final packet = jsonDecode(packets.single) as Map<String, dynamic>;
      final entry = (packet['entries'] as List).single;
      final restored = NearbyHistory.decodeEntry(entry, now)!;
      expect(restored.id, 'old');
      expect(restored.senderId, 'sender');
      expect(restored.payload, 'Hello');
      expect(restored.isBroadcast, isTrue);
      expect(
        restored.createdAt.millisecondsSinceEpoch,
        oldDate.millisecondsSinceEpoch,
      );
    },
  );

  test(
    'a clear cutoff excludes old room text and preserves one-to-one text',
    () {
      final cutoff = oldDate.millisecondsSinceEpoch;
      expect(ChatArchive.isCleared(message('room'), cutoff), isTrue);
      expect(
        ChatArchive.isCleared(message('direct', target: 'peer'), cutoff),
        isFalse,
      );
      expect(ChatArchive.isCleared(message('newer'), cutoff - 1), isFalse);
      expect(ChatArchive.isCleared(message('no-cutoff'), null), isFalse);
      expect(
        jsonDecode(NearbyHistory.request([], after: cutoff))['after'],
        cutoff,
      );
    },
  );

  test('nearby responses respect the UTF-8 packet budget', () {
    final messages = [
      message('one', text: '🗨️' * 15),
      message('two', text: '🗨️' * 15),
    ];
    final packets = NearbyHistory.responses(messages, {}, 320).toList();
    expect(packets, hasLength(2));
    expect(
      packets.every((packet) => utf8.encode(packet).length <= 320),
      isTrue,
    );
  });

  test('nearby replies reject entries claiming to be directed messages', () {
    expect(
      NearbyHistory.decodeEntry({
        'id': 'private',
        'senderId': 'sender',
        'senderName': 'Sender',
        'text': 'Direct',
        'targetId': 'recipient',
        'at': oldDate.millisecondsSinceEpoch,
      }, now),
      isNull,
    );
  });
}
