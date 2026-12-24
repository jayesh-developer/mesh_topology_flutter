import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';

import 'config.dart';
import 'logger.dart';
import 'models/device_sighting.dart';
import 'models/enums.dart';
import 'models/mesh_link.dart';
import 'models/mesh_message.dart';
import 'models/mesh_node.dart';
import 'protocol/codec.dart';
import 'protocol/peer_token.dart';
import 'routing/mesh_router.dart';
import 'storage/mesh_storage.dart';
import 'storage/mesh_store.dart';
import 'transport/ble_transport.dart';
import 'transport/lan_transport.dart';
import 'transport/nearby_transport.dart';
import 'transport/transport.dart';

/// The entry point of the library: an offline mesh network between nearby
/// devices, with no internet or cellular infrastructure.
///
/// ```dart
/// final mesh = MeshNetwork(config: MeshConfig(networkKey: teamKey));
/// mesh.onMessage.listen((m) => print('${m.senderName}: ${m.payload}'));
/// await MeshNetwork.requestPermissions();
/// await mesh.start(userId: myStableId, userName: 'Ahmet');
/// await mesh.sendText('Bina girişindeyim');
/// await mesh.dispose();
/// ```
///
/// Only one instance may exist per isolate: the native radios are shared.
/// Dispose the old one before creating another.
class MeshNetwork {
  /// Creates a mesh network with the given [config]. Nothing touches the
  /// radio until [start].
  ///
  /// Throws [ArgumentError] for a network key that is not 32 bytes and
  /// [StateError] when another, undisposed instance exists.
  factory MeshNetwork({MeshConfig config = const MeshConfig()}) {
    if (_live != null) {
      throw StateError('Only one MeshNetwork may exist at a time; dispose the other first');
    }
    MeshLogger.enabled = config.enableLogging;
    final codec = MeshCodec(config);
    final tokens = PeerTokens(config.networkKey);
    final mesh = MeshNetwork._(
      config,
      [
        if (config.transports.contains(TransportType.ble)) BleTransport(config, codec, tokens),
        if (config.transports.contains(TransportType.nearby))
          NearbyTransport(config, codec),
        if (config.transports.contains(TransportType.lan)) LanTransport(config, codec, tokens),
      ],
      config.persistData ? SqliteMeshStore(config.databaseName) : MemoryMeshStore(),
      tokens,
      codec.isSealed,
    );
    _live = mesh;
    return mesh;
  }

  /// Builds a network on custom transports and storage (tests, simulators).
  /// Not subject to the one-instance rule. [clock] stands in for this
  /// device's clock (messages are dated with it), e.g. to simulate devices
  /// whose clocks disagree; the transports must decode with the same clock.
  @visibleForTesting
  factory MeshNetwork.custom({
    required MeshConfig config,
    required List<MeshTransport> transports,
    MeshStore? store,
    DateTime Function()? clock,
  }) =>
      MeshNetwork._(config, transports, store ?? MemoryMeshStore(),
          PeerTokens(config.networkKey), MeshCodec(config).isSealed, clock: clock);

  MeshNetwork._(this.config, this._transports, this._store, PeerTokens tokens, this.isSealed,
      {DateTime Function()? clock})
      : _router = MeshRouter(
            config: config, transports: _transports, store: _store, tokens: tokens, clock: clock);

  static MeshNetwork? _live;

  /// The configuration this network was created with.
  final MeshConfig config;

  /// Whether traffic is sealed with [MeshConfig.networkKey].
  final bool isSealed;

  final List<MeshTransport> _transports;
  final MeshStore _store;
  final MeshRouter _router;

  String? _userId;
  String _userName = '';
  bool _running = false;
  bool _disposed = false;
  Future<void> _lifecycle = Future.value();

  // ---------------------------------------------------------------------------
  // State
  // ---------------------------------------------------------------------------

  /// Whether the mesh network is running.
  bool get isRunning => _running;

  /// This node's user id while running.
  String? get userId => _userId;

  /// Known nodes heard from within the last five minutes.
  int get onlineNodeCount => _router.onlineNodeCount;

  /// Peers heard in the last 90 seconds, directly or through a relay.
  /// The local device is excluded.
  int get meshPeerCount => _router.meshPeerCount;

