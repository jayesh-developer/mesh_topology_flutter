import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Name and password of a hotspot.
@immutable
class HotspotCredentials {
  const HotspotCredentials({required this.ssid, required this.password});

  final String ssid;
  final String password;

  /// Text for a QR code that phone cameras (Android and iOS) recognise as
  /// "join this Wi-Fi network".
  String get qrData =>
      'WIFI:T:WPA;S:${_escape(ssid)};P:${_escape(password)};;';

  static String _escape(String s) =>
      s.replaceAllMapped(RegExp(r'[\\;,:"]'), (m) => '\\${m[0]}');

  @override
  bool operator ==(Object other) =>
      other is HotspotCredentials &&
      other.ssid == ssid &&
      other.password == password;

  @override
  int get hashCode => Object.hash(ssid, password);
}

/// What the device can do. On iOS apps cannot open a hotspot (the user turns
/// on Personal Hotspot in Settings), only join one.
typedef HotspotSupport = ({bool canHost, bool canJoin});

/// Thrown when a hotspot could not be opened or joined. [code] is one of
/// `permission`, `declined`, `tethering`, `unavailable`, `unsupported`,
/// `busy` or `failed`.
class HotspotException implements Exception {
  const HotspotException(this.code);

  final String code;

  @override
  String toString() => 'HotspotException($code)';
}

/// Opens a hotspot without internet, or joins one, so that phones with no
/// shared router can use `TransportType.lan`. iOS can only join, and
/// needs the Hotspot Configuration entitlement for it.
class WifiHotspot {
  WifiHotspot() {
    _channel.setMethodCallHandler((call) async {
      if (_changes.isClosed) return;
      if (call.method == 'onHotspotStopped') _changes.add(HotspotEvent.stopped);
      if (call.method == 'onLeft') _changes.add(HotspotEvent.left);
      if (call.method == 'onNetworkChanged') _changes.add(HotspotEvent.networkChanged);
    });
  }

  static const _channel = MethodChannel('flutter_mesh_network/hotspot');
  final _changes = StreamController<HotspotEvent>.broadcast();

  /// Events the app did not cause itself.
  Stream<HotspotEvent> get events => _changes.stream;

  Future<HotspotSupport> support() async {
    try {
      final map = await _channel.invokeMapMethod<String, bool>('support');
      return (
        canHost: map?['canHost'] ?? false,
        canJoin: map?['canJoin'] ?? false,
      );
    } on MissingPluginException {
      return (canHost: false, canJoin: false);
    } on PlatformException {
      return (canHost: false, canJoin: false);
    }
  }

  /// Keeps this app's sockets on Wi-Fi while connected to a network without
  /// internet; Android otherwise sends them over mobile data. No-op on iOS.
  Future<void> followWifi() async {
    try {
      await _channel.invokeMethod<void>('followWifi');
    } on MissingPluginException {
      // Not needed there.
    } on PlatformException {
      // Best effort: networks with internet work without it.
    }
  }

  /// Opens a hotspot with a random name and password chosen by Android.
  Future<HotspotCredentials> host() async {
    final map = await _call<Map<Object?, Object?>>('host');
    final ssid = map?['ssid'], password = map?['password'];
    if (ssid is! String || password is! String) {
      throw const HotspotException('failed');
    }
    return HotspotCredentials(ssid: ssid, password: password);
  }

  Future<void> stopHosting() => _call<void>('stopHosting');

  /// Joins a hotspot; the system asks the user to confirm. iOS may report
  /// success before the link is up, or when it never comes up.
  Future<void> join(HotspotCredentials c) =>
      _call<void>('join', {'ssid': c.ssid, 'password': c.password});

  Future<void> leave() => _call<void>('leave');

  Future<T?> _call<T>(String method, [Object? args]) async {
    try {
      return await _channel.invokeMethod<T>(method, args);
    } on MissingPluginException {
      throw const HotspotException('unsupported');
    } on PlatformException catch (e) {
      throw HotspotException(e.code);
    }
  }

  Future<void> dispose() async {
    _channel.setMethodCallHandler(null);
    await _changes.close();
    for (final method in ['stopHosting', 'leave']) {
      try {
        await _channel.invokeMethod<void>(method);
      } catch (_) {}
    }
  }
}

enum HotspotEvent {
  /// The system closed the hotspot this device was hosting.
  stopped,

  /// The joined hotspot went away.
  left,

  /// Sockets must be reopened (`MeshNetwork.refreshDiscovery`).
  networkChanged,
}
