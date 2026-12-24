import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:mesh_topology_flutter/mesh_topology_flutter.dart';

import '../application/mesh_chat_session.dart';
import 'widgets/link_style.dart';

/// Which device is linked to which, and over what.
class MeshMapPage extends StatefulWidget {
  const MeshMapPage({super.key, required this.session});

  final MeshChatSession session;

  @override
  State<MeshMapPage> createState() => _MeshMapPageState();
}

class _MeshMapPageState extends State<MeshMapPage> {
  /// The device whose links are singled out, if any.
  String? _selected;

  MeshChatSession get _session => widget.session;

  String _name(String id) => id == _session.userId
      ? 'This device'
      : _session.peerName(id) ?? 'Unknown device';

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('Mesh map'),
      actions: [
        ListenableBuilder(
          listenable: _session,
          builder: (_, _) => TextButton.icon(
            onPressed: _session.reconnecting || !_session.isRunning
                ? null
                : () => unawaited(_session.reconnect()),
            icon: const Icon(Icons.refresh),
            label: Text(_session.reconnecting ? 'Reconnecting…' : 'Reconnect'),
          ),
        ),
        const SizedBox(width: 8),
      ],
    ),
    body: SafeArea(
      child: ListenableBuilder(
        listenable: _session,
        builder: (context, _) {
          final me = _session.userId;
          final links = _session.meshLinks;
          final others = {
            for (final link in links) ...[link.a, link.b],
            for (final peer in _session.meshPeers) peer.node.id,
          }..remove(me);
          final devices = [
            ?me,
            ...others.toList()..sort((a, b) => _name(a).compareTo(_name(b))),
          ];
          final selected = devices.contains(_selected) ? _selected : null;
          return Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 720),
              child: ListView(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
                children: [
                  Text(_summary(devices.length, links)),
                  const SizedBox(height: 8),
                  const LinkKindLabel(LinkKind.values),
                  AspectRatio(
                    aspectRatio: 1,
                    child: InteractiveViewer(
                      maxScale: 4,
                      child: _MeshGraph(
                        devices: devices,
                        links: links,
                        me: me,
                        selected: selected,
                        nameOf: _name,
                        onSelect: (id) => setState(
                          () => _selected = id == selected ? null : id,
                        ),
                      ),
                    ),
                  ),
                  ..._links(context, links, selected),
                  const SizedBox(height: 16),
                  Text(
                    'Tap a device to see only its links. Links of this device '
                    'are live; the others report theirs about every 30 '
                    'seconds.',
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    ),
  );

  String _summary(int devices, List<MeshLink> links) {
    int count(LinkKind kind) =>
        links.where((l) => LinkKind.ofAll(l.transports).contains(kind)).length;
    return '$devices ${devices == 1 ? 'device' : 'devices'} · '
        '${count(LinkKind.wifi)} over Wi-Fi · '
        '${count(LinkKind.bluetooth)} over Bluetooth';
  }

  List<Widget> _links(
    BuildContext context,
    List<MeshLink> links,
    String? selected,
  ) {
    final me = _session.userId;
    final titles = Theme.of(context).textTheme.titleMedium;

    Widget tile(String title, MeshLink link) => ListTile(
      contentPadding: EdgeInsets.zero,
      dense: true,
      title: Text(title),
      subtitle: LinkKindLabel(LinkKind.ofAll(link.transports)),
    );

    /// The links of one device, named by their other end.
    List<Widget> linksOf(String id) => [
      for (final link in links)
        if (link.touches(id)) tile(_name(link.a == id ? link.b : link.a), link),
    ];

    if (selected != null && selected != me) {
      final own = linksOf(selected);
      final path = me == null
          ? null
          : shortestPath(links, from: me, to: selected);
      return [
        Text('Best path', style: titles),
        Text(path == null ? 'No path known' : path.map(_name).join(' → ')),
        const SizedBox(height: 12),
        Text('${_name(selected)} is linked to', style: titles),
        if (own.isEmpty) const Text('No links reported yet'),
        ...own,
      ];
    }
    final own = me == null ? const <Widget>[] : linksOf(me);
    final rest = [
      for (final link in links)
        if (me == null || !link.touches(me))
          tile('${_name(link.a)} – ${_name(link.b)}', link),
    ];
    return [
      Text('This device is linked to', style: titles),
      if (own.isEmpty) const Text('No device yet'),
      ...own,
      if (rest.isNotEmpty && selected == null) ...[
        const SizedBox(height: 12),
        Text('Links between other devices', style: titles),
        ...rest,
      ],
    ];
  }
}

/// Devices on a circle, so that no link runs through a third device.
class _MeshGraph extends StatelessWidget {
  const _MeshGraph({
    required this.devices,
    required this.links,
    required this.me,
    required this.selected,
    required this.nameOf,
    required this.onSelect,
  });

  final List<String> devices;
  final List<MeshLink> links;
  final String? me;
  final String? selected;
  final String Function(String id) nameOf;
  final ValueChanged<String> onSelect;

  static const _nodeWidth = 84.0;
  static const _nodeHeight = 62.0;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final size = constraints.biggest;
      final center = size.center(Offset.zero);
      final rx = devices.length < 2 ? 0.0 : (size.width - _nodeWidth) / 2;
      final ry = devices.length < 2 ? 0.0 : (size.height - _nodeHeight) / 2;
      // This device at the bottom, the others clockwise from there.
      final positions = {
        for (final (i, id) in devices.indexed)
          id:
              center +
              Offset(
                -rx * sin(2 * pi * i / devices.length),
                ry * cos(2 * pi * i / devices.length),
              ),
      };
      return Stack(
        children: [
          Positioned.fill(
            child: CustomPaint(
              painter: _LinkPainter(
                links: links,
                positions: positions,
                selected: selected,
                colors: {
                  for (final kind in LinkKind.values) kind: kind.color(context),
                },
              ),
            ),
          ),
          for (final MapEntry(key: id, value: at) in positions.entries)
            Positioned(
              left: at.dx - _nodeWidth / 2,
              top: at.dy - _nodeHeight / 2,
              width: _nodeWidth,
              height: _nodeHeight,
              child: _DeviceNode(
                name: nameOf(id),
                isMe: id == me,
                selected: id == selected,
                onTap: () => onSelect(id),
              ),
            ),
        ],
      );
    },
  );
}

