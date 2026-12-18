import 'dart:convert';

import 'package:mesh_topology_flutter/mesh_topology_flutter.dart';

import 'nearby_history.dart';

/// Requests and serves Nearby history using directed mesh commands.
class NearbyHistorySync {
  NearbyHistorySync(this._mesh);

  final MeshNetwork _mesh;
  final _requestedHistory = <String, DateTime>{};
  final _servedHistory = <String, DateTime>{};
  static const _syncInterval = Duration(minutes: 2);

  Future<void> request(
    String peer,
    Iterable<MeshMessage> messages, {
    int? after,
  }) async {
    if (!_mesh.isRunning) return;
    final now = DateTime.now();
    final previous = _requestedHistory[peer];
    if (previous != null && now.difference(previous) < _syncInterval) return;
    _requestedHistory.removeWhere(
      (_, time) => now.difference(time) >= _syncInterval,
    );
    _requestedHistory[peer] = now;
    try {
      await _mesh.sendCommand(
        NearbyHistory.request(messages, after: after),
        targetId: peer,
        waitForTransport: false,
      );
    } catch (_) {
      _requestedHistory.remove(peer);
    }
  }

  Future<void> handle(
    MeshMessage command,
    Iterable<MeshMessage> messages,
    void Function(List<MeshMessage>) onHistory,
  ) async {
    final Object? decoded;
    try {
      decoded = jsonDecode(command.payload);
    } on FormatException {
      return;
    }
    if (decoded is! Map<String, dynamic>) return;
    final peer = command.senderId;
    final now = DateTime.now();
    if (decoded['kind'] == NearbyHistory.requestType) {
      final known = decoded['known'];
      if (known is! List || known.length > NearbyHistory.limit) return;
      final previous = _servedHistory[peer];
      if (previous != null && now.difference(previous) < _syncInterval) return;
      _servedHistory.removeWhere(
        (_, time) => now.difference(time) >= _syncInterval,
      );
      _servedHistory[peer] = now;
      final after = decoded['after'];
      final responses = NearbyHistory.responses(
        after is int
            ? messages.where((m) => m.createdAt.millisecondsSinceEpoch > after)
            : messages,
        known.whereType<String>().toSet(),
        _mesh.config.maxPayloadBytes,
      );
      try {
        for (final payload in responses) {
          await _mesh.sendCommand(
            payload,
            targetId: peer,
            priority: MessagePriority.low,
            waitForTransport: false,
          );
        }
      } catch (_) {
        _servedHistory.remove(peer);
      }
    } else if (decoded['kind'] == NearbyHistory.responseType) {
      final requested = _requestedHistory[peer];
      final entries = decoded['entries'];
      if (requested == null ||
          now.difference(requested) >= _syncInterval ||
          entries is! List ||
          entries.length > NearbyHistory.limit) {
        return;
      }
      onHistory([
        for (final entry in entries) ?NearbyHistory.decodeEntry(entry, now),
      ]);
    }
  }
}
