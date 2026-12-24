import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';

import '../config.dart';
import '../logger.dart';
import '../models/device_sighting.dart';
import '../models/enums.dart';
import '../models/mesh_message.dart';
import '../protocol/codec.dart';
import '../protocol/frame.dart';
import '../protocol/peer_token.dart';
import 'radio_queue.dart';
import 'transport.dart';

/// BLE transport.
///
/// - **Central** (scan + GATT client, via `flutter_blue_plus`): finds peers
///   of this network and writes frames to them in MTU-sized chunks.
/// - **Peripheral** (advertising + GATT server, native code behind the
///   `flutter_mesh_network/ble` channel): announces this node's network tag
///   and token and passes every chunk written to it up here, where frames
///   are reassembled per sender. Native code never parses messages.
class BleTransport implements MeshTransport, LinkReporting {
  BleTransport(this._config, this._codec, this._tokens)
      : _serviceGuid = Guid(_config.bleServiceUuid),
        _txGuid = Guid(_config.bleTxCharUuid);

  static const _channel = MethodChannel('flutter_mesh_network/ble');

  static const _adapterSettleDelay = Duration(seconds: 1);
  /// Android-to-iPhone connections often take 5–8 s to establish (the
  /// iPhone's connection parameters are negotiated slowly); a shorter limit
  /// fails them and backs the peer off.
  static const _connectTimeout = Duration(seconds: 10);

  /// iPhones connect within a second or two, or not at all.
  static const _iosConnectTimeout = Duration(seconds: 5);

  /// Outgoing links kept open at most.
  static const _maxLinks = 6;

  /// Connections a phone's radio holds at once, in both directions: links
  /// other phones opened to this one take slots from the same pool.
  static const _radioSlots = 7;

  /// A connect that fails sooner than this was refused, not out of range.
  static const _refusalTime = Duration(seconds: 3);

  /// How long a link limit learnt from a refusal is trusted.
  static const _learntLimitAge = Duration(minutes: 2);

  /// Sightings of one address closer than this are not reported again.
  static const _directSignalAge = Duration(seconds: 10);
  static const _minimumDirectRssi = -75;
  static const _sightingGap = Duration(seconds: 2);

  /// Peers not seen for this long are no longer written to: a connect
  /// attempt to a phone that left costs a full timeout.
  static const _peerTimeout = Duration(minutes: 2);

  /// A peer that failed a write is left alone for a while (doubling up to
  /// [_maxBackoff]); otherwise one unresponsive phone — another network's,
  /// or one with a dead stack — stalls the radio for everyone.
  ///
  /// Kept short: cross-platform links (Android ↔ iOS) fail their first
  /// attempt often (GATT error 133, a peripheral still setting up), and a
  /// long back-off left chat messages waiting for minutes.
  static const _firstBackoff = Duration(seconds: 5);
  static const _maxBackoff = Duration(minutes: 2);

  /// Android allows five scan starts per 30 s; beyond that scans silently
  /// return nothing for a while. Restarts are spaced out and coalesced.
  static const _minScanGap = Duration(seconds: 6);

  static const _maxPeers = 256;
  static const _maxReaders = 64;

  final MeshConfig _config;
  final MeshCodec _codec;
  final PeerTokens _tokens;
  final Guid _serviceGuid;
  final Guid _txGuid;

  final _messages = StreamController<MeshMessage>.broadcast();
  final _sightings = StreamController<PeerSighting>.broadcast();
  final _devices = StreamController<DeviceSighting>.broadcast();
  final _random = Random();

  /// Peers in range by BLE address (addresses rotate; tokens do not).
  final _peers = <String, _Peer>{};

  /// Addresses that failed a write, with the moment they may be tried again.
  final _backoff = <String, _Backoff>{};

  /// Open GATT links by address, kept between messages.
  final _links = <String, _PeerLink>{};

  /// Peers whose fast (unacknowledged) writes failed: written slowly.
  final _slowPeers = <String>{};

  /// Frame reassembly per writing central.
  final _readers = <String, FrameReader>{};

  // Subscribed centrals whose routing token was learned from a mesh frame.
  final _subscribers = <String, String?>{};

  /// Phones connected to this one, with their token once a frame told it.
  final _inbound = <String, String?>{};