  /// The peers included in [meshPeerCount], with their observed route and
  /// direct Bluetooth signal when available. A relay count of zero is direct.
  List<({MeshNode node, int? relayCount, int? rssi})> get meshPeers =>
      _router.meshPeers;

  /// Peers in direct radio range right now, including ones that have not
  /// sent anything yet (and so have no name).
  int get neighborCount => _router.neighbourCount;

  /// Peers on the same Wi-Fi network or hotspot right now.
  int get lanPeerCount => _lan?.peerCount ?? 0;

  /// Messages no identified peer has accepted yet; they go out as soon as
  /// one comes into range.
  int get pendingCount => _router.pendingCount;

  /// Whether the message [messageId] sent from here is still waiting for a
  /// route to its recipient (`false` once a peer has taken it).
  bool isWaiting(String messageId) => _router.isWaiting(messageId);

  /// All known nodes, keyed by user id.
  Map<String, MeshNode> get knownNodes => _router.knownNodes;

  /// Every direct link in the mesh and what carries it. This device's own
  /// links are live; the others' are as of their last relayed
  /// [announcePresence], and disappear 75 seconds after it.
  Future<List<MeshLink>> topology() => _router.topology();

  /// The user behind [MeshLogEntry.peer], when known.
  String? userIdOf(String peer) => _router.userIdOf(peer);

  /// Transports that are currently up. Empty while running means nobody
  /// can be reached — typically Bluetooth is off or permission was denied.
  List<TransportType> get activeTransports =>
      [for (final t in _transports.where((t) => t.isActive)) t.type];

  /// Emits [activeTransports] each time it changes. Bluetooth coming back
  /// on is not the moment the mesh works again — advertising and discovery
  /// are re-established seconds later — so an indicator such as "listening"
  /// should follow this stream, not the adapter state. Cancelling completes
  /// at once.
  Stream<List<TransportType>> get onActiveTransportsChanged {
    final subs = <StreamSubscription<bool>>[];
    late List<TransportType> last;
    late final StreamController<List<TransportType>> out;
    void check(bool _) {
      final now = activeTransports;
      if (listEquals(now, last)) return;
      last = now;
      out.add(now);
    }

    out = StreamController<List<TransportType>>(
      onListen: () {
        last = activeTransports;
        for (final t in _transports) {
          subs.add(t.activity.listen(check));
        }
      },
      // A plain Future<void>: callers may chain it as such (e.g. a timeout).
      onCancel: () async {
        for (final s in subs) {
          await s.cancel();
        }
      },
    );
    return out.stream;
  }

  /// The active transport strategy.
  TransportStrategy get strategy => _router.strategy;

  /// Asks for the runtime permissions BLE needs and returns whether all were
  /// granted: on Android 12+ the nearby-device permissions (scan, advertise,
  /// connect), on Android 11 and below fine location (BLE scanning requires
  /// it there). With [nearby], also what Wi-Fi Aware needs (nearby Wi-Fi
  /// devices on Android 13+, fine location below). iOS prompts by itself on
  /// first use and reports `true`. Call before [start]; without them the
  /// transports do not come up.
  static Future<bool> requestPermissions({bool nearby = false}) =>
      BleTransport.requestPermissions(nearby: nearby);

  /// Whether the device's Bluetooth adapter is on. Check before [start] to
  /// warn the user: BLE fails silently when the adapter is off.
  static Future<bool> isBluetoothOn() async {
    try {
      if (!await FlutterBluePlus.isSupported) return false;
      final state = await FlutterBluePlus.adapterState
          .firstWhere((s) => s != BluetoothAdapterState.unknown)
          .timeout(const Duration(seconds: 3));
      return state == BluetoothAdapterState.on;
    } catch (_) {
      return false;
    }
  }

  /// Asks the OS to turn Bluetooth on (consent dialog on Android; no-op on
  /// iOS). The outcome arrives through [bluetoothState].
  static Future<void> requestBluetoothOn() async {
    try {
      if (!await FlutterBluePlus.isSupported) return;
      await FlutterBluePlus.turnOn();
    } catch (e) {
      MeshLogger.error('BLE', 'Bluetooth enable request failed (${e.runtimeType})');
    }
  }

  /// Bluetooth adapter on/off, emitted on every change. Where there is no
  /// Bluetooth stack at all (simulator, tests) it reports `false`.
  static Stream<bool> get bluetoothState =>
      radioState.map((s) => s == RadioState.on).distinct();

