import 'dart:async';

import 'package:flutter/material.dart';

import '../../application/mesh_chat_session.dart';
import '../connection_page.dart';

/// Offers a hotspot someone nearby opened, on whatever screen the user is.
class HotspotInviteBanner extends StatelessWidget {
  const HotspotInviteBanner({super.key, required this.session});

  final MeshChatSession session;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: session,
    builder: (context, _) {
      final wifi = session.wifi;
      final invite = wifi.pendingInvite;
      if (invite == null) return const SizedBox.shrink();
      final colors = Theme.of(context).colorScheme;
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
        child: Material(
          color: colors.secondaryContainer,
          borderRadius: BorderRadius.circular(14),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 6, 4, 6),
            child: Row(
              children: [
                Icon(Icons.wifi_tethering, color: colors.onSecondaryContainer),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    wifi.error ?? '${invite.hostName} opened a faster link',
                    style: TextStyle(color: colors.onSecondaryContainer),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  onPressed: wifi.busy
                      ? null
                      : wifi.canJoin
                      ? () => unawaited(wifi.join(invite))
                      : () => Navigator.of(context).push(
                          MaterialPageRoute<String>(
                            builder: (_) => ConnectionPage(session: session),
                          ),
                        ),
                  child: Text(
                    wifi.busy
                        ? 'Joining…'
                        : wifi.canJoin
                        ? 'Connect'
                        : 'Show how',
                  ),
                ),
                IconButton(
                  tooltip: 'Not now',
                  onPressed: wifi.busy ? null : wifi.dismissInvite,
                  icon: const Icon(Icons.close),
                ),
              ],
            ),
          ),
        ),
      );
    },
  );
}