  /// Links that fitted when the radio last refused one more (accessories
  /// and other apps take slots this transport cannot see).
  ({int links, DateTime at})? _learntLimit;

  final _radio = RadioQueue();

  /// Bumped by [stop]: work started before it stops at its next await.
  int _generation = 0;

  bool _deviceScan = false;
  bool _urgentDiscovery = false;
  Timer? _scanTimer;
  Timer? _scanRestart;
  DateTime? _lastScanStart;
  StreamSubscription<List<ScanResult>>? _scanSubscription;
  StreamSubscription<BluetoothAdapterState>? _adapterSub;
  BluetoothAdapterState _adapterState = BluetoothAdapterState.unknown;

  /// Discovery is wanted ([start] was called) vs. a scan actually running.
  bool _wantScan = false;
  int _radioBusy = 0;
  bool _serving = false;
  String? _userId;

  // [isActive]'s inputs report every change on [activity].
  bool _scanningNow = false;
  bool get _scanning => _scanningNow;
  set _scanning(bool value) {
    _scanningNow = value;
    _reportActivity();
  }

  bool _advertisingNow = false;
  bool get _advertising => _advertisingNow;
  set _advertising(bool value) {
    _advertisingNow = value;
    _reportActivity();
  }

  final _activity = StreamController<bool>.broadcast();
  bool _wasActive = false;

  void _reportActivity() {
    final now = isActive;
    if (now == _wasActive || _activity.isClosed) return;
    _wasActive = now;
    _activity.add(now);
  }

  // ---------------------------------------------------------------------------
  // MeshTransport
  // ---------------------------------------------------------------------------

  @override
  TransportType get type => TransportType.ble;

  /// Up only while a scan or the advertiser actually runs and the adapter
  /// is on.
  @override
  bool get isActive =>
      (_scanning || _advertising) &&
      FlutterBluePlus.adapterStateNow == BluetoothAdapterState.on;

  @override
  Stream<bool> get activity => _activity.stream;

  @override
  Stream<MeshMessage> get messages => _messages.stream;

  @override
  Stream<PeerSighting> get sightings => _sightings.stream;

  /// Every advertisement while [setDeviceScan] is on (victim-device sweeps).
  Stream<DeviceSighting> get devices => _devices.stream;

  @override
  Future<bool> start({
    required String userId,
    required String userName,
    double? latitude,
    double? longitude,
  }) async {
    try {
      if (!await FlutterBluePlus.isSupported) {
        MeshLogger.error('BLE', 'Not supported on this device');
        return false;
      }
    } catch (e) {
      MeshLogger.error('BLE', 'BLE unavailable (${e.runtimeType})');
      return false;
    }
    _userId = userId;
    _channel.setMethodCallHandler(_onNative);

    // Advertising and the GATT server die with the adapter and never come
    // back on their own (airplane mode, manual toggle): watch the adapter
    // and re-establish them.
    _adapterSub ??= FlutterBluePlus.adapterState.listen(_onAdapterState,
        onError: (Object e) => MeshLogger.error(
            'BLE', 'Adapter state unavailable (${e.runtimeType})'));

    await _startScanning();
    await _startPeripheral();
    MeshLogger.ble('BLE active (scan: $_scanning, advertise: $_advertising)');
    return isActive;
  }

  /// See `MeshNetwork.requestPermissions`.
  static Future<bool> requestPermissions({bool nearby = false}) async {
    try {
      return await _channel
              .invokeMethod<bool>('requestPermissions', {'nearby': nearby}) ??
          false;
    } on MissingPluginException {
      return true; // no native side (tests, desktop): nothing to ask for
    } catch (e) {
      MeshLogger.error('BLE', 'Permission request failed (${e.runtimeType})');
      return false;
    }
  }

  @override
  Future<Set<String>> linkedPeers() async => {
        ..._links.keys.map((address) => _peers[address]?.token).nonNulls,
        ..._inbound.values.nonNulls,
      };

