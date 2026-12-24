import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_blue_plus_platform_interface/flutter_blue_plus_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_topology_flutter/mesh_topology_flutter.dart';
import 'package:mesh_topology_flutter/src/protocol/peer_token.dart';
import 'package:mesh_topology_flutter/src/transport/ble_transport.dart';

/// A phone's radio with a fixed number of connection slots. Links that
/// other phones opened to this one ([inbound]) use the same slots.
final class _SlottedRadio extends FlutterBluePlusPlatform {
  _SlottedRadio(this.config);

  final MeshConfig config;
  final int slots = 7;
  int inbound = 0;

  void reset() {
    inbound = refused = connects = 0;
    open.clear();
    writes.clear();
    chunks.clear();
    dead.clear();
    hanging.clear();
  }

  final scans = StreamController<BmScanResponse>.broadcast();
  final _states = StreamController<BmConnectionStateResponse>.broadcast();
  final _services = StreamController<BmDiscoverServicesResult>.broadcast();
  final _written = StreamController<BmCharacteristicData>.broadcast();

  final open = <String>{};
  final writes = <String>[];

  /// Chunks written, by address.
  final chunks = <String, int>{};
  int refused = 0;
  int connects = 0;

  /// Connecting to these fails at once.
  final dead = <String>{};

  /// Connecting to these hangs until [release].
  final hanging = <String>{};
  void release() {
    for (final id in hanging.toList()) {
      _state(DeviceIdentifier(id), BmConnectionStateEnum.disconnected);
    }
    hanging.clear();
  }

  @override
  Stream<BmScanResponse> get onScanResponse => scans.stream;
  @override
  Stream<BmConnectionStateResponse> get onConnectionStateChanged =>
      _states.stream;
  @override
  Stream<BmDiscoverServicesResult> get onDiscoveredServices => _services.stream;
  @override
  Stream<BmCharacteristicData> get onCharacteristicWritten => _written.stream;
  @override
  Stream<BmBluetoothAdapterState> get onAdapterStateChanged =>
      const Stream.empty();

  @override
  Future<bool> isSupported(BmIsSupportedRequest request) async => true;
  @override
  Future<bool> startScan(BmScanSettings request) async => true;
  @override
  Future<BmBluetoothAdapterState> getAdapterState(
          BmBluetoothAdapterStateRequest request) async =>
      BmBluetoothAdapterState(adapterState: BmAdapterStateEnum.on);

  void _state(DeviceIdentifier id, BmConnectionStateEnum state) =>
      scheduleMicrotask(() => _states.add(BmConnectionStateResponse(
          remoteId: id,
          connectionState: state,
          disconnectReasonCode: 133,
          disconnectReasonString: 'no free slot')));

  @override
  Future<bool> connect(BmConnectRequest request) async {
    connects++;
    if (hanging.contains(request.remoteId.str)) return true;
    final free = !dead.contains(request.remoteId.str) &&
        open.length + inbound < slots;
    if (free) {
      open.add(request.remoteId.str);
    } else {
      refused++;
    }
    _state(
        request.remoteId,
        free
            ? BmConnectionStateEnum.connected
            : BmConnectionStateEnum.disconnected);
    return true;
  }

  @override
  Future<bool> disconnect(BmDisconnectRequest request) async {
    if (!open.remove(request.remoteId.str)) return false;
    _state(request.remoteId, BmConnectionStateEnum.disconnected);
    return true;
  }

  @override
  Future<bool> discoverServices(BmDiscoverServicesRequest request) async {
    final service = Guid(config.bleServiceUuid);
    scheduleMicrotask(() => _services.add(BmDiscoverServicesResult(
          remoteId: request.remoteId,
          success: true,
          errorCode: 0,
          errorString: '',
          services: [
            BmBluetoothService(
              remoteId: request.remoteId,
              primaryServiceUuid: null,
              serviceUuid: service,
              characteristics: [
                BmBluetoothCharacteristic(
                  remoteId: request.remoteId,
                  primaryServiceUuid: null,
                  serviceUuid: service,
                  characteristicUuid: Guid(config.bleTxCharUuid),
                  instanceId: 0,
                  descriptors: [],
                  properties: BmCharacteristicProperties(
                    broadcast: false,
                    read: false,
                    writeWithoutResponse: true,
                    write: true,
                    notify: false,
                    indicate: false,
                    authenticatedSignedWrites: false,
                    extendedProperties: false,
                    notifyEncryptionRequired: false,
                    indicateEncryptionRequired: false,
                  ),
                ),
              ],
            ),
          ],
        )));
    return true;
  }

