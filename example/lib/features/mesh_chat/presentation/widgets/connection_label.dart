import 'package:mesh_topology_flutter/mesh_topology_flutter.dart';

/// How a device is reached, in words.
String connectionLabel(int? relays, int? rssi, TransportType? via) {
  if (relays == null) return 'Seen a moment ago';
  if (relays > 0) {
    return relays == 1 ? 'Through 1 device' : 'Through $relays devices';
  }
  if (via == TransportType.lan) return 'Direct · Wi-Fi';
  if (via == TransportType.nearby) return 'Direct · Nearby';
  if (rssi == null) return 'Direct · Bluetooth';
  final strength = rssi >= -60
      ? 'strong signal'
      : rssi >= -78
      ? 'medium signal'
      : 'weak signal, move closer';
  return 'Direct · Bluetooth, $strength';
}
