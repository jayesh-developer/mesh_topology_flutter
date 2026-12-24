import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_topology_flutter/mesh_topology_flutter.dart';
import 'package:mesh_topology_flutter/src/routing/shortest_path.dart' show linkCost;

const wifi = {TransportType.nearby};
const ble = {TransportType.ble};

void main() {
  test('takes the fewest hops over equal links', () {
    final links = [
      MeshLink('a', 'b', wifi),
      MeshLink('b', 'c', wifi),
      MeshLink('c', 'd', wifi),
      MeshLink('a', 'x', wifi),
      MeshLink('x', 'd', wifi),
    ];
    expect(shortestPath(links, from: 'a', to: 'd'), ['a', 'x', 'd']);
    expect(shortestPath(links, from: 'd', to: 'a'), ['d', 'x', 'a']);
  });

  test('prefers two Wi-Fi hops over one Bluetooth hop, but not four', () {
    final direct = MeshLink('a', 'z', ble);
    final two = [MeshLink('a', 'b', wifi), MeshLink('b', 'z', wifi)];
    final four = [
      MeshLink('a', 'b', wifi),
      MeshLink('b', 'c', wifi),
      MeshLink('c', 'd', wifi),
      MeshLink('d', 'z', wifi),
    ];
    expect(shortestPath([direct, ...two], from: 'a', to: 'z'), ['a', 'b', 'z']);
    expect(shortestPath([direct, ...four], from: 'a', to: 'z'), ['a', 'z']);
  });

  test('no route, avoided devices, and the trivial route', () {
    final links = [MeshLink('a', 'b', wifi), MeshLink('b', 'c', wifi)];
    expect(shortestPath(links, from: 'a', to: 'q'), isNull);
    expect(shortestPath(links, from: 'a', to: 'c', avoid: {'b'}), isNull);
    expect(shortestPath(links, from: 'a', to: 'a'), ['a']);
  });

  test('matches an exhaustive search on random meshes', () {
    final random = Random(7);
    for (var round = 0; round < 200; round++) {
      final ids = [for (var i = 0; i < 6; i++) 'n\$i'];
      final links = [
        for (var i = 0; i < 6; i++)
          for (var j = i + 1; j < 6; j++)
            if (random.nextDouble() < .4) MeshLink(ids[i], ids[j], random.nextBool() ? wifi : ble),
      ];
      int? costBetween(String a, String b) => links
          .where((l) => l.touches(a) && l.touches(b))
          .map((l) => linkCost(l.transports))
          .firstOrNull;
      int? best;
      void search(String at, Set<String> seen, int cost) {
        if (at == ids.last) {
          if (best == null || cost < best!) best = cost;
          return;
        }
        for (final id in ids) {
          final step = seen.contains(id) ? null : costBetween(at, id);
          if (step != null) search(id, {...seen, id}, cost + step);
        }
      }

      search(ids.first, {ids.first}, 0);
      final path = shortestPath(links, from: ids.first, to: ids.last);
      final cost = path == null
          ? null
          : [for (var i = 1; i < path.length; i++) costBetween(path[i - 1], path[i])!]
              .fold(0, (a, b) => a + b);
      expect(cost, best, reason: '\$links');
    }
  });
}