  /// The Bluetooth radio's state in more detail than [bluetoothState]:
  /// apps can tell "turn Bluetooth on" from "grant the Bluetooth
  /// permission in Settings" (iOS reports a denied permission here).
  ///
  /// Cancelling a subscription completes at once. (Built from stream
  /// operators on purpose: an `async*` generator waiting inside `await for`
  /// would not finish cancelling until the adapter state next changed —
  /// possibly never — and would hang an app that awaits the cancel.)
  static Stream<RadioState> get radioState => Stream.fromFuture(_isSupported())
      // Where there is no Bluetooth stack, flutter_blue_plus fails outside
      // the stream it returns; support is checked first so nothing escapes.
      .asyncExpand((supported) => supported
          ? FlutterBluePlus.adapterState.map(_radioOf).where((s) => s != null).cast<RadioState>()
          : Stream.value(RadioState.unavailable))
      .transform(StreamTransformer<RadioState, RadioState>.fromHandlers(
        handleError: (error, stackTrace, sink) => sink.add(RadioState.unavailable),
      ))
      .distinct();

  static Future<bool> _isSupported() async {
    try {
      return await FlutterBluePlus.isSupported;
    } catch (_) {
      return false;
    }
  }

  static RadioState? _radioOf(BluetoothAdapterState s) => switch (s) {
        BluetoothAdapterState.on => RadioState.on,
        BluetoothAdapterState.off ||
        BluetoothAdapterState.turningOff ||
        BluetoothAdapterState.turningOn =>
          RadioState.off,
        BluetoothAdapterState.unauthorized => RadioState.unauthorized,
        BluetoothAdapterState.unavailable => RadioState.unavailable,
        BluetoothAdapterState.unknown => null,
      };

  // ---------------------------------------------------------------------------
  // Streams
  // ---------------------------------------------------------------------------

  /// Messages received by this node — broadcasts and messages addressed to
  /// it — plus the messages it sends itself (compare [MeshMessage.senderId]
  /// with [userId] to tell them apart).
  Stream<MeshMessage> get onMessage => _router.messages;

  /// A message for this device that it already reported on [onMessage]
  /// and that its sender sent again: the confirmation did not reach the
  /// sender, so send it once more.
  Stream<MeshMessage> get onResent => _router.resent;

  /// Emits whenever a node is discovered or updated.
  Stream<MeshNode> get onNodeChanged => _router.nodes;

  /// Emits when a peer first comes into direct radio range or returns.
  Stream<void> get onNeighborDiscovered => _router.neighborDiscovered;

  /// Re-arms discovery after the host app returns to the foreground or the
  /// Wi-Fi network changed.
  void refreshDiscovery() {
    if (!_running) return;
    _ble?.refreshDiscovery();
    refreshLan();
  }

  /// Limits [TransportType.lan] to the networks of [addresses]: none when
  /// empty, every Wi-Fi network when `null` (the default).
  Future<void> limitLan(Set<String>? addresses) async =>
      _lan?.limitTo(addresses);

  /// This device's addresses on Wi-Fi networks and hotspots.
  static Future<Set<String>> localAddresses() => LanTransport.localAddresses();

  /// Whether two addresses belong to the same hotspot-sized network.
  static bool sameNetwork(String a, String b) => LanTransport.sameNetwork(a, b);

  /// Reopens the Wi-Fi sockets and looks for peers there.
  void refreshLan() {
    if (_running) unawaited(_lan?.refresh(rebind: true));
  }

  /// Updates the local display name without stopping the mesh or changing its id.
  /// Announce presence afterwards to publish the change to nearby devices.
  void updateUserName(String name) {
    _checkNotDisposed();
    if (!_running) throw StateError('MeshNetwork is not running.');
    if (name.trim().isEmpty || name.length > 128) {
      throw ArgumentError('Display name must be 1–128 characters.');
    }
    _userName = name;
    _router.setUserName(name);
  }

  /// Raw BLE advertisements (mesh or not) between [startDeviceScan] and
  /// [stopDeviceScan], for victim-device sweeps. Identity clustering and
  /// interpretation are the app's job.
  Stream<DeviceSighting> get onDeviceSighted =>
      _ble?.devices ?? const Stream.empty();

  /// Starts emitting every BLE advertisement on [onDeviceSighted].
  void startDeviceScan() => _ble?.setDeviceScan(true);

