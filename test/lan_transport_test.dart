import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_topology_flutter/mesh_topology_flutter.dart';
import 'package:mesh_topology_flutter/src/protocol/peer_token.dart';
import 'package:mesh_topology_flutter/src/transport/lan_transport.dart';
import 'package:mesh_topology_flutter/src/transport/transport_selector.dart';

final _key = List<int>.generate(32, (i) => i);

Future<int> _freePort() async {
  final s = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = s.port;
  s.close();
  return port;
}

Future<void> _until(bool Function() done) async {
  final deadline = DateTime.now().add(const Duration(seconds: 6));
  while (!done()) {
    if (DateTime.now().isAfter(deadline)) fail('Timed out');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

/// A mesh node on real loopback sockets.
class _Phone {
  _Phone(this.id, int port, List<int> others, {List<int>? key}) {
    final config = MeshConfig(networkKey: key ?? _key, persistData: false);
    lan = LanTransport(
      config,
      MeshCodec(config),
      PeerTokens(config.networkKey),
      address: InternetAddress.loopbackIPv4,
      discoveryPort: port,
      probeTargets: () => [
        for (final p in others) (address: InternetAddress.loopbackIPv4, port: p),
      ],
    );
    mesh = MeshNetwork.custom(config: config, transports: [lan]);
    mesh.onMessage.where((m) => m.senderId != id).listen(received.add);
    addTearDown(mesh.dispose);
  }

  final String id;
  late final LanTransport lan;
  late final MeshNetwork mesh;
  final received = <MeshMessage>[];

  Future<void> start() => mesh.start(userId: id, userName: id);
}

void main() {
  test('phones on one network find each other and exchange messages', () async {
    final pa = await _freePort(), pb = await _freePort();
    final a = _Phone('a', pa, [pb]), b = _Phone('b', pb, []);
    await b.start();
    await a.start();
    // Only a probes: b must learn about a from the probe itself.
    await _until(() => a.lan.peerCount == 1 && b.lan.peerCount == 1);

    await a.mesh.sendText('to everyone');
    await b.mesh.sendText('to a', targetId: 'a');
    await _until(() => a.received.isNotEmpty && b.received.isNotEmpty);
    expect(b.received.single.payload, 'to everyone');
    expect(a.received.single.payload, 'to a');
    expect(b.mesh.meshPeers.single.relayCount, 0);
  });

  test('the hotspot host relays between phones that cannot reach each other',
      () async {
    final pa = await _freePort(), ph = await _freePort(), pb = await _freePort();
    final host = _Phone('host', ph, [pa, pb]);
    final a = _Phone('a', pa, [ph]), b = _Phone('b', pb, [ph]);
    await Future.wait([host.start(), a.start(), b.start()]);
    await host.lan.refresh(rebind: true);
    await _until(() =>
        host.lan.peerCount == 2 && a.lan.peerCount == 1 && b.lan.peerCount == 1);

    final big = 'x' * (16 * 1024);
    await a.mesh.sendText(big, targetId: 'b');
    await _until(() => b.received.isNotEmpty);
    expect(b.received.single.payload, big);
    expect(host.received, isEmpty);
  });

  test('a phone with another key is ignored', () async {
    final pa = await _freePort(), pb = await _freePort();
    final a = _Phone('a', pa, [pb]);
    final b = _Phone('b', pb, [pa], key: List.filled(32, 9));
    await a.start();
    await b.start();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(a.lan.peerCount, 0);
    expect(b.lan.peerCount, 0);
  });

  test('a peer that cannot prove receipt does not count as delivery', () async {
    final pa = await _freePort(), pb = await _freePort();
    final a = _Phone('a', pa, [pb]);
    // Copies b's public token but does not hold the key.
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((s) => s.listen((_) => s.add(List.filled(16, 0)),
        onError: (Object _) {}));
    final udp = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, pb);
    addTearDown(() async {
      udp.close();
      await server.close();
    });
    await a.start();
    final packet = Uint8List.fromList([
      ...'MSHL'.codeUnits,
      1,
      1,
      ...PeerTokens(_key).serviceData('b').skip(1),
      server.port >> 8,
      server.port & 0xFF,
    ]);
    await _until(() {
      udp.send(packet, InternetAddress.loopbackIPv4, pa);
      return a.lan.peerCount == 1;
    });
    await a.mesh.sendText('secret', targetId: 'b');
    expect(a.mesh.pendingCount, 1);
  });

  test('delivery resumes after the network changes', () async {
    final pa = await _freePort(), pb = await _freePort();
    final a = _Phone('a', pa, [pb]), b = _Phone('b', pb, [pa]);
    await a.start();
    await a.mesh.sendText('queued', targetId: 'b');
    expect(a.mesh.pendingCount, 1);
    await b.start();
    await _until(() => b.received.isNotEmpty);
    await b.lan.refresh(rebind: true);
    await _until(() => a.lan.peerCount == 1 && b.lan.peerCount == 1);
    await a.mesh.sendText('again', targetId: 'b');
    await _until(() => b.received.length == 2);
    // The recipient confirmed both, so nothing waits for another road.
    expect(a.mesh.pendingCount, 0);
  });

  test('Wi-Fi goes before Bluetooth and stays on in power saving', () {
    final now = DateTime.now();
    final message = MeshMessage(
      id: 'm',
      senderId: 'a',
      senderName: 'A',
      type: MessageType.text,
      priority: MessagePriority.normal,
      payload: 'hi',
      createdAt: now,
      expiresAt: now.add(const Duration(hours: 1)),
    );
    for (final (strategy, expected) in [
      (
        TransportStrategy.balanced,
        [TransportType.lan, TransportType.nearby, TransportType.ble]
      ),
      (TransportStrategy.lowPower, [TransportType.lan, TransportType.ble]),
    ]) {
      expect(
          const TransportSelector().select(
              message: message,
              strategy: strategy,
              batteryLevel: null,
              running: TransportType.values.toSet()),
          expected);
    }
  });

  test('mobile data and VPN interfaces are not swept', () {
    for (final name in ['rmnet_data0', 'pdp_ip0', 'utun3', 'tun0', 'ccmni1', 'lo']) {
      expect(LanTransport.isLocalLink(name), isFalse, reason: name);
    }
    for (final name in ['wlan0', 'swlan0', 'ap0', 'en0', 'bridge100']) {
      expect(LanTransport.isLocalLink(name), isTrue, reason: name);
    }
  });

  test('the QR text escapes reserved characters', () {
    const c = HotspotCredentials(ssid: r'A;B', password: r'p:a\ss,1');
    expect(c.qrData, r'WIFI:T:WPA;S:A\;B;P:p\:a\\ss\,1;;');
  });
}
