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
    this.address,
  });

  final String hostId;
  final String hostName;
  final HotspotCredentials credentials;
  final DateTime createdAt;
  final DateTime expiresAt;

  /// The host's own address in its hotspot, used to recognise the network
  /// after joining it in Settings.
  final String? address;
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
    Future<Set<String>> Function()? localAddresses,
  }) : _hotspot = hotspot ?? WifiHotspot(),
       _requestPermissions =
           requestPermissions ??
           (() => MeshNetwork.requestPermissions(nearby: true)),
       _localAddresses = localAddresses ?? MeshNetwork.localAddresses {
    // Only hotspots are used: an office or home network is left alone.
    unawaited(_mesh.limitLan(const {}));
    _watch = Timer.periodic(_watchInterval, (_) => unawaited(checkNetwork()));
    _events = _hotspot.events.listen(_onEvent);
    unawaited(_initialize());
  }

  static const _kind = 'hotspot';
  static const _watchInterval = Duration(seconds: 4);
  static const _joinPoll = Duration(milliseconds: 500);

  final MeshNetwork _mesh;
  final WifiHotspot _hotspot;
  final Future<bool> Function() _requestPermissions;
  final Future<Set<String>> Function() _localAddresses;
  late final StreamSubscription<HotspotEvent> _events;
  late final Timer _watch;

  final _invites = <String, HotspotInvite>{};

  /// Newest open or close per host: a relayed copy may arrive late.
  final _latest = <String, DateTime>{};
  WifiLinkState _state = WifiLinkState.idle;
  HotspotSupport _support = (canHost: false, canJoin: false);
  HotspotCredentials? _credentials;
  String? _error;
  String? _joinedAddress;
  bool _disposed = false;

  /// The hotspot joined outside the app (QR code or Wi-Fi settings).
  HotspotInvite? _joinedInSettings;

  /// Networks the user told us are a hotspot.
  Set<String>? _confirmed;

  WifiLinkState get state => _state;
  bool get canHost => _support.canHost;
  bool get canJoin => _support.canJoin;

  /// Whether this device is on a hotspot, however it got there.
  bool get onHotspot =>
      _state == WifiLinkState.hosting ||
      _state == WifiLinkState.joined ||
      _joinedInSettings != null ||
      _confirmed != null;
  HotspotInvite? get joinedInSettings => _joinedInSettings;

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

  HotspotInvite? _dismissed;

  /// The invite to offer on every screen, until it is used or dismissed.
  HotspotInvite? get pendingInvite {
    if (onHotspot || _state == WifiLinkState.starting) return null;
    final invite = invites.firstOrNull;
    return invite?.credentials == _dismissed?.credentials ? null : invite;
  }

  void dismissInvite() => _set(() => _dismissed = pendingInvite);

  Future<void> _initialize() async {
    final support = await _hotspot.support();
    if (_disposed) return;
    _set(() => _support = support);
    if (support.canHost) await _hotspot.followWifi();
  }

  /// The one-tap action: joins a hotspot that is already open nearby, or
  /// opens one for the others.
  Future<void> connect() async {
    final open = invites;
    if (open.isNotEmpty && canJoin) return join(open.first);
    if (canHost) return host();
  }

  /// Notices a hotspot joined (or left) in the system's Wi-Fi settings.
  Future<void> checkNetwork() async {
    if (_disposed || busy) return;
    if (_state == WifiLinkState.joined) return _checkJoined();
    if (_state != WifiLinkState.idle) return;
    final open = invites;
    if (open.isEmpty && _joinedInSettings == null && _confirmed == null) return;
    final addresses = await _localAddresses();
    if (_disposed || _state != WifiLinkState.idle) return;
    if (_confirmed case final confirmed?
        when !setEquals(confirmed, addresses)) {
      _set(() => _confirmed = null);
    }
    HotspotInvite? found;
    for (final invite in open) {
      final address = invite.address;
      if (address == null) continue;
      if (addresses.any((a) => MeshNetwork.sameNetwork(address, a))) {
        found = invite;
        break;
      }
    }
    if (found?.credentials != _joinedInSettings?.credentials) {
      _set(() {
        _joinedInSettings = found;
        if (found != null) _error = null;
      });
    }
    final address = found?.address;
    await _mesh.limitLan(
      _confirmed ?? (address == null ? const {} : {address}),
    );
  }

  /// iOS does not report that a joined hotspot went away.
  Future<void> _checkJoined() async {
    final address = _joinedAddress;
    if (canHost || address == null) return;
    if (await _onNetworkOf(address)) return;
    if (_disposed || _state != WifiLinkState.joined) return;
    _reset(error: 'The hotspot is no longer in range.');
  }

  Future<bool> _onNetworkOf(String address) async =>
      (await _localAddresses()).any((a) => MeshNetwork.sameNetwork(address, a));

  Future<bool> _waitForNetworkOf(String address) async {
    for (var i = 0; i < 20 && !_disposed; i++) {
      if (await _onNetworkOf(address)) return true;
      await Future<void>.delayed(_joinPoll);
    }
    return false;
  }

  /// The user joined with the QR code while Bluetooth could not tell us
  /// which network it is: use the current one.
  Future<void> confirmJoined() async {
    final addresses = await _localAddresses();
    if (_disposed) return;
    if (addresses.isEmpty) {
      _set(
        () =>
            _error = 'This device is not on Wi-Fi yet. Join the hotspot first.',
      );
      return;
    }
    _set(() {
      _confirmed = addresses;
      _error = null;
    });
    await _mesh.limitLan(addresses);
  }

  /// The hotspot's interface can take a moment to get its address.
  Future<String?> _newAddress(Set<String> before) async {
    for (var i = 0; i < 10 && !_disposed; i++) {
      final added = (await _localAddresses()).difference(before);
      if (added.isNotEmpty) return added.first;
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
    return null;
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
      final before = await _localAddresses();
      final credentials = await _hotspot.host();
      final address = await _newAddress(before);
      if (_disposed) return;
      _set(() {
        _credentials = credentials;
        _state = WifiLinkState.hosting;
      });
      unawaited(_mesh.limitLan(address == null ? null : {address}));
      await _publish({
        'ssid': credentials.ssid,
        'password': credentials.password,
        'address': ?address,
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
      final address = invite.address;
      if (!canHost && address != null && !await _waitForNetworkOf(address)) {
        await _hotspot.leave();
        throw const HotspotException('unavailable');
      }
      if (_disposed) return;
      _set(() {
        _credentials = invite.credentials;
        _state = WifiLinkState.joined;
        _joinedAddress = address;
      });
      unawaited(_mesh.limitLan(address == null ? null : {address}));
    } on HotspotException catch (e) {
      if (e.code == 'unsupported') {
        // Offer the QR code and password instead.
        _support = (canHost: canHost, canJoin: false);
      }
      _fail(switch (e.code) {
        'permission' => 'Allow nearby devices in Settings to join a hotspot.',
        'declined' => null,
        'unsupported' =>
          'This app cannot join by itself. Use the code or password below.',
        _ =>
          'Could not join ${invite.hostName}’s hotspot. Move closer and try again.',
      });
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
    final address = json['address'];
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
          address: address is String && address.length <= 15 ? address : null,
        );
      });
      unawaited(checkNetwork());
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

  void _reset({String? error}) {
    _set(() {
      _state = WifiLinkState.idle;
      _credentials = null;
      _joinedAddress = null;
      _error = error;
      _joinedInSettings = null;
      _confirmed = null;
    });
    if (!_disposed) unawaited(_mesh.limitLan(const {}));
  }

  void _fail(String? message) => _reset(error: message);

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
    _watch.cancel();
    unawaited(_events.cancel());
    unawaited(_hotspot.dispose());
    super.dispose();
  }
}
