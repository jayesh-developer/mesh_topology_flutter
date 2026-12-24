import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:mesh_topology_flutter/mesh_topology_flutter.dart';

import '../../application/message_receipts.dart';

/// Compact status icon + label used in bubbles and conversation previews.
class DeliveryStatusIndicator extends StatelessWidget {
  const DeliveryStatusIndicator({
    super.key,
    required this.status,
    this.showLabel = true,
  });

  final MessageDeliveryStatus status;
  final bool showLabel;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final textStyle = Theme.of(context).textTheme.labelSmall;
    final (icon, label, color) = switch (status) {
      MessageDeliveryStatus.sending => (
        Icons.schedule_rounded,
        'Waiting',
        colors.onSurfaceVariant,
      ),
      MessageDeliveryStatus.sent => (
        Icons.done_rounded,
        'Sent',
        colors.onSurfaceVariant,
      ),
      MessageDeliveryStatus.delivered => (
        Icons.done_all_rounded,
        'Delivered',
        colors.onSurfaceVariant,
      ),
      MessageDeliveryStatus.read => (
        Icons.done_all_rounded,
        'Read',
        colors.primary,
      ),
    };

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 14, color: color),
        if (showLabel) ...[
          const SizedBox(width: 3),
          Text(
            label,
            style: textStyle?.copyWith(
              color: color,
              fontWeight: status == MessageDeliveryStatus.read
                  ? FontWeight.w700
                  : FontWeight.w500,
            ),
          ),
        ],
      ],
    );
  }
}

class MessageBubble extends StatelessWidget {
  const MessageBubble({
    super.key,
    required this.message,
    required this.mine,
    required this.showSender,
    this.status = MessageDeliveryStatus.sent,
    this.notDelivered = false,
    this.onRetry,
  });

  final MeshMessage message;
  final bool mine;
  final bool showSender;
  final MessageDeliveryStatus status;
  final bool notDelivered;

  /// Sends an undelivered message again.
  final VoidCallback? onRetry;

  Future<void> _copyMessage(BuildContext context) async {
    await Clipboard.setData(ClipboardData(text: message.payload));
    if (!context.mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        const SnackBar(
          content: Text('Message copied'),
          duration: Duration(seconds: 2),
        ),
      );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final time = MaterialLocalizations.of(
      context,
    ).formatTimeOfDay(TimeOfDay.fromDateTime(message.createdAt.toLocal()));

    return RepaintBoundary(
      child: Align(
        alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
        child: FractionallySizedBox(
          widthFactor: 0.85,
          alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
          child: Align(
            alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
            child: GestureDetector(
              onTap: onRetry,
              onLongPress: () => _copyMessage(context),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 9,
                ),
                margin: const EdgeInsets.symmetric(vertical: 3),
                decoration: BoxDecoration(
                  color: mine
                      ? colors.primaryContainer
                      : colors.surfaceContainerLow,
                  border: mine
                      ? null
                      : Border.all(
                          color: colors.outlineVariant.withValues(alpha: .55),
                        ),
                  borderRadius: BorderRadius.only(
                    topLeft: const Radius.circular(14),
                    topRight: const Radius.circular(14),
                    bottomLeft: Radius.circular(mine ? 14 : 4),
                    bottomRight: Radius.circular(mine ? 4 : 14),
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (showSender && !mine)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 2),
                        child: Text(
                          message.senderName,
                          style: theme.textTheme.labelMedium?.copyWith(
                            color: colors.primary,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    Text(
                      message.payload,
                      style: theme.textTheme.bodyLarge?.copyWith(
                        color: mine
                            ? colors.onPrimaryContainer
                            : colors.onSurface,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          time,
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                        if (mine) ...[
                          const SizedBox(width: 8),
                          if (notDelivered)
                            Flexible(
                              child: Text(
                                onRetry == null
                                    ? 'Not delivered'
                                    : 'Not delivered · Tap to retry',
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: colors.error,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            )
                          else
                            DeliveryStatusIndicator(status: status),
                        ],
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
