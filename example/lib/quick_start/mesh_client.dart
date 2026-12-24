import 'dart:async';
import 'dart:convert';

import 'package:mesh_topology_flutter/mesh_topology_flutter.dart';

enum SendStatus { sending, delivered, failed }

/// The smallest complete chat client on top of the package. Copy this file
/// into your app and change it as you need.
///
/// The package routes and relays. This class adds what an app decides for
/// itself: "delivered" confirmations, and sending again without one.
class MeshClient {
  MeshClient(
    this.mesh, {
    this.retryAfter = const [
      Duration(seconds: 15),
      Duration(seconds: 30),
      Duration(minutes: 1),
    ],
  });

  /// [networkKey] is 32 secret bytes shared by everyone who may chat, best
  /// fetched from your server. Without it anyone in range can read messages.
  ///
  /// [serviceName] must match NSBonjourServices in ios/Runner/Info.plist.
  factory MeshClient.create({
    required String serviceName,
    List<int>? networkKey,
  }) => MeshClient(
    MeshNetwork(
      config: MeshConfig(
        serviceName: serviceName,
        networkKey: networkKey,
        transports: const {TransportType.ble, TransportType.nearby},
        nearbyConnections: true,
        bleContinuousDiscovery: true,
        strategy: TransportStrategy.maxPerformance,
      ),
    ),
  );

  final MeshNetwork mesh;

  /// How long to wait for a confirmation before each new try.
  final List<Duration> retryAfter;

  final _unconfirmed = <String, MeshMessage>{};
  final _timers = <String, Timer>{};
  final _incoming = StreamController<MeshMessage>.broadcast();
  final _status = StreamController<(String, SendStatus)>.broadcast();
  final _subscriptions = <StreamSubscription<void>>[];
  Timer? _presence;

  /// Text messages from other people, each reported once.
  Stream<MeshMessage> get incoming => _incoming.stream;

  /// Progress of direct messages, by message id.
  Stream<(String, SendStatus)> get status => _status.stream;

  /// Joins the mesh. [userId] must be unique, and stay the same for this
  /// user. Returns `false` when permission was denied.
  Future<bool> start({required String userId, required String userName}) async {
    if (!await MeshNetwork.requestPermissions(nearby: true)) return false;
    if (_subscriptions.isEmpty) {
      _subscriptions.addAll([
        mesh.onMessage.listen(_receive),
        // The sender did not get our confirmation: confirm once more.
        mesh.onResent.listen(_confirm),
        mesh.onNeighborDiscovered.listen((_) => _announce()),
      ]);
    }
    await mesh.start(userId: userId, userName: userName);
    // Lets others see this user, and tells them its links: the best path is
    // calculated from these reports, which expire after 75 seconds.
    _presence ??= Timer.periodic(
      const Duration(seconds: 30),
      (_) => _announce(),
    );
    _announce();
    return true;
  }

  /// Sends to one person along the best path, and again until confirmed.
  Future<MeshMessage> sendTo(String userId, String text) async {
    final message = await mesh.sendText(
      text,
      targetId: userId,
      waitForTransport: false,
    );
    _track(message);
    return message;
  }

  /// Sends to everyone in the mesh.
  Future<MeshMessage> sendToAll(String text) =>
      mesh.sendText(text, waitForTransport: false);

  /// Tries a failed message again. Its id stays the same, so the recipient
  /// never sees it twice.
  Future<void> retry(MeshMessage message) async {
    if (await mesh.resend(message)) {
      _track(message);
    } else {
      _report(message.id, SendStatus.failed); // expired
    }
  }

  Future<void> dispose() async {
    _presence?.cancel();
    _unconfirmed.clear(); // stops a retry that is under way
    for (final timer in _timers.values) {
      timer.cancel();
    }
    for (final subscription in _subscriptions) {
      await subscription.cancel();
    }
    await mesh.dispose();
    await _incoming.close();
    await _status.close();
  }

  void _receive(MeshMessage message) {
    if (message.senderId == mesh.userId) return; // our own, echoed back
    if (message.type == MessageType.text) {
      _incoming.add(message);
      _confirm(message);
    } else if (message.type == MessageType.command) {
      final id = _confirmedId(message.payload);
      // Only the recipient can confirm a message.
      if (id == null || _unconfirmed[id]?.targetId != message.senderId) return;
      _unconfirmed.remove(id);
      _timers.remove(id)?.cancel();
      mesh.confirmDelivered([id]);
      _report(id, SendStatus.delivered);
    }
  }

  void _confirm(MeshMessage message) {
    if (message.type != MessageType.text || message.isBroadcast) return;
    unawaited(
      _ignoreIfStopped(
        () => mesh.sendCommand(
          jsonEncode({'delivered': message.id}),
          targetId: message.senderId,
          waitForTransport: false,
        ),
      ),
    );
  }

  static String? _confirmedId(String payload) {
    try {
      final body = jsonDecode(payload);
      final id = body is Map ? body['delivered'] : null;
      return id is String ? id : null;
    } on FormatException {
      return null;
    }
  }

  void _track(MeshMessage message) {
    _unconfirmed[message.id] = message;
    _report(message.id, SendStatus.sending);
    _scheduleRetry(message, 0);
  }

  void _scheduleRetry(MeshMessage message, int tries) {
    _timers.remove(message.id)?.cancel();
    if (tries >= retryAfter.length) {
      // Still tracked: a late confirmation turns it into delivered.
      _report(message.id, SendStatus.failed);
      return;
    }
    _timers[message.id] = Timer(retryAfter[tries], () async {
      final sent = await mesh.resend(message);
      if (!_unconfirmed.containsKey(message.id)) return; // confirmed meanwhile
      _scheduleRetry(message, sent ? tries + 1 : retryAfter.length);
    });
  }

  void _announce() =>
      unawaited(_ignoreIfStopped(() => mesh.announcePresence(relay: true)));

  /// Background sends may hit a mesh that was just stopped.
  Future<void> _ignoreIfStopped(Future<void> Function() send) async {
    if (!mesh.isRunning) return;
    try {
      await send();
    } catch (_) {
      // The next announcement or retry makes up for it.
    }
  }

  void _report(String id, SendStatus status) {
    if (!_status.isClosed) _status.add((id, status));
  }
}
