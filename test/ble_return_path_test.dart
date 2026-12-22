import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_blue_plus_platform_interface/flutter_blue_plus_platform_interface.dart';
import 'package:mesh_topology_flutter/mesh_topology_flutter.dart';
import 'package:mesh_topology_flutter/src/protocol/peer_token.dart';
import 'package:mesh_topology_flutter/src/transport/ble_transport.dart';
import 'package:flutter_test/flutter_test.dart';

final class _BleAdapter extends FlutterBluePlusPlatform {
  final scanResults = StreamController<BmScanResponse>.broadcast();

  @override
  Stream<BmScanResponse> get onScanResponse => scanResults.stream;

  @override
  Future<bool> startScan(BmScanSettings request) async => true;

  @override
  Future<bool> isSupported(BmIsSupportedRequest request) async => true;

  @override
  Future<BmBluetoothAdapterState> getAdapterState(
    BmBluetoothAdapterStateRequest request,
  ) async =>
      BmBluetoothAdapterState(adapterState: BmAdapterStateEnum.on);

  @override
  Stream<BmBluetoothAdapterState> get onAdapterStateChanged =>
      const Stream.empty();
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('flutter_mesh_network/ble');
  final messenger = binding.defaultBinaryMessenger;
  const codec = StandardMethodCodec();

  Future<void> native(String method, Object arguments) async {
    await messenger.handlePlatformMessage(
      channel.name,
      codec.encodeMethodCall(MethodCall(method, arguments)),
      (_) {},
    );
  }

  MeshMessage text(String sender, String payload, {String? target}) {
    final now = DateTime.now();
    return MeshMessage(
      id: payload,
      senderId: sender,
      senderName: sender,
      targetId: target,
      type: MessageType.text,
      priority: MessagePriority.normal,
      payload: payload,
      createdAt: now,
      expiresAt: now.add(const Duration(minutes: 1)),
      visitedNodes: [sender],
    );
  }

  test('a subscribed peer can receive a reply without an advertisement',
      () async {
    final adapter = _BleAdapter();
    FlutterBluePlusPlatform.instance = adapter;
    addTearDown(adapter.scanResults.close);
    final key = List<int>.filled(32, 7);
    final config = MeshConfig(networkKey: key);
    final frameCodec = MeshCodec(config);
    final tokens = PeerTokens(key);
    final sent = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'stop') return null;
      if (call.method == 'sendToSubscriber') sent.add(call);
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final transport = BleTransport(config, frameCodec, tokens);
    addTearDown(transport.dispose);
    await transport.start(userId: 'ipad', userName: 'iPad');

    final reply = text('ipad', 'reply');
    await native('onBleSubscriber', {'deviceId': 'inbound'});
    expect(await transport.broadcast(reply), isEmpty);

    await native('onBleData', {
      'deviceId': 'inbound',
      'data': frameCodec.encode(text('iphone', 'hello')),
    });

    expect(await transport.broadcast(reply), {tokens.of('iphone')});
    final frame = (sent.single.arguments as Map)['data'] as Uint8List;
    final received = frameCodec.decode(FrameReader().add(frame).single);
    expect(received?.payload, 'reply');

    await native('onBleDisconnected', {'deviceId': 'inbound'});
    expect(await transport.broadcast(reply), isEmpty);
  });
  for (final (directWorks, weakSignal) in [
    (true, false),
    (false, false),
    (true, true)
  ]) {
    test(
        'directed BLE uses relays when needed (write succeeds: $directWorks, weak signal: $weakSignal)',
        () async {
      final adapter = _BleAdapter();
      FlutterBluePlusPlatform.instance = adapter;
      addTearDown(adapter.scanResults.close);
      final key = List<int>.filled(32, 7);
      final config = MeshConfig(networkKey: key);
      final frameCodec = MeshCodec(config);
      final tokens = PeerTokens(key);
      final writes = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'stop') return null;
        if (call.method != 'sendToSubscriber') return true;
        final device = (call.arguments as Map)['deviceId'] as String;
        writes.add(device);
        return device != 'recipient' || directWorks;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final transport = BleTransport(config, frameCodec, tokens);
      addTearDown(transport.dispose);
      await transport.start(userId: 'local', userName: 'Local');

      for (final peer in ['relay', 'recipient']) {
        await native('onBleSubscriber', {'deviceId': peer});
        await native('onBleData', {
          'deviceId': peer,
          'data': frameCodec.encode(text(peer, 'hello from $peer')),
        });
      }

      if (weakSignal) {
        final sighted = transport.sightings.first;
        adapter.scanResults.add(BmScanResponse.fromMap({
          'advertisements': [
            {
              'remote_id': 'recipient-address',
              'adv_name': tokens.advertisedName('recipient'),
              'rssi': -90,
            },
          ],
        }));
        await sighted.timeout(const Duration(seconds: 2));
      }
      final message = text('local', 'direct', target: 'recipient');
      final accepted = await transport.broadcast(message);
      expect(
          writes,
          weakSignal
              ? ['relay', 'recipient']
              : (directWorks ? ['recipient'] : ['recipient', 'relay']));
      expect(accepted, {
        if (directWorks) tokens.of('recipient'),
        if (!directWorks || weakSignal) tokens.of('relay')
      });
      if (directWorks) {
        writes.clear();
        expect(
            await transport.broadcast(message, delivered: accepted), isEmpty);
        expect(writes, isEmpty);
      }
    });
  }
}
