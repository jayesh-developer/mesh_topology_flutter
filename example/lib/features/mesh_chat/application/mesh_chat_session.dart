import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:mesh_topology_flutter/mesh_topology_flutter.dart';
import 'package:geolocator/geolocator.dart';

import '../data/chat_archive.dart';
import '../data/chat_profile.dart';
import 'app_log.dart';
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

/// A message on its way, with when to try it again.
class _Unconfirmed {
  _Unconfirmed(this.message, [Iterable<String> expected = const []])
    : expected = expected.toSet(),
      next = DateTime.now().add(const Duration(seconds: 15));

  final MeshMessage message;

  /// Who was in the mesh when it was sent, and who has it for certain.
  final Set<String> expected;
  final confirmedBy = <String>{};
  DateTime next;
  int tries = 0;
  bool logged = false;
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
    AppLog? log,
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
               // TEST BUILDS ONLY: without a networkKey chats are readable by
               // anyone in range. Before a release set a private key and
               // correct ITSAppUsesNonExemptEncryption in Info.plist.
               bleContinuousDiscovery: true,
               commandTtl: const Duration(hours: 6),
               strategy: TransportStrategy.maxPerformance,
             ),
           ) {
    this.log =
        log ??
        AppLog(
          nameOf: (peer) => _peers[_mesh.userIdOf(peer) ?? peer],
          file: AppLog.defaultFile,
        );
    wifi = WifiLink(_mesh)..addListener(_onWifiChanged);
    _subscriptions
      ..add(_mesh.onMessage.listen(_receive))
      ..add(_mesh.onResent.listen(_confirmAgain))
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
          if (radio != RadioState.on && radio != _radio) {
            this.log.add('Bluetooth', switch (radio) {
              RadioState.off => 'Bluetooth is off',
              RadioState.unauthorized => 'Bluetooth is not allowed in Settings',
              _ => 'Bluetooth is unavailable',
            }, isFailure: true);
          }
          _update(() => _radio = radio);
          if (radio == RadioState.on) unawaited(_ensureJoined());
        }),
      );
    if (autoInitialize) {
      unawaited(_initialize());
    }
  }

  /// Bluetooth alone is enough to run; the rest only adds faster links.
  static Future<bool> _askPermissions() async =>
      await MeshNetwork.requestPermissions(nearby: true) ||
      await MeshNetwork.requestPermissions();

  final MeshNetwork _mesh;
  final ChatArchiveStore _archive;
  final ChatProfileStore _profiles;
  final BackgroundMeshService _background;
  final Future<bool> Function() _requestPermissions;
  final distances = MeshDistances();

  /// Failures and events, for the Logs screen.
  late final AppLog log;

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
  Timer? _monitor;
  List<MeshLink> _links = const [];

  /// Names of the devices in the mesh when last checked.
  Map<String, String> _present = const {};

  /// Messages sent from here that nobody has confirmed yet.
  final _unconfirmed = <String, _Unconfirmed>{};

  /// Direct messages that stay unconfirmed after several tries.
  final _notDelivered = <String>{};
  static const _triesBeforeFailed = 3;
  static const _maxTries = 10;
  static const _confirmWithin = Duration(seconds: 60);
  String? _loggedWifiError;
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

  /// Every direct link between devices of the mesh.
  List<MeshLink> get meshLinks => _links;

  /// What links this device to [peer] directly right now.
  Set<TransportType> linksTo(String peer) => {
    for (final link in _links)
      if (link.touches(peer) && link.touches(_userId ?? '')) ...link.transports,
  };

  /// How many devices this one is linked to over [test]'s transports.
  int linkCount(bool Function(TransportType type) test) => _links
      .where((l) => l.touches(_userId ?? '') && l.transports.any(test))
      .length;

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
    _unconfirmed[message.id] = _Unconfirmed(message, _present.keys);
    if (!_disposed && !_statuses.containsKey(message.id)) {
      _statuses[message.id] = MessageDeliveryStatus.sent;
      notifyListeners();
    }
    return message;
  }

  /// Repeats what was not confirmed: direct messages after 15 s, 30 s, then
  /// every minute, Nearby Chat up to three times while someone who was there
  /// has not confirmed. Logs what stays unsent.
  void _checkUnconfirmed(Set<String> present) {
    final now = DateTime.now();
    _unconfirmed.removeWhere((id, entry) {
      final message = entry.message;
      final target = message.targetId;
      if (target == null) return _checkNearby(entry, present, now);
      if (_isConfirmed(id)) return true;
      final to = _peers[target] ?? 'a device';
      if (!entry.logged && now.difference(message.createdAt) > _confirmWithin) {
        entry.logged = true;
        log.add(
          'Message',
          present.contains(target)
              ? 'Message to $to was sent, but nobody confirmed it after '
                    '${_confirmWithin.inSeconds} seconds'
              : 'Message to $to is still waiting: no route to that device',
          isFailure: true,
        );
      }
      if (message.isExpiredAt(now)) {
        _notDelivered.add(id);
        log.add(
          'Message',
          'Message to $to expired undelivered',
          isFailure: true,
        );
        return true;
      }
      // Without a route the message waits in the mesh queue instead.
      if (!present.contains(target) || now.isBefore(entry.next)) return false;
      if (entry.tries >= _triesBeforeFailed) _notDelivered.add(id);
      if (entry.tries >= _maxTries) return true;
      _resend(entry);
      return false;
    });
  }

  /// Returns whether nothing more is to be done for a Nearby Chat message.
  bool _checkNearby(_Unconfirmed entry, Set<String> present, DateTime now) {
    final id = entry.message.id;
    if (!_messages.containsKey(id) || entry.message.isExpiredAt(now)) {
      return true;
    }
    if (now.isBefore(entry.next)) return false;
    // Devices that join later catch up by themselves.
    final missing = entry.expected
        .difference(entry.confirmedBy)
        .intersection(present);
    if (missing.isEmpty) {
      return entry.confirmedBy.isNotEmpty || entry.expected.isEmpty;
    }
    if (entry.tries < _triesBeforeFailed) {
      _resend(entry);
      return false;
    }
    if (entry.confirmedBy.isEmpty) _notDelivered.add(id);
    log.add(
      'Message',
      'Nearby Chat message not confirmed by '
          '${missing.map((p) => _peers[p] ?? 'a device').join(', ')}',
      isFailure: true,
    );
    return true;
  }

  bool _isConfirmed(String id) =>
      (_statuses[id] ?? MessageDeliveryStatus.sent).index >
      MessageDeliveryStatus.sent.index;

  void _resend(_Unconfirmed entry) {
    entry.tries++;
    entry.next = DateTime.now().add(
      entry.tries == 1
          ? const Duration(seconds: 30)
          : const Duration(minutes: 1),
    );
    log.add(
      'Message',
      'Sending again to ${entry.message.isBroadcast ? 'Nearby Chat' : _peers[entry.message.targetId] ?? 'a device'} '
          '(try ${entry.tries + 1})',
    );
    unawaited(_mesh.resend(entry.message));
  }

  /// Whether the message [id] could not be delivered so far.
  bool isNotDelivered(String id) => _notDelivered.contains(id);

  /// Whether the user can send the undelivered message [id] again.
  bool canRetry(String id) =>
      isNotDelivered(id) && !(_messages[id]?.isExpired ?? true);

  void retryMessage(String id) {
    final message = _messages[id];
    if (message == null || !canRetry(id)) return;
    _notDelivered.remove(id);
    _resend(
      _unconfirmed[id] = _Unconfirmed(message, _present.keys)..logged = true,
    );
    notifyListeners();
  }

  bool _reconnecting = false;
  bool get reconnecting => _reconnecting;

  /// Restarts every link. Waiting messages are kept.
  Future<void> reconnect() async {
    if (_reconnecting || !_mesh.isRunning) return;
    _update(() => _reconnecting = true);
    try {
      await _mesh.reconnect();
      if (!_disposed) await _announce(repeatIfBusy: true);
    } finally {
      if (!_disposed) _update(() => _reconnecting = false);
    }
  }

  void reportError(String? error) {
    if (error != null) log.add('App', error, isFailure: true);
    _update(() => _error = error);
  }

  void _onWifiChanged() {
    final error = wifi.error;
    if (error != null && error != _loggedWifiError) {
      log.add('Hotspot', error, isFailure: true);
    }
    _loggedWifiError = error;
    notifyListeners();
  }

  /// Notices what no event tells: links, devices that came or left, and
  /// messages that stay unconfirmed.
  Future<void> _check() async {
    final links = await _mesh.topology();
    if (_disposed) return;
    final present = {for (final p in _mesh.meshPeers) p.node.id: p.node.name};
    for (final MapEntry(key: id, value: name) in present.entries) {
      if (!_present.containsKey(id)) log.add('Mesh', '$name joined the mesh');
    }
    for (final MapEntry(key: id, value: name) in _present.entries) {
      if (!present.containsKey(id)) {
        log.add('Mesh', '$name is no longer reachable', isFailure: true);
      }
    }
    _present = present;
    _checkUnconfirmed(present.keys.toSet());
    _update(() => _links = links);
  }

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
          // Sent before the app was closed and still not confirmed.
          for (final message in list) {
            if (message.senderId == _userId &&
                !message.isExpired &&
                !_isConfirmed(message.id)) {
              _unconfirmed[message.id] = _Unconfirmed(message);
            }
          }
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
      log.add('App', 'Could not load local chat data', isFailure: true);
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

  /// The sender did not get our confirmation.
  void _confirmAgain(MeshMessage message) {
    if (_disposed || message.type != MessageType.text) return;
    unawaited(
      _sendAck(
        targetId: message.senderId,
        status: _readAckSent.contains(message.id)
            ? MessageDeliveryStatus.read
            : MessageDeliveryStatus.delivered,
        messageIds: [message.id],
      ),
    );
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
      _unconfirmed[id]?.confirmedBy.add(ackSenderId);
      final current = _statuses[id] ?? MessageDeliveryStatus.sent;
      final merged = MessageReceipts.merge(current, incoming);
      if (merged != current) {
        _statuses[id] = merged;
        updates[id] = merged;
      }
    }
    if (updates.isEmpty) return;
    _notDelivered.removeAll(updates.keys);
    // One reader of Nearby Chat does not mean everyone has the message.
    _mesh.confirmDelivered(
      updates.keys.where((id) => _messages[id]?.targetId != null),
    );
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
      if (!_disposed) reportError('Could not save chat history.');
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
        log.add(
          'App',
          'Permission to find devices was denied',
          isFailure: true,
        );
        if (!_disposed) _update(() => _permissionDenied = true);
        return;
      }
      if (_disposed) return;
      await _mesh.start(userId: userId, userName: name);
      if (_disposed) return;
      notifyListeners();
      // Before anything that may wait for the user.
      _heartbeat = Timer.periodic(const Duration(seconds: 30), (_) {
        if (_disposed) return;
        notifyListeners();
        unawaited(_announce());
      });
      _monitor = Timer.periodic(
        const Duration(seconds: 3),
        (_) => unawaited(_check()),
      );
      unawaited(_announce());
      final bgStatus = await _background.requestPermissions();
      await _background.startService();
      final updatedBg = await _background.getStatus();
      if (_disposed) return;
      _backgroundStatus = updatedBg.supported ? updatedBg : bgStatus;
    } catch (_) {
      if (!_disposed) reportError('Could not start the mesh.');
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
    _monitor?.cancel();
    for (final subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    wifi
      ..removeListener(_onWifiChanged)
      ..dispose();
    log.dispose();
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