  @override
  Future<Set<String>> broadcast(MeshMessage message,
      {Set<String> delivered = const {}, Set<String>? only}) async {
    final now = DateTime.now();
    final targetId = message.targetId;
    final recipient = targetId == null ? null : _tokens.of(targetId);
    if (recipient != null && delivered.contains(recipient)) return const {};
    final route = {for (final id in message.visitedNodes) _tokens.of(id)};
    final targets = [
      for (final e in _peers.entries)
        if ((only == null || only.contains(e.value.token)) &&
            now.difference(e.value.lastSeen) < _peerTimeout &&
            !route.contains(e.value.token) &&
            !delivered.contains(e.value.key(e.key)) &&
            !_backedOff(e.key, now))
          e.key,
    ]..shuffle(_random); // relays reach different peers first: faster spread
    final returnPaths = {
      for (final entry in _subscribers.entries)
        if (entry.value != null &&
            (only == null || only.contains(entry.value)) &&
            !route.contains(entry.value) &&
            !delivered.contains(entry.value))
          entry.key: entry.value!,
    };
    if (targets.isEmpty && returnPaths.isEmpty) return const {};

    final frame = _codec.encode(message, now: now);
    final generation = _generation;
    final accepted = <String>{};
    bool stale() => generation != _generation;

    // Every step is a radio job of its own. Connecting can take seconds and
    // often fails: it goes behind all traffic for peers that are linked
    // already, so one unreachable phone does not hold up the others.
    Future<T> onRadio<T>(Future<T> Function() job, {bool connecting = false}) =>
        _radio.run(
            connecting && message.priority != MessagePriority.critical
                ? message.priority.index - MessagePriority.values.length
                : message.priority.index,
            () => _withScanPaused(job));

    Future<bool> connectAndSend(String address) => onRadio(() async {
          final token = _peers[address]?.token;
          // Things change while this waits: another message may have found
          // the peer unreachable, and [delivered] grows when a relayed copy
          // comes back.
          if (stale() ||
              _backedOff(address, DateTime.now()) ||
              accepted.contains(token) ||
              delivered.contains(token)) {
            return false;
          }
          return _sendFrame(address, frame, generation);
        }, connecting: true);

    if (recipient != null) {
      bool hasFreshSignal(_Peer peer) =>
          now.difference(peer.lastSeen) < _directSignalAge && peer.rssi < 0;
      final directPeer = _peers.values
          .where((peer) => peer.token == recipient && hasFreshSignal(peer))
          .firstOrNull;
      if (directPeer == null || directPeer.rssi >= _minimumDirectRssi) {
        final address = targets.where((address) {
          final peer = _peers[address];
          return peer != null &&
              peer.token == recipient &&
              hasFreshSignal(peer) &&
              peer.rssi >= _minimumDirectRssi;
        }).firstOrNull;
        final linked = address != null && _links.containsKey(address);
        // A subscribed link can work even without an advertisement.
        final subscriber = returnPaths.entries
            .where((entry) => entry.value == recipient)
            .firstOrNull;
        if (subscriber != null || linked) {
          final reached = await onRadio(() async {
            if (stale()) return false;
            if (subscriber != null &&
                _subscribers[subscriber.key] == recipient) {
              returnPaths.remove(subscriber.key);
              if (await _sendToSubscriber(subscriber.key, frame)) return true;
            }
            if (!linked || stale()) return false;
            targets.remove(address);
            return _sendFrame(address, frame, generation);
          });
          if (reached) return {recipient};
        }
        // Worth waiting for a new link only when the last one did not fail;
        // otherwise the relays go first.
        if (address != null &&
            targets.contains(address) &&
            !_backoff.containsKey(address)) {
          targets.remove(address);
          if (await connectAndSend(address)) return {recipient};
        }
      }
    }

    // Open links first: those peers get the message at once and relay it
    // while the slower new connections are made.
    final linked = targets.where(_links.containsKey).toList();
    if (returnPaths.isNotEmpty || linked.isNotEmpty) {
      await onRadio(() async {
        for (final entry in returnPaths.entries) {
          if (stale()) return;
          if (_subscribers[entry.key] != entry.value ||
              accepted.contains(entry.value)) {
            continue;
          }
          if (await _sendToSubscriber(entry.key, frame)) {
            accepted.add(entry.value);
          }
        }
        for (final address in linked) {
          if (stale()) return;
          final token = _peers[address]?.token;
          if (accepted.contains(token) || delivered.contains(token)) continue;
          // Lost its link meanwhile: connecting is for the second round.
          if (!_links.containsKey(address)) continue;
          targets.remove(address);
          if (await _sendFrame(address, frame, generation)) {
            accepted.add(_peers[address]?.key(address) ?? '?$address');
          }
        }
      });
    }
    // Peers that failed before are tried last.
    for (final address in [
      ...targets.where((a) => !_backoff.containsKey(a)),
      ...targets.where(_backoff.containsKey),
    ]) {
      if (stale()) break;
      if (await connectAndSend(address)) {
        accepted.add(_peers[address]?.key(address) ?? '?$address');
      }
    }
    return accepted;
  }

