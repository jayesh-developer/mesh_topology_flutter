import 'dart:async';

import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../application/mesh_chat_session.dart';
import '../application/wifi_link.dart';
import 'widgets/chat_avatar.dart';

/// Create or join a hotspot, and see who is reachable over Wi-Fi.
class WifiLinkPage extends StatelessWidget {
  const WifiLinkPage({super.key, required this.session});

  final MeshChatSession session;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Wi-Fi & hotspot')),
    body: SafeArea(
      child: ListenableBuilder(
        listenable: session,
        builder: (context, _) => Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
              children: _content(context),
            ),
          ),
        ),
      ),
    ),
  );

  List<Widget> _content(BuildContext context) {
    final wifi = session.wifi;
    final colors = Theme.of(context).colorScheme;
    final muted = TextStyle(color: colors.onSurfaceVariant);
    final hosting = wifi.state == WifiLinkState.hosting;
    final joined = wifi.state == WifiLinkState.joined;
    final credentials = wifi.credentials;
    final peers = session.wifiPeerCount;

    return [
      ListTile(
        contentPadding: EdgeInsets.zero,
        leading: Icon(
          session.hasWifi ? Icons.wifi : Icons.wifi_off,
          color: session.hasWifi ? colors.primary : colors.onSurfaceVariant,
        ),
        title: Text(
          !session.hasWifi
              ? 'Not on Wi-Fi'
              : peers == 0
              ? 'Looking for phones on this Wi-Fi…'
              : peers == 1
              ? '1 phone connected over Wi-Fi'
              : '$peers phones connected over Wi-Fi',
        ),
        subtitle: const Text(
          'Phones on the same Wi-Fi or hotspot connect automatically. No internet needed.',
        ),
      ),
      if (wifi.error case final error?)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Text(error, style: TextStyle(color: colors.error)),
        ),
      const SizedBox(height: 8),
      if (hosting && credentials != null) ...[
        Center(
          child: Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              // Cameras need dark modules on a light background in any theme.
              color: Colors.white,
              borderRadius: BorderRadius.circular(16),
            ),
            child: QrImageView(
              data: credentials.qrData,
              size: 220,
              semanticsLabel: 'QR code to join the hotspot',
            ),
          ),
        ),
        const SizedBox(height: 12),
        Text(
          'Nearby phones in Mesh Chat see a Join button here. On iPhone, scan the code with the Camera app, then open Mesh Chat.',
          textAlign: TextAlign.center,
          style: muted,
        ),
        ListTile(
          title: const Text('Network'),
          subtitle: SelectableText(credentials.ssid),
        ),
        ListTile(
          title: const Text('Password'),
          subtitle: SelectableText(credentials.password),
        ),
        OutlinedButton(
          onPressed: () => unawaited(wifi.disconnect()),
          child: const Text('Turn off hotspot'),
        ),
      ] else if (joined) ...[
        ListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Joined hotspot'),
          subtitle: Text(credentials?.ssid ?? ''),
        ),
        OutlinedButton(
          onPressed: () => unawaited(wifi.disconnect()),
          child: const Text('Leave hotspot'),
        ),
      ] else if (wifi.canHost)
        FilledButton.icon(
          onPressed: wifi.busy ? null : () => unawaited(wifi.host()),
          icon: const Icon(Icons.wifi_tethering),
          label: Text(
            wifi.state == WifiLinkState.starting
                ? 'Creating hotspot…'
                : 'Create hotspot',
          ),
        )
      else
        Text(
          'To host from this phone, turn on Personal Hotspot in Settings and let the others join it.',
          style: muted,
        ),
      if (!hosting && !joined && wifi.invites.isNotEmpty) ...[
        const SizedBox(height: 20),
        Text('Nearby hotspots', style: Theme.of(context).textTheme.titleSmall),
        for (final invite in wifi.invites)
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: ChatAvatar(name: invite.hostName),
            title: Text(invite.hostName),
            subtitle: wifi.canJoin
                ? Text(invite.credentials.ssid)
                : SelectableText(
                    'Join in Wi-Fi settings: ${invite.credentials.ssid}\nPassword: ${invite.credentials.password}',
                  ),
            trailing: wifi.canJoin
                ? FilledButton.tonal(
                    onPressed: wifi.busy
                        ? null
                        : () => unawaited(wifi.join(invite)),
                    child: Text(
                      wifi.state == WifiLinkState.joining ? 'Joining…' : 'Join',
                    ),
                  )
                : null,
          ),
      ],
    ];
  }
}
