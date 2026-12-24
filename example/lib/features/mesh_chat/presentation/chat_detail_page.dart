import 'dart:async';

import 'package:flutter/material.dart';

import '../application/mesh_chat_session.dart';
import 'widgets/chat_avatar.dart';
import 'widgets/hotspot_invite_banner.dart';
import 'widgets/message_bubble.dart';

class ChatDetailPage extends StatefulWidget {
  const ChatDetailPage({
    super.key,
    required this.session,
    required this.peerId,
    required this.onOpenPeers,
    this.initialDraft = '',
    this.onDraftChanged,
  });

  final MeshChatSession session;
  final String? peerId;
  final Future<void> Function() onOpenPeers;
  final String initialDraft;
  final void Function(String? peerId, String draft)? onDraftChanged;

  @override
  State<ChatDetailPage> createState() => _ChatDetailPageState();
}

class _ChatDetailPageState extends State<ChatDetailPage> {
  late final TextEditingController _composer = TextEditingController(
    text: widget.initialDraft,
  );

  @override
  void initState() {
    super.initState();
    _composer.addListener(_handleDraftChanged);
  }

  void _handleDraftChanged() {
    widget.onDraftChanged?.call(widget.peerId, _composer.text);
  }

  @override
  void dispose() {
    _composer.removeListener(_handleDraftChanged);
    _composer.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    final text = _composer.text.trim();
    final session = widget.session;
    if (text.isEmpty || !session.isRunning) return;
    if (!session.fitsMessage(text)) {
      session.reportError('This message is too long.');
      return;
    }
    session.reportError(null);
    _composer.clear();
    try {
      await session.sendText(text, targetId: widget.peerId);
    } catch (_) {
      if (!mounted) return;
      session.reportError('Could not queue the message.');
      if (_composer.text.isEmpty) _composer.text = text;
    }
  }

