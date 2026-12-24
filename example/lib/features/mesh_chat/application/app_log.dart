import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:mesh_topology_flutter/mesh_topology_flutter.dart';
import 'package:sqflite/sqflite.dart';

/// One line on the Logs screen. The same line repeated is counted, not
/// listed again.
@immutable
class LogLine {
  const LogLine({
    required this.time,
    required this.tag,
    required this.message,
    required this.isFailure,
    this.count = 1,
  });

  final DateTime time;
  final String tag;
  final String message;
  final bool isFailure;
  final int count;

  bool isSameAs(LogLine other) =>
      tag == other.tag &&
      message == other.message &&
      isFailure == other.isFailure;

  Map<String, Object> toJson() => {
    't': time.millisecondsSinceEpoch,
    'g': tag,
    'm': message,
    'f': isFailure,
    'n': count,
  };

  static LogLine? fromJson(Object? json) => switch (json) {
    {
      't': final int time,
      'g': final String tag,
      'm': final String message,
      'f': final bool isFailure,
      'n': final int count,
    } =>
      LogLine(
        time: DateTime.fromMillisecondsSinceEpoch(time),
        tag: tag,
        message: message,
        isFailure: isFailure,
        count: count,
      ),
    _ => null,
  };
}

/// What happened on this device, newest first: mesh failures and events.
/// Failures are kept in a file, so they survive a restart. Never holds
/// message text.
class AppLog extends ChangeNotifier {
  AppLog({String? Function(String peer)? nameOf, this.file})
    : _nameOf = nameOf {
    _subscription = MeshLogger.entries.listen((entry) {
      final peer = entry.peer;
      final name = peer == null ? null : _nameOf?.call(peer);
      add(
        entry.tag,
        name == null ? entry.message : '$name: ${entry.message}',
        isFailure: entry.isFailure,
      );
    });
    unawaited(_load());
  }

  /// The log file next to the chat database.
  static Future<File> defaultFile() async =>
      File('${await getDatabasesPath()}/mesh_log.json');

  static const _maxFailures = 300;
  static const _maxEvents = 200;

  /// Repeats of a line are merged when at most this many lines apart.
  static const _mergeWindow = 20;

  final String? Function(String peer)? _nameOf;
  final Future<File> Function()? file;
  late final StreamSubscription<MeshLogEntry> _subscription;
  Timer? _saveTimer;
  bool _disposed = false;

  final _failures = <LogLine>[];
  final _events = <LogLine>[];

  List<LogLine> get failures => List.unmodifiable(_failures);

  List<LogLine> get all =>
      [..._failures, ..._events]..sort((a, b) => b.time.compareTo(a.time));

  void add(String tag, String message, {bool isFailure = false}) {
    if (_disposed) return;
    final list = isFailure ? _failures : _events;
    var line = LogLine(
      time: DateTime.now(),
      tag: tag,
      message: message.length > 500 ? message.substring(0, 500) : message,
      isFailure: isFailure,
    );
    final repeat = list.take(_mergeWindow).toList().indexWhere(line.isSameAs);
    if (repeat >= 0) {
      line = LogLine(
        time: line.time,
        tag: line.tag,
        message: line.message,
        isFailure: isFailure,
        count: list.removeAt(repeat).count + 1,
      );
    }
    list.insert(0, line);
    final limit = isFailure ? _maxFailures : _maxEvents;
    if (list.length > limit) list.removeRange(limit, list.length);
    if (isFailure) _saveSoon();
    notifyListeners();
  }

  void clear() {
    _failures.clear();
    _events.clear();
    _saveSoon();
    notifyListeners();
  }

  /// The whole log as text, to paste into a message.
  String toText() => [
    for (final line in all)
      '${line.time.toIso8601String()} '
          '${line.isFailure ? 'FAILURE' : 'event'} [${line.tag}] '
          '${line.message}${line.count > 1 ? ' (${line.count} times)' : ''}',
  ].join('\n');

  Future<void> _load() async {
    final open = file;
    if (open == null) return;
    try {
      final saved = await open();
      if (!saved.existsSync()) return;
      final lines = jsonDecode(await saved.readAsString());
      if (_disposed || lines is! List) return;
      _failures.addAll(lines.map(LogLine.fromJson).nonNulls);
      notifyListeners();
    } catch (_) {
      // An unreadable old log is not worth failing over.
    }
  }

  void _saveSoon() {
    if (file == null) return;
    _saveTimer ??= Timer(const Duration(seconds: 2), () {
      _saveTimer = null;
      unawaited(_save());
    });
  }

  Future<void> _save() async {
    try {
      final text = jsonEncode([for (final line in _failures) line.toJson()]);
      await (await file!()).writeAsString(text, flush: true);
    } catch (_) {
      // The log stays available in memory.
    }
  }

  @override
  void dispose() {
    _disposed = true;
    if (_saveTimer?.isActive ?? false) {
      _saveTimer!.cancel();
      unawaited(_save());
    }
    unawaited(_subscription.cancel());
    super.dispose();
  }
}
