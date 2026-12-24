import 'dart:async';
import 'dart:math';

import '../config.dart';
import '../logger.dart';
import '../models/enums.dart';
import '../models/mesh_link.dart';
import '../models/mesh_message.dart';
import '../models/mesh_node.dart';
import '../protocol/peer_token.dart';
import '../storage/mesh_store.dart';
import '../transport/transport.dart';
import '../transport/transport_selector.dart';
import 'seen_ids.dart';
import 'shortest_path.dart';

/// A message this node keeps offering to peers until it expires, with the
/// transport keys that already accepted it.
class _Pending {
  _Pending(this.message);

  final MeshMessage message;
  final delivered = <String>{};

  /// When it was handed to the next device of its best path. For a while it
  /// is then left to that path before every other peer is offered it too.
  DateTime? routedAt;

  /// Whether a peer whose identity is known accepted it. Keys starting with
  /// `?` are peers a transport could not identify (see
  /// [MeshTransport.broadcast]); they may belong to another network.
  bool get reached => delivered.any((k) => !k.startsWith('?'));
}

/// Routing engine: ties transports, storage and controlled flooding
/// together. Internal — apps use it through `MeshNetwork`.
///
/// - Every message is processed once (synchronous duplicate check by id,
///   remembered until a copy could no longer be accepted anyway).
/// - Broadcasts and directed messages still seeking their recipient can be
///   offered to peers that appear later, until they expire
///   (store-and-forward by gossip). Live messages are restored from the
///   store on start, so a restart does not lose them.
/// - Nodes are keyed by user id. A BLE sighting only carries a token; the
///   owner of a token is learnt from the messages that user relays.
class MeshRouter {
  MeshRouter({
    required MeshConfig config,
    required List<MeshTransport> transports,
    required MeshStore store,
    required PeerTokens tokens,
    TransportSelector selector = const TransportSelector(),
    DateTime Function()? clock,
  })  : _config = config,
        _transports = transports,
        _store = store,
        _tokens = tokens,
        _selector = selector,
        _now = clock ?? DateTime.now,
        _strategy = config.strategy;

  final MeshConfig _config;
  final List<MeshTransport> _transports;
  final MeshStore _store;
  final PeerTokens _tokens;
  final TransportSelector _selector;
  final DateTime Function() _now;

  /// Messages kept for gossip; beyond this the least useful go.
  static const _maxQueued = 500;

  /// Messages offered per retry round, so a newcomer is not flooded with
  /// hundreds of old beacons before it gets the SOS.
  static const _offerBudget = 20;

  /// Live messages re-queued from the store on start.
  static const _restoreLimit = 200;

  /// Neighbours not heard from for this long are out of range.
  static const _meshPeerTimeout = Duration(seconds: 90);
  static const _neighbourTimeout = Duration(minutes: 3);

  /// Gap between queue flushes triggered by peer sightings.
  static const _flushGap = Duration(seconds: 2);

  /// Persisted node state is refreshed at most this often per node, unless
  /// something meaningful (name, status, position) changed.
  static const _persistGap = Duration(minutes: 1);

  static final _random = Random.secure();

  String? _userId;
  String _userName = '';
  TransportStrategy _strategy;
  TransportStrategy? _preEmergencyStrategy;
  double? _batteryLevel;
  bool _running = false;
  bool _disposed = false;

  final _seen = SeenIds(8192);
  final _queue = <_Pending>[];

  /// Messages being offered right now (not all of them are queued yet).
  final _offering = <_Pending>{};
  final _nodes = <String, MeshNode>{};
  final _persistedAt = <String, DateTime>{};
  final _nameChangedAt = <String, DateTime>{};
  final _tokenOwners = <String, String>{};
  final _neighbours = <String, DateTime>{};
  final _routes = <String, ({int relays, DateTime seen})>{};

  /// What each device last said about its own links.
  final _linkReports =
      <String, ({Map<TransportType, List<String>> links, DateTime at})>{};

  /// How long a message sent along its best path is left to it, before it is
  /// offered to everyone. A relay waits longer: the sender notices first.
  static const _senderHold = Duration(seconds: 10);
  static const _relayHold = Duration(seconds: 45);

  /// The highest attempt seen of messages that were sent more than once.
  final _attempts = <String, int>{};

  final _resentStream = StreamController<MeshMessage>.broadcast();

  /// Repeats of messages addressed to this node that it already reported.
  Stream<MeshMessage> get resent => _resentStream.stream;

