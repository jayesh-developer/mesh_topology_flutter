import 'dart:async';
import 'dart:developer' as dev;

import 'package:flutter/foundation.dart';

/// One line of the library's log, for an in-app log screen.
@immutable
class MeshLogEntry {
  const MeshLogEntry({
    required this.time,
    required this.tag,
    required this.message,
    this.isFailure = false,
    this.peer,
  });

  final DateTime time;
  final String tag;
  final String message;
  final bool isFailure;

  /// The device it concerns, as a user id or Bluetooth token: resolve it
  /// with `MeshNetwork.userIdOf`.
  final String? peer;
}

/// Structured logger for the mesh network library.
///
/// Off unless [MeshConfig.enableLogging] is set (the default is on in debug
/// builds only). Log lines carry types, sizes and counts — never message
/// payloads, names or positions.
class MeshLogger {
  MeshLogger._();

  /// Master switch, set from [MeshConfig.enableLogging].
  static bool enabled = kDebugMode;

  static final _entries = StreamController<MeshLogEntry>.broadcast(sync: true);

  /// Every log line as it happens, whether or not [enabled] is set.
  static Stream<MeshLogEntry> get entries => _entries.stream;

  /// Logs a failure, optionally about the device [peer].
  static void failure(String tag, String message, {String? peer}) {
    _entries.add(MeshLogEntry(
      time: DateTime.now(),
      tag: tag,
      message: message,
      isFailure: true,
      peer: peer,
    ));
    if (!enabled) return;
    dev.log('[$tag] $message', name: 'mesh.error', level: 1000);
    if (kReleaseMode) debugPrint('[mesh.error][$tag] $message');
  }

  /// Logs something that happened with the device [peer].
  static void event(String tag, String message, {String? peer}) {
    _entries.add(MeshLogEntry(
        time: DateTime.now(), tag: tag, message: message, peer: peer));
    if (enabled) dev.log('[$tag] $message', name: 'mesh.event');
  }

  /// Logs a BLE transport event.
  static void ble(String message) => _log(message, name: 'mesh.ble');

  /// Logs a Wi-Fi Aware / MultipeerConnectivity transport event.
  static void nearby(String message) => _log(message, name: 'mesh.nearby');

  /// Logs a routing event.
  static void mesh(String message) => _log(message, name: 'mesh.core');

  /// Logs a storage event.
  static void storage(String message) => _log(message, name: 'mesh.storage');

  /// Logs an error with the given [tag] and optional [error] object.
  static void error(String tag, String message, [Object? error]) {
    _entries.add(MeshLogEntry(
      time: DateTime.now(),
      tag: tag,
      message: message,
      isFailure: true,
    ));
    if (!enabled) return;
    dev.log('[$tag] $message', name: 'mesh.error', error: error, level: 1000);
    if (kReleaseMode) debugPrint('[mesh.error][$tag] $message: $error');
  }

  static void _log(String message, {required String name}) {
    _entries.add(MeshLogEntry(
      time: DateTime.now(),
      tag: name.substring(name.indexOf('.') + 1),
      message: message,
    ));
    if (!enabled) return;
    dev.log(message, name: name);
    // dart:developer output never reaches a release build's system log;
    // mirror it so a phone in the field can still be diagnosed when an app
    // opts in.
    if (kReleaseMode) debugPrint('[$name] $message');
  }
}