  /// Stops [onDeviceSighted] and returns to duty-cycled discovery.
  void stopDeviceScan() => _ble?.setDeviceScan(false);

  LanTransport? get _lan {
    for (final t in _transports) {
      if (t is LanTransport) return t;
    }
    return null;
  }

  BleTransport? get _ble {
    for (final t in _transports) {
      if (t is BleTransport) return t;
    }
    return null;
  }

  // ---------------------------------------------------------------------------
  // Lifecycle
  // ---------------------------------------------------------------------------

  /// Starts the mesh.
  ///
  /// [userId] must be unique within the mesh and stable for as long as
  /// peers should recognise this device (a random id per app install is a
  /// good default; a new one per session hides the device from long-term
  /// tracking). [userName] travels inside messages only — sealed when a
  /// network key is set — never in Bluetooth advertisements.
  ///
  /// Calls are serialised with [stop]: overlapping calls cannot leave the
  /// radios half-started.
  Future<void> start({
    required String userId,
    required String userName,
    double? latitude,
    double? longitude,
  }) {
    if (userId.isEmpty) throw ArgumentError.value(userId, 'userId', 'Must not be empty');
    return _serial(() async {
      _checkNotDisposed();
      if (_running) return;
      final started = <TransportType>[];
      for (final t in _transports) {
        try {
          if (await t.start(
            userId: userId,
            userName: userName,
            latitude: latitude,
            longitude: longitude,
          )) {
            started.add(t.type);
          }
        } catch (e) {
          MeshLogger.error('Mesh', 'Transport ${t.type.name} failed to start (${e.runtimeType})');
        }
      }
      try {
        await _router.start(userId, userName);
      } catch (_) {
        for (final t in _transports) {
          await t.stop().catchError((Object _) {});
        }
        rethrow;
      }
      _userId = userId;
      _userName = userName;
      _running = true;
      MeshLogger.mesh(started.isEmpty
          ? 'Running, but no transport is up (Bluetooth off or permission missing?)'
          : 'Running on ${started.map((t) => t.name).join(', ')}');
    });
  }

  /// Drops every link and starts discovery afresh, without losing messages
  /// that wait. For a mesh that got stuck.
  Future<void> reconnect() => _serial(() async {
        final userId = _userId;
        if (!_running || userId == null) return;
        MeshLogger.mesh('Reconnecting');
        for (final t in _transports) {
          try {
            await t.stop();
            await t.start(userId: userId, userName: _userName);
          } catch (e) {
            MeshLogger.error('Mesh',
                'Transport ${t.type.name} failed to restart (${e.runtimeType})');
          }
        }
      });

  /// Stops the mesh; [start] may be called again. Live messages stay in
  /// the store and are offered again after the next [start].
  Future<void> stop() => _serial(() async {
        if (!_running) return;
        _running = false;
        await _router.stop();
        for (final t in _transports) {
          await t.stop().catchError((Object e) {
            MeshLogger.error('Mesh', 'Transport ${t.type.name} failed to stop (${e.runtimeType})');
          });
        }
        MeshLogger.mesh('Stopped');
      });

  /// Releases all resources. The instance cannot be used afterwards.
  Future<void> dispose() => _serial(() async {
        if (_disposed) return;
        _running = false;
        _disposed = true;
        if (identical(_live, this)) _live = null;
        await _router.dispose();
        for (final t in _transports) {
          await t.dispose().catchError((Object _) {});
        }
        await _store.close().catchError((Object _) {});
      });