  /// Two heartbeats and some slack: a device that stopped reporting left.
  static const _linkReportAge = Duration(seconds: 75);
  final _signals = <String, ({int rssi, DateTime seen})>{};

  /// Newest SOS or cancel per sender, by the sender's clock: a late copy of
  /// an old SOS must not overwrite its newer cancellation.
  final _sosClock = <String, int>{};

  final _messageStream = StreamController<MeshMessage>.broadcast();
  final _nodeStream = StreamController<MeshNode>.broadcast();
  final _neighborStream = StreamController<void>.broadcast();
  final _subscriptions = <StreamSubscription<Object?>>[];
  Timer? _retryTimer;
  Timer? _cleanupTimer;
  Timer? _flushTimer;
  DateTime? _lastFlush;
  bool _flushing = false;
  bool _flushAgain = false;

  /// Messages this node received (addressed to it or to everyone) and the
  /// ones it sent itself.
  Stream<MeshMessage> get messages => _messageStream.stream;

  /// Node discovery and update events.
  Stream<MeshNode> get nodes => _nodeStream.stream;

  Stream<void> get neighborDiscovered => _neighborStream.stream;

  /// Unmodifiable snapshot of all known nodes, keyed by user id.
  Map<String, MeshNode> get knownNodes => Map.unmodifiable(_nodes);

  /// Known nodes heard from within the last five minutes.
  int get onlineNodeCount => _nodes.values.where((n) => n.isOnline()).length;

  /// Named peers heard recently, including peers heard through a relay.
  int get meshPeerCount {
    final cutoff = _now().subtract(_meshPeerTimeout);
    return _nodes.values.where((node) => node.lastSeen.isAfter(cutoff)).length;
  }

  List<({MeshNode node, int? relayCount, int? rssi})> get meshPeers {
    final cutoff = _now().subtract(_meshPeerTimeout);
    return [
      for (final node in _nodes.values)
        if (node.lastSeen.isAfter(cutoff)) _meshPeer(node, cutoff),
    ];
  }

  ({MeshNode node, int? relayCount, int? rssi}) _meshPeer(
    MeshNode node,
    DateTime cutoff,
  ) {
    final route = _routes[node.id];
    final signal = _signals[node.id];
    final rssi =
        signal != null && signal.seen.isAfter(cutoff) ? signal.rssi : null;
    final direct =
        rssi != null || (_neighbours[node.id]?.isAfter(cutoff) ?? false);
    return (
      node: node,
      relayCount: direct
          ? 0
          : route != null && route.seen.isAfter(cutoff)
              ? route.relays
              : null,
      rssi: rssi,
    );
  }

  /// The user behind a transport's peer [key] (a user id or BLE token).
  String? userIdOf(String key) {
    if (_nodes.containsKey(key) || key == _userId) return key;
    final owner = _tokenOwners[key];
    if (owner != null) return owner;
    for (final id in _nodes.keys) {
      if (_tokens.of(id) == key) return id;
    }
    return null;
  }

  /// This device's links right now, by transport. Peers that have not said
  /// who they are yet are left out.
  Future<Map<TransportType, List<String>>> ownLinks() async => {
        for (final t in _transports)
          if (t is LinkReporting && t.isActive)
            t.type: (await (t as LinkReporting).linkedPeers())
                .map(userIdOf)
                .nonNulls
                .toSet()
                .where((id) => id != _userId)
                .take(MeshMessage.maxLinksPerTransport)
                .toList(),
      };

  /// Every link in the mesh: this device's own, and what the others last
  /// reported. Either end's word is enough.
  Future<List<MeshLink>> topology() async {
    final me = _userId;
    if (me == null || !_running) return const [];
    final own = await ownLinks();
    final oldest = _now().subtract(_linkReportAge);
    _linkReports.removeWhere((_, r) => r.at.isBefore(oldest));
    final merged = <(String, String), Set<TransportType>>{};
    void add(String from, Map<TransportType, List<String>> links) {
      for (final MapEntry(key: transport, value: ids) in links.entries) {
        for (final to in ids) {
          if (to == from) continue;
          final pair = from.compareTo(to) < 0 ? (from, to) : (to, from);
          (merged[pair] ??= {}).add(transport);
        }
      }
    }

    add(me, own);
    _linkReports.forEach((id, report) => add(id, report.links));
    return [
      for (final e in merged.entries) MeshLink(e.key.$1, e.key.$2, e.value),
    ];
  }

