import 'package:flutter/material.dart';
import 'package:mesh_topology_flutter/mesh_topology_flutter.dart';

/// Wi-Fi (Apple's or Google's direct link, or a hotspot) or Bluetooth.
enum LinkKind {
  wifi('Wi-Fi', Icons.wifi),
  bluetooth('Bluetooth', Icons.bluetooth);

  const LinkKind(this.label, this.icon);

  final String label;
  final IconData icon;

  Color color(BuildContext context) => switch (this) {
    wifi => Theme.of(context).colorScheme.primary,
    bluetooth =>
      Theme.of(context).brightness == Brightness.dark
          ? const Color(0xff8ab4ff)
          : const Color(0xff2f62d9),
  };

  static LinkKind of(TransportType type) =>
      type == TransportType.ble ? bluetooth : wifi;

  /// The kinds in [types], Wi-Fi first.
  static List<LinkKind> ofAll(Iterable<TransportType> types) {
    final kinds = types.map(of).toSet();
    return values.where(kinds.contains).toList();
  }
}

/// "Wi-Fi", "Bluetooth" or both, with icons.
class LinkKindLabel extends StatelessWidget {
  const LinkKindLabel(this.kinds, {super.key});

  final List<LinkKind> kinds;

  @override
  Widget build(BuildContext context) => Wrap(
    spacing: 12,
    children: [
      for (final kind in kinds)
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(kind.icon, size: 16, color: kind.color(context)),
            const SizedBox(width: 4),
            Text(kind.label, style: TextStyle(color: kind.color(context))),
          ],
        ),
    ],
  );
}
