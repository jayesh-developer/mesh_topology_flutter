import 'package:flutter/services.dart';
import 'package:flutter_mesh_network_example/features/mesh_chat/application/wifi_link.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_topology_flutter/mesh_topology_flutter.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('flutter_mesh_network/hotspot');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];
  String? failure;
  late MeshNetwork mesh;
  late WifiLink link;
  late List<MeshMessage> sent;

  setUp(() async {
    calls.clear();
    failure = null;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'support') return {'canHost': true, 'canJoin': true};
      if (failure case final code? when const {
        'host',
        'join',
      }.contains(call.method)) {
        throw PlatformException(code: code);
      }
      if (call.method == 'host') {
        return {'ssid': 'AndroidShare_1', 'password': 'secret123'};
      }
      return null;
    });
    mesh = MeshNetwork.custom(
      config: const MeshConfig(persistData: false),
      transports: const [],
    );
    sent = [];
    mesh.onMessage.listen(sent.add);
    await mesh.start(userId: 'me', userName: 'Me');
    link = WifiLink(mesh, requestPermissions: () async => true);
    await pumpEventQueue();
  });

  tearDown(() async {
    link.dispose();
    await mesh.dispose();
    messenger.setMockMethodCallHandler(channel, null);
  });

  MeshMessage from(String payload, DateTime at) => MeshMessage(
    id: '$payload$at',
    senderId: 'host',
    senderName: 'Hari',
    type: MessageType.command,
    priority: MessagePriority.high,
    payload: payload,
    createdAt: at,
    expiresAt: at.add(const Duration(hours: 1)),
  );

  test('hosting announces the hotspot and closing withdraws it', () async {
    await link.host();
    await pumpEventQueue();
    expect(link.state, WifiLinkState.hosting);
    final opened = sent.single.payload;
    await link.disconnect();
    await pumpEventQueue();
    expect(link.state, WifiLinkState.idle);
    expect(calls.map((c) => c.method), contains('stopHosting'));

    final now = DateTime.now();
    expect(link.handle(from(opened, now)), isTrue);
    expect(link.invites.single.credentials.password, 'secret123');
    link.handle(
      from(sent.last.payload, now.add(const Duration(seconds: 1))),
    );
    expect(link.invites, isEmpty);
    // A late relayed copy must not bring the closed hotspot back.
    link.handle(from(opened, now));
    expect(link.invites, isEmpty);
  });

  test('joining passes the invite on and failure is explained', () async {
    link.handle(
      from(
        '{"kind":"hotspot","ssid":"S","password":"secret123"}',
        DateTime.now(),
      ),
    );
    failure = 'unavailable';
    await link.join(link.invites.single);
    expect(link.state, WifiLinkState.idle);
    expect(link.error, contains('Hari'));
    failure = null;
    await link.join(link.invites.single);
    expect(link.state, WifiLinkState.joined);
    expect(calls.last.arguments, {'ssid': 'S', 'password': 'secret123'});
  });

  test('other commands are left alone', () {
    expect(link.handle(from('hello', DateTime.now())), isFalse);
    expect(link.handle(from('{"kind":"x"}', DateTime.now())), isFalse);
  });
}
