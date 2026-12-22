import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:mesh_topology_flutter/mesh_topology_flutter.dart';

enum WifiLinkState { idle, starting, hosting, joining, joined }

/// A hotspot a nearby phone opened, offered over the mesh.
@immutable
class HotspotInvite {
  const HotspotInvite({
    required this.hostId,
    required this.hostName,
    required this.credentials,
    required this.createdAt,
    required this.expiresAt,
  });

  final String hostId;
  final String hostName;
  final HotspotCredentials credentials;
  final DateTime createdAt;
  final DateTime expiresAt;
}

/// Opens or joins a hotspot so the mesh can run over Wi-Fi with no router.
///
/// The host sends the name and password as a mesh command, so phones in
/// Bluetooth range can join with one tap instead of scanning a code.
class WifiLink extends ChangeNotifier {
  WifiLink(
    this._mesh, {
    WifiHotspot? hotspot,
    Future<bool> Function()? requestPermissions,
  }) : _hotspot = hotspot ?? WifiHotspot(),
       _requestPermissions =
           requestPermissions ??
           (() => MeshNetwork.requestPermissions(nearby: true)) {
    _events = _hotspot.events.listen(_onEvent);
    unawaited(_initialize());
  }

  static const _kind = 'hotspot';

  final MeshNetwork _mesh;
  final WifiHotspot _hotspot;
  final Future<bool> Function() _requestPermissions;
  late final StreamSubscription<HotspotEvent> _events;

  final _invites = <String, HotspotInvite>{};

  /// Newest open or close per host: a relayed copy may arrive late.
  final _latest = <String, DateTime>{};
  WifiLinkState _state = WifiLinkState.idle;
  HotspotSupport _support = (canHost: false, canJoin: false);
  HotspotCredentials? _credentials;
  String? _error;
  bool _disposed = false;

  WifiLinkState get state => _state;
  bool get canHost => _support.canHost;
  bool get canJoin => _support.canJoin;
  bool get busy =>
      _state == WifiLinkState.starting || _state == WifiLinkState.joining;

  /// The hotspot this phone hosts or joined.
  HotspotCredentials? get credentials => _credentials;
  String? get error => _error;

  List<HotspotInvite> get invites {
    final now = DateTime.now();
    return [
      for (final invite in _invites.values)
        if (invite.expiresAt.isAfter(now)) invite,
    ]..sort((a, b) => b.createdAt.compareTo(a.createdAt));
  }

  Future<void> _initialize() async {
    final support = await _hotspot.support();
    if (_disposed) return;
    _set(() => _support = support);
    if (support.canHost) await _hotspot.followWifi();
  }

  Future<void> host() async {
    if (busy || _state == WifiLinkState.hosting) return;
    _set(() {
      _state = WifiLinkState.starting;
      _error = null;
    });
    try {
      if (!await _requestPermissions()) {
        throw const HotspotException('permission');
      }
      final credentials = await _hotspot.host();
      if (_disposed) return;
      _set(() {
        _credentials = credentials;
        _state = WifiLinkState.hosting;
      });
      _mesh.refreshLan();
      await _publish({
        'ssid': credentials.ssid,
        'password': credentials.password,
      });
    } on HotspotException catch (e) {
      _fail(_hostError(e.code));
    }
  }

  Future<void> join(HotspotInvite invite) async {
    if (busy) return;
    final wasHosting = _state == WifiLinkState.hosting;
    _set(() {
      _state = WifiLinkState.joining;
      _error = null;
    });
    try {
      if (wasHosting) await _publish({'closed': true});
      if (!await _requestPermissions()) {
        throw const HotspotException('permission');
      }
      await _hotspot.join(invite.credentials);
      if (_disposed) return;
      _set(() {
        _credentials = invite.credentials;
        _state = WifiLinkState.joined;
      });
      _mesh.refreshLan();
    } on HotspotException catch (e) {
      _fail(
        e.code == 'permission'
            ? 'Allow nearby devices in Settings to join a hotspot.'
            : 'Could not join ${invite.hostName}’s hotspot. Move closer and try again.',
      );
    }
  }

  /// Closes the hosted hotspot or leaves the joined one.
  Future<void> disconnect() async {
    final hosting = _state == WifiLinkState.hosting;
    if (!hosting && _state != WifiLinkState.joined) return;
    _reset();
    if (hosting) await _publish({'closed': true});
    try {
      await (hosting ? _hotspot.stopHosting() : _hotspot.leave());
    } on HotspotException {
      // Already closed by the system.
    }
    _mesh.refreshLan();
  }

  /// Consumes hotspot announcements; returns whether [message] was one.
  bool handle(MeshMessage message) {
    final Object? json;
    try {
      json = jsonDecode(message.payload);
    } on FormatException {
      return false;
    }
    if (json is! Map || json['kind'] != _kind) return false;
    if (message.senderId == _mesh.userId) return true;
    final latest = _latest[message.senderId];
    if (latest != null && message.createdAt.isBefore(latest)) return true;
    _latest[message.senderId] = message.createdAt;

    final ssid = json['ssid'], password = json['password'];
    if (ssid is String &&
        password is String &&
        ssid.isNotEmpty &&
        utf8.encode(ssid).length <= 32 &&
        password.length >= 8 &&
        password.length <= 63) {
      _set(() {
        _invites[message.senderId] = HotspotInvite(
          hostId: message.senderId,
          hostName: message.senderName,
          credentials: HotspotCredentials(ssid: ssid, password: password),
          createdAt: message.createdAt,
          expiresAt: message.expiresAt,
        );
      });
    } else {
      _set(() => _invites.remove(message.senderId));
    }
    return true;
  }

  Future<void> _publish(Map<String, Object> body) async {
    try {
      await _mesh.sendCommand(
        jsonEncode({'kind': _kind, ...body}),
        waitForTransport: false,
      );
    } catch (_) {
      // Mesh not running: the QR code still works.
    }
  }

  void _onEvent(HotspotEvent event) {
    if (_disposed) return;
    switch (event) {
      case HotspotEvent.networkChanged:
        break;
      case HotspotEvent.stopped:
        _reset(error: 'The hotspot was turned off.');
        unawaited(_publish({'closed': true}));
      case HotspotEvent.left:
        _reset(error: 'The hotspot is no longer in range.');
    }
    _mesh.refreshLan();
  }

  void _reset({String? error}) => _set(() {
    _state = WifiLinkState.idle;
    _credentials = null;
    _error = error;
  });

  void _fail(String message) => _reset(error: message);

  static String _hostError(String code) => switch (code) {
    'permission' =>
      'Allow nearby devices (and turn on Location on older phones) to create a hotspot.',
    'tethering' =>
      'Turn off your phone’s own hotspot in Settings, then try again.',
    _ => 'Could not create a hotspot. Check that Wi-Fi is on.',
  };

  void _set(VoidCallback change) {
    if (_disposed) return;
    change();
    notifyListeners();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    unawaited(_events.cancel());
    unawaited(_hotspot.dispose());
    super.dispose();
  }
}