  Future<void> _clearNearby() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Clear Nearby Chat?'),
        content: const Text(
          'This clears the shared room history on this device. Other devices keep their own history.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Clear chat'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    if (await widget.session.clearNearby() && mounted) {
      _composer.clear();
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Nearby Chat cleared')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final session = widget.session;
    final peerId = widget.peerId;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;

    return PopScope(
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) session.exitConversation();
      },
      child: Scaffold(
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 840),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ListenableBuilder(
                    listenable: session,
                    builder: (context, _) {
                      final title = peerId == null
                          ? 'Nearby Chat'
                          : session.peerName(peerId) ?? 'Peer';
                      final isOnline =
                          peerId != null &&
                          session.meshPeers.any((p) => p.node.id == peerId);
                      final subtitle = peerId == null
                          ? (session.hasActiveTransport
                                ? 'Shared room · ${session.meshPeerCount} in mesh'
                                : session.connectionStatus)
                          : (isOnline
                                ? 'In mesh · Direct or relayed'
                                : 'Offline · Messages queue until nearby');

                      return Padding(
                        padding: const EdgeInsets.fromLTRB(8, 8, 8, 6),
                        child: Row(
                          children: [
                            IconButton(
                              tooltip: 'Back to Chats',
                              onPressed: () => Navigator.maybePop(context),
                              icon: const Icon(Icons.arrow_back),
                            ),
                            ChatAvatar(
                              icon: peerId == null
                                  ? Icons.groups_outlined
                                  : null,
                              name: peerId == null ? null : title,
                              radius: 20,
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: theme.textTheme.titleMedium
                                        ?.copyWith(fontWeight: FontWeight.w800),
                                  ),
                                  Text(
                                    subtitle,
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
                              tooltip: 'Mesh peers',
                              onPressed: session.hasActiveTransport
                                  ? widget.onOpenPeers
                                  : null,
                              icon: Badge(
                                isLabelVisible: session.meshPeerCount > 0,
                                label: Text('${session.meshPeerCount}'),
                                child: const Icon(Icons.hub_outlined),
                              ),
                            ),
                            if (peerId == null)
                              PopupMenuButton<String>(
                                tooltip: 'Nearby Chat options',
                                onSelected: (_) => unawaited(_clearNearby()),
                                itemBuilder: (_) => [
                                  PopupMenuItem(
                                    value: 'clear',
                                    enabled: session.canClearNearby,
                                    child: const Text('Clear Nearby Chat'),
                                  ),
                                ],
                              ),
                          ],
                        ),
                      );
                    },
                  ),
                  HotspotInviteBanner(session: session),
                  if (peerId != null)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(18, 0, 18, 6),
                      child: Text(
                        'Mesh members can read relayed traffic.',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ),
                  Expanded(
                    child: ListenableBuilder(
                      listenable: session,
                      builder: (context, _) {
                        final messages = session.conversationMessagesFor(
                          peerId,
                        );
                        final title = peerId == null
                            ? 'Nearby Chat'
                            : session.peerName(peerId) ?? 'Peer';
                        if (messages.isEmpty) {
                          return Center(
                            child: Padding(
                              padding: const EdgeInsets.all(24),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  ChatAvatar(
                                    icon: peerId == null
                                        ? Icons.groups_outlined
                                        : Icons.chat_bubble_outline,
                                    radius: 30,
                                  ),
                                  const SizedBox(height: 14),
                                  Text(
                                    'No messages yet',
                                    style: theme.textTheme.titleMedium
                                        ?.copyWith(fontWeight: FontWeight.w700),
                                  ),
                                  const SizedBox(height: 4),
                                  Text(
                                    !session.isRunning
                                        ? 'Mesh Chat connects when Bluetooth or Wi-Fi is available.'
                                        : peerId == null
                                        ? 'Send a message to everyone nearby.'
                                        : 'Start a conversation with $title.',
                                    style: TextStyle(
                                      color: colors.onSurfaceVariant,
                                    ),
                                    textAlign: TextAlign.center,
                                  ),
                                ],
                              ),
                            ),
                          );
                        }

                        return ListView.builder(
                          key: PageStorageKey(peerId ?? 'nearby-room'),
                          reverse: true,
                          addAutomaticKeepAlives: false,
                          padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
                          itemCount: messages.length,
                          itemBuilder: (context, index) {
                            final message = messages[index];
                            final day = message.createdAt.toLocal();
                            final older = index + 1 < messages.length
                                ? messages[index + 1].createdAt.toLocal()
                                : null;
                            final mine = message.senderId == session.userId;
                            return Column(
                              key: ValueKey(message.id),
                              children: [
                                if (older == null ||
                                    !DateUtils.isSameDay(day, older))
                                  Padding(
                                    padding: const EdgeInsets.symmetric(
                                      vertical: 10,
                                    ),
                                    child: Text(
                                      MaterialLocalizations.of(
                                        context,
                                      ).formatMediumDate(day),
                                      style: theme.textTheme.labelSmall
                                          ?.copyWith(
                                            color: colors.onSurfaceVariant,
                                          ),
                                    ),
                                  ),
                                MessageBubble(
                                  message: message,
                                  mine: mine,
                                  showSender: peerId == null,
                                  status: session.statusOf(message.id),
                                  notDelivered: session.isNotDelivered(
                                    message.id,
                                  ),
                                  onRetry: session.canRetry(message.id)
                                      ? () => session.retryMessage(message.id)
                                      : null,
                                ),
                              ],
                            );
                          },
                        );
                      },
                    ),
                  ),
                  ListenableBuilder(
                    listenable: session,
                    builder: (context, _) {
                      if (session.error case final error?) {
                        return Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 16),
                          child: Text(
                            error,
                            style: TextStyle(color: colors.error),
                          ),
                        );
                      }
                      return const SizedBox.shrink();
                    },
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
                    child: ListenableBuilder(
                      listenable: session,
                      builder: (context, _) {
                        final title = peerId == null
                            ? 'Nearby Chat'
                            : session.peerName(peerId) ?? 'Peer';
                        return Row(
                          crossAxisAlignment: CrossAxisAlignment.end,
                          children: [
                            Expanded(
                              child: TextField(
                                controller: _composer,
                                minLines: 1,
                                maxLines: 5,
                                keyboardType: TextInputType.multiline,
                                textCapitalization:
                                    TextCapitalization.sentences,
                                onSubmitted: (_) => unawaited(_send()),
                                decoration: InputDecoration(
                                  hintText: peerId == null
                                      ? 'Message nearby room'
                                      : 'Message $title',
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            ValueListenableBuilder<TextEditingValue>(
                              valueListenable: _composer,
                              builder: (context, value, child) =>
                                  IconButton.filled(
                                    tooltip: 'Send message',
                                    style: IconButton.styleFrom(
                                      minimumSize: const Size(48, 48),
                                    ),
                                    onPressed:
                                        session.isRunning &&
                                            value.text.trim().isNotEmpty
                                        ? () => unawaited(_send())
                                        : null,
                                    icon: child!,
                                  ),
                              child: const Icon(Icons.arrow_upward_rounded),
                            ),
                          ],
                        );
                      },
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