  /// Peers in direct radio range right now, identified or not.
  int get neighbourCount {
    final cutoff = _now().subtract(_neighbourTimeout);
    return _neighbours.values.where((t) => t.isAfter(cutoff)).length;
  }

  /// Messages no identified peer has accepted yet.
  int get pendingCount => _queue.where((p) => !p.reached).length;

  /// Whether [messageId] still waits for its recipient to take it (it was
  /// sent, but no peer on the way to the recipient accepted it yet).
  bool isWaiting(String messageId) =>
      _queue.any((p) => p.message.id == messageId);

  TransportStrategy get strategy => _strategy;

  // ---------------------------------------------------------------------------
  // Lifecycle
  // ---------------------------------------------------------------------------

  Future<void> start(String userId, String userName) async {
    if (_disposed) throw StateError('MeshRouter was disposed');
    if (_running) return;
    _userId = userId;
    _userName = userName;
    _running = true;
    for (final t in _transports) {
      _subscriptions
        ..add(t.messages.listen(_onReceived))
        ..add(t.sightings.listen(_onSighting));
    }
    final now = _now();
    try {
      for (final n in await _store.getAllNodes()) {
        if (n.id != userId) _nodes.putIfAbsent(n.id, () => n);
      }
      // Store-and-forward survives a restart: live messages are offered
      // again; receivers drop the copies they already have.
      for (final m in await _store.getLiveMessages(now, limit: _restoreLimit)) {
        _seen.add(m.id, m.createdAt.add(_config.maxAge), now: now);
        if (m.type == MessageType.presence) continue;
        final mine = m.senderId == userId || m.hasVisited(userId);
        final limit = min(m.maxHops, _config.maxHops);
        if (mine) {
          _queue.add(_Pending(m));
        } else if (m.targetId != userId && m.hopCount < limit) {
          _queue.add(_Pending(m.forwarded(userId)));
        }
      }
    } catch (e) {
      MeshLogger.error('Router', 'Could not restore state (${e.runtimeType})');
    }
    _armRetryTimer();
    _cleanupTimer =
        Timer.periodic(const Duration(minutes: 30), (_) => _cleanup());
    _updateUrgency();
    MeshLogger.mesh('Router started (${_transports.length} transports, '
        '${_queue.length} live messages)');
  }

  Future<void> stop() async {
    if (!_running) return;
    _running = false;
    for (final s in _subscriptions) {
      await s.cancel();
    }
    _subscriptions.clear();
    _retryTimer?.cancel();
    _cleanupTimer?.cancel();
    _flushTimer?.cancel();
    _flushTimer = null;
    _queue.clear();
    _neighbours.clear();
    _signals.clear();
    _routes.clear();
    _linkReports.clear();
    MeshLogger.mesh('Router stopped');
  }

  Future<void> dispose() async {
    if (_disposed) return;
    await stop();
    _disposed = true;
    await _messageStream.close();
    await _nodeStream.close();
    await _resentStream.close();
    await _neighborStream.close();
  }

  // ---------------------------------------------------------------------------
  // Strategy
  // ---------------------------------------------------------------------------

  void setUserName(String name) => _userName = name;

  void setStrategy(TransportStrategy strategy) {
    _strategy = strategy;
    if (_running) _armRetryTimer();
    MeshLogger.mesh('Strategy: ${strategy.name}');
  }

  void setBatteryLevel(double level) {
    _batteryLevel = level.clamp(0.0, 1.0);
    if (_running) _armRetryTimer();
  }

  void _armRetryTimer() {
    _retryTimer?.cancel();
    _retryTimer = Timer.periodic(
      _selector.retryInterval(_strategy, _batteryLevel),
      (_) => _retryPending(),
    );
  }

  // ---------------------------------------------------------------------------
  // Outgoing
  // ---------------------------------------------------------------------------

