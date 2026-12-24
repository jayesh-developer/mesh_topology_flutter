import '../models/enums.dart';
import '../models/mesh_link.dart';

/// What sending over a link costs. Bluetooth is slower and drops more often
/// than Wi-Fi, so up to two extra Wi-Fi hops are preferred over one
/// Bluetooth hop.
int linkCost(Set<TransportType> transports) =>
    transports.any((t) => t != TransportType.ble) ? 1 : 3;

/// Dijkstra's algorithm: the cheapest route over [links], as the devices
/// from [from] to [to] with both ends, or `null` when there is none.
/// Devices in [avoid] are not used.
List<String>? shortestPath(
  Iterable<MeshLink> links, {
  required String from,
  required String to,
  Set<String> avoid = const {},
}) {
  if (from == to) return [from];
  final neighbours = <String, Map<String, int>>{};
  for (final link in links) {
    if (link.transports.isEmpty) continue;
    final cost = linkCost(link.transports);
    (neighbours[link.a] ??= {})[link.b] = cost;
    (neighbours[link.b] ??= {})[link.a] = cost;
  }

  final cost = {from: 0};
  final previous = <String, String>{};
  final done = <String>{};
  while (true) {
    // A scan instead of a heap: a mesh has tens of devices, not thousands.
    // Ties go to the smaller id, so the choice does not flicker.
    String? next;
    for (final id in cost.keys) {
      if (done.contains(id)) continue;
      if (next == null ||
          cost[id]! < cost[next]! ||
          (cost[id] == cost[next] && id.compareTo(next) < 0)) {
        next = id;
      }
    }
    if (next == null) return null;
    if (next == to) break;
    done.add(next);
    for (final MapEntry(key: id, value: step)
        in (neighbours[next] ?? const {}).entries) {
      if (done.contains(id) || avoid.contains(id)) continue;
      final total = cost[next]! + step;
      if (total < (cost[id] ?? 1 << 30)) {
        cost[id] = total;
        previous[id] = next;
      }
    }
  }

  final path = [to];
  while (path.last != from) {
    path.add(previous[path.last]!);
  }
  return path.reversed.toList();
}
