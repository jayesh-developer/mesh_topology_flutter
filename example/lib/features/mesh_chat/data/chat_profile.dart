import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

abstract interface class KeyValueBackend {
  Future<String?> getString(String key);
  Future<void> setString(String key, String value);
}

class _PrefsBackend implements KeyValueBackend {
  late final _preferences = SharedPreferencesAsync();

  @override
  Future<String?> getString(String key) => _preferences.getString(key);

  @override
  Future<void> setString(String key, String value) =>
      _preferences.setString(key, value);
}

class MemoryKeyValueBackend implements KeyValueBackend {
  MemoryKeyValueBackend([Map<String, String>? initial])
    : _data = {...?initial};

  final Map<String, String> _data;

  @override
  Future<String?> getString(String key) async => _data[key];

  @override
  Future<void> setString(String key, String value) async {
    _data[key] = value;
  }
}

class ChatProfileStore {
  ChatProfileStore({KeyValueBackend? backend})
    : _backend = backend ?? _PrefsBackend();

  static const _identityChannel = MethodChannel('mesh_chat/identity');
  static const _identityKey = 'mesh.chat.identity';
  static const _nameKey = 'mesh.chat.displayName';

  final KeyValueBackend _backend;

  Future<({String id, String? name})> load() async {
    final rawName = await _backend.getString(_nameKey);
    final storedName = rawName?.trim();
    var userId = await _backend.getString(_identityKey);
    if (userId == null) {
      final random = Random.secure();
      userId = base64UrlEncode(
        List<int>.generate(16, (_) => random.nextInt(256)),
      );
    }
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.iOS) {
      userId = await _identityChannel.invokeMethod<String>('resolve', userId);
      if (userId == null) throw StateError('Keychain identity unavailable');
    } else {
      await _backend.setString(_identityKey, userId);
    }
    return (
      id: userId,
      name: storedName == null || storedName.isEmpty ? null : storedName,
    );
  }

  Future<void> saveName(String name) =>
      _backend.setString(_nameKey, name.trim());
}
