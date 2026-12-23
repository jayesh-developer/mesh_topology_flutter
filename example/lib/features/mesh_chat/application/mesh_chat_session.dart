import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:mesh_topology_flutter/mesh_topology_flutter.dart';
import 'package:geolocator/geolocator.dart';

import '../data/chat_archive.dart';
import '../data/chat_profile.dart';
import 'background_mesh_service.dart';
import 'mesh_distances.dart';
import 'message_receipts.dart';
import 'nearby_history_sync.dart';
import 'wifi_link.dart';

/// Summary row for a direct conversation on the chats list.
@immutable
class DirectChatSummary {
  const DirectChatSummary({
    required this.peerId,
    required this.name,
    required this.lastMessage,
    required this.lastStatus,
    required this.unreadCount,
    required this.isOnline,
    this.relayCount,
    this.rssi,
  });

  final String peerId;
  final String name;
  final MeshMessage? lastMessage;
  final MessageDeliveryStatus? lastStatus;
  final int unreadCount;
  final bool isOnline;
  final int? relayCount;
  final int? rssi;
}

enum ConnectionProblem { permission, bluetoothOff }

/// Owns the local profile, mesh connection, receipts, and conversation data.
class MeshChatSession extends ChangeNotifier {
  MeshChatSession({
    ChatProfileStore? profiles,
    ChatArchiveStore? archive,
    BackgroundMeshService? background,
    MeshNetwork? mesh,
    Future<bool> Function()? requestPermissions,
    bool autoInitialize = true,
  }) : _profiles = profiles ?? ChatProfileStore(),
       _archive = archive ?? ChatArchive(),
       _background = background ?? BackgroundMeshService(),
       _requestPermissions = requestPermissions ?? _askPermissions,
       _mesh =
           mesh ??
           MeshNetwork(
             config: MeshConfig(
               serviceName: 'mesh-demo',
               transports: {
                 TransportType.ble,
                 TransportType.lan,
                 // Direct links between devices of the same platform, with
                 // nothing to set up.
                 TransportType.nearby,
               },
               nearbyConnections: true,
               // Indoors a hop is often only 20-30 m: allow enough of them
               // to cross a large office.
               maxHops: 20,
               networkKey: _demoKey,
               bleContinuousDiscovery: true,
               commandTtl: const Duration(hours: 6),
               strategy: TransportStrategy.maxPerformance,
             ),
           ) {
    wifi = WifiLink(_mesh)..addListener(notifyListeners);
    _subscriptions
      ..add(_mesh.onMessage.listen(_receive))
      ..add(
        _mesh.onNeighborDiscovered.listen((_) {
          if (_disposed) return;
          notifyListeners();
          unawaited(_announce(repeatIfBusy: true));
        }),
      )
      ..add(
        _mesh.onNodeChanged.listen((node) {
          if (_disposed) return;
          if (_peers[node.id] == node.name) return;
          _update(() => _peers[node.id] = node.name);
        }),
      )
      ..add(
        _mesh.onActiveTransportsChanged.listen((transports) {
          if (_disposed) return;
          notifyListeners();
          if (transports.isNotEmpty) unawaited(_announce());
        }),
      )
      ..add(
        MeshNetwork.radioState.listen((radio) {
          if (_disposed) return;
          _update(() => _radio = radio);
          if (radio == RadioState.on) unawaited(_ensureJoined());
        }),
      );
    if (autoInitialize) {
      unawaited(_initialize());
    }
  }

  // Public demo key shared by all installs. Use an out-of-band team key in
  // an app that carries sensitive messages.
  /// Bluetooth alone is enough to run; the rest only adds faster links.
  static Future<bool> _askPermissions() async =>
      await MeshNetwork.requestPermissions(nearby: true) ||
      await MeshNetwork.requestPermissions();

  static final _demoKey = List<int>.generate(32, (i) => i * 37 % 256);