  @override
  Future<void> updateLocation(double latitude, double longitude) async {
    // Positions travel inside (sealable) messages, never in advertisements.
  }

  @override
  void setUrgentDiscovery(bool urgent) {
    if (_urgentDiscovery == urgent) return;
    final wasOpen = _keepDiscoveryOpen;
    _urgentDiscovery = urgent;
    if (_wantScan && wasOpen != _keepDiscoveryOpen) _performScan();
  }

  /// Toggles sweep mode: every advertisement — mesh or not — is reported
  /// on [devices], with continuous RSSI updates.
  void setDeviceScan(bool enabled) {
    if (_deviceScan == enabled) return;
    _deviceScan = enabled;
    if (_wantScan) _performScan();
  }

  @override
  Future<void> stop() async {
    _generation++;
    _wantScan = false;
    _scanning = false;
    _scanTimer?.cancel();
    _scanTimer = null;
    _scanRestart?.cancel();
    _scanRestart = null;
    await _scanSubscription?.cancel();
    _scanSubscription = null;
    await _adapterSub?.cancel();
    _adapterSub = null;
    _adapterState = BluetoothAdapterState.unknown;
    _advertising = false;
    _serving = false;
    _urgentDiscovery = false;
    _peers.clear();
    _backoff.clear();
    _readers.clear();
    _subscribers.clear();
    _inbound.clear();
    _learntLimit = null;
    try {
      await FlutterBluePlus.stopScan();
    } catch (_) {}
    await _closeAllLinks();
    try {
      await _channel.invokeMethod<void>('stop');
    } catch (_) {}
    MeshLogger.ble('BLE stopped');
  }

  @override
  Future<void> dispose() async {
    await stop();
    _channel.setMethodCallHandler(null);
    await _messages.close();
    await _sightings.close();
    await _devices.close();
    await _activity.close();
  }

  // ---------------------------------------------------------------------------
  // Central — scanning
  // ---------------------------------------------------------------------------

  void refreshDiscovery() {
    if (_adapterState == BluetoothAdapterState.on) _performScan();
  }

  bool get _keepDiscoveryOpen =>
      _config.bleContinuousDiscovery || _deviceScan || _urgentDiscovery;

  Future<void> _startScanning() async {
    if (_wantScan) return;
    _wantScan = true;
    await _scanNow();
    _scanTimer = Timer.periodic(_config.bleRescanInterval, (_) {
      // A continuous scan (sweep or pending delivery) is left running; a
      // scan that failed to start is tried again.
      if (_scanning && _keepDiscoveryOpen && FlutterBluePlus.isScanningNow) {
        return;
      }
      _performScan();
    });
  }

  /// Starts (or restarts) a scan window, no sooner than [_minScanGap] after
  /// the previous start; several requests in that gap become one.
  void _performScan() {
    if (!_wantScan) return;
    _scanRestart?.cancel();
    final last = _lastScanStart;
    final wait = last == null
        ? Duration.zero
        : _minScanGap - DateTime.now().difference(last);
    if (wait <= Duration.zero) {
      unawaited(_scanNow());
    } else {
      _scanRestart = Timer(wait, () => unawaited(_scanNow()));
    }
  }

