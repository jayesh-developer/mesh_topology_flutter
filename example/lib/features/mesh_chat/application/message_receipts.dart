import 'dart:convert';

import 'package:mesh_topology_flutter/mesh_topology_flutter.dart';

/// Delivery lifecycle of a local outgoing message.
enum MessageDeliveryStatus { sending, sent, delivered, read }

/// Encodes and decodes delivery and read receipts sent as directed mesh commands.
class MessageReceipts {
  static const ackKind = 'mesh.chat.ack.v1';
  static const maxIdsPerPacket = 50;

  static Iterable<String> encodeBatches({
    required MessageDeliveryStatus status,
    required Iterable<String> messageIds,
  }) sync* {
    assert(
      status == MessageDeliveryStatus.delivered ||
          status == MessageDeliveryStatus.read,
    );
    final unique = <String>[];
    final seen = <String>{};
    for (final id in messageIds) {
      if (id.isNotEmpty && id.length <= 128 && seen.add(id)) {
        unique.add(id);
      }
    }
    for (var i = 0; i < unique.length; i += maxIdsPerPacket) {
      final end = (i + maxIdsPerPacket).clamp(0, unique.length);
      yield jsonEncode({
        'kind': ackKind,
        'status': status.name,
        'ids': unique.sublist(i, end),
      });
    }
  }

  static ({MessageDeliveryStatus status, List<String> ids})? decode(
    String payload,
  ) {
    final Object? decoded;
    try {
      decoded = jsonDecode(payload);
    } on FormatException {
      return null;
    }
    if (decoded is! Map<String, dynamic>) return null;
    if (decoded['kind'] != ackKind) return null;
    final rawStatus = decoded['status'];
    final status = switch (rawStatus) {
      'delivered' => MessageDeliveryStatus.delivered,
      'read' => MessageDeliveryStatus.read,
      _ => null,
    };
    if (status == null) return null;
    final rawIds = decoded['ids'];
    if (rawIds is! List ||
        rawIds.isEmpty ||
        rawIds.length > maxIdsPerPacket) {
      return null;
    }
    final ids = <String>[];
    for (final item in rawIds) {
      if (item is! String || item.isEmpty || item.length > 128) return null;
      ids.add(item);
    }
    return (status: status, ids: ids);
  }

  /// Whether an ack from [ackSenderId] may advance [message]'s status.
  static bool canAck(
    MeshMessage message, {
    required String localUserId,
    required String ackSenderId,
  }) {
    if (message.senderId != localUserId || ackSenderId == localUserId) {
      return false;
    }
    if (message.isBroadcast) return true;
    return message.targetId == ackSenderId;
  }

  static MessageDeliveryStatus merge(
    MessageDeliveryStatus current,
    MessageDeliveryStatus incoming,
  ) => incoming.index > current.index ? incoming : current;
}
