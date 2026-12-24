import 'package:flutter_mesh_network_example/quick_start/mesh_client.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_topology_flutter/mesh_topology_flutter.dart';

import '../../../test/support/fake_air.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const quick = [Duration(milliseconds: 100), Duration(milliseconds: 100)];

  /// Three phones in a row: a and c only reach each other through b.
  Future<(List<MeshClient>, List<FakeRadio>)> row() async {
    final air = FakeAir();
    const config = MeshConfig();
    final radios = [for (var i = 0; i < 3; i++) FakeRadio(air, config)];
    air
      ..link(radios[0], radios[1])
      ..link(radios[1], radios[2]);
    final clients = [
      for (final radio in radios)
        MeshClient(
          MeshNetwork.custom(config: config, transports: [radio]),
          retryAfter: quick,
        ),
    ];
    for (final (i, client) in clients.indexed) {
      addTearDown(client.dispose);
      expect(await client.start(userId: 'abc'[i], userName: 'abc'[i]), isTrue);
    }
    await settle();
    return (clients, radios);
  }

  test('a relayed direct message arrives and is confirmed', () async {
    final (clients, _) = await row();
    final got = [<String>[], <String>[], <String>[]];
    for (final (i, client) in clients.indexed) {
      client.incoming.listen((m) => got[i].add(m.payload));
    }
    final status = <SendStatus>[];
    clients[0].status.listen((s) => status.add(s.$2));

    await clients[0].sendTo('c', 'hi');
    await settle();

    expect(got, [
      <String>[],
      <String>[],
      ['hi'],
    ]);
    expect(status, [SendStatus.sending, SendStatus.delivered]);
  });

  test('a message to everyone reaches everyone', () async {
    final (clients, _) = await row();
    final got = <String>[];
    for (final client in clients.skip(1)) {
      client.incoming.listen((m) => got.add(m.payload));
    }
    await clients[0].sendToAll('hello');
    await settle();
    expect(got, ['hello', 'hello']);
  });

  test('a lost message is sent again by itself, and shown once', () async {
    final (clients, radios) = await row();
    final got = <String>[];
    clients[2].incoming.listen((m) => got.add(m.payload));
    final status = <SendStatus>[];
    clients[0].status.listen((s) => status.add(s.$2));

    radios[1].swallow = true;
    await clients[0].sendTo('c', 'hi');
    await settle();
    expect(got, isEmpty);
    radios[1].swallow = false;

    await clients[0].status
        .firstWhere((s) => s.$2 == SendStatus.delivered)
        .timeout(const Duration(seconds: 5));
    expect(got, ['hi']);
    expect(status, [SendStatus.sending, SendStatus.delivered]);
  });

  test('a lost confirmation is repeated without showing it twice', () async {
    final (clients, radios) = await row();
    final got = <String>[];
    clients[2].incoming.listen((m) => got.add(m.payload));

    radios[2].swallow = true; // c hears, but nothing it sends arrives
    await clients[0].sendTo('c', 'hi');
    await settle();
    expect(got, ['hi']);
    radios[2].swallow = false;

    await clients[0].status
        .firstWhere((s) => s.$2 == SendStatus.delivered)
        .timeout(const Duration(seconds: 5));
    expect(got, ['hi']);
  });

  test('a message fails after the last try, and can be retried', () async {
    final (clients, radios) = await row();
    radios[1].swallow = true;
    final message = await clients[0].sendTo('c', 'hi');
    await clients[0].status
        .firstWhere((s) => s.$2 == SendStatus.failed)
        .timeout(const Duration(seconds: 5));

    radios[1].swallow = false;
    final delivered = clients[0].status.firstWhere(
      (s) => s.$2 == SendStatus.delivered,
    );
    await clients[0].retry(message);
    await delivered.timeout(const Duration(seconds: 5));
  });

  test('only the recipient can confirm a message', () async {
    final (clients, radios) = await row();
    radios[1].swallow = true;
    final status = <SendStatus>[];
    clients[0].status.listen((s) => status.add(s.$2));
    final message = await clients[0].sendTo('c', 'hi');
    await settle(); // the message is lost at b
    radios[1].swallow = false;
    await clients[1].mesh.sendCommand(
      '{"delivered":"${message.id}"}',
      targetId: 'a',
    );
    await settle();
    expect(status, isNot(contains(SendStatus.delivered)));
  });
}
