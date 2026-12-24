import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../application/mesh_chat_session.dart';
import '../application/wifi_link.dart';
import 'logs_page.dart';
import 'mesh_map_page.dart';
import 'widgets/chat_avatar.dart';
import 'widgets/connection_label.dart';
import 'widgets/link_style.dart';

/// Who is connected, what needs fixing, and the one-tap hotspot. Pops with a
/// device id when the user picks a device to chat with.
class ConnectionPage extends StatefulWidget {
  const ConnectionPage({super.key, required this.session});

  final MeshChatSession session;

  @override
  State<ConnectionPage> createState() => _ConnectionPageState();
}

class _ConnectionPageState extends State<ConnectionPage> {
  /// Links come and go without an event; keeps the list current.
  late final Timer _refresh = Timer.periodic(
    const Duration(seconds: 2),
    (_) => setState(() {}),
  );

  @override
  void initState() {
    super.initState();
    _refresh;
  }

  @override
  void dispose() {
    _refresh.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Connection')),
    body: SafeArea(
      child: ListenableBuilder(
        listenable: widget.session,
        builder: (context, _) => Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
              children: [
                ConnectionStatusCard(session: widget.session),
                const SizedBox(height: 8),
                _screen(
                  Icons.hub_outlined,
                  'Mesh map',
                  'Which device is linked to which',
                  () => MeshMapPage(session: widget.session),
                ),
                ListenableBuilder(
                  listenable: widget.session.log,
                  builder: (_, _) => _screen(
                    Icons.receipt_long_outlined,
                    'Logs',
                    switch (widget.session.log.failures.length) {
                      0 => 'No failures',
                      1 => '1 failure',
                      final n => '$n failures',
                    },
                    () => LogsPage(log: widget.session.log),
                  ),
                ),
                const SizedBox(height: 12),
                ..._devices(context),
                const SizedBox(height: 20),
                _HotspotSection(session: widget.session),
                const SizedBox(height: 20),
                ..._range(context),
              ],
            ),
          ),
        ),
      ),
    ),
  );

  Widget _screen(
    IconData icon,
    String title,
    String subtitle,
    Widget Function() page,
  ) => ListTile(
    contentPadding: const EdgeInsets.symmetric(horizontal: 16),
    leading: Icon(icon),
    title: Text(title),
    subtitle: Text(subtitle),
    trailing: const Icon(Icons.chevron_right),
    onTap: () => Navigator.of(
      context,
    ).push(MaterialPageRoute<void>(builder: (_) => page())),
  );

  List<Widget> _devices(BuildContext context) {
    final peers = widget.session.meshPeers;
    if (peers.isEmpty) return const [];
    return [
      Text('Devices', style: Theme.of(context).textTheme.titleMedium),
      for (final peer in peers)
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: ChatAvatar(name: peer.node.name),
          title: Text(peer.node.name),
          subtitle: Text(switch (LinkKind.ofAll(
            widget.session.linksTo(peer.node.id),
          )) {
            [] when peer.relayCount == 0 => 'In range, not linked right now',
            [] => connectionLabel(peer.relayCount, peer.rssi, null),
            final kinds => 'Direct · ${kinds.map((k) => k.label).join(' + ')}',
          }),
          trailing: const Icon(Icons.chat_bubble_outline),
          onTap: () => Navigator.pop(context, peer.node.id),
        ),
    ];
  }

  List<Widget> _range(BuildContext context) {
    final theme = Theme.of(context);
    return [
      Text('Covering a large office', style: theme.textTheme.titleMedium),
      const SizedBox(height: 4),
      Text(
        'Messages travel from device to device. Keep a device with Mesh Chat '
        'open about every 20 to 30 metres, closer through thick walls. '
        'A message with no route waits and goes out when one appears.',
        style: TextStyle(color: theme.colorScheme.onSurfaceVariant),
      ),
    ];
  }
}

/// The overall state in one line, with a button when something needs fixing.
class ConnectionStatusCard extends StatelessWidget {
  const ConnectionStatusCard({super.key, required this.session, this.onTap});

  final MeshChatSession session;
  final VoidCallback? onTap;

  /// "Linked to 3 over Wi-Fi, 2 over Bluetooth".
  String? _linkSummary() {
    final counts = [
      for (final kind in LinkKind.values)
        if (session.linkCount((t) => LinkKind.of(t) == kind) case final n
            when n > 0)
          '$n over ${kind.label}',
    ];
    return counts.isEmpty ? null : 'Linked to ${counts.join(', ')}';
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final problem = session.connectionProblem;
    final connected = session.meshPeerCount > 0;
    final hint = switch (problem) {
      ConnectionProblem.permission =>
        session.canFixConnection
            ? 'Needed to find devices around you'
            : 'Allow it in Settings > Mesh Chat',
      ConnectionProblem.bluetoothOff =>
        session.canFixConnection
            ? 'Needed to find devices around you'
            : 'Turn it on in Settings or Control Center',
      null when !connected => 'Open Mesh Chat on the other device',
      null => _linkSummary(),
    };
    return Material(
      color: problem == null
          ? colors.surfaceContainer
          : colors.secondaryContainer,
      borderRadius: BorderRadius.circular(16),
      clipBehavior: Clip.antiAlias,
      child: ListTile(
        leading: Icon(
          problem != null
              ? Icons.bluetooth_disabled
              : connected
              ? Icons.check_circle
              : Icons.radar,
          color: connected ? colors.primary : null,
        ),
        title: Text(session.connectionStatus),
        subtitle: hint == null ? null : Text(hint),
        trailing: problem != null && session.canFixConnection
            ? FilledButton(
                onPressed: session.fixConnection,
                child: Text(
                  problem == ConnectionProblem.permission ? 'Allow' : 'Turn on',
                ),
              )
            : onTap == null
            ? null
            : const Icon(Icons.chevron_right),
        onTap: onTap,
      ),
    );
  }
}

