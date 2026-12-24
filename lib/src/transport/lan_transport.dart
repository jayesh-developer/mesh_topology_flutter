import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:cryptography/dart.dart';
import 'package:flutter/foundation.dart';

import '../config.dart';
import '../logger.dart';
import '../models/enums.dart';
import '../models/mesh_message.dart';
import '../protocol/codec.dart';
import '../protocol/frame.dart';
import '../protocol/peer_token.dart';
import 'transport.dart';

/// A peer's discovery endpoint.
typedef LanEndpoint = ({InternetAddress address, int port});

/// Wi-Fi transport for phones on the same network: a shared router, or a
/// hotspot one of them opened. Neither needs internet. Works between
/// Android and iOS.
///
/// - **Discovery** is a small UDP datagram carrying the same network tag and
///   peer token as a BLE advertisement. It is sent to each address of the
///   local /24 rather than broadcast: iOS requires a special entitlement for
///   broadcast and multicast, and many hotspots drop both.
/// - **Messages** use one short TCP connection each: the frame goes out, and
///   the receiver answers with a receipt only a holder of the network key
///   can compute. A write into a socket whose peer just left the network
///   succeeds locally, so only the receipt counts as delivery.
class LanTransport implements MeshTransport, LinkReporting {
  LanTransport(
    MeshConfig config,
    this._codec,
    this._tokens, {
    @visibleForTesting InternetAddress? address,
    @visibleForTesting int? discoveryPort,
    @visibleForTesting this.probeTargets,
  })  : _bindAddress = address ?? InternetAddress.anyIPv4,
        _discoveryPort = discoveryPort ?? defaultDiscoveryPort,
        _receiptKey = config.networkKey == null
            ? null
            : SecretKeyData(List<int>.unmodifiable(config.networkKey ?? const []));

  /// UDP port every node listens on for discovery.
  static const defaultDiscoveryPort = 45892;

  static const _tick = Duration(seconds: 5);
  static const _busySweep = Duration(seconds: 10);
  static const _idleSweep = Duration(seconds: 30);
  static const _peerTimeout = Duration(seconds: 20);
  static const _connectTimeout = Duration(seconds: 3);
  static const _transferTimeout = Duration(seconds: 8);
  static const _maxPeers = 256;
  static const _maxInbound = 32;

  // Discovery datagram: 'MSHL', version, kind, tag (2), token (6), TCP port (2).
  static const _magic = [0x4D, 0x53, 0x48, 0x4C];
  static const _version = 1;
  static const _hello = 0;
  static const _reply = 1;
  static const _datagramLength = 16;
  static const _receiptLength = 16;

  static final _hmac = DartHmac.sha256();
  static const _sha = DartSha256();

  final MeshCodec _codec;
  final PeerTokens _tokens;
  final InternetAddress _bindAddress;
  final int _discoveryPort;
  final SecretKeyData? _receiptKey;

  /// Replaces the address sweep in tests.
  final Iterable<LanEndpoint> Function()? probeTargets;

  final _messages = StreamController<MeshMessage>.broadcast();
  final _sightings = StreamController<PeerSighting>.broadcast();
  final _activity = StreamController<bool>.broadcast();

  /// Peers heard recently, by token.
  final _peers = <String, _LanPeer>{};
  final _inbound = <Socket>{};

  String? _userId;
  RawDatagramSocket? _udp;
  ServerSocket? _server;
  Timer? _timer;
  Set<String> _localAddresses = const {};
  DateTime? _lastSweep;
  bool _active = false;
  bool _urgent = false;
  bool _refreshing = false;
  bool _refreshAgain = false;
  bool _rebindNext = false;

  /// Bumped by [stop] so work started before it gives up at its next await.
  int _generation = 0;

  /// Addresses whose networks may be used; `null` means every Wi-Fi network.
  Set<String>? _allowed;

  /// Limits the link to the networks of [addresses] (none when empty), so an
  /// app can use a hotspot without probing the office Wi-Fi next to it.
  Future<void> limitTo(Set<String>? addresses) {
    if (setEquals(addresses, _allowed)) return Future.value();
    _allowed = addresses;
    return refresh(rebind: true);
  }

