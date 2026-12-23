import 'package:mesh_topology_flutter/mesh_topology_flutter.dart';
import 'package:flutter_mesh_network_example/features/mesh_chat/application/message_receipts.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final now = DateTime.utc(2026, 12, 15, 10);

  MeshMessage textMessage({
    required String id,
    required String senderId,
    String? targetId,
  }) => MeshMessage(
    id: id,
    senderId: senderId,
    senderName: senderId,
    targetId: targetId,
    type: MessageType.text,
    priority: MessagePriority.normal,
    payload: 'Hello',
    createdAt: now,
    expiresAt: now.add(const Duration(hours: 1)),
  );

  test('encodeBatches chunks >50 unique ids and decode round-trips', () {
    final ids = [
      for (var i = 0; i < 65; i++) 'm-$i',
      'm-0', // duplicate should be deduplicated
    ];
    final batches = MessageReceipts.encodeBatches(
      status: MessageDeliveryStatus.read,
      messageIds: ids,
    ).toList();

    expect(batches, hasLength(2));
    final first = MessageReceipts.decode(batches[0])!;
    final second = MessageReceipts.decode(batches[1])!;
    expect(first.status, MessageDeliveryStatus.read);
    expect(first.ids, hasLength(50));
    expect(second.status, MessageDeliveryStatus.read);
    expect(second.ids, hasLength(15));
  });

  test('decode rejects invalid or hostile payloads', () {
    expect(MessageReceipts.decode('not json'), isNull);
    expect(MessageReceipts.decode('{"kind":"other"}'), isNull);
    expect(
      MessageReceipts.decode(
        '{"kind":"mesh.chat.ack.v1","status":"sent","ids":["a"]}',
      ),
      isNull,
    );
    expect(
      MessageReceipts.decode(
        '{"kind":"mesh.chat.ack.v1","status":"delivered","ids":[]}',
      ),
      isNull,
    );
    expect(
      MessageReceipts.decode(
        '{"kind":"mesh.chat.ack.v1","status":"read","ids":[123]}',
      ),
      isNull,
    );
  });

  test(
    'canAck validates direct vs broadcast senders and prevents self-ack',
    () {
      final direct = textMessage(id: 'd1', senderId: 'alice', targetId: 'bob');
      expect(
        MessageReceipts.canAck(
          direct,
          localUserId: 'alice',
          ackSenderId: 'bob',
        ),
        isTrue,
      );
      expect(
        MessageReceipts.canAck(
          direct,
          localUserId: 'alice',
          ackSenderId: 'mallory',
        ),
        isFalse,
      );
      expect(
        MessageReceipts.canAck(
          direct,
          localUserId: 'alice',
          ackSenderId: 'alice',
        ),
        isFalse,
      );

      final nearby = textMessage(id: 'n1', senderId: 'alice');
      expect(
        MessageReceipts.canAck(
          nearby,
          localUserId: 'alice',
          ackSenderId: 'bob',
        ),
        isTrue,
      );
      expect(
        MessageReceipts.canAck(
          nearby,
          localUserId: 'alice',
          ackSenderId: 'charlie',
        ),
        isTrue,
      );
    },
  );

  test('merge upgrades monotonically and never downgrades', () {
    expect(
      MessageReceipts.merge(
        MessageDeliveryStatus.sent,
        MessageDeliveryStatus.delivered,
      ),
      MessageDeliveryStatus.delivered,
    );
    expect(
      MessageReceipts.merge(
        MessageDeliveryStatus.read,
        MessageDeliveryStatus.delivered,
      ),
      MessageDeliveryStatus.read,
    );
  });
}
