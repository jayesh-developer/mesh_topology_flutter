import 'package:flutter/foundation.dart';

import 'enums.dart';

/// A direct link between two devices of the mesh, over one or more
/// transports. [a] and [b] are user ids in alphabetical order; a link has
/// no direction.
@immutable
class MeshLink {
  MeshLink(String first, String second, this.transports)
      : a = first.compareTo(second) <= 0 ? first : second,
        b = first.compareTo(second) <= 0 ? second : first;

  final String a;
  final String b;
  final Set<TransportType> transports;

  /// Whether [userId] is one of the two ends.
  bool touches(String userId) => a == userId || b == userId;

  @override
  bool operator ==(Object other) =>
      other is MeshLink &&
      other.a == a &&
      other.b == b &&
      setEquals(other.transports, transports);

  @override
  int get hashCode => Object.hash(a, b, Object.hashAllUnordered(transports));

  @override
  String toString() =>
      'MeshLink($a - $b: ${transports.map((t) => t.name).join('+')})';
}
