import 'dart:async';

import 'package:mesh_topology_flutter/mesh_topology_flutter.dart';
import 'package:mesh_topology_flutter/src/transport/transport_selector.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_air.dart';

List<int> key([int seed = 1]) => List.generate(32, (i) => (i * 7 + seed) % 256);

void main() {
  late FakeAir air;
  final nodes = <Node>[];

  Future<List<Node>> network(List<String> ids, {MeshConfig config = const MeshConfig()}) async {
    final created = [for (final id in ids) Node(air, id, config: config)];
    nodes.addAll(created);
    for (final n in created) {
      await n.start();
    }
    return created;
  }

  void chain(List<Node> ns) {
    for (var i = 0; i + 1 < ns.length; i++) {
      air.link(ns[i].radio, ns[i + 1].radio);
    }
  }

  setUp(() => air = FakeAir());

  tearDown(() async {
    for (final n in nodes) {
      await n.mesh.dispose();
    }
    nodes.clear();
  });

  group('flooding', () {
    test('a message crosses a chain of relays once per node', () async {
      final ns = await network(['a', 'b', 'c', 'd']);
      chain(ns);
      await ns[0].mesh.sendText('merhaba');
      await settle();
      for (final n in ns.skip(1)) {
        expect(n.received.single.payload, 'merhaba', reason: n.id);
      }
      expect(ns[3].received.single.hopCount, 2);
      expect(ns[3].received.single.visitedNodes, ['a', 'b', 'c']);
      expect(ns[0].received, isEmpty, reason: 'the echo of an own message is dropped');
    });

    test('copies arriving over several paths are delivered once', () async {
      final ns = await network(['a', 'b', 'c', 'd']);
      for (var i = 0; i < ns.length; i++) {
        for (var j = i + 1; j < ns.length; j++) {
          air.link(ns[i].radio, ns[j].radio);
        }
      }
      await ns[0].mesh.sendText('tek');
      await settle();
      for (final n in ns.skip(1)) {
        expect(n.received, hasLength(1), reason: n.id);
      }
    });

    test('relays never send a message back to the nodes it came through', () async {
      final ns = await network(['a', 'b']);
      chain(ns);
      await ns[0].mesh.sendText('x');
      await settle();
      expect(ns[1].radio.broadcasts, 1, reason: 'b tries once…');
      expect(ns[1].radio.frames, isEmpty, reason: '…and writes nothing: a already has it');
      expect(ns[0].received, isEmpty);
    });

    test('a relay skips a peer whose own copy came back meanwhile', () async {
      final air = FakeAir();
      final [a, b, c, d] = [for (final id in 'abcd'.split('')) Node(air, id)];
      air
        ..link(a.radio, b.radio)
        ..link(a.radio, c.radio)
        ..link(b.radio, d.radio)
        ..link(c.radio, d.radio);
      for (final n in [a, b, c, d]) {
        await n.start();
        addTearDown(n.mesh.dispose);
      }
      await settle();
      final gate = d.radio.gate = Completer<void>();
      final before = d.radio.frames.length;

      await a.mesh.sendText('hello');
      await settle(); // both copies reach d while its radio is still busy
      gate.complete();
      await settle();

      expect(d.received.where((m) => m.payload == 'hello'), hasLength(1));
      expect(d.radio.frames.length, before);
    });

    test('30 devices with six links each all get every message', () async {
      final air = FakeAir();
      final nodes = [for (var i = 0; i < 30; i++) Node(air, 'n$i')];
      for (var i = 0; i < 30; i++) {
        for (var step = 1; step <= 3; step++) {
          air.link(nodes[i].radio, nodes[(i + step) % 30].radio);
        }
      }
      for (final n in nodes) {
        await n.start();
        addTearDown(n.mesh.dispose);
      }
      for (final n in nodes) {
        await n.mesh.sendText('from ${n.id}');
      }
      for (var i = 0; i < 10; i++) {
        await settle();
      }
      for (final n in nodes) {
        expect(
          n.received.where((m) => m.type == MessageType.text).map((m) => m.payload).toSet(),
          {for (final o in nodes) if (o != n) 'from ${o.id}'},
        );
      }
    });

    test('a relay stops at its own hop limit', () async {
      final ns = await network(['a', 'b', 'c', 'd'], config: const MeshConfig(maxHops: 1));
      chain(ns);
      await ns[0].mesh.sendText('yakın');
      await settle();
      expect(ns[1].received, hasLength(1));
      expect(ns[2].received, hasLength(1), reason: 'relayed once by b');
      expect(ns[3].received, isEmpty, reason: 'c may not relay again');
    });

    test('a node with a smaller hop limit still receives; it just stops relaying', () async {
      final far = Node(air, 'd', config: const MeshConfig(maxHops: 1));
      nodes.add(far);
      await far.start();
      final ns = await network(['a', 'b', 'c']);
      chain([...ns, far]);
      await ns[0].mesh.sendText('uzak', targetId: 'd');
      await settle();
      expect(far.received.single.hopCount, 2);
    });

    test('presence discovers a direct peer without going through a relay', () async {
      final ns = await network(['a', 'b', 'c']);
      chain(ns);

      await ns[0].mesh.announcePresence();
      await settle();

      expect(ns[1].mesh.knownNodes, contains('a'));
      expect(ns[1].received.single.type, MessageType.presence);
      expect(ns[2].mesh.knownNodes, isNot(contains('a')));
      expect(ns[2].received, isEmpty);
    });

    test('mesh presence and room chat reach peers outside direct range', () async {
      var now = DateTime.now();
      final ns = [
        for (final id in ['a', 'b', 'c']) Node(air, id, clock: () => now),
      ];
      nodes.addAll(ns);
      for (final node in ns) {
        await node.start();
      }
      chain(ns);
      final [a, b, c] = ns;
      a.radio.sight(b.radio);

      await b.mesh.announcePresence(relay: true);
      await c.mesh.announcePresence(relay: true);
      await a.mesh.sendText('Hello mesh');
      await settle();

      expect(a.mesh.neighborCount, 1);
      expect(a.mesh.meshPeerCount, 2);
      final peers = {for (final peer in a.mesh.meshPeers) peer.node.id: peer};
      expect(peers.keys, unorderedEquals(['b', 'c']));
      expect(peers['b']!.relayCount, 0);
      expect(peers['b']!.rssi, -60);
      expect(peers['c']!.relayCount, 1);
      expect(peers['c']!.rssi, isNull);
      expect(a.mesh.knownNodes.keys, unorderedEquals(['b', 'c']));
      final distantPresence = a.received.singleWhere(
        (m) => m.isRelayedPresence && m.senderId == 'c',
      );
      expect(distantPresence.hopCount, 1);
      final roomMessage = c.received.singleWhere((m) => m.type == MessageType.text);
      expect(roomMessage.payload, 'Hello mesh');
      expect(roomMessage.hopCount, 1);

      await a.mesh.sendText('Direct to C', targetId: 'c');
      await c.mesh.sendText('Direct reply to A', targetId: 'a');
      await settle();
      final directed = c.received.singleWhere((m) => m.targetId == 'c');
      final reply = a.received.singleWhere((m) => m.targetId == 'a');
      expect(directed.payload, 'Direct to C');
      expect(reply.payload, 'Direct reply to A');
      expect(directed.hopCount, 1);
      expect(reply.hopCount, 1);
      expect(b.received.where((m) => m.targetId != null), isEmpty);

      now = now.add(const Duration(seconds: 91));
      expect(a.mesh.meshPeerCount, 0);
      expect(a.mesh.meshPeers, isEmpty);
    });

    test('shared positions cross the mesh without entering persistent history', () async {
      final ns = await network(['a', 'b', 'c']);
      chain(ns);

      final position = await ns[0].mesh.sharePosition(
        latitude: 51.5, longitude: -0.12, accuracyMeters: 8,
      );
      await settle();

      final relayed = ns[2].received.single;
      expect(relayed.type, MessageType.sharedPosition);
      expect(relayed.hopCount, 1);
      expect(relayed.latitude, 51.5);
      expect(relayed.payload, '8.0');
      expect(position.expiresAt.difference(position.createdAt), const Duration(minutes: 2));
      for (final n in ns) {
        expect(await n.mesh.getMessages(types: [MessageType.sharedPosition]), isEmpty);
        expect(n.mesh.knownNodes['a']?.latitude, isNull);
      }
    });

    test('rediscovered neighbors flush queued chat without restarting', () async {
      var now = DateTime.now();
      final a = Node(air, 'a', clock: () => now);
      final b = Node(air, 'b', clock: () => now);
      nodes.addAll([a, b]);
      await a.start();
      await b.start();
      var discoveries = 0;
      final subscription = a.mesh.onNeighborDiscovered.listen((_) {
        discoveries++;
      });
      addTearDown(subscription.cancel);

      air.link(a.radio, b.radio);
      a.radio.sight(b.radio);
      await settle();
      expect(discoveries, 1);

      air.unlink(a.radio, b.radio);
      now = now.add(const Duration(seconds: 20));
      await a.mesh.sendText('waiting', targetId: 'b');
      expect(b.received, isEmpty);

      air.link(a.radio, b.radio);
      a.radio.sight(b.radio);
      a.radio.sight(b.radio);
      await settle();

      expect(discoveries, 2);
      expect(b.received.single.payload, 'waiting');
    });

    test('announced display name changes without changing the peer identity', () async {
      final ns = await network(['a', 'b']);
      chain(ns);

      await ns[0].mesh.announcePresence();
      await settle();
      final original = ns[1].mesh.knownNodes['a']!.name;
      ns[0].mesh.updateUserName('A new name');
      await ns[0].mesh.announcePresence();
      await settle();

      expect(original, isNot('A new name'));
      expect(ns[1].mesh.knownNodes.keys, ['a']);
      expect(ns[1].mesh.knownNodes['a']!.name, 'A new name');
    });

    test('directed messages are relayed but only the target reports them', () async {
      final ns = await network(['a', 'b', 'c']);
      chain(ns);
      await ns[0].mesh.sendText('sana', targetId: 'c');
      await settle();
      expect(ns[1].received, isEmpty, reason: 'b relays without reporting');
      expect(ns[2].received.single.targetId, 'c');
    });
  });

  group('topology', () {
    Future<Set<String>> linksSeenBy(Node n) async =>
        {for (final l in await n.mesh.topology()) '${l.a}-${l.b}'};

    test('every device learns the links of the whole mesh', () async {
      final ns = await network(['a', 'b', 'c', 'd']);
      chain(ns);
      // The first round tells who is who, the second carries the links.
      for (var round = 0; round < 2; round++) {
        for (final n in ns) {
          await n.mesh.announcePresence(relay: true);
          await settle();
        }
      }
      for (final n in ns) {
        expect(await linksSeenBy(n), {'a-b', 'b-c', 'c-d'}, reason: n.id);
      }
      expect((await ns.first.mesh.topology()).first.transports, {TransportType.ble});
    });

    test('the links of a device that went silent disappear', () async {
      var now = DateTime.now();
      final [a, b, c] = [for (final id in ['a', 'b', 'c']) Node(air, id, clock: () => now)];
      nodes.addAll([a, b, c]);
      for (final n in [a, b, c]) {
        await n.start();
      }
      chain([a, b, c]);
      for (var round = 0; round < 2; round++) {
        for (final n in [a, b, c]) {
          await n.mesh.announcePresence(relay: true);
          await settle();
        }
      }
      expect(await linksSeenBy(a), {'a-b', 'b-c'});
      now = now.add(const Duration(seconds: 80));
      expect(await linksSeenBy(a), {'a-b'}, reason: 'own links are live');
    });

    test('malformed links do not cost the message', () {
      final now = DateTime.now();
      final wire = MeshMessage(
        id: 'm',
        senderId: 'a',
        senderName: 'A',
        type: MessageType.presence,
        priority: MessagePriority.low,
        payload: 'mesh',
        createdAt: now,
        expiresAt: now.add(const Duration(seconds: 45)),
        visitedNodes: const ['a'],
      ).toWire(now)
        ..['links'] = {'ble': ['b', 7, ''], 'nearby': 'x', 'warp': ['c']};
      final parsed = MeshMessage.fromWire(
        wire,
        receivedAt: now,
        maxTtl: const Duration(hours: 1),
        maxClockSkew: const Duration(hours: 1),
        maxPayloadBytes: 1024,
      );
      expect(parsed.links, {
        TransportType.ble: ['b'],
      });
      expect(parsed.forwarded('b').links, parsed.links);
    });
  });

  group('best path', () {
    /// Lets every device report its links to all others.
    Future<void> learnLinks(List<Node> ns) async {
      for (var round = 0; round < 2; round++) {
        for (final n in ns) {
          await n.mesh.announcePresence(relay: true);
          await settle();
        }
      }
      for (final n in ns) {
        n.radio.frames.clear();
      }
    }

    /// a - b - c - d, and the detour a - x - y - z - d.
    Future<Map<String, Node>> detour({DateTime Function()? clock}) async {
      final ns = {
        for (final id in ['a', 'b', 'c', 'd', 'x', 'y', 'z']) id: Node(air, id, clock: clock),
      };
      nodes.addAll(ns.values);
      for (final n in ns.values) {
        await n.start();
      }
      chain([for (final id in ['a', 'b', 'c', 'd']) ns[id]!]);
      chain([for (final id in ['a', 'x', 'y', 'z', 'd']) ns[id]!]);
      await learnLinks(ns.values.toList());
      return ns;
    }

    test('a direct message takes only the shortest route', () async {
      final ns = await detour();
      await ns['a']!.mesh.sendText('hi', targetId: 'd');
      await settle();
      expect(ns['d']!.received.where((m) => m.type == MessageType.text).single.visitedNodes,
          ['a', 'b', 'c']);
      expect(ns['x']!.radio.frames, isEmpty);
      expect(ns.values.fold(0, (n, node) => n + node.radio.frames.length), 3);
    });

    test('a broadcast still reaches everyone', () async {
      final ns = await detour();
      await ns['a']!.mesh.sendText('all');
      await settle();
      for (final n in ns.values.where((n) => n.id != 'a')) {
        expect(n.received.where((m) => m.payload == 'all'), hasLength(1), reason: n.id);
      }
    });

    test('when the next device is gone the message takes the other way', () async {
      final ns = await detour();
      air.unlink(ns['a']!.radio, ns['b']!.radio);
      await ns['a']!.mesh.sendText('hi', targetId: 'd');
      await settle();
      expect(ns['d']!.received.where((m) => m.payload == 'hi').single.visitedNodes,
          ['a', 'x', 'y', 'z']);
    });

    test('a message lost with a link arrives by resend, reported once', () async {
      final ns = await detour();
      final repeats = <MeshMessage>[];
      ns['d']!.mesh.onResent.listen(repeats.add);
      ns['b']!.radio.swallow = true; // b takes it, but it never leaves
      final sent = await ns['a']!.mesh.sendText('hi', targetId: 'd');
      await settle();
      expect(ns['d']!.received.where((m) => m.payload == 'hi'), isEmpty);

      expect(await ns['a']!.mesh.resend(sent), isTrue);
      await settle();
      expect(ns['d']!.received.where((m) => m.payload == 'hi'), hasLength(1));
      expect(repeats, isEmpty);

      // The confirmation got lost: the next try is only a repeat.
      expect(await ns['a']!.mesh.resend(sent), isTrue);
      await settle();
      expect(ns['d']!.received.where((m) => m.payload == 'hi'), hasLength(1));
      expect(repeats.map((m) => m.id), [sent.id]);

      ns['a']!.mesh.confirmDelivered([sent.id]);
      expect(ns['a']!.mesh.isWaiting(sent.id), isFalse);
    });

    test('relays that already carried a message carry its resend', () async {
      final ns = await network(['a', 'b', 'c']);
      chain(ns);
      await learnLinks(ns);
      ns[1].radio.swallow = true;
      final sent = await ns[0].mesh.sendText('hi', targetId: 'c');
      await settle();
      expect(ns[2].received.where((m) => m.payload == 'hi'), isEmpty);
      ns[1].radio.swallow = false;
      await ns[0].mesh.resend(sent);
      await settle();
      expect(ns[2].received.where((m) => m.payload == 'hi'), hasLength(1));
    });

    test('only own messages can be sent again', () async {
      final [a, b] = await network(['a', 'b']);
      air.link(a.radio, b.radio);
      final direct = await a.mesh.sendText('hi', targetId: 'b');
      await settle();
      expect(await b.mesh.resend(direct), isFalse);
    });

    test('a broadcast lost on a relay reaches everyone by resend, once', () async {
      final ns = await network(['a', 'b', 'c']);
      chain(ns);
      final repeats = <String>[];
      ns[1].mesh.onResent.listen((m) => repeats.add(m.id));
      ns[1].radio.swallow = true;
      final sent = await ns[0].mesh.sendText('all');
      await settle();
      expect(ns[2].received.where((m) => m.payload == 'all'), isEmpty);
      ns[1].radio.swallow = false;
      expect(await ns[0].mesh.resend(sent), isTrue);
      await settle();
      for (final n in ns.skip(1)) {
        expect(n.received.where((m) => m.payload == 'all'), hasLength(1));
      }
      expect(repeats, [sent.id]);
    });

    test('reconnecting keeps the mesh working', () async {
      final [a, b] = await network(['a', 'b']);
      air.link(a.radio, b.radio);
      await a.mesh.reconnect();
      expect(a.mesh.isRunning, isTrue);
      await a.mesh.sendText('back');
      await settle();
      expect(b.received.where((m) => m.payload == 'back'), hasLength(1));
    });
  });

  group('store and forward', () {
    test('a message sent with nobody in range goes out when a peer appears', () async {
      final ns = await network(['a', 'b']);
      await ns[0].mesh.sendSos(latitude: 39.9, longitude: 32.8);
      expect(ns[0].mesh.pendingCount, 1);
      expect(ns[0].radio.urgent, isTrue, reason: 'discovery hunts while something waits');

      air.link(ns[0].radio, ns[1].radio);
      ns[0].radio.sight(ns[1].radio);
      await settle();
      expect(ns[1].received.single.type, MessageType.sos);
      expect(ns[0].mesh.pendingCount, 0);
      expect(ns[0].radio.urgent, isFalse);
    });

    test('a relay with nobody further keeps the message for later', () async {
      final ns = await network(['a', 'b', 'c']);
      air.link(ns[0].radio, ns[1].radio);
      await ns[0].mesh.sendText('ilet');
      await settle();
      expect(ns[1].mesh.pendingCount, 1);
      air.link(ns[1].radio, ns[2].radio);
      ns[1].radio.sight(ns[2].radio);
      await settle();
      expect(ns[2].received.single.payload, 'ilet');
    });

    test('a delivered message is still offered to peers that appear later', () async {
      final ns = await network(['a', 'b', 'c']);
      air.link(ns[0].radio, ns[1].radio);
      await ns[0].mesh.sendText('herkese');
      await settle();
      expect(ns[1].received, hasLength(1));
      expect(ns[0].mesh.pendingCount, 0, reason: 'reached someone');

      await Future<void>.delayed(const Duration(milliseconds: 2100)); // sighting flush gap
      air.link(ns[0].radio, ns[2].radio);
      ns[0].radio.sight(ns[2].radio);
      await settle();
      expect(ns[2].received.single.payload, 'herkese');
      expect(ns[1].received, hasLength(1), reason: 'b is not written to again');
    });

    test('a peer sighted right after another is served when the flush gap ends', () async {
      final ns = await network(['a', 'b', 'c']);
      await ns[0].mesh.sendSos(latitude: 1, longitude: 2); // nobody in range: queued
      air.link(ns[0].radio, ns[1].radio);
      ns[0].radio.sight(ns[1].radio); // flushes now
      await settle();
      expect(ns[1].received, hasLength(1));

      air.link(ns[0].radio, ns[2].radio);
      ns[0].radio.sight(ns[2].radio); // inside the gap: coalesced, not dropped
      await settle();
      expect(ns[2].received, isEmpty, reason: 'the gap still holds back a broadcast storm');
      await Future<void>.delayed(const Duration(milliseconds: 2100));
      await settle();
      expect(ns[2].received.single.type, MessageType.sos, reason: 'one flush when the gap ends');
      expect(ns[1].received, hasLength(1), reason: 'b is not written to again');
    });

    test('a peer that appears during a slow flush gets another round', () async {
      final ns = await network(['a', 'b', 'c']);
      await ns[0].mesh.sendSos(latitude: 1, longitude: 2);
      final gate = ns[0].radio.gate = Completer<void>();
      air.link(ns[0].radio, ns[1].radio);
      ns[0].radio.sight(ns[1].radio); // flush starts; its write to b stalls
      await settle();
      await Future<void>.delayed(const Duration(milliseconds: 2100));
      air.link(ns[0].radio, ns[2].radio);
      ns[0].radio.sight(ns[2].radio); // arrives while the flush is still writing
      ns[0].radio.gate = null;
      gate.complete();
      await settle();
      expect(ns[1].received, hasLength(1));
      expect(ns[2].received.single.type, MessageType.sos,
          reason: 'c missed the first round: the flush runs once more');
    });

    test('consecutive text sends can queue while Bluetooth is busy', () async {
      var now = DateTime.now();
      final sender = Node(air, 'a', clock: () => now);
      final recipient = Node(air, 'b', clock: () => now);
      nodes.addAll([sender, recipient]);
      await sender.start();
      await recipient.start();
      air.link(sender.radio, recipient.radio);

      final gate = sender.radio.gate = Completer<void>();
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });

      await sender.mesh.sendText('first', waitForTransport: false)
          .timeout(const Duration(seconds: 1));
      expect(sender.radio.broadcasts, 1);
      now = now.add(const Duration(seconds: 3));
      await sender.mesh.sendText('second', waitForTransport: false)
          .timeout(const Duration(seconds: 1));
      expect(sender.mesh.pendingCount, 2);
      expect(recipient.received, isEmpty);

      sender.radio.gate = null;
      gate.complete();
      await settle();
      expect(recipient.received.map((m) => m.payload), ['first', 'second']);
    });

    test('live messages survive stop and start', () async {
      final ns = await network(['a', 'b']);
      await ns[0].mesh.sendSos(latitude: 1, longitude: 2);
      await ns[0].mesh.stop();
      await ns[0].start();
      expect(ns[0].mesh.pendingCount, 1, reason: 'restored from the store');
      air.link(ns[0].radio, ns[1].radio);
      ns[0].radio.sight(ns[1].radio);
      await settle();
      expect(ns[1].received.single.type, MessageType.sos);
    });
  });

  group('network key', () {
    test('only devices with the same key take part', () async {
      final team = await network(['a', 'b'], config: MeshConfig(networkKey: key()));
      final outsider = await network(['x'], config: MeshConfig(networkKey: key(2)));
      final open = await network(['y']);
      air
        ..link(team[0].radio, team[1].radio)
        ..link(team[0].radio, outsider[0].radio)
        ..link(team[0].radio, open[0].radio);
      await team[0].mesh.sendText('gizli');
      await settle();
      expect(team[1].received.single.payload, 'gizli');
      expect(outsider[0].received, isEmpty);
      expect(open[0].received, isEmpty);
      expect(team[0].mesh.isSealed, isTrue);

      await open[0].mesh.sendText('sahte');
      await settle();
      expect(team[0].received, isEmpty, reason: 'unsealed messages are not accepted');
    });

    test('clocks: devices further apart than maxClockSkew do not hear each other', () async {
      Future<Node> device(String id, Duration off, Duration skew) async {
        final n = Node(air, id,
            config: MeshConfig(maxClockSkew: skew), clock: () => DateTime.now().add(off));
        nodes.add(n);
        await n.start();
        return n;
      }

      // Two hours apart, one tolerated: each side sees the other's messages as
      // too far in the future (or, the other way, still fresh enough).
      final a = await device('a', Duration.zero, const Duration(hours: 1));
      final late = await device('b', const Duration(hours: -2), const Duration(hours: 1));
      air.link(a.radio, late.radio);
      await a.mesh.sendCommand('ileri');
      await settle();
      expect(late.received, isEmpty, reason: 'created 2 h in the future by its clock');

      // With a wider tolerance the same pair talks (the app judges the time).
      final c = await device('c', Duration.zero, const Duration(hours: 48));
      final d = await device('d', const Duration(hours: -20), const Duration(hours: 48));
      air.link(c.radio, d.radio);
      await c.mesh.sendCommand('ileri');
      await d.mesh.sendCommand('geri');
      await settle();
      expect(d.received.single.payload, 'ileri');
      expect(c.received.single.payload, 'geri');
      expect(c.received.single.createdAt.isBefore(DateTime.now().subtract(const Duration(hours: 19))),
          isTrue,
          reason: 'dated by the sender\'s clock');
    });

    test('a wrong key length is refused when the network is created', () {
      expect(
          () => MeshNetwork.custom(config: MeshConfig(networkKey: key().sublist(0, 16)), transports: []),
          throwsArgumentError);
    });
  });

  group('nodes', () {
    test('a sighting counts as a neighbour; a message names the node', () async {
      final ns = await network(['a', 'b']);
      chain(ns);
      ns[1].radio.sight(ns[0].radio);
      await settle();
      expect(ns[1].mesh.neighborCount, 1);
      expect(ns[1].mesh.knownNodes, isEmpty, reason: 'a token alone has no name');

      await ns[0].mesh.broadcastLocation(latitude: 41.0, longitude: 29.0);
      await settle();
      final a = ns[1].mesh.knownNodes['a']!;
      expect([a.name, a.latitude, a.longitude], ['User a', 41.0, 29.0]);

      ns[1].radio.sight(ns[0].radio, rssi: -42);
      await settle();
      expect(ns[1].mesh.knownNodes['a']!.signalStrength, -42,
          reason: 'later sightings of the token update the named node');
      expect(ns[1].mesh.neighborCount, 1, reason: 'token and owner are one neighbour');
    });

    test('an SOS stays until it is cancelled', () async {
      final ns = await network(['a', 'b']);
      chain(ns);
      await ns[0].mesh.sendSos(latitude: 39.9, longitude: 32.8);
      expect(ns[0].mesh.strategy, TransportStrategy.emergency);
      await settle();
      expect(ns[1].mesh.knownNodes['a']!.status, NodeStatus.sos);

      await ns[0].mesh.broadcastLocation(latitude: 39.91, longitude: 32.81);
      await settle();
      expect(ns[1].mesh.knownNodes['a']!.status, NodeStatus.sos,
          reason: 'routine traffic does not clear a distress marker');

      await ns[0].mesh.cancelSos();
      await settle();
      expect(ns[1].mesh.knownNodes['a']!.status, NodeStatus.active);
      expect(ns[0].mesh.strategy, TransportStrategy.balanced);
    });

    test('a late copy of an old SOS does not undo its newer cancellation', () async {
      final ns = await network(['a', 'b']);
      await ns[0].mesh.sendSos(latitude: 1, longitude: 1);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await ns[0].mesh.cancelSos();
      // Nobody in range: both wait. When b appears the newer cancel goes
      // first and the old SOS after it.
      air.link(ns[0].radio, ns[1].radio);
      ns[0].radio.sight(ns[1].radio);
      await settle();
      expect(ns[1].received.map((m) => m.type).toList(),
          [MessageType.sosCancel, MessageType.sos]);
      expect(ns[1].mesh.knownNodes['a']!.status, NodeStatus.active);
    });
  });

  group('lifecycle and limits', () {
    test('sending before start or after stop fails loudly', () async {
      final n = Node(air, 'a');
      nodes.add(n);
      expect(() => n.mesh.sendText('x'), throwsStateError);
      await n.start();
      await n.mesh.stop();
      expect(() => n.mesh.sendText('x'), throwsStateError);
      await n.start();
      expect(n.mesh.isRunning, isTrue, reason: 'a stopped mesh can start again');
    });

    test('payloads over the limit are refused; empty user ids too', () async {
      final ns = await network(['a'], config: const MeshConfig(maxPayloadBytes: 8));
      expect(() => ns[0].mesh.sendText('çok uzun mesaj'), throwsArgumentError);
      expect(() => ns[0].mesh.start(userId: '', userName: 'x'), throwsArgumentError);
      expect(() => ns[0].mesh.sendSos(latitude: 91, longitude: 0), throwsArgumentError);
    });

    test('overlapping start and stop calls leave a consistent state', () async {
      final n = Node(air, 'a');
      nodes.add(n);
      await Future.wait([n.start(), n.mesh.stop(), n.start()]);
      expect(n.mesh.isRunning, isTrue);
      expect(n.radio.active, isTrue);
    });

    test('active transports are reported when the radio goes and when it is back', () async {
      final ns = await network(['a']);
      final changes = <List<TransportType>>[];
      final sub = ns[0].mesh.onActiveTransportsChanged.listen(changes.add);
      ns[0].radio.active = false; // Bluetooth off
      await settle();
      ns[0].radio.active = true; // back, and re-established
      await settle();
      ns[0].radio.active = true; // no change, no event
      await settle();
      expect(changes, [<TransportType>[], [TransportType.ble]]);
      // Cancels at once, as a plain Future<void> (onTimeout's type must fit).
      await sub.cancel().timeout(const Duration(seconds: 1), onTimeout: () {});
    });

    test('dispose during traffic is safe and final', () async {
      final ns = await network(['a', 'b']);
      chain(ns);
      final sending = ns[0].mesh.sendText('son');
      await ns[1].mesh.dispose();
      await sending;
      await settle();
      expect(() => ns[1].start(), throwsStateError);
    });

    test('history is kept in memory when persistence is off', () async {
      final ns = await network(['a', 'b'], config: const MeshConfig(persistData: false));
      chain(ns);
      await ns[0].mesh.sendText('bir');
      await settle();
      final history = await ns[1].mesh.getMessages();
      expect(history.single.payload, 'bir');
    });
  });

  group('TransportSelector', () {
    const selector = TransportSelector();
    final both = {TransportType.ble, TransportType.nearby};
    MeshMessage msg(MessagePriority p) => MeshMessage(
          id: 'x',
          senderId: 'a',
          senderName: '',
          type: MessageType.text,
          priority: p,
          payload: '',
          createdAt: DateTime(2026),
          expiresAt: DateTime(2027),
        );

    test('saving power means BLE only, unless it is critical', () {
      expect(
          selector.select(
              message: msg(MessagePriority.normal),
              strategy: TransportStrategy.lowPower,
              batteryLevel: null,
              running: both),
          [TransportType.ble]);
      expect(
          selector.select(
              message: msg(MessagePriority.normal),
              strategy: TransportStrategy.balanced,
              batteryLevel: 0.1,
              running: both),
          [TransportType.ble]);
      expect(
          selector.select(
              message: msg(MessagePriority.critical),
              strategy: TransportStrategy.lowPower,
              batteryLevel: 0.05,
              running: both),
          [TransportType.nearby, TransportType.ble]);
    });

    test('a message is never left without a road', () {
      expect(
          selector.select(
              message: msg(MessagePriority.low),
              strategy: TransportStrategy.lowPower,
              batteryLevel: 0.05,
              running: {TransportType.nearby}),
          [TransportType.nearby]);
      expect(
          selector.select(
              message: msg(MessagePriority.low),
              strategy: TransportStrategy.balanced,
              batteryLevel: null,
              running: const {}),
          isEmpty);
    });
  });
}