  final MeshNetwork _mesh;
  final ChatArchiveStore _archive;
  final ChatProfileStore _profiles;
  final BackgroundMeshService _background;
  final Future<bool> Function() _requestPermissions;
  final distances = MeshDistances();

  /// Hotspot hosting and joining.
  late final WifiLink wifi;
  bool sharingLocation = false;
  String? locationError;
  late final _historySync = NearbyHistorySync(_mesh);
  bool _disposed = false;

  final _messages = <String, MeshMessage>{};
  final _nearbyMessages = <MeshMessage>[];
  final _directMessages = <String, List<MeshMessage>>{};
  final _statuses = <String, MessageDeliveryStatus>{};
  final _readAckSent = <String>{};
  final _peers = <String, String>{};
  final _unreadCounts = <String?, int>{};
  final _subscriptions = <StreamSubscription<Object?>>[];

  Timer? _heartbeat;
  RadioState? _radio;
  String? _userId;
  String? _displayName;
  String? _peerId;
  bool _inConversationScreen = false;
  bool _appInForeground = true;
  String? _error;
  bool _busy = false;
  bool _profileLoaded = false;
  bool _loadingHistory = false;
  bool _historyReady = false;
  bool _clearingNearby = false;
  int? _nearbyCutoff;
  bool _announcing = false;
  bool _announceAgain = false;
  bool _permissionDenied = false;
  BackgroundMeshStatus _backgroundStatus =
      const BackgroundMeshStatus.unsupported();

  String? get displayName => _displayName;
  String? get userId => _userId;
  String? get peerId => _peerId;
  bool get inConversationScreen => _inConversationScreen;
  String? get error => _error;
  bool get busy => _busy;
  bool get profileLoaded => _profileLoaded;
  bool get needsNameSetup =>
      _profileLoaded && (_displayName == null || _displayName!.trim().isEmpty);
  bool get canClearNearby => _historyReady && !_clearingNearby;
  BackgroundMeshStatus get backgroundStatus => _backgroundStatus;

  bool get isRunning => _mesh.isRunning;
  bool get hasActiveTransport => _mesh.activeTransports.isNotEmpty;
  int get wifiPeerCount => _mesh.lanPeerCount;
  int get meshPeerCount => _mesh.meshPeerCount;

  List<({MeshNode node, int? relayCount, int? rssi})> get meshPeers =>
      _mesh.meshPeers..sort((a, b) {
        final byName = a.node.name.toLowerCase().compareTo(
          b.node.name.toLowerCase(),
        );
        return byName == 0 ? a.node.id.compareTo(b.node.id) : byName;
      });

  bool get permissionDenied => _permissionDenied;
  bool get hasUnreadPeers => _unreadCounts.entries.any(
    (entry) => entry.key != null && entry.value > 0,
  );
  bool isUnread(String peer) => unreadCountFor(peer) > 0;
  int unreadCountFor(String? peer) => _unreadCounts[peer] ?? 0;
  String? peerName(String? peer) => _peers[peer];

  MessageDeliveryStatus statusOf(String messageId) {
    final status = _statuses[messageId] ?? MessageDeliveryStatus.sent;
    // A direct message nobody could take to its recipient yet.
    return status == MessageDeliveryStatus.sent &&
            _messages[messageId]?.targetId != null &&
            _mesh.isWaiting(messageId)
        ? MessageDeliveryStatus.sending
        : status;
  }

  /// The one thing the user must fix before devices can connect, if any.
  ConnectionProblem? get connectionProblem {
    if (_permissionDenied) return ConnectionProblem.permission;
    return switch (_radio) {
      RadioState.off => ConnectionProblem.bluetoothOff,
      RadioState.unauthorized => ConnectionProblem.permission,
      _ => null,
    };
  }

  /// Android can turn Bluetooth on from here; iOS leaves it to the user.
  bool get canFixConnection =>
      _permissionDenied || defaultTargetPlatform == TargetPlatform.android;

  void fixConnection() {
    if (_permissionDenied) {
      retryPermission();
    } else {
      unawaited(MeshNetwork.requestBluetoothOn());
    }
  }