  /// Creates a message from this node and floods it.
  Future<MeshMessage> send({
    required MessageType type,
    required MessagePriority priority,
    required String payload,
    required Duration ttl,
    String? targetId,
    double? latitude,
    double? longitude,
    int? maxHops,
    bool waitForTransport = true,
    Map<TransportType, List<String>>? links,
  }) async {
    final userId = _userId;
    if (!_running || userId == null) {
      throw StateError('MeshNetwork is not running. Call start() first.');
    }
    if (_utf8Length(payload) > _config.maxPayloadBytes) {
      throw ArgumentError.value(payload.length, 'payload',
          'Larger than MeshConfig.maxPayloadBytes (${_config.maxPayloadBytes} B)');
    }
    final now = _now();
    final message = MeshMessage(
      id: _newId(),
      senderId: userId,
      senderName: _userName,
      targetId: targetId,
      type: type,
      priority: priority,
      payload: payload,
      latitude: latitude,
      longitude: longitude,
      maxHops: min(maxHops ?? _config.maxHops, _config.maxHops),
      createdAt: now,
      expiresAt: now.add(ttl),
      visitedNodes: [userId],
      links: links,
    );
    _seen.add(message.id, now.add(_config.maxAge), now: now);
    if (message.type != MessageType.sharedPosition) await _persist(message);
    _emit(message);
    if (waitForTransport) {
      await _deliver(message);
    } else if (_running) {
      _enqueue(_Pending(message));
      _updateUrgency();
      _flushSoon(_now());
    }
    return message;
  }

  /// Switches to the emergency strategy and floods an SOS.
  Future<MeshMessage> sendSos(double latitude, double longitude) {
    if (_strategy != TransportStrategy.emergency) {
      _preEmergencyStrategy = _strategy;
      setStrategy(TransportStrategy.emergency);
    }
    return send(
      type: MessageType.sos,
      priority: MessagePriority.critical,
      payload: 'SOS',
      ttl: _config.sosTtl,
      latitude: latitude,
      longitude: longitude,
    );
  }

  /// Floods the cancellation of this node's SOS and restores the strategy
  /// that was active before it.
  Future<MeshMessage> cancelSos({double? latitude, double? longitude}) async {
    final message = await send(
      type: MessageType.sosCancel,
      priority: MessagePriority.critical,
      payload: '',
      ttl: _config.sosTtl,
      latitude: latitude,
      longitude: longitude,
    );
    if (_strategy == TransportStrategy.emergency) {
      setStrategy(_preEmergencyStrategy ?? _config.strategy);
      _preEmergencyStrategy = null;
    }
    return message;
  }

  /// Floods a location beacon (three hops: it is only of local interest).
  Future<MeshMessage> broadcastLocation(
      double latitude, double longitude) async {
    for (final t in _transports) {
      if (t.isActive) await t.updateLocation(latitude, longitude);
    }
    return send(
      type: MessageType.beacon,
      priority: MessagePriority.low,
      payload: '',
      ttl: const Duration(minutes: 10),
      latitude: latitude,
      longitude: longitude,
      maxHops: 3,
    );
  }

  // ---------------------------------------------------------------------------
  // Incoming
  // ---------------------------------------------------------------------------

  Future<void> _onReceived(MeshMessage message) async {
    final userId = _userId;
    if (!_running || userId == null) return;
    final now = _now();
    // Remembered until no copy could be accepted anyway, so a captured
    // frame cannot be replayed into a node that merely forgot it.
    if (!_seen.add(message.id, message.createdAt.add(_config.maxAge),
        now: now)) {
      if (message.attempt > (_attempts[message.id] ?? 0)) {
        await _onResent(message, now);
      } else {
        _markHeldBy(message);
      }
      return;
    }
    if (message.attempt > 0) _rememberAttempt(message);
    if (message.isExpiredAt(now)) return;
    if (message.senderId == userId || message.hasVisited(userId)) return;

    if (message.type != MessageType.sharedPosition &&
        !await _persist(message)) {
      return;
    }
    if (!_running) return;

    _learnRoute(message);
    _updateSender(message, now);
    _learnLinks(message, now);
    if (message.isBroadcast || message.targetId == userId) _emit(message);

    // Delivered whatever the hop count; relayed only within this node's limit.
    final limit = min(message.maxHops, _config.maxHops);
    if ((message.type != MessageType.presence || message.isRelayedPresence) &&
        message.targetId != userId &&
        message.hopCount < limit) {
      await _deliver(message.forwarded(userId));
    }
    MeshLogger.mesh('Received ${message.type.name} (hop ${message.hopCount})');
  }

  /// The sender tries again: its first copy may have died with a link, so
  /// this node passes the message on once more, to everyone.
  Future<void> _onResent(MeshMessage message, DateTime now) async {
    final userId = _userId;
    if (userId == null ||
        message.isExpiredAt(now) ||
        message.senderId == userId ||
        message.hasVisited(userId)) {
      return;
    }
    _rememberAttempt(message);
    _learnRoute(message);
    final forMe = message.targetId == userId;
    if ((forMe || message.isBroadcast) && !_resentStream.isClosed) {
      _resentStream.add(message);
    }
    if (!forMe && message.hopCount < min(message.maxHops, _config.maxHops)) {
      await _deliver(message.forwarded(userId));
    }
  }