  Future<void> _serial(Future<void> Function() action) {
    final next = _lifecycle.then((_) => action());
    _lifecycle = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  void _checkNotDisposed() {
    if (_disposed) throw StateError('MeshNetwork was disposed');
  }

  // ---------------------------------------------------------------------------
  // Messaging
  // ---------------------------------------------------------------------------

  /// Sends a text message to everyone, or to [targetId] only.
  ///
  /// By default this waits for the first transport attempt. Set
  /// [waitForTransport] to false to return once the message is queued locally.
  Future<MeshMessage> sendText(
    String text, {
    String? targetId,
    bool waitForTransport = true,
  }) =>
      _router.send(
        type: MessageType.text,
        priority: MessagePriority.normal,
        payload: text,
        ttl: config.messageTtl,
        targetId: targetId,
        waitForTransport: waitForTransport,
      );

  /// Sends a [message] of this device again under the same id, over
  /// every path: for one that was not confirmed. A recipient
  /// reports it only once ([onResent] tells about repeats). Returns `false`
  /// for a message that expired or is not from here.
  Future<bool> resend(MeshMessage message) => _router.resend(message);

  /// Tells the mesh that the recipients confirmed these messages, so it
  /// stops offering them.
  void confirmDelivered(Iterable<String> messageIds) =>
      _router.confirmDelivered(messageIds);

  /// Announces this node's name and id without sending its location.
  /// Set [relay] to reach peers outside direct radio range.
  /// A relayed announcement also carries this device's links, from which
  /// every device builds [topology].
  Future<MeshMessage> announcePresence({bool relay = false}) async =>
      _router.send(
        type: MessageType.presence,
        priority: MessagePriority.low,
        payload: relay ? MeshMessage.relayedPresencePayload : '',
        ttl: const Duration(seconds: 45),
        maxHops: relay ? null : 1,
        links: relay ? await _router.ownLinks() : null,
      );

  /// Sends an SOS with the user's position and switches to the emergency
  /// strategy. The SOS stays on other nodes until [cancelSos].
  Future<MeshMessage> sendSos({required double latitude, required double longitude}) {
    _checkCoordinates(latitude, longitude);
    return _router.sendSos(latitude, longitude);
  }

  /// Tells every node this user's SOS is over and restores the strategy
  /// that was active before [sendSos].
  Future<MeshMessage> cancelSos({double? latitude, double? longitude}) {
    if (latitude != null && longitude != null) _checkCoordinates(latitude, longitude);
    return _router.cancelSos(latitude: latitude, longitude: longitude);
  }

  /// Sends an application-defined command (typically JSON) to everyone or
  /// to [targetId], with [MeshConfig.commandTtl].
  ///
  /// By default this waits for the first transport attempt. Set
  /// [waitForTransport] to false to return once the command is queued locally.
  Future<MeshMessage> sendCommand(
    String payload, {
    String? targetId,
    MessagePriority priority = MessagePriority.high,
    bool waitForTransport = true,
  }) =>
      _router.send(
        type: MessageType.command,
        priority: priority,
        payload: payload,
        ttl: config.commandTtl,
        targetId: targetId,
        waitForTransport: waitForTransport,
      );

  /// Broadcasts the user's position as a beacon (three hops).
  Future<MeshMessage> broadcastLocation({
    required double latitude,
    required double longitude,
  }) {
    _checkCoordinates(latitude, longitude);
    return _router.broadcastLocation(latitude, longitude);
  }

  /// Shares a short-lived location sample with mesh members for ranging.
  Future<MeshMessage> sharePosition({
    required double latitude,
    required double longitude,
    required double accuracyMeters,
  }) {
    _checkCoordinates(latitude, longitude);
    if (!accuracyMeters.isFinite || accuracyMeters <= 0) {
      throw ArgumentError.value(accuracyMeters, 'accuracyMeters');
    }
    return _router.send(
      type: MessageType.sharedPosition,
      priority: MessagePriority.low,
      payload: accuracyMeters.toString(),
      ttl: const Duration(minutes: 2),
      latitude: latitude,
      longitude: longitude,
    );
  }

  static void _checkCoordinates(double latitude, double longitude) {
    if (!(latitude.abs() <= 90) || !(longitude.abs() <= 180)) {
      throw ArgumentError('Invalid coordinates: $latitude, $longitude');
    }
  }

  // ---------------------------------------------------------------------------
  // Configuration
  // ---------------------------------------------------------------------------

  /// Changes the transport strategy at runtime.
  void setStrategy(TransportStrategy strategy) => _router.setStrategy(strategy);

  /// Informs the library of the battery level (0.0 – 1.0) so it can save
  /// power when it runs low.
  void setBatteryLevel(double level) => _router.setBatteryLevel(level);

  // ---------------------------------------------------------------------------
  // History
  // ---------------------------------------------------------------------------

  /// Stored messages, newest first (text and SOS unless [types] is given).
  /// Empty when [MeshConfig.persistData] is off and the app restarted.
  Future<List<MeshMessage>> getMessages({int limit = 100, List<MessageType>? types}) =>
      _store.getMessages(limit: limit, types: types);

  /// Stored nodes.
  Future<List<MeshNode>> getNodes() => _store.getAllNodes();
}
