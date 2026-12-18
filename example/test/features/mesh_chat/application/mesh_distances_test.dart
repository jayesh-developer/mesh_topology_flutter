import 'package:mesh_topology_flutter/mesh_topology_flutter.dart';
import 'package:flutter_mesh_network_example/features/mesh_chat/application/mesh_distances.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'two relayed locations give a pairwise distance until either expires',
    () {
      final now = DateTime.utc(2026, 12, 11);
      final distances = MeshDistances();
      MeshMessage sample(String id, double longitude) => MeshMessage(
        id: id,
        senderId: id,
        senderName: id,
        type: MessageType.sharedPosition,
        priority: MessagePriority.low,
        payload: '5',
        latitude: 0,
        longitude: longitude,
        hopCount: 1,
        createdAt: now,
        expiresAt: now.add(const Duration(minutes: 2)),
      );

      distances.update(sample('peer-a', 0), now);
      expect(distances.distance('peer-a', 'peer-b', now), isNull);
      distances.update(sample('peer-b', 0.001), now);
      final result = distances.distance('peer-a', 'peer-b', now)!;
      expect(result.meters, closeTo(111, 1));
      expect(result.accuracy, 10);
      expect(distances.distance('peer-b', 'peer-a', now), result);
      expect(
        distances.distance(
          'peer-a',
          'peer-b',
          now.add(const Duration(minutes: 2)),
        ),
        isNull,
      );
    },
  );
}