  void _rememberAttempt(MeshMessage message) {
    _attempts.remove(message.id);
    while (_attempts.length >= 2048) {
      _attempts.remove(_attempts.keys.first);
    }
    _attempts[message.id] = message.attempt;
  }

  /// Sends an unconfirmed [message] of this node again, over every path.
  /// Returns `false` when it is not one, or has expired.
  Future<bool> resend(MeshMessage message) async {
    final now = _now();
    if (!_running ||
        message.senderId != _userId ||
        message.isExpiredAt(now)) {
      return false;
    }
    // Seconds since creation: keeps growing across restarts of the app.
    final attempt = max((_attempts[message.id] ?? 0) + 1,
        now.difference(message.createdAt).inSeconds);
    final again = message.resent(attempt);
    _rememberAttempt(again);
    MeshLogger.mesh('Sending a message again over every path');
    await _deliver(again);
    return true;
  }

  /// Stops offering messages whose recipient confirmed them.
  void confirmDelivered(Iterable<String> ids) {
    final confirmed = ids.toSet();
    _queue.removeWhere((p) => confirmed.contains(p.message.id));
    _updateUrgency();
  }

  /// Another copy came back: everyone it travelled through has the message
  /// and need not be offered it. In a crowd this saves most of the airtime.
  void _markHeldBy(MeshMessage copy) {
    for (final pending in {..._offering, ..._queue}) {
      if (pending.message.id != copy.id ||
          copy.attempt < pending.message.attempt) {
        continue;
      }
      for (final id in copy.visitedNodes) {
        if (id != _userId) pending.delivered.addAll([id, _tokens.of(id)]);
      }
    }
  }

  /// The previous hop is a neighbour: remember which user owns its token.
  void _learnRoute(MeshMessage message) {
    final hop = message.lastHop;
    if (hop == null) return;
    if (_tokenOwners.length >= 4096) _tokenOwners.clear();
    final token = _tokens.of(hop);
    _tokenOwners[token] = hop;
    // A neighbour counted by token so far is the same phone: count it once.
    final seen = _neighbours.remove(token);
    if (seen != null) _neighbours[hop] = seen;
    final signal = _signals.remove(token);
    final existing = _signals[hop];
    if (signal != null &&
        (existing == null || signal.seen.isAfter(existing.seen))) {
      _signals[hop] = signal;
    }
  }

  void _learnLinks(MeshMessage message, DateTime now) {
    final links = message.links;
    if (links == null || message.type != MessageType.presence) return;
    // Dated by its creation, like presence itself; a clock that runs ahead
    // must not keep links alive.
    final at = message.createdAt.isAfter(now) || message.hopCount == 0
        ? now
        : message.createdAt;
    final previous = _linkReports[message.senderId];
    if (previous != null && previous.at.isAfter(at)) return;
    if (_linkReports.length >= 1024) _linkReports.clear();
    _linkReports[message.senderId] = (links: links, at: at);
  }

  void _updateSender(MeshMessage message, DateTime now) {
    final previous = _nodes[message.senderId];
    final status = _statusAfter(message, previous);
    final lastNameChange = _nameChangedAt[message.senderId];
    final newerName =
        lastNameChange == null || !message.createdAt.isBefore(lastNameChange);
    if (newerName) _nameChangedAt[message.senderId] = message.createdAt;
    // A relayed copy says nothing about the sender's presence now: date it
    // by its creation (the sender's clock) rather than by its arrival.
    final heard = message.hopCount == 0 || message.createdAt.isAfter(now)
        ? now
        : message.createdAt;
    final route = _routes[message.senderId];
    if (route == null || !heard.isBefore(route.seen)) {
      _routes[message.senderId] = (relays: message.hopCount, seen: heard);
    }
    final node = MeshNode(
      id: message.senderId,
      name:
          newerName ? message.senderName : previous?.name ?? message.senderName,
      role: previous?.role ?? NodeRole.volunteer,
      status: status,
      latitude: message.type == MessageType.sharedPosition
          ? previous?.latitude
          : message.latitude ?? previous?.latitude,
      longitude: message.type == MessageType.sharedPosition
          ? previous?.longitude
          : message.longitude ?? previous?.longitude,
      batteryLevel: previous?.batteryLevel,
      connectionType: previous?.connectionType,
      lastSeen: previous != null && previous.lastSeen.isAfter(heard)
          ? previous.lastSeen
          : heard,
      signalStrength: previous?.signalStrength ?? 0,
    );
    _putNode(node, previous: previous);
  }