class _DeviceNode extends StatelessWidget {
  const _DeviceNode({
    required this.name,
    required this.isMe,
    required this.selected,
    required this.onTap,
  });

  final String name;
  final bool isMe;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      selected: selected,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Column(
          children: [
            CircleAvatar(
              radius: 20,
              backgroundColor: selected ? colors.primary : colors.surface,
              child: CircleAvatar(
                radius: 17,
                backgroundColor: isMe
                    ? colors.primary
                    : colors.primaryContainer,
                foregroundColor: isMe
                    ? colors.onPrimary
                    : colors.onPrimaryContainer,
                child: const Icon(Icons.phone_iphone, size: 18),
              ),
            ),
            const SizedBox(height: 2),
            Flexible(
              child: DecoratedBox(
                // Keeps the name readable where links pass behind it.
                decoration: BoxDecoration(
                  color: colors.surface,
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  child: Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.labelMedium?.copyWith(
                      fontWeight: isMe ? FontWeight.w700 : null,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _LinkPainter extends CustomPainter {
  _LinkPainter({
    required this.links,
    required this.positions,
    required this.selected,
    required this.colors,
  });

  final List<MeshLink> links;
  final Map<String, Offset> positions;
  final String? selected;
  final Map<LinkKind, Color> colors;

  /// Links meet the devices at their icon, not at the middle of the label.
  static const _iconOffset = Offset(0, -11);

  @override
  void paint(Canvas canvas, Size size) {
    for (final link in links) {
      final from = positions[link.a];
      final to = positions[link.b];
      if (from == null || to == null || from == to) continue;
      final faded = selected != null && !link.touches(selected!);
      final kinds = LinkKind.ofAll(link.transports);
      final along = (to - from) / (to - from).distance;
      final across = Offset(-along.dy, along.dx) * 2.5;
      for (final (i, kind) in kinds.indexed) {
        // Both kinds run side by side.
        final shift = kinds.length == 1
            ? Offset.zero
            : i == 0
            ? across
            : -across;
        final paint = Paint()
          ..color = colors[kind]!.withValues(alpha: faded ? .12 : .9)
          ..strokeWidth = kind == LinkKind.wifi ? 3 : 2
          ..strokeCap = StrokeCap.round;
        final start = from + _iconOffset + shift;
        final end = to + _iconOffset + shift;
        if (kind == LinkKind.wifi) {
          canvas.drawLine(start, end, paint);
        } else {
          final length = (end - start).distance;
          for (var d = 0.0; d < length; d += 10) {
            canvas.drawLine(
              start + along * d,
              start + along * min(d + 5, length),
              paint,
            );
          }
        }
      }
    }
  }

  @override
  bool shouldRepaint(_LinkPainter old) => true;
}