  /// Whether two addresses are on the same /24.
  static bool sameNetwork(String a, String b) {
    final end = a.lastIndexOf('.');
    return end > 0 && b.startsWith(a.substring(0, end + 1));
  }

  /// Peers on this Wi-Fi network right now.
  int get peerCount => _peers.length;

  @override
  Future<Set<String>> linkedPeers() async => _active ? {..._peers.keys} : {};

  @override
  TransportType get type => TransportType.lan;

  @override
  bool get isActive => _active;

  @override
  Stream<bool> get activity => _activity.stream;

  @override
  Stream<MeshMessage> get messages => _messages.stream;

  @override
  Stream<PeerSighting> get sightings => _sightings.stream;

  @override
  Future<bool> start({
    required String userId,
    required String userName,
    double? latitude,
    double? longitude,
  }) async {
    _userId = userId;
    _timer ??= Timer.periodic(_tick, (_) => unawaited(refresh()));
    await refresh();
    return _active;
  }

  /// Re-checks the network and looks for peers. With [rebind] the sockets are
  /// reopened even when the addresses look unchanged: on Android a socket
  /// stays on the network that was selected when it was created.
  Future<void> refresh({bool rebind = false}) async {
    if (_userId == null) return;
    _rebindNext |= rebind;
    if (_refreshing) {
      _refreshAgain |= rebind;
      return;
    }
    _refreshing = true;
    try {
      do {
        _refreshAgain = false;
        final force = _rebindNext;
        _rebindNext = false;
        await _refreshOnce(force);
      } while (_refreshAgain && _userId != null);
    } catch (e) {
      MeshLogger.error('LAN', 'Refresh failed (${e.runtimeType})');
      _closeSockets();
      _setActive(false);
    } finally {
      _refreshing = false;
    }
  }

  Future<void> _refreshOnce(bool rebind) async {
    final generation = _generation;
    final found =
        probeTargets == null ? await localAddresses() : {_bindAddress.address};
    if (generation != _generation) return;
    final allowed = _allowed;
    final addresses = {
      for (final a in found)
        if (allowed == null || allowed.any((b) => sameNetwork(b, a))) a,
    };
    if (rebind || !setEquals(addresses, _localAddresses)) {
      _closeSockets();
      _localAddresses = addresses;
    }
    if (addresses.isEmpty) {
      _setActive(false);
      return;
    }
    if (_udp == null || _server == null) {
      _closeSockets();
      if (!await _open(generation)) return;
    }
    _setActive(true);

    final now = DateTime.now();
    _peers.removeWhere((_, p) => now.difference(p.seen) > _peerTimeout);
    for (final peer in _peers.values) {
      _send(_hello, peer.address, peer.discoveryPort);
    }
    final gap = _peers.isEmpty || _urgent ? _busySweep : _idleSweep;
    final last = _lastSweep;
    // Half a tick of slack: a timer firing a moment early must not skip a turn.
    if (last == null || now.difference(last) >= gap - _tick ~/ 2) {
      _lastSweep = now;
      _sweep();
    }
  }

  Future<bool> _open(int generation) async {
    final server = await ServerSocket.bind(_bindAddress, 0);
    final RawDatagramSocket udp;
    try {
      udp = await RawDatagramSocket.bind(_bindAddress, _discoveryPort);
    } catch (_) {
      await server.close();
      rethrow;
    }
    if (generation != _generation) {
      udp.close();
      await server.close();
      return false;
    }
    _server = server;
    _udp = udp;
    server.listen((s) => unawaited(_receive(s)), onError: (Object _) {});
    udp.listen((event) {
      if (event == RawSocketEvent.read) _readDatagrams(udp);
      // Unreachable addresses in a sweep surface here; they are expected.
    }, onError: (Object _) {});
    MeshLogger.mesh('Wi-Fi link up on ${_localAddresses.length} network(s)');
    return true;
  }

  // ---------------------------------------------------------------------------
  // Discovery
  // ---------------------------------------------------------------------------