  NodeStatus _statusAfter(MeshMessage message, MeshNode? previous) {
    final sticky =
        previous?.status == NodeStatus.sos ? NodeStatus.sos : NodeStatus.active;
    if (message.type != MessageType.sos &&
        message.type != MessageType.sosCancel) {
      return sticky;
    }
    final at = message.createdAt.millisecondsSinceEpoch;
    final newest = _sosClock[message.senderId];
    if (newest != null && at < newest) return sticky; // older than what we know
    if (_sosClock.length >= 4096) _sosClock.clear();
    _sosClock[message.senderId] = at;
    return message.type == MessageType.sos ? NodeStatus.sos : NodeStatus.active;
  }

  void _onSighting(PeerSighting sighting) {
    if (!_running) return;
    final now = _now();
    final owner = sighting.userId ?? _tokenOwners[sighting.token];
    // One entry per phone: a token whose owner is known counts under the
    // owner, so a peer seen on two transports is not counted twice.
    final key = owner ?? sighting.token;
    if (key != null) {
      if (_neighbours.length >= 1024) {
        _neighbours.clear();
        _signals.clear();
      }
      final previous = _neighbours[key] ?? _neighbours[sighting.token];
      if (owner != null && sighting.token != null) {
        _neighbours.remove(sighting.token);
      }
      _neighbours[key] = now;
      final rssi = sighting.rssi;
      if (sighting.transport == TransportType.ble &&
          rssi != null &&
          rssi < 0 &&
          rssi >= -127) {
        _signals[key] = (rssi: rssi, seen: now);
      }
      if (key != _userId &&
          (previous == null ||
              now.difference(previous) >= const Duration(seconds: 10))) {
        _neighborStream.add(null);
      }
    }
    if (owner != null && owner != _userId) {
      final previous = _nodes[owner];
      final name = sighting.name ?? previous?.name;
      if (name != null) {
        _putNode(
          MeshNode(
            id: owner,
            name: name,
            role: previous?.role ?? NodeRole.volunteer,
            status: previous?.status ?? NodeStatus.active,
            latitude: previous?.latitude,
            longitude: previous?.longitude,
            batteryLevel: previous?.batteryLevel,
            connectionType: sighting.transport,
            lastSeen: now,
            signalStrength: sighting.rssi ?? previous?.signalStrength ?? 0,
          ),
          previous: previous,
        );
      }
    }
    _flushSoon(now);
  }

  void _putNode(MeshNode node, {MeshNode? previous}) {
    _nodes[node.id] = node;
    _emitNode(node);
    final changed = previous == null ||
        previous.name != node.name ||
        previous.status != node.status ||
        previous.latitude != node.latitude ||
        previous.longitude != node.longitude;
    final last = _persistedAt[node.id];
    if (!changed &&
        last != null &&
        node.lastSeen.difference(last) < _persistGap) {
      return;
    }
    _persistedAt[node.id] = node.lastSeen;
    _store.upsertNode(node).catchError((Object e) {
      MeshLogger.error('Router', 'Could not store node (${e.runtimeType})');
    });
  }

  // ---------------------------------------------------------------------------
  // Delivery
  // ---------------------------------------------------------------------------

  /// Offers a message now and queues it for later opportunities.
  Future<void> _deliver(MeshMessage message) async {
    final pending = _Pending(message);
    await _offer(pending);
    if (_running && !_recipientAccepted(pending)) _enqueue(pending);
    _updateUrgency();
  }

  bool _recipientAccepted(_Pending pending) {
    final target = pending.message.targetId;
    return target != null &&
        (pending.delivered.contains(target) ||
            pending.delivered.contains(_tokens.of(target)));
  }

  Future<void> _offer(_Pending pending) async {
    _offering.add(pending);
    try {
      await _offerToTransports(pending);
    } finally {
      _offering.remove(pending);
    }
  }

  bool _isHeld(_Pending pending) {
    final at = pending.routedAt;
    if (at == null) return false;
    final hold =
        pending.message.senderId == _userId ? _senderHold : _relayHold;
    return _now().difference(at) < hold;
  }