  /// Returns whether a scan is running afterwards.
  Future<bool> _scanNow() async {
    // Radio work in progress: its finally re-arms discovery.
    if (!_wantScan || _radioBusy > 0) return _scanning;
    // Started again once Bluetooth is back on.
    if (_adapterState == BluetoothAdapterState.off) return false;
    final generation = _generation;
    _lastScanStart = DateTime.now();
    try {
      await FlutterBluePlus.stopScan();
      await _scanSubscription?.cancel();
      if (generation != _generation) return false;
      _scanSubscription = FlutterBluePlus.onScanResults.listen(
        (results) {
          for (final r in results) {
            _onScanResult(r);
          }
        },
        onError: (Object e) {
          _scanning = false;
          MeshLogger.error('BLE', 'Scan failed (${e.runtimeType})');
        },
      );
      // Discovery normally uses cheap windows. Sweeps and undelivered
      // traffic keep the radio open: a peer must be caught the moment it
      // appears, not at the next window.
      await FlutterBluePlus.startScan(
        // A service filter keeps Android scanning with the screen off;
        // sweeps need everything.
        withServices: _deviceScan ? const [] : [_serviceGuid],
        timeout: _keepDiscoveryOpen ? null : _config.bleScanDuration,
        continuousUpdates: _deviceScan || _config.bleContinuousDiscovery,
        oneByOne: true,
      );
      if (generation != _generation) {
        await FlutterBluePlus.stopScan();
        return false;
      }
      _scanning = true;
    } catch (e) {
      _scanning = false;
      MeshLogger.error('BLE', 'Scan start failed (${e.runtimeType})');
    }
    return _scanning;
  }

  void _onScanResult(ScanResult result) {
    final adv = result.advertisementData;
    final serviceData = adv.serviceData[_serviceGuid];
    final parsed =
        PeerTokens.parse(name: adv.advName, serviceData: serviceData);
    final isPeer = adv.serviceUuids.contains(_serviceGuid) ||
        serviceData != null ||
        parsed != null;
    final address = result.device.remoteId.str;
    final now = DateTime.now();

    if (_deviceScan && !_devices.isClosed) {
      _devices.add(DeviceSighting(
        id: address,
        name: adv.advName,
        rssi: result.rssi,
        isMeshPeer: isPeer,
        timestamp: now,
      ));
    }
    if (!isPeer) return;
    // Another network on the same UUID (another team, another app) is not
    // a peer: writing to it would only feed a black hole.
    if (parsed != null && parsed.net != _tokens.netTag) return;
    final token = parsed?.token;
    if (token != null && token == _tokens.of(_userId ?? '')) return;

    final known = _peers[address];
    if (known != null &&
        known.token == (token ?? known.token) &&
        now.difference(known.lastSeen) < _sightingGap) {
      return;
    }
    if (token != null) {
      // The same phone under a fresh (rotated) address: forget the old one.
      _peers.removeWhere((a, p) => a != address && p.token == token);
    }
    _peers[address] = _Peer(token ?? known?.token, now, result.rssi);
    if (_peers.length > _maxPeers) _prunePeers(now);
    if (!_sightings.isClosed) {
      _sightings.add(PeerSighting(
        transport: TransportType.ble,
        token: token ?? known?.token ?? '?$address',
        rssi: result.rssi,
      ));
    }
  }

  void _prunePeers(DateTime now) {
    _peers.removeWhere((_, p) => now.difference(p.lastSeen) >= _peerTimeout);
    _backoff.removeWhere((_, b) => !b.until.isAfter(now));
    while (_peers.length > _maxPeers) {
      _peers.remove(_peers.keys.first);
    }
  }

  // ---------------------------------------------------------------------------
  // Central — writing
  // ---------------------------------------------------------------------------

  /// Android cannot scan and connect well at once: connects made during an
  /// active scan crawl or time out. Radio work runs with discovery paused,
  /// and discovery resumes once no radio work is left.
  Future<T> _withScanPaused<T>(Future<T> Function() action) async {
    if (defaultTargetPlatform == TargetPlatform.iOS) return action();
    _radioBusy++;
    _scanRestart?.cancel();
    try {
      await FlutterBluePlus.stopScan();
    } catch (e) {
      MeshLogger.error('BLE', 'Could not pause scan (${e.runtimeType})');
    }
    try {
      return await action();
    } finally {
      _radioBusy--;
      if (_wantScan && _radioBusy == 0) _performScan();
    }
  }

  bool _backedOff(String address, DateTime now) {
    final b = _backoff[address];
    return b != null && b.until.isAfter(now);
  }

  Future<bool> _sendToSubscriber(String address, Uint8List frame) async {
    try {
      return await _channel.invokeMethod<bool>('sendToSubscriber', {
            'deviceId': address,
            'data': frame,
          }) ??
          false;
    } catch (e) {
      MeshLogger.error('BLE', 'Return path failed (${e.runtimeType})');
      return false;
    }
  }