class _HotspotSection extends StatelessWidget {
  const _HotspotSection({required this.session});

  final MeshChatSession session;

  @override
  Widget build(BuildContext context) {
    final wifi = session.wifi;
    final theme = Theme.of(context);
    final muted = TextStyle(color: theme.colorScheme.onSurfaceVariant);
    final credentials = wifi.credentials;
    final invite = wifi.invites.firstOrNull;
    final count = session.wifiPeerCount;
    final connected = count == 1 ? '1 device on it' : '$count devices on it';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('Faster link', style: theme.textTheme.titleMedium),
        const SizedBox(height: 4),
        if (wifi.error case final error?)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              error,
              style: TextStyle(color: theme.colorScheme.error),
            ),
          ),
        if (wifi.state == WifiLinkState.hosting && credentials != null) ...[
          Text('Your hotspot is on · $connected', style: muted),
          const SizedBox(height: 12),
          Center(
            child: Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                // Cameras need dark modules on a light background.
                color: Colors.white,
                borderRadius: BorderRadius.circular(16),
              ),
              child: QrImageView(
                data: credentials.qrData,
                size: 200,
                semanticsLabel: 'QR code to join the hotspot',
              ),
            ),
          ),
          const SizedBox(height: 12),
          Text(
            'On the other device, tap Connect in Mesh Chat. '
            'If that does not appear, scan this with its camera.',
            textAlign: TextAlign.center,
            style: muted,
          ),
          _Credentials(credentials.ssid, credentials.password),
          OutlinedButton(
            onPressed: () => unawaited(wifi.disconnect()),
            child: const Text('Turn off hotspot'),
          ),
        ] else if (wifi.state == WifiLinkState.joined) ...[
          Text('On a nearby hotspot · $connected', style: muted),
          const SizedBox(height: 12),
          OutlinedButton(
            onPressed: () => unawaited(wifi.disconnect()),
            child: const Text('Leave hotspot'),
          ),
        ] else if (wifi.onHotspot)
          Text(
            'On ${wifi.joinedInSettings?.hostName ?? 'a nearby'}'
            '${wifi.joinedInSettings == null ? '' : '’s'} hotspot · $connected',
            style: muted,
          )
        else if (wifi.canHost) ...[
          Text(
            invite == null
                ? 'Bluetooth connects by itself. For more speed, open a hotspot. No internet or office Wi-Fi is used.'
                : '${invite.hostName} opened a hotspot. Join it for more speed.',
            style: muted,
          ),
          const SizedBox(height: 12),
          FilledButton.icon(
            onPressed: wifi.busy ? null : () => unawaited(wifi.connect()),
            icon: const Icon(Icons.wifi_tethering),
            label: Text(switch (wifi.state) {
              WifiLinkState.starting => 'Opening hotspot…',
              WifiLinkState.joining => 'Joining…',
              _ when invite != null && wifi.canJoin =>
                'Connect to ${invite.hostName}',
              _ => 'Open hotspot',
            }),
          ),
        ] else if (invite != null && wifi.canJoin) ...[
          Text(
            '${invite.hostName} opened a hotspot. Join it for more speed.',
            style: muted,
          ),
          const SizedBox(height: 12),
          FilledButton.icon(
            onPressed: wifi.busy ? null : () => unawaited(wifi.connect()),
            icon: const Icon(Icons.wifi),
            label: Text(
              wifi.busy ? 'Joining…' : 'Connect to ${invite.hostName}',
            ),
          ),
        ] else if (invite != null) ...[
          Text(
            '${invite.hostName} opened a hotspot. Scan the code on that '
            'device with the Camera, or join it in Settings > Wi-Fi:',
            style: muted,
          ),
          _Credentials(invite.credentials.ssid, invite.credentials.password),
        ] else ...[
          Text(
            'Bluetooth connects by itself. For more speed with Android, tap '
            'Open hotspot in Mesh Chat on the Android device, then connect '
            'here or scan its code with the Camera.',
            style: muted,
          ),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              onPressed: () => unawaited(wifi.confirmJoined()),
              child: const Text('I joined the hotspot'),
            ),
          ),
        ],
      ],
    );
  }
}

class _Credentials extends StatelessWidget {
  const _Credentials(this.ssid, this.password);

  final String ssid;
  final String password;

  Future<void> _copy(BuildContext context) async {
    await Clipboard.setData(ClipboardData(text: password));
    if (!context.mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('Password copied')));
  }

  @override
  Widget build(BuildContext context) => ListTile(
    contentPadding: EdgeInsets.zero,
    title: Text(ssid),
    subtitle: Text('Password: $password'),
    trailing: IconButton(
      tooltip: 'Copy password',
      onPressed: () => unawaited(_copy(context)),
      icon: const Icon(Icons.copy),
    ),
  );
}