  /// Hands a direct message to the next device of its best path only.
  /// Returns `false` when that is not possible: then everyone gets it.
  Future<bool> _offerAlongPath(_Pending pending) async {
    final message = pending.message;
    final me = _userId, target = message.targetId;
    // Urgent and repeated messages take every road at once.
    if (me == null ||
        target == null ||
        pending.routedAt != null ||
        message.attempt > 0 ||
        message.priority == MessagePriority.critical) {
      return false;
    }
    final links = await topology();
    final path = shortestPath(links,
        from: me,
        to: target,
        avoid: {...message.visitedNodes}..remove(me));
    if (path == null || path.length < 2) return false;
    final hop = path[1];
    final keys = {hop, _tokens.of(hop)};
    if (pending.delivered.any(keys.contains)) return false;
    final over = links
        .firstWhere((l) => l.touches(me) && l.touches(hop))
        .transports
        .toList()
      // Wi-Fi before Bluetooth.
      ..sort((a, b) => linkCost({a}).compareTo(linkCost({b})));
    for (final type in over) {
      for (final t in _transports) {
        if (t.type != type || !t.isActive || t is! LinkReporting) continue;
        try {
          final accepted = await (t as LinkReporting).broadcast(message,
              delivered: pending.delivered, only: keys);
          if (accepted.isEmpty) continue;
          pending.delivered.addAll(accepted);
          pending.routedAt = _now();
          MeshLogger.mesh('Sent a direct message along the best path '
              '(${path.length - 1} ${path.length == 2 ? 'hop' : 'hops'}, '
              '${type == TransportType.ble ? 'Bluetooth' : 'Wi-Fi'})');
          return true;
        } catch (e) {
          MeshLogger.error(
              'Router', 'Best path failed on ${type.name} (${e.runtimeType})');
        }
      }
    }
    return false;
  }

  Future<void> _offerToTransports(_Pending pending) async {
    if (_isHeld(pending)) return;
    // Broadcasts go out at once: only direct messages have a best path.
    if (!pending.message.isBroadcast && await _offerAlongPath(pending)) return;
    final running = {
      for (final t in _transports)
        if (t.isActive) t.type,
    };
    for (final type in _selector.select(
      message: pending.message,
      strategy: _strategy,
      batteryLevel: _batteryLevel,
      running: running,
    )) {
      if (_recipientAccepted(pending)) break;
      final transport = _transports.firstWhere((t) => t.type == type);
      // One transport failing must not stop the others: an SOS gets every
      // road it can.
      try {
        pending.delivered.addAll(await transport.broadcast(pending.message,
            delivered: pending.delivered));
      } catch (e) {
        MeshLogger.error(
            'Router', 'Broadcast failed on ${type.name} (${e.runtimeType})');
      }
    }
  }

  void _enqueue(_Pending pending) {
    if (pending.message.isRelayedPresence) {
      final message = pending.message;
      final previous = _queue
          .where((entry) =>
              entry.message.isRelayedPresence &&
              entry.message.senderId == message.senderId)
          .firstOrNull;
      if (previous != null && previous.message.id != message.id) {
        if (message.createdAt.isBefore(previous.message.createdAt)) return;
        _queue.remove(previous);
      }
    }
    final existing =
        _queue.where((p) => p.message.id == pending.message.id).firstOrNull;
    if (existing != null &&
        existing.message.attempt < pending.message.attempt) {
      _queue.remove(existing);
    } else if (existing != null) {
      existing.delivered.addAll(pending.delivered);
      return;
    }
    _queue.add(pending);
    if (_queue.length <= _maxQueued) return;
    // Over capacity: drop what helps least — already reached, low priority,
    // expiring soonest.
    var worst = 0;
    for (var i = 1; i < _queue.length; i++) {
      if (_dropRank(_queue[i]) < _dropRank(_queue[worst])) worst = i;
    }
    MeshLogger.error('Mesh', 'Too many waiting messages: dropping ${_queue[worst].message.type.name}');
    _queue.removeAt(worst);
  }

  /// Lower ranks are dropped first.
  static int _dropRank(_Pending p) =>
      (p.reached ? 0 : 1 << 40) +
      (p.message.priority.index << 32) +
      (p.message.expiresAt.millisecondsSinceEpoch >> 10);