  MeshMessage? get lastNearbyMessage =>
      _nearbyMessages.isEmpty ? null : _nearbyMessages.first;

  List<MeshMessage> conversationMessagesFor(String? peer) {
    if (peer == null) return List.unmodifiable(_nearbyMessages);
    final list = _directMessages[peer];
    return list == null ? const [] : List.unmodifiable(list);
  }

  List<MeshMessage> get conversationMessages =>
      conversationMessagesFor(_peerId);

  List<MapEntry<String, String>> get peers =>
      _peers.entries.where((peer) => peer.key != _userId).toList()
        ..sort((a, b) => a.value.compareTo(b.value));

  /// Direct conversations ordered by latest activity, then online status, then name.
  List<DirectChatSummary> get directChatSummaries {
    final activeById = {for (final p in _mesh.meshPeers) p.node.id: p};
    final knownIds = <String>{
      ..._peers.keys.where((id) => id != _userId),
      ...activeById.keys.where((id) => id != _userId),
    };
    final summaries = <DirectChatSummary>[];
    for (final id in knownIds) {
      final list = _directMessages[id];
      final last = list == null || list.isEmpty ? null : list.first;
      final active = activeById[id];
      final name = active?.node.name ?? _peers[id] ?? 'Peer';
      summaries.add(
        DirectChatSummary(
          peerId: id,
          name: name,
          lastMessage: last,
          lastStatus: last != null && last.senderId == _userId
              ? statusOf(last.id)
              : null,
          unreadCount: unreadCountFor(id),
          isOnline: active != null,
          relayCount: active?.relayCount,
          rssi: active?.rssi,
        ),
      );
    }
    summaries.sort((a, b) {
      final aTime = a.lastMessage?.createdAt;
      final bTime = b.lastMessage?.createdAt;
      if (aTime != null && bTime != null) {
        final byTime = bTime.compareTo(aTime);
        if (byTime != 0) return byTime;
      } else if (aTime != null || bTime != null) {
        return aTime != null ? -1 : 1;
      }
      if (a.isOnline != b.isOnline) return a.isOnline ? -1 : 1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return summaries;
  }

  void openConversation(String? peer) {
    _peerId = peer;
    _inConversationScreen = true;
    _unreadCounts.remove(peer);
    _error = null;
    notifyListeners();
    if (_appInForeground) {
      unawaited(_sendPendingReadAcks(peer));
    }
  }

  void exitConversation() {
    if (!_inConversationScreen && _peerId == null) return;
    _inConversationScreen = false;
    _peerId = null;
    _error = null;
    notifyListeners();
  }

  void selectConversation(String? peer) => openConversation(peer);

  void setAppForeground(bool foreground) {
    if (_appInForeground == foreground) return;
    _appInForeground = foreground;
    if (foreground) {
      resumeDiscovery();
      unawaited(refreshBackgroundStatus());
      if (_inConversationScreen) {
        _unreadCounts.remove(_peerId);
        unawaited(_sendPendingReadAcks(_peerId));
      }
    }
  }

  bool fitsMessage(String text) =>
      utf8.encode(jsonEncode(text)).length + 1024 <=
      _mesh.config.maxPayloadBytes;

  Future<MeshMessage> sendText(String text, {String? targetId}) async {
    final message = await _mesh.sendText(
      text,
      targetId: targetId,
      waitForTransport: false,
    );
    if (!_disposed && !_statuses.containsKey(message.id)) {
      _statuses[message.id] = MessageDeliveryStatus.sent;
      notifyListeners();
    }
    return message;
  }

  void reportError(String? error) => _update(() => _error = error);

  void retryPermission() {
    _update(() => _permissionDenied = false);
    unawaited(_ensureJoined());
  }

  Future<void> refreshBackgroundStatus() async {
    final status = await _background.getStatus();
    if (_disposed) return;
    if (status != _backgroundStatus) {
      _update(() => _backgroundStatus = status);
    }
  }

  Future<void> requestBackgroundAccess() async {
    var status = await _background.requestPermissions();
    if (_disposed) return;
    if (_mesh.isRunning) {
      await _background.startService();
      status = await _background.getStatus();
    }
    if (!_disposed) _update(() => _backgroundStatus = status);
    if (status.needsBatteryExemption) {
      await _background.requestBatteryOptimizationExemption();
      await refreshBackgroundStatus();
    }
  }

  Future<void> requestBatteryExemption() async {
    await _background.requestBatteryOptimizationExemption();
    await refreshBackgroundStatus();
  }

  Future<bool> clearNearby() async {
    if (!canClearNearby) return false;
    _update(() => _clearingNearby = true);
    try {
      final cutoff = await _archive.clearNearby(DateTime.now());
      if (_disposed) return false;
      _update(() {
        _nearbyCutoff = cutoff;
        final removedIds = <String>[];
        _messages.removeWhere((id, message) {
          final cleared = ChatArchive.isCleared(message, cutoff);
          if (cleared) removedIds.add(id);
          return cleared;
        });
        for (final id in removedIds) {
          _statuses.remove(id);
          _readAckSent.remove(id);
        }
        _nearbyMessages.removeWhere(
          (message) => ChatArchive.isCleared(message, cutoff),
        );
        _unreadCounts.remove(null);
        _error = null;
      });
      return true;
    } catch (_) {
      if (!_disposed) reportError('Could not clear Nearby Chat.');
      return false;
    } finally {
      if (!_disposed) _update(() => _clearingNearby = false);
    }
  }

  void _mergeHistory(List<MeshMessage> messages) {
    if (_disposed) return;
    final added = <MeshMessage>[];
    final syncedReadIds = <String>{};
    for (final message in messages) {
      if (_remember(message)) {
        added.add(message);
        if (message.senderId != _userId) {
          _readAckSent.add(message.id);
          syncedReadIds.add(message.id);
        }
      }
    }
    if (added.isEmpty) return;
    notifyListeners();
    unawaited(_saveHistory(added, readAckSent: syncedReadIds));
  }

  Future<void> _initialize() async {
    await _loadHistory();
    if (_disposed) return;
    unawaited(refreshBackgroundStatus());
    if (!needsNameSetup) {
      await _ensureJoined();
    }
  }

  Future<void> _loadHistory() async {
    if (_loadingHistory) return;
    _loadingHistory = true;
    try {
      final profile = await _profiles.load();
      if (_disposed) return;
      _update(() {
        _userId = profile.id;
        _displayName = profile.name;
        _profileLoaded = true;
      });
      final history = await _mesh.getMessages(
        limit: 1000,
        types: [MessageType.text],
      );
      final archived = await _archive.load();
      final nodes = await _mesh.getNodes();
      if (_disposed) return;
      final migrated = <MeshMessage>[];
      _update(() {
        _error = null;
        for (final node in nodes) {
          _peers.putIfAbsent(node.id, () => node.name);
        }
        _nearbyCutoff = archived.cutoff;
        _historyReady = true;
        _statuses.addAll(archived.statuses);
        _readAckSent.addAll(archived.readAckSent);
        for (final message in archived.messages) {
          _remember(message, sortNow: false);
        }
        for (final message in history.reversed) {
          if (_remember(message, sortNow: false)) migrated.add(message);
        }
        _nearbyMessages.sort(_compareMessagesDesc);
        for (final list in _directMessages.values) {
          list.sort(_compareMessagesDesc);
        }
      });
      if (migrated.isNotEmpty) {
        final legacyRead = {
          for (final m in migrated)
            if (m.senderId != _userId) m.id,
        };
        _readAckSent.addAll(legacyRead);
        await _archive.save(
          migrated,
          statuses: _statuses,
          readAckSent: legacyRead,
        );
      }
    } catch (_) {
      if (_disposed) return;
      _update(() {
        _profileLoaded = true;
        _error ??= 'Could not load local chat data.';
      });
    } finally {
      _loadingHistory = false;
    }
  }

  void _receive(MeshMessage message) {
    if (_disposed) return;
    switch (message.type) {
      case MessageType.presence:
        if (message.senderId != _userId && message.hopCount == 0) {
          unawaited(
            _historySync.request(
              message.senderId,
              _nearbyMessages,
              after: _nearbyCutoff,
            ),
          );
        }
      case MessageType.command:
        if (message.isBroadcast) {
          wifi.handle(message);
          return;
        }
        if (message.senderId != _userId && message.targetId == _userId) {
          final receipt = MessageReceipts.decode(message.payload);
          if (receipt != null) {
            _applyReceipt(message.senderId, receipt.status, receipt.ids);
            return;
          }
          unawaited(
            _historySync.handle(message, _nearbyMessages, _mergeHistory),
          );
        }
      case MessageType.sharedPosition:
        distances.update(message, DateTime.now());
        notifyListeners();
      case MessageType.text:
        if (_remember(message)) {
          final mine = message.senderId == _userId;
          final conversationKey = message.isBroadcast ? null : message.senderId;
          if (mine) {
            _statuses.putIfAbsent(message.id, () => MessageDeliveryStatus.sent);
            notifyListeners();
            unawaited(_saveHistory([message]));
          } else if (_isConversationVisible(message)) {
            _readAckSent.add(message.id);
            notifyListeners();
            unawaited(_saveHistory([message], readAckSent: {message.id}));
            unawaited(
              _sendAck(
                targetId: message.senderId,
                status: MessageDeliveryStatus.read,
                messageIds: [message.id],
              ),
            );
          } else {
            _update(() {
              _unreadCounts[conversationKey] =
                  (_unreadCounts[conversationKey] ?? 0) + 1;
            });
            unawaited(_saveHistory([message]));
            unawaited(
              _sendAck(
                targetId: message.senderId,
                status: MessageDeliveryStatus.delivered,
                messageIds: [message.id],
              ),
            );
          }
        }
      default:
        break;
    }
  }

  bool _isConversationVisible(MeshMessage message) {
    if (!_appInForeground || !_inConversationScreen) return false;
    if (message.isBroadcast) return _peerId == null;
    return _peerId == message.senderId && message.targetId == _userId;
  }

  void _applyReceipt(
    String ackSenderId,
    MessageDeliveryStatus incoming,
    List<String> ids,
  ) {
    final localUserId = _userId;
    if (localUserId == null) return;
    final updates = <String, MessageDeliveryStatus>{};
    for (final id in ids) {
      final message = _messages[id];
      if (message == null ||
          !MessageReceipts.canAck(
            message,
            localUserId: localUserId,
            ackSenderId: ackSenderId,
          )) {
        continue;
      }
      final current = _statuses[id] ?? MessageDeliveryStatus.sent;
      final merged = MessageReceipts.merge(current, incoming);
      if (merged != current) {
        _statuses[id] = merged;
        updates[id] = merged;
      }
    }
    if (updates.isEmpty) return;
    notifyListeners();
    unawaited(_archive.updateStatuses(updates));
  }

  Future<void> _sendPendingReadAcks(String? peer) async {
    if (!_mesh.isRunning || _userId == null) return;
    final list = peer == null
        ? _nearbyMessages
        : (_directMessages[peer] ?? const []);
    final bySender = <String, List<String>>{};
    final newlyAcked = <String>[];
    for (final message in list) {
      if (message.senderId == _userId || _readAckSent.contains(message.id)) {
        continue;
      }
      _readAckSent.add(message.id);
      newlyAcked.add(message.id);
      bySender.putIfAbsent(message.senderId, () => []).add(message.id);
    }
    if (newlyAcked.isEmpty) return;
    unawaited(_archive.markReadAckSent(newlyAcked));
    for (final entry in bySender.entries) {
      await _sendAck(
        targetId: entry.key,
        status: MessageDeliveryStatus.read,
        messageIds: entry.value,
      );
    }
  }

  Future<void> _sendAck({
    required String targetId,
    required MessageDeliveryStatus status,
    required List<String> messageIds,
  }) async {
    if (!_mesh.isRunning || messageIds.isEmpty) return;
    for (final batch in MessageReceipts.encodeBatches(
      status: status,
      messageIds: messageIds,
    )) {
      try {
        await _mesh.sendCommand(
          batch,
          targetId: targetId,
          priority: MessagePriority.high,
          waitForTransport: true,
        );
      } catch (_) {
        // Mesh router queues or drops cleanly when shutting down.
      }
    }
  }

  Future<void> shareLocation() async {
    if (sharingLocation || !_mesh.isRunning) return;
    _update(() {
      sharingLocation = true;
      locationError = null;
    });
    try {
      var permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
      }
      if (_disposed) return;
      if (permission != LocationPermission.always &&
          permission != LocationPermission.whileInUse) {
        _update(
          () => locationError =
              'Allow location access in Settings to share your position.',
        );
        return;
      }
      final position = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
          timeLimit: Duration(seconds: 15),
        ),
      );
      if (_disposed) return;
      await _mesh.sharePosition(
        latitude: position.latitude,
        longitude: position.longitude,
        accuracyMeters: position.accuracy,
      );
    } catch (_) {
      if (!_disposed) {
        _update(
          () => locationError =
              'Could not share your location. Check that Location Services is on.',
        );
      }
    } finally {
      if (!_disposed) _update(() => sharingLocation = false);
    }
  }

  Future<void> _saveHistory(
    List<MeshMessage> messages, {
    Set<String> readAckSent = const {},
  }) async {
    try {
      await _archive.save(
        messages,
        statuses: _statuses,
        readAckSent: readAckSent,
      );
    } catch (_) {
      if (!_disposed) _update(() => _error = 'Could not save chat history.');
    }
  }

  static int _compareMessagesDesc(MeshMessage a, MeshMessage b) {
    final byTime = b.createdAt.compareTo(a.createdAt);
    return byTime == 0 ? b.id.compareTo(a.id) : byTime;
  }

  static void _insertDesc(List<MeshMessage> list, MeshMessage message) {
    if (list.isEmpty || _compareMessagesDesc(message, list.first) <= 0) {
      list.insert(0, message);
      return;
    }
    var low = 0;
    var high = list.length;
    while (low < high) {
      final mid = (low + high) >> 1;
      if (_compareMessagesDesc(message, list[mid]) <= 0) {
        high = mid;
      } else {
        low = mid + 1;
      }
    }
    list.insert(low, message);
  }

  bool _remember(MeshMessage message, {bool sortNow = true}) {
    final mine = message.senderId == _userId;
    if (ChatArchive.isCleared(message, _nearbyCutoff) ||
        (!message.isBroadcast && !mine && message.targetId != _userId) ||
        _messages.containsKey(message.id)) {
      return false;
    }
    _messages[message.id] = message;
    if (message.isBroadcast) {
      if (sortNow) {
        _insertDesc(_nearbyMessages, message);
      } else {
        _nearbyMessages.add(message);
      }
    } else {
      final conversationPeer = mine ? message.targetId! : message.senderId;
      final list = _directMessages.putIfAbsent(conversationPeer, () => []);
      if (sortNow) {
        _insertDesc(list, message);
      } else {
        list.add(message);
      }
    }
    if (!mine && message.senderName.trim().isNotEmpty) {
      _peers[message.senderId] = message.senderName;
    }
    final target = message.targetId;
    if (mine && target != null) {
      _peers.putIfAbsent(
        target,
        () => 'Peer ${target.substring(0, min(6, target.length))}',
      );
    }
    return true;
  }

  void resumeDiscovery() {
    if (_mesh.isRunning) {
      _mesh.refreshDiscovery();
      unawaited(_announce());
    } else if (!needsNameSetup) {
      unawaited(_ensureJoined());
    }
  }

  Future<void> _ensureJoined() async {
    final userId = _userId;
    final name = _displayName;
    if (_disposed ||
        _busy ||
        _loadingHistory ||
        _permissionDenied ||
        _mesh.isRunning ||
        userId == null ||
        name == null ||
        name.trim().isEmpty) {
      return;
    }
    _update(() => _busy = true);
    try {
      if (!await _requestPermissions()) {
        if (!_disposed) _update(() => _permissionDenied = true);
        return;
      }
      if (_disposed) return;
      await _mesh.start(userId: userId, userName: name);
      if (_disposed) return;
      notifyListeners();
      final bgStatus = await _background.requestPermissions();
      await _background.startService();
      final updatedBg = await _background.getStatus();
      if (_disposed) return;
      _backgroundStatus = updatedBg.supported ? updatedBg : bgStatus;
      _heartbeat = Timer.periodic(const Duration(seconds: 30), (_) {
        if (_disposed) return;
        notifyListeners();
        unawaited(_announce());
      });
      unawaited(_announce());
    } catch (_) {
      if (!_disposed) _update(() => _error = 'Could not start the mesh.');
    } finally {
      if (!_disposed) _update(() => _busy = false);
    }
  }

  Future<void> _announce({bool repeatIfBusy = false}) async {
    if (!_mesh.isRunning || _mesh.activeTransports.isEmpty) return;
    if (_announcing) {
      if (repeatIfBusy) _announceAgain = true;
      return;
    }
    _announcing = true;
    try {
      await _mesh.announcePresence(relay: true);
    } catch (_) {
      // The heartbeat retries when the radio is available.
    } finally {
      _announcing = false;
      if (!_disposed && _announceAgain) {
        _announceAgain = false;
        unawaited(_announce());
      }
    }
  }

  Future<bool> saveInitialName(String rawName) async {
    final trimmed = rawName.trim();
    if (_disposed || trimmed.isEmpty || trimmed.length > 128) return false;
    try {
      await _profiles.saveName(trimmed);
      if (_disposed) return false;
      _update(() {
        _displayName = trimmed;
        _error = null;
      });
      unawaited(_ensureJoined());
      return true;
    } catch (_) {
      if (!_disposed) {
        _update(() => _error = 'Could not save your display name.');
      }
      return false;
    }
  }

  Future<void> rename(String updated) async {
    final trimmed = updated.trim();
    if (_disposed ||
        trimmed.isEmpty ||
        trimmed == _displayName ||
        trimmed.length > 128) {
      return;
    }
    try {
      await _profiles.saveName(trimmed);
      if (_disposed) return;
      _update(() => _displayName = trimmed);
      if (_mesh.isRunning) {
        _mesh.updateUserName(trimmed);
        unawaited(_announce(repeatIfBusy: true));
      } else {
        unawaited(_ensureJoined());
      }
    } catch (_) {
      if (!_disposed) {
        _update(() => _error = 'Could not save your display name.');
      }
    }
  }

  String get connectionStatus {
    if (_busy) return 'Starting…';
    final count = meshPeerCount;
    if (count > 0) {
      return count == 1
          ? 'Connected to 1 device'
          : 'Connected to $count devices';
    }
    return switch (connectionProblem) {
      ConnectionProblem.permission => 'Allow Bluetooth to connect',
      ConnectionProblem.bluetoothOff => 'Bluetooth is off',
      null =>
        hasActiveTransport
            ? 'Looking for nearby devices…'
            : _radio == RadioState.unavailable
            ? 'Bluetooth unavailable'
            : 'Starting…',
    };
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _heartbeat?.cancel();
    for (final subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    wifi
      ..removeListener(notifyListeners)
      ..dispose();
    unawaited(_background.stopService());
    unawaited(_mesh.dispose());
    unawaited(_archive.close());
    super.dispose();
  }

  void _update(VoidCallback change) {
    change();
    notifyListeners();
  }
}