  Future<bool> _sendFrame(
      String address, Uint8List frame, int generation) async {
    final hadLink = _links.containsKey(address);
    var ok = await _write(address, frame, generation);
    // A kept-open link can die silently between messages; one fresh
    // attempt costs far less than waiting for the next retry.
    if (!ok && hadLink && generation == _generation) {
      ok = await _write(address, frame, generation);
    }
    if (ok) {
      _backoff.remove(address);
    } else {
      final previous = _backoff[address];
      final wait = previous == null
          ? _firstBackoff
          : Duration(
              milliseconds: min(previous.wait.inMilliseconds * 2,
                  _maxBackoff.inMilliseconds));
      _backoff[address] = _Backoff(DateTime.now().add(wait), wait);
    }
    return ok;
  }

  Future<bool> _write(String address, Uint8List frame, int generation) async {
    if (generation != _generation) return false;
    try {
      final link = _links[address] ?? await _openLink(address, generation);
      link.lastUsed = DateTime.now();
      // Without a response per chunk, several chunks share one connection
      // event: several times faster. The frame codec already rejects
      // anything incomplete, and flutter_blue_plus waits for the radio's
      // go-ahead before each chunk, so none is dropped.
      final fast = link.fastWrite;
      final chunkSize = (link.device.mtuNow - 3).clamp(20, 512);
      for (var i = 0; i < frame.length; i += chunkSize) {
        if (generation != _generation) return false;
        final end = min(i + chunkSize, frame.length);
        await link.tx
            .write(Uint8List.sublistView(frame, i, end), withoutResponse: fast);
      }
      return true;
    } catch (e) {
      // A peer that stalls on fast writes while still connected gets
      // acknowledged ones from the next link on.
      final failed = _links[address];
      if (failed != null && failed.fastWrite && failed.device.isConnected) {
        _slowPeers.add(address);
      }
      MeshLogger.failure(
          'Bluetooth',
          '${failed == null ? 'Could not connect' : 'Could not send a message'}'
              ' (${_reason(e)})',
          peer: _peers[address]?.token);
      await _closeLink(address);
      return false;
    }
  }

  static String _reason(Object e) => switch (e) {
        FlutterBluePlusException() =>
          '${e.description ?? 'unknown'}, code ${e.code}',
        StateError() => e.message,
        _ => '${e.runtimeType}',
      };

  /// Opens a GATT link and keeps it: reconnecting per message costs
  /// seconds, which an SOS or a siren-stop cannot afford.
  Future<_PeerLink> _openLink(String address, int generation) async {
    final device = BluetoothDevice.fromId(address);
    await _connect(device, generation);
    try {
      if (generation != _generation) throw StateError('Transport stopped');
      final services = await device.discoverServices();
      final tx = services
          .firstWhere((s) => s.uuid == _serviceGuid,
              orElse: () => throw StateError('Mesh service not found'))
          .characteristics
          .firstWhere((c) => c.uuid == _txGuid,
              orElse: () => throw StateError('Mesh characteristic not found'));
      if (generation != _generation) throw StateError('Transport stopped');
      final link = _PeerLink(
        device: device,
        tx: tx,
        fastWrite:
            tx.properties.writeWithoutResponse && !_slowPeers.contains(address),
      );
      // Drop the link the instant the peer vanishes, so the next send
      // opens a fresh one instead of writing into a dead connection.
      link.watch = device.connectionState
          .where((s) => s == BluetoothConnectionState.disconnected)
          .listen((_) => _closeLink(address));
      _links[address] = link;
      // Notifications when the peer offers them (much faster than
      // indications, which wait for an acknowledgement per chunk).
      if (tx.properties.notify || tx.properties.indicate) {
        link.indications = tx.onValueReceived.listen((value) {
          if (generation == _generation && _links[address] == link) {
            _onChunk('indication:$address', Uint8List.fromList(value));
          }
        });
        try {
          await tx.setNotifyValue(true, timeout: 4);
        } catch (e) {
          await link.indications?.cancel();
          link.indications = null;
          MeshLogger.error(
              'BLE', 'Return path subscription failed (${e.runtimeType})');
        }
      }
      if (generation != _generation || _links[address] != link) {
        throw StateError('Transport link closed');
      }
      return link;
    } catch (_) {
      // Setup failed after the connect succeeded: hand the slot back.
      try {
        await device.disconnect();
      } catch (_) {}
      rethrow;
    }
  }

