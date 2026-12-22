import 'dart:async';

import 'package:flutter/material.dart';
import 'package:mesh_topology_flutter/mesh_topology_flutter.dart';

import '../application/mesh_chat_session.dart';
import '../application/message_receipts.dart';
import '../application/wifi_link.dart';
import 'chat_detail_page.dart';
import 'name_setup_page.dart';
import 'wifi_link_page.dart';
import 'widgets/chat_avatar.dart';
import 'widgets/mesh_peers_sheet.dart';
import 'widgets/message_bubble.dart';

class MeshChatPage extends StatefulWidget {
  const MeshChatPage({super.key, this.session});

  final MeshChatSession? session;

  @override
  State<MeshChatPage> createState() => _MeshChatPageState();
}

class _MeshChatPageState extends State<MeshChatPage>
    with WidgetsBindingObserver {
  static const _maxNameLength = 32;
  late final MeshChatSession _session;
  late final bool _ownsSession;
  final _drafts = <String?, String>{};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _ownsSession = widget.session == null;
    _session = widget.session ?? MeshChatSession();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.resumed:
        _session.setAppForeground(true);
      case AppLifecycleState.inactive:
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
      case AppLifecycleState.detached:
        _session.setAppForeground(false);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (_ownsSession) _session.dispose();
    super.dispose();
  }

  Future<void> _editName() async {
    var name = _session.displayName ?? '';
    final updated = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Your display name'),
        content: TextFormField(
          initialValue: name,
          autofocus: true,
          textCapitalization: TextCapitalization.words,
          maxLength: _maxNameLength,
          onChanged: (value) => name = value,
          onFieldSubmitted: (_) => Navigator.pop(dialogContext, name.trim()),
          decoration: const InputDecoration(
            labelText: 'Name shown to nearby peers',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, name.trim()),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    if (mounted && updated != null) await _session.rename(updated);
  }

  Future<void> _openConversation(String? peerId) async {
    _session.openConversation(peerId);
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => ChatDetailPage(
          session: _session,
          peerId: peerId,
          initialDraft: _drafts[peerId] ?? '',
          onDraftChanged: (id, draft) => _drafts[id] = draft,
          onOpenPeers: _openMeshPeersFromDetail,
        ),
      ),
    );
    if (mounted) _session.exitConversation();
  }

  Future<void> _openWifi() => Navigator.of(context).push(
    MaterialPageRoute<void>(builder: (_) => WifiLinkPage(session: _session)),
  );

  Future<void> _openMeshPeers() async {
    final peerId = await _showPeersSheet();
    if (mounted && peerId != null) {
      await _openConversation(peerId);
    }
  }

  Future<void> _openMeshPeersFromDetail() async {
    final peerId = await _showPeersSheet();
    if (!mounted || peerId == null) return;
    if (_session.inConversationScreen && _session.peerId == peerId) return;
    _session.openConversation(peerId);
    await Navigator.of(context).pushReplacement(
      MaterialPageRoute<void>(
        builder: (_) => ChatDetailPage(
          session: _session,
          peerId: peerId,
          initialDraft: _drafts[peerId] ?? '',
          onDraftChanged: (id, draft) => _drafts[id] = draft,
          onOpenPeers: _openMeshPeersFromDetail,
        ),
      ),
    );
  }

  Future<String?> _showPeersSheet() {
    return showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      constraints: const BoxConstraints(maxWidth: 640),
      builder: (_) => ListenableBuilder(
        listenable: _session,
        builder: (_, _) => MeshPeersSheet(
          peers: _session.meshPeers,
          localId: _session.userId,
          distances: _session.distances,
          sharingLocation: _session.sharingLocation,
          locationError: _session.locationError,
          onShareLocation:
              _session.sharingLocation || !_session.hasActiveTransport
              ? null
              : _session.shareLocation,
        ),
      ),
    );
  }

  String _formatPreviewTime(BuildContext context, DateTime dateTime) {
    final local = dateTime.toLocal();
    final now = DateTime.now();
    if (DateUtils.isSameDay(local, now)) {
      return MaterialLocalizations.of(
        context,
      ).formatTimeOfDay(TimeOfDay.fromDateTime(local));
    }
    return MaterialLocalizations.of(context).formatShortDate(local);
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _session,
      builder: (context, _) {
        if (!_session.profileLoaded) {
          return const Scaffold(
            body: Center(child: CircularProgressIndicator()),
          );
        }
        if (_session.needsNameSetup) {
          return NameSetupPage(
            onSubmit: _session.saveInitialName,
            error: _session.error,
          );
        }
        return _buildChatsList(context);
      },
    );
  }

  Widget _buildChatsList(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final name = _session.displayName;
    final nearbyLast = _session.lastNearbyMessage;
    final nearbyUnread = _session.unreadCountFor(null);
    final directChats = _session.directChatSummaries;
    final bg = _session.backgroundStatus;
    final showBackgroundBanner =
        bg.supported && (bg.needsPermissions || bg.needsBatteryExemption);

    return Scaffold(
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 840),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 10, 10, 6),
                  child: Row(
                    children: [
                      const ChatAvatar(icon: Icons.hub_outlined, radius: 21),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Chats',
                              style: theme.textTheme.titleLarge?.copyWith(
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                            if (name != null)
                              Text(
                                'Chatting as $name',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: colors.onSurfaceVariant,
                                ),
                              ),
                          ],
                        ),
                      ),
                      IconButton(
                        tooltip: 'Wi-Fi & hotspot',
                        onPressed: _openWifi,
                        icon: Badge(
                          isLabelVisible:
                              _session.wifi.state == WifiLinkState.idle &&
                              _session.wifi.invites.isNotEmpty,
                          child: Icon(
                            _session.hasWifi
                                ? Icons.wifi
                                : Icons.wifi_tethering,
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: 'Mesh peers',
                        onPressed: _session.hasActiveTransport
                            ? _openMeshPeers
                            : null,
                        icon: Badge(
                          isLabelVisible: _session.meshPeerCount > 0,
                          label: Text('${_session.meshPeerCount}'),
                          child: const Icon(Icons.radar_outlined),
                        ),
                      ),
                      IconButton(
                        tooltip: name == null
                            ? 'Your profile'
                            : 'Edit name · $name',
                        onPressed: name == null || _session.busy
                            ? null
                            : _editName,
                        icon: ChatAvatar(name: name, radius: 16),
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 6),
                  child: Material(
                    color: colors.surfaceContainer,
                    borderRadius: BorderRadius.circular(16),
                    clipBehavior: Clip.antiAlias,
                    child: ListTile(
                      dense: true,
                      leading: Icon(
                        _session.hasWifi && !_session.hasBluetooth
                            ? Icons.wifi
                            : _session.hasActiveTransport
                            ? Icons.bluetooth_connected
                            : Icons.bluetooth,
                        color: _session.hasActiveTransport
                            ? colors.primary
                            : colors.onSurfaceVariant,
                      ),
                      title: Text(_session.connectionStatus),
                      subtitle: _session.hasActiveTransport
                          ? Text(
                              bg.supported && bg.isFullyEnabled
                                  ? '${_session.meshPeerCount} in mesh · Background active'
                                  : '${_session.meshPeerCount} in mesh',
                            )
                          : null,
                      trailing:
                          _session.hasActiveTransport ||
                              _session.permissionDenied
                          ? const Icon(Icons.chevron_right)
                          : null,
                      onTap: _session.permissionDenied
                          ? _session.retryPermission
                          : _session.hasActiveTransport
                          ? _openMeshPeers
                          : null,
                    ),
                  ),
                ),
                if (showBackgroundBanner)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
                    child: Material(
                      color: colors.secondaryContainer.withValues(alpha: .65),
                      borderRadius: BorderRadius.circular(14),
                      clipBehavior: Clip.antiAlias,
                      child: ListTile(
                        dense: true,
                        leading: Icon(
                          Icons.notifications_active_outlined,
                          color: colors.onSecondaryContainer,
                        ),
                        title: const Text('Allow background mesh'),
                        subtitle: Text(
                          bg.needsPermissions
                              ? 'Allow notifications so chats sync in the background'
                              : 'Disable battery optimization for reliable delivery',
                        ),
                        trailing: FilledButton.tonal(
                          onPressed: () =>
                              unawaited(_session.requestBackgroundAccess()),
                          child: const Text('Enable'),
                        ),
                      ),
                    ),
                  ),
                if (_session.error case final error?)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 2, 16, 6),
                    child: Text(error, style: TextStyle(color: colors.error)),
                  ),
                Expanded(
                  child: ListView.builder(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
                    itemCount: 2 + (directChats.isEmpty ? 1 : directChats.length),
                    itemBuilder: (context, index) {
                      if (index == 0) {
                        return _NearbyChatTile(
                          lastMessage: nearbyLast,
                          isMine: nearbyLast?.senderId == _session.userId,
                          lastStatus: nearbyLast != null
                              ? _session.statusOf(nearbyLast.id)
                              : null,
                          unreadCount: nearbyUnread,
                          meshPeerCount: _session.meshPeerCount,
                          timeLabel: nearbyLast == null
                              ? null
                              : _formatPreviewTime(
                                  context,
                                  nearbyLast.createdAt,
                                ),
                          onTap: () => unawaited(_openConversation(null)),
                        );
                      }
                      if (index == 1) {
                        return Padding(
                          padding: const EdgeInsets.fromLTRB(4, 14, 4, 6),
                          child: Text(
                            'Direct chats',
                            style: theme.textTheme.labelLarge?.copyWith(
                              color: colors.onSurfaceVariant,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        );
                      }
                      if (directChats.isEmpty) {
                        return Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 20,
                          ),
                          child: Text(
                            'Nearby devices that join the mesh appear here for 1-to-1 chats. Use Nearby Chat above to message everyone.',
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: colors.onSurfaceVariant,
                            ),
                          ),
                        );
                      }
                      final chat = directChats[index - 2];
                      return _DirectChatTile(
                        chat: chat,
                        isMine: chat.lastMessage?.senderId == _session.userId,
                        timeLabel: chat.lastMessage == null
                            ? null
                            : _formatPreviewTime(
                                context,
                                chat.lastMessage!.createdAt,
                              ),
                        onTap: () => unawaited(_openConversation(chat.peerId)),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _NearbyChatTile extends StatelessWidget {
  const _NearbyChatTile({
    required this.lastMessage,
    required this.isMine,
    required this.lastStatus,
    required this.unreadCount,
    required this.meshPeerCount,
    required this.timeLabel,
    required this.onTap,
  });

  final MeshMessage? lastMessage;
  final bool isMine;
  final MessageDeliveryStatus? lastStatus;
  final int unreadCount;
  final int meshPeerCount;
  final String? timeLabel;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final msg = lastMessage;
    final status = lastStatus;

    return Card(
      elevation: 0,
      color: colors.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: BorderSide(color: colors.outlineVariant.withValues(alpha: .55)),
      ),
      clipBehavior: Clip.antiAlias,
      child: ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
        leading: const ChatAvatar(icon: Icons.groups_outlined, radius: 24),
        title: Row(
          children: [
            const Expanded(
              child: Text(
                'Nearby Chat',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
            ),
            if (timeLabel != null)
              Text(
                timeLabel!,
                style: theme.textTheme.labelSmall?.copyWith(
                  color: unreadCount > 0
                      ? colors.primary
                      : colors.onSurfaceVariant,
                  fontWeight: unreadCount > 0 ? FontWeight.w700 : null,
                ),
              ),
          ],
        ),
        subtitle: Row(
          children: [
            if (msg != null && isMine && status != null) ...[
              DeliveryStatusIndicator(status: status, showLabel: false),
              const SizedBox(width: 4),
            ],
            Expanded(
              child: Text(
                msg == null
                    ? 'Shared room · $meshPeerCount in mesh'
                    : isMine
                    ? 'You: ${msg.payload}'
                    : '${msg.senderName}: ${msg.payload}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (unreadCount > 0) ...[
              const SizedBox(width: 8),
              Badge(label: Text('$unreadCount')),
            ],
          ],
        ),
        onTap: onTap,
      ),
    );
  }
}

class _DirectChatTile extends StatelessWidget {
  const _DirectChatTile({
    required this.chat,
    required this.isMine,
    required this.timeLabel,
    required this.onTap,
  });

  final DirectChatSummary chat;
  final bool isMine;
  final String? timeLabel;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final msg = chat.lastMessage;

    return RepaintBoundary(
      child: ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        leading: Stack(
          clipBehavior: Clip.none,
          children: [
            ChatAvatar(name: chat.name, radius: 22),
            if (chat.isOnline)
              Positioned(
                right: 0,
                bottom: 0,
                child: Container(
                  width: 12,
                  height: 12,
                  decoration: BoxDecoration(
                    color: Colors.green.shade500,
                    shape: BoxShape.circle,
                    border: Border.all(color: colors.surface, width: 2),
                  ),
                ),
              ),
          ],
        ),
        title: Row(
          children: [
            Expanded(
              child: Text(
                chat.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
            ),
            if (timeLabel != null)
              Text(
                timeLabel!,
                style: theme.textTheme.labelSmall?.copyWith(
                  color: chat.unreadCount > 0
                      ? colors.primary
                      : colors.onSurfaceVariant,
                  fontWeight: chat.unreadCount > 0 ? FontWeight.w700 : null,
                ),
              ),
          ],
        ),
        subtitle: Row(
          children: [
            if (msg != null && isMine && chat.lastStatus != null) ...[
              DeliveryStatusIndicator(
                status: chat.lastStatus!,
                showLabel: false,
              ),
              const SizedBox(width: 4),
            ],
            Expanded(
              child: Text(
                msg != null
                    ? msg.payload
                    : (chat.isOnline ? 'In mesh · Tap to chat' : 'Previously seen'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (chat.unreadCount > 0) ...[
              const SizedBox(width: 8),
              Badge(label: Text('${chat.unreadCount}')),
            ],
          ],
        ),
        onTap: onTap,
      ),
    );
  }
}
