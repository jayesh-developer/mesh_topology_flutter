import 'package:mesh_topology_flutter/mesh_topology_flutter.dart';
import 'package:geolocator/geolocator.dart';

class MeshDistances {
  static const lifetime = Duration(minutes: 2);
  final _positions = <String, MeshMessage>{};

  void update(MeshMessage message, DateTime now) {
    final accuracy = double.tryParse(message.payload);
    if (message.type != MessageType.sharedPosition ||
        !message.isBroadcast ||
        message.latitude == null ||
        message.longitude == null ||
        accuracy == null ||
        !accuracy.isFinite ||
        accuracy <= 0 ||
        !_isFresh(message, now)) {
      return;
    }
    _positions.removeWhere((_, position) => !_isFresh(position, now));
    final previous = _positions[message.senderId];
    if (previous != null && message.createdAt.isBefore(previous.createdAt)) {
      return;
    }
    _positions[message.senderId] = message;
  }

  bool hasLocation(String peer, DateTime now) {
    final position = _positions[peer];
    return position != null && _isFresh(position, now);
  }

  ({double meters, double accuracy})? distance(
    String a,
    String b,
    DateTime now,
  ) {
    final first = _positions[a];
    final second = _positions[b];
    if (a == b ||
        first == null ||
        second == null ||
        !_isFresh(first, now) ||
        !_isFresh(second, now)) {
      return null;
    }
    return (
      meters: Geolocator.distanceBetween(
        first.latitude!,
        first.longitude!,
        second.latitude!,
        second.longitude!,
      ),
      accuracy: double.parse(first.payload) + double.parse(second.payload),
    );
  }

  static bool _isFresh(MeshMessage position, DateTime now) =>
      !position.isExpiredAt(now) &&
      now.difference(position.createdAt) < lifetime;
}