  Future<void> _closeLink(String address) async {
    final link = _links.remove(address);
    if (link == null) return;
    await link.watch?.cancel();
    await link.indications?.cancel();
    _readers.remove('indication:$address');
    try {
      await link.device.disconnect(timeout: 5);
    } catch (_) {}
  }

  Future<void> _closeAllLinks() async {
    for (final address in _links.keys.toList(growable: false)) {
      await _closeLink(address);
    }
  }

  /// Connects once a radio slot is free. With more peers in range than
  /// slots, the links take turns; waiting for a slot nobody gives up would
  /// leave every further peer without the message.
  Future<void> _connect(BluetoothDevice device, int generation) async {
    while (_links.length >= _linkLimit) {
      await _closeOldestLink();
    }
    if (generation != _generation) throw StateError('Transport stopped');
    // flutter_blue_plus negotiates the MTU right after connecting (Android);
    // iOS reports the negotiated value itself.
    Future<void> connect() => device.connect(
        license: License.nonprofit,
        timeout: defaultTargetPlatform == TargetPlatform.iOS
            ? _iosConnectTimeout
            : _connectTimeout,
        mtu: 247);
    final elapsed = Stopwatch()..start();
    try {
      await connect();
    } catch (_) {
      // Possibly out of slots, taken by something not counted here. A peer
      // that failed before is the problem itself: it costs no more links.
      if (_backoff.containsKey(device.remoteId.str)) rethrow;
      if (_links.length + _extraInbound < 3 || _links.isEmpty) rethrow;
      await _closeOldestLink();
      if (elapsed.elapsed > _refusalTime || generation != _generation) rethrow;
      await connect();
      _learntLimit = (links: _links.length + 1, at: DateTime.now());
    }
  }

  /// Incoming connections from phones this one has no link to itself; the
  /// two directions between a pair normally share one connection.
  int get _extraInbound {
    final linked = {for (final a in _links.keys) _peers[a]?.token};
    return _inbound.values.where((t) => t == null || !linked.contains(t)).length;
  }

  /// Outgoing links that fit beside the incoming ones, always at least one.
  int get _linkLimit {
    var limit = min(_maxLinks, _radioSlots - _extraInbound);
    final learnt = _learntLimit;
    if (learnt != null &&
        DateTime.now().difference(learnt.at) < _learntLimitAge) {
      limit = min(limit, learnt.links);
    }
    return max(1, limit);
  }

  /// The least recently used link gives up its slot first.
  Future<void> _closeOldestLink() async {
    if (_links.isEmpty) return;
    final oldest = _links.entries.reduce(
        (a, b) => a.value.lastUsed.isBefore(b.value.lastUsed) ? a : b);
    await _closeLink(oldest.key);
  }

  // ---------------------------------------------------------------------------
  // Peripheral
  // ---------------------------------------------------------------------------

  Future<void> _startPeripheral() async {
    final userId = _userId;
    if (userId == null) return;
    try {
      final ok = await _channel.invokeMethod<bool>('start', {
        'serviceUuid': _config.bleServiceUuid,
        'txUuid': _config.bleTxCharUuid,
        'serviceData': Uint8List.fromList(_tokens.serviceData(userId)),
        'localName': _tokens.advertisedName(userId),
        'logging': MeshLogger.enabled,
      });
      if (ok != true) MeshLogger.error('BLE', 'Could not become visible to other devices');
    } on MissingPluginException {
      MeshLogger.ble('BLE peripheral not available on this platform');
    } catch (e) {
      MeshLogger.error('BLE', 'Peripheral start failed (${e.runtimeType})');
    }
  }