  @override
  Future<bool> writeCharacteristic(BmWriteCharacteristicRequest request) async {
    chunks.update(request.remoteId.str, (n) => n + 1, ifAbsent: () => 1);
    if (writes.isEmpty || writes.last != request.remoteId.str) {
      writes.add(request.remoteId.str);
    }
    scheduleMicrotask(() => _written.add(BmCharacteristicData(
          remoteId: request.remoteId,
          primaryServiceUuid: request.primaryServiceUuid,
          serviceUuid: request.serviceUuid,
          characteristicUuid: request.characteristicUuid,
          instanceId: request.instanceId,
          value: request.value,
          success: true,
          errorCode: 0,
          errorString: '',
        )));
    return true;
  }
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('flutter_mesh_network/ble');
  const codec = StandardMethodCodec();
  final messenger = binding.defaultBinaryMessenger;
  final key = List<int>.filled(32, 7);
  final config = MeshConfig(networkKey: key);
  final frames = MeshCodec(config);
  final tokens = PeerTokens(key);
  // flutter_blue_plus listens to the first instance it meets: one for all.
  final radio = _SlottedRadio(config);
  setUpAll(() => FlutterBluePlusPlatform.instance = radio);

  Future<void> native(String method, Object arguments) =>
      messenger.handlePlatformMessage(channel.name,
          codec.encodeMethodCall(MethodCall(method, arguments)), (_) {});

  var serial = 0;
  MeshMessage text(String sender) {
    final now = DateTime.now();
    return MeshMessage(
      id: 'm${serial++}',
      senderId: sender,
      senderName: sender,
      type: MessageType.text,
      priority: MessagePriority.normal,
      payload: 'hello',
      createdAt: now,
      expiresAt: now.add(const Duration(minutes: 1)),
      visitedNodes: [sender],
    );
  }

  Future<(BleTransport, _SlottedRadio)> start(String test, int peers) async {
    radio.reset();
    messenger.setMockMethodCallHandler(
        channel, (call) async => call.method == 'stop' ? null : true);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final transport = BleTransport(config, frames, tokens);
    addTearDown(transport.dispose);
    await transport.start(userId: 'me', userName: 'Me');
    final seen = transport.sightings.take(peers).drain<void>();
    for (var i = 0; i < peers; i++) {
      radio.scans.add(BmScanResponse.fromMap({
        'advertisements': [
          {
            'remote_id': '$test-$i',
            'adv_name': tokens.advertisedName('peer$i'),
            'rssi': -60,
          },
        ],
      }));
    }
    await seen.timeout(const Duration(seconds: 2));
    return (transport, radio);
  }

  /// Other phones connect to this one and write to it, taking slots.
  Future<void> connectInbound(_SlottedRadio radio, List<String> users) async {
    for (final user in users) {
      radio.inbound++;
      await native('onBleData',
          {'deviceId': 'in-$user', 'data': frames.encode(text(user))});
    }
  }

  test('one send reaches every peer when incoming links hold slots', () async {
    final (transport, radio) = await start('a', 12);
    await connectInbound(radio, ['x', 'y', 'z']);

    final accepted = await transport.broadcast(text('me'));

    expect(accepted, {for (var i = 0; i < 12; i++) tokens.of('peer$i')});
    expect(radio.refused, 0);
  });

  test('a slot is freed after a refused connection we could not foresee',
      () async {
    final (transport, radio) = await start('b', 12);
    radio.inbound = 4; // taken by something the transport cannot see

    final accepted = await transport.broadcast(text('me'));

    expect(accepted, {for (var i = 0; i < 12; i++) tokens.of('peer$i')});
  });

  test('connected peers are written before any new connection is made',
      () async {
    final (transport, radio) = await start('c', 12);
    await transport.broadcast(text('me'));
    final linked = {...radio.open};
    expect(linked, isNotEmpty);
    radio.writes.clear();

    await transport.broadcast(text('me'));

    expect(radio.writes.take(linked.length).toSet(), linked);
  });

  test('a phone that does not answer holds up nobody with an open link',
      () async {
    final (transport, radio) = await start('d', 4);
    radio.dead.add('d-3');
    await transport.broadcast(text('me'));
    // The first failure may cost one link, in case the radio was full; the
    // next message opens it again.
    await transport.broadcast(text('me'));
    expect(radio.open, {'d-0', 'd-1', 'd-2'});
    // Its first back-off passes; it still does not answer.
    await Future<void>.delayed(const Duration(milliseconds: 5100));
    radio.hanging.add('d-3');
    final linked = {...radio.open};
    final before = radio.connects;
    radio.chunks.clear();
    await transport.broadcast(text('me'), delivered: {tokens.of('peer3')});
    final perMessage = {...radio.chunks};
    radio.chunks.clear();

    // Three messages at once, before the dead phone's connection gives up.
    final first = transport.broadcast(text('me'));
    final second = transport.broadcast(text('me'));
    final third = transport.broadcast(text('me'));
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(radio.connects, before + 1, reason: 'the connection is hanging');
    expect(radio.chunks, {for (final id in linked) id: 3 * perMessage[id]!},
        reason: 'all three went to all links');

    radio.release();
    await Future.wait([first, second, third]);
    expect(radio.connects, before + 1,
        reason: 'the others do not try the failed phone again right away');
    expect(radio.open, linked, reason: 'no working link was given up');
  });
}