  /// Every sighting is a delivery opportunity, but a burst of sightings
  /// must not turn into a broadcast storm: sightings within [_flushGap] of
  /// the last flush are coalesced into one flush when the gap ends — never
  /// dropped, or a peer that appears once right after another would wait
  /// for its next sighting.
  void _flushSoon(DateTime now) {
    if (_queue.isEmpty || _flushTimer != null) return;
    final last = _lastFlush;
    final wait =
        last == null ? Duration.zero : _flushGap - now.difference(last);
    if (wait <= Duration.zero) {
      _flushNow(now);
    } else {
      _flushTimer = Timer(wait, () {
        _flushTimer = null;
        if (_running) _flushNow(_now());
      });
    }
  }

  void _flushNow(DateTime now) {
    _lastFlush = now;
    unawaited(_retryPending());
  }

  Future<void> _retryPending() async {
    if (_queue.isEmpty || !_running) return;
    if (_flushing) {
      // A peer that appeared mid-flush has missed the messages offered
      // before it: go round once more when this flush ends.
      _flushAgain = true;
      return;
    }
    _flushing = true;
    try {
      do {
        _flushAgain = false;
        final now = _now();
        _queue.removeWhere((p) => p.message.isExpiredAt(now));
        final batch = _queue.where((p) => !_isHeld(p)).toList()
          ..sort(_offerOrder);
        for (final p in batch.take(_offerBudget)) {
          if (!_running) break;
          await _offer(p);
          if (_recipientAccepted(p)) _queue.remove(p);
        }
      } while (_flushAgain && _running);
    } finally {
      _flushing = false;
      _flushAgain = false;
      _updateUrgency();
    }
  }

  /// Unreached first, then by priority, then newest first.
  static int _offerOrder(_Pending a, _Pending b) {
    if (a.reached != b.reached) return a.reached ? 1 : -1;
    final p = b.message.priority.index.compareTo(a.message.priority.index);
    return p != 0 ? p : b.message.createdAt.compareTo(a.message.createdAt);
  }

  /// Transports hunt for peers harder exactly while something waits for
  /// its first identified peer.
  void _updateUrgency() {
    final urgent = _running && _queue.any((p) => !p.reached);
    for (final t in _transports) {
      t.setUrgentDiscovery(urgent);
    }
  }

  // ---------------------------------------------------------------------------
  // Helpers
  // ---------------------------------------------------------------------------

  /// Stores [message]; returns `false` if it was already stored.
  Future<bool> _persist(MeshMessage message) async {
    try {
      return await _store.insertMessage(message);
    } catch (e) {
      // History is a convenience; delivery must not depend on the disk.
      // (The error object is not logged: sqflite's includes the row.)
      MeshLogger.error('Router', 'Could not store message (${e.runtimeType})');
      return true;
    }
  }

  void _emit(MeshMessage message) {
    if (!_messageStream.isClosed) _messageStream.add(message);
  }

  void _emitNode(MeshNode node) {
    if (!_nodeStream.isClosed) _nodeStream.add(node);
  }

  Future<void> _cleanup() async {
    final now = _now();
    _neighbours.removeWhere((_, t) => now.difference(t) > _neighbourTimeout);
    _signals.removeWhere(
        (_, reading) => now.difference(reading.seen) >= _meshPeerTimeout);
    _routes.removeWhere(
        (_, route) => now.difference(route.seen) >= _meshPeerTimeout);
    final cutoff = now.subtract(_config.staleNodeThreshold);
    _nodes.removeWhere((_, n) => n.lastSeen.isBefore(cutoff));
    _persistedAt.removeWhere((id, _) => !_nodes.containsKey(id));
    _nameChangedAt.removeWhere((id, _) => !_nodes.containsKey(id));
    try {
      await _store.deleteMessagesCreatedBefore(now.subtract(_config.maxAge));
      await _store.deleteNodesSeenBefore(cutoff);
    } catch (e) {
      MeshLogger.error('Router', 'Cleanup failed (${e.runtimeType})');
    }
  }

  static int _utf8Length(String s) {
    var n = 0;
    for (final r in s.runes) {
      n += r < 0x80
          ? 1
          : r < 0x800
              ? 2
              : r < 0x10000
                  ? 3
                  : 4;
    }
    return n;
  }

  /// 128 random bits, URL-safe: unique without coordination.
  static String _newId() {
    const alphabet =
        'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';
    return String.fromCharCodes(List.generate(
        22, (_) => alphabet.codeUnitAt(_random.nextInt(alphabet.length))));
  }
}