  /// This device's addresses on Wi-Fi networks and hotspots.
  static Future<Set<String>> localAddresses() async => {
        for (final i
            in await NetworkInterface.list(type: InternetAddressType.IPv4))
          if (isLocalLink(i.name))
            for (final a in i.addresses)
              if (_isPrivate(a.rawAddress)) a.address,
      };

  /// Whether an interface may be Wi-Fi or a hotspot. Mobile data and VPNs
  /// also use private addresses, and sweeping those would probe strangers.
  @visibleForTesting
  static bool isLocalLink(String name) => !RegExp(
          r'^(rmnet|r_rmnet|rev_rmnet|v4-|ccmni|pdp|ppp|tun|utun|tap|ipsec|wg|clat|dummy|awdl|llw|lo)')
      .hasMatch(name.toLowerCase());

  static bool _isPrivate(Uint8List a) =>
      a[0] == 10 ||
      (a[0] == 172 && a[1] >= 16 && a[1] < 32) ||
      (a[0] == 192 && a[1] == 168);

  void _sweep() {
    final targets = probeTargets;
    if (targets != null) {
      for (final t in targets()) {
        _send(_hello, t.address, t.port);
      }
      return;
    }
    for (final local in _localAddresses) {
      final raw = InternetAddress(local).rawAddress;
      for (var host = 1; host < 255; host++) {
        if (host == raw[3]) continue;
        _send(
          _hello,
          InternetAddress.fromRawAddress(
              Uint8List.fromList([raw[0], raw[1], raw[2], host])),
          _discoveryPort,
        );
      }
    }
  }

  void _send(int kind, InternetAddress address, int port) {
    final userId = _userId;
    final server = _server;
    final udp = _udp;
    if (userId == null || server == null || udp == null) return;
    final packet = Uint8List(_datagramLength)
      ..setRange(0, 4, _magic)
      ..[4] = _version
      ..[5] = kind
      // Tag and token, without the BLE version byte in front.
      ..setRange(6, 14, _tokens.serviceData(userId).skip(1));
    ByteData.sublistView(packet).setUint16(14, server.port);
    try {
      udp.send(packet, address, port);
    } catch (_) {
      // No route right now (network changing); the next tick tries again.
    }
  }

  void _readDatagrams(RawDatagramSocket udp) {
    for (var d = udp.receive(); d != null; d = udp.receive()) {
      _onDatagram(d);
    }
  }

  void _onDatagram(Datagram d) {
    final userId = _userId;
    final data = d.data;
    if (userId == null ||
        data.length != _datagramLength ||
        !listEquals(data.sublist(0, 4), _magic) ||
        data[4] != _version) {
      return;
    }
    final seen = PeerTokens.parse(
        name: '', serviceData: [PeerTokens.dataVersion, ...data.sublist(6, 14)]);
    if (seen == null ||
        seen.net != _tokens.netTag ||
        seen.token == _tokens.of(userId)) {
      return;
    }
    final port = ByteData.sublistView(data).getUint16(14);
    if (port == 0) return;
    if (_peers.length >= _maxPeers && !_peers.containsKey(seen.token)) return;
    _peers[seen.token] = _LanPeer(d.address, d.port, port, DateTime.now());
    if (data[5] == _hello) _send(_reply, d.address, d.port);
    if (!_sightings.isClosed) {
      _sightings
          .add(PeerSighting(transport: TransportType.lan, token: seen.token));
    }
  }

  // ---------------------------------------------------------------------------
  // Messages
  // ---------------------------------------------------------------------------