  Future<void> _onAdapterState(BluetoothAdapterState state) async {
    _adapterState = state;
    _reportActivity(); // the adapter is one of isActive's inputs
    if (state == BluetoothAdapterState.off) {
      _advertising = false;
      _serving = false;
      _scanning = false;
      _readers.clear();
      _subscribers.clear();
      _inbound.clear();
      _learntLimit = null;
      await _closeAllLinks();
      MeshLogger.ble('Adapter off');
    } else if (state == BluetoothAdapterState.on) {
      final generation = _generation;
      if (_advertising && _serving && _scanning) return;
      // The stack rejects calls fired right after power-on.
      await Future<void>.delayed(_adapterSettleDelay);
      if (generation != _generation ||
          _adapterState != BluetoothAdapterState.on) {
        return;
      }
      MeshLogger.ble('Adapter on: re-establishing');
      if (!(_advertising && _serving)) {
        try {
          await _channel.invokeMethod<void>('stop');
        } catch (_) {}
        await _startPeripheral();
      }
      if (_wantScan) _performScan();
    }
  }

  Future<void> _onNative(MethodCall call) async {
    final args = call.arguments;
    switch (call.method) {
      case 'onBleData':
        if (args is! Map) return;
        final device = args['deviceId'], data = args['data'];
        if (device is! String || data is! Uint8List) return;
        if (_wantScan) _inbound.putIfAbsent(device, () => null);
        _onChunk(device, data);
      case 'onBleSubscriber':
        if (_wantScan && args is Map && args['deviceId'] is String) {
          _subscribers[args['deviceId'] as String] = null;
          _inbound.putIfAbsent(args['deviceId'] as String, () => null);
        }
      case 'onBleDisconnected':
        if (args is Map && args['deviceId'] is String) {
          _readers.remove(args['deviceId']);
          _subscribers.remove(args['deviceId']);
          _inbound.remove(args['deviceId']);
        }
      case 'onLog':
        if (args case {'message': final String message}) {
          MeshLogger.failure('Bluetooth', message);
        }
      case 'onPeripheralState':
        if (args is! Map) return;
        _advertising = args['advertising'] == true;
        _serving = args['serving'] == true;
    }
  }

  void _onChunk(String device, Uint8List chunk) {
    var reader = _readers[device];
    if (reader == null) {
      if (_readers.length >= _maxReaders) _readers.remove(_readers.keys.first);
      reader = _readers[device] = FrameReader();
    }
    for (final body in reader.add(chunk)) {
      final message = _codec.decode(body);
      if (message == null) {
        MeshLogger.failure('Bluetooth',
            'Could not read a received message (different app version or key?)');
      } else if (!_messages.isClosed) {
        final hop = message.lastHop;
        // Heard from it: it is reachable after all.
        if (hop != null && _backoff.isNotEmpty) {
          final token = _tokens.of(hop);
          _backoff.removeWhere((address, _) => _peers[address]?.token == token);
        }
        if (hop != null && _inbound.containsKey(device)) {
          _inbound[device] = _tokens.of(hop);
        }
        if (hop != null && _subscribers.containsKey(device)) {
          final token = _tokens.of(hop);
          final newPath = _subscribers[device] != token;
          _subscribers[device] = token;
          if (newPath && !_sightings.isClosed) {
            _sightings
                .add(PeerSighting(transport: TransportType.ble, token: token));
          }
        }
        const indicationPrefix = 'indication:';
        if (hop != null && device.startsWith(indicationPrefix)) {
          final address = device.substring(indicationPrefix.length);
          final peer = _peers[address];
          if (peer != null && peer.token == null) {
            _peers[address] = _Peer(_tokens.of(hop), peer.lastSeen, peer.rssi);
          }
        }
        _messages.add(message);
      }
    }
  }
}

class _Peer {
  _Peer(this.token, this.lastSeen, this.rssi);

  final String? token;
  final DateTime lastSeen;
  final int rssi;

  /// The delivery key: the stable token, or the address of a peer whose
  /// identity is unknown (marked `?`: it may belong to another network).
  String key(String address) => token ?? '?$address';
}

class _Backoff {
  _Backoff(this.until, this.wait);

  final DateTime until;
  final Duration wait;
}

/// A GATT link held open between messages, with everything the write path
/// would otherwise have to rediscover each time.
class _PeerLink {
  _PeerLink({required this.device, required this.tx, required this.fastWrite});

  final BluetoothDevice device;
  final BluetoothCharacteristic tx;

  /// Writes without a response per chunk.
  final bool fastWrite;

  StreamSubscription<BluetoothConnectionState>? watch;
  StreamSubscription<List<int>>? indications;
  DateTime lastUsed = DateTime.now();
}