  @override
  Future<Set<String>> broadcast(MeshMessage message,
      {Set<String> delivered = const {}, Set<String>? only}) async {
    if (!_active || _peers.isEmpty) return const {};
    final skip = {
      ...delivered,
      for (final id in message.visitedNodes) _tokens.of(id),
    };
    final targets = [
      for (final e in _peers.entries)
        if (!skip.contains(e.key) && (only == null || only.contains(e.key))) e,
    ];
    if (targets.isEmpty) return const {};
    final frame = _codec.encode(message);
    final receipt = _receiptFor(Uint8List.sublistView(frame, Frame.headerLength));
    final accepted = <String>{};
    await Future.wait([
      for (final t in targets)
        _transfer(t.value, frame, receipt).then((ok) {
          if (ok) {
            accepted.add(t.key);
          } else if (identical(_peers[t.key], t.value)) {
            MeshLogger.failure('Hotspot', 'Could not send a message',
                peer: t.key);
            // Probably gone; its next hello brings it back.
            _peers.remove(t.key);
          }
        }),
    ]);
    return accepted;
  }

  Future<bool> _transfer(
      _LanPeer peer, Uint8List frame, List<int> receipt) async {
    Socket? socket;
    try {
      socket = await Socket.connect(peer.address, peer.port,
          timeout: _connectTimeout);
      socket.setOption(SocketOption.tcpNoDelay, true);
      // Write errors also surface on the read side below.
      unawaited(socket.done.then<void>((_) {}, onError: (Object _) {}));
      socket.add(frame);
      final answer = BytesBuilder();
      await for (final chunk in socket.timeout(_transferTimeout)) {
        answer.add(chunk);
        if (answer.length >= _receiptLength) break;
      }
      return listEquals(answer.takeBytes(), receipt);
    } catch (_) {
      return false;
    } finally {
      socket?.destroy();
    }
  }

  Future<void> _receive(Socket socket) async {
    if (_inbound.length >= _maxInbound) {
      socket.destroy();
      return;
    }
    _inbound.add(socket);
    // Bounds the whole transfer: a peer trickling bytes cannot hold a slot.
    final deadline = Timer(_transferTimeout, socket.destroy);
    try {
      unawaited(socket.done.then<void>((_) {}, onError: (Object _) {}));
      final reader = FrameReader();
      await for (final chunk in socket) {
        final bodies = reader.add(chunk);
        if (bodies.isEmpty) continue;
        final message = _codec.decode(bodies.first);
        if (message == null || _messages.isClosed) return;
        _messages.add(message);
        socket.add(_receiptFor(bodies.first));
        await socket.flush();
        await socket.close();
        return;
      }
    } catch (_) {
      // The sender left mid-transfer; it keeps the message and retries.
    } finally {
      deadline.cancel();
      _inbound.remove(socket);
      socket.destroy();
    }
  }

  /// Proof that the frame [body] arrived intact at a member of this network.
  List<int> _receiptFor(List<int> body) {
    final key = _receiptKey;
    final data = [...'flutter_mesh_network/lan-receipt'.codeUnits, ...body];
    final bytes = key == null
        ? _sha.hashSync(data).bytes
        : _hmac.calculateMacSync(data, secretKeyData: key, nonce: const []).bytes;
    return bytes.sublist(0, _receiptLength);
  }

  // ---------------------------------------------------------------------------
  // Lifecycle
  // ---------------------------------------------------------------------------

  @override
  Future<void> updateLocation(double latitude, double longitude) async {
    // Positions travel inside (sealable) messages, never in discovery data.
  }

  @override
  void setUrgentDiscovery(bool urgent) => _urgent = urgent;

  @override
  Future<void> stop() async {
    _generation++;
    _userId = null;
    _timer?.cancel();
    _timer = null;
    _closeSockets();
    _localAddresses = const {};
    _setActive(false);
  }

  @override
  Future<void> dispose() async {
    await stop();
    await _messages.close();
    await _sightings.close();
    await _activity.close();
  }

  void _closeSockets() {
    _udp?.close();
    _udp = null;
    unawaited(_server?.close());
    _server = null;
    for (final s in [..._inbound]) {
      s.destroy();
    }
    _peers.clear();
    _lastSweep = null;
  }

  void _setActive(bool value) {
    if (value == _active) return;
    _active = value;
    if (!_activity.isClosed) _activity.add(value);
  }
}

class _LanPeer {
  _LanPeer(this.address, this.discoveryPort, this.port, this.seen);

  final InternetAddress address;
  final int discoveryPort;
  final int port;
  final DateTime seen;
}
