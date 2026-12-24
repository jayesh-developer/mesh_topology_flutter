import 'dart:async';

import 'package:mesh_topology_flutter/mesh_topology_flutter.dart';
import 'package:flutter_mesh_network_example/features/mesh_chat/application/background_mesh_service.dart';
import 'package:flutter_mesh_network_example/features/mesh_chat/application/mesh_chat_session.dart';
import 'package:flutter_mesh_network_example/features/mesh_chat/application/message_receipts.dart';
import 'package:flutter_mesh_network_example/features/mesh_chat/data/chat_archive.dart';
import 'package:flutter_mesh_network_example/features/mesh_chat/data/chat_profile.dart';
import 'package:flutter_test/flutter_test.dart';

class _InMemoryBus {
  /// Direct texts vanish while every write still succeeds.
  bool loseTexts = false;

  final radios = <_SimTransport>[];

  void deliver(MeshMessage message, _SimTransport from) {
    if (loseTexts && message.type == MessageType.text) return;
    for (final radio in radios) {
      if (identical(radio, from) || !radio.isActive) continue;
      radio.deliver(message);
    }
  }
}

class _SimTransport implements MeshTransport {
  _SimTransport(this.bus, this.codec);

  final _InMemoryBus bus;
  final MeshCodec codec;
  final _messages = StreamController<MeshMessage>.broadcast();
  final _sightings = StreamController<PeerSighting>.broadcast();
  final _activity = StreamController<bool>.broadcast();
  bool _active = false;
  String? _userId;

  @override
  TransportType get type => TransportType.ble;

  @override
  bool get isActive => _active;

  @override
  Stream<bool> get activity => _activity.stream;

  @override
  Stream<MeshMessage> get messages => _messages.stream;

  @override
  Stream<PeerSighting> get sightings => _sightings.stream;

  void deliver(MeshMessage message) {
    for (final body in FrameReader().add(codec.encode(message))) {
      final decoded = codec.decode(body);
      if (decoded != null && !_messages.isClosed) {
        _messages.add(decoded);
      }
    }
  }

  @override
  Future<bool> start({
    required String userId,
    required String userName,
    double? latitude,
    double? longitude,
  }) async {
    _userId = userId;
    _active = true;
    bus.radios.add(this);
    _activity.add(true);
    for (final other in bus.radios) {
      if (!identical(other, this) && other._userId != null) {
        _sightings.add(
          PeerSighting(transport: TransportType.ble, userId: other._userId),
        );
        other._sightings.add(
          PeerSighting(transport: TransportType.ble, userId: userId),
        );
      }
    }
    return true;
  }

  @override
  Future<Set<String>> broadcast(
    MeshMessage message, {
    Set<String> delivered = const {},
  }) async {
    if (!_active) return const {};
    bus.deliver(message, this);
    return {
      for (final r in bus.radios)
        if (!identical(r, this) && r._userId != null) r._userId!,
    };
  }

  @override
  Future<void> updateLocation(double latitude, double longitude) async {}

  @override
  void setUrgentDiscovery(bool urgent) {}

  @override
  Future<void> stop() async {
    _active = false;
    bus.radios.remove(this);
    if (!_activity.isClosed) _activity.add(false);
  }

  @override
  Future<void> dispose() async {
    await stop();
    await _messages.close();
    await _sightings.close();
    await _activity.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const config = MeshConfig(persistData: false);

  MeshChatSession createSession({
    required _InMemoryBus bus,
    required MemoryKeyValueBackend prefs,
    MemoryChatArchive? archive,
  }) {
    final transport = _SimTransport(bus, MeshCodec(config));
    final mesh = MeshNetwork.custom(
      config: config,
      transports: [transport],
      store: MemoryMeshStore(),
    );
    return MeshChatSession(
      profiles: ChatProfileStore(backend: prefs),
      archive: archive ?? MemoryChatArchive(),
      background: BackgroundMeshService(),
      mesh: mesh,
      requestPermissions: () async => true,
    );
  }

  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 100));

  test('prompts for name first when missing, skips when saved', () async {
    final bus = _InMemoryBus();
    final prefs = MemoryKeyValueBackend();

    final firstLaunch = createSession(bus: bus, prefs: prefs);
    await settle();

    expect(firstLaunch.profileLoaded, isTrue);
    expect(firstLaunch.needsNameSetup, isTrue);
    expect(firstLaunch.isRunning, isFalse);

    final saved = await firstLaunch.saveInitialName('  Hari  ');
    expect(saved, isTrue);
    await settle();

    expect(firstLaunch.displayName, 'Hari');
    expect(firstLaunch.needsNameSetup, isFalse);
    expect(firstLaunch.isRunning, isTrue);

    firstLaunch.dispose();

    final secondLaunch = createSession(bus: bus, prefs: prefs);
    addTearDown(secondLaunch.dispose);
    await settle();

    expect(secondLaunch.profileLoaded, isTrue);
    expect(secondLaunch.needsNameSetup, isFalse);
    expect(secondLaunch.displayName, 'Hari');
    expect(secondLaunch.isRunning, isTrue);
  });

  test('nearby and direct chats track sent, delivered, and read states', () async {
    final bus = _InMemoryBus();
    final alice = createSession(
      bus: bus,
      prefs: MemoryKeyValueBackend({
        'mesh.chat.identity': 'alice-id',
        'mesh.chat.displayName': 'Alice',
      }),
    );
    final bob = createSession(
      bus: bus,
      prefs: MemoryKeyValueBackend({
        'mesh.chat.identity': 'bob-id',
        'mesh.chat.displayName': 'Bob',
      }),
    );
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);
    await settle();

    // Alice opens Nearby Chat and sends a broadcast while Bob is on Chats List.
    alice.openConversation(null);
    final nearbyMsg = await alice.sendText('Hello nearby!');
    // Wait past MeshRouter's 2s sighting flush gap so the queued text flushes.
    await Future<void>.delayed(const Duration(milliseconds: 2200));
    await settle();

    expect(alice.statusOf(nearbyMsg.id), MessageDeliveryStatus.delivered);
    expect(bob.unreadCountFor(null), 1);
    expect(bob.lastNearbyMessage?.payload, 'Hello nearby!');

    // Bob opens Nearby Chat -> unread clears and Alice sees Read.
    bob.openConversation(null);
    await settle();

    expect(bob.unreadCountFor(null), 0);
    expect(alice.statusOf(nearbyMsg.id), MessageDeliveryStatus.read);

    // Bob sends a 1-to-1 message to Alice while Alice is already inside Bob's chat.
    await Future<void>.delayed(const Duration(milliseconds: 2200));
    bob.openConversation('alice-id');
    alice.openConversation('bob-id');
    final directMsg = await bob.sendText('Hey Alice', targetId: 'alice-id');
    await settle();

    expect(bob.statusOf(directMsg.id), MessageDeliveryStatus.read);
    expect(alice.conversationMessagesFor('bob-id').first.payload, 'Hey Alice');
  });

  test('a lost direct message is sent again until it is confirmed', () async {
    final bus = _InMemoryBus();
    MeshChatSession person(String id, String name) => createSession(
      bus: bus,
      prefs: MemoryKeyValueBackend({
        'mesh.chat.identity': id,
        'mesh.chat.displayName': name,
      }),
    );
    final alice = person('alice-id', 'Alice');
    final bob = person('bob-id', 'Bob');
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);
    await Future<void>.delayed(const Duration(milliseconds: 2500));
    expect(alice.meshPeerCount, 1);

    bus.loseTexts = true;
    final lost = await alice.sendText('Hello?', targetId: 'bob-id');
    await Future<void>.delayed(const Duration(seconds: 3));
    expect(bob.conversationMessagesFor('alice-id'), isEmpty);
    bus.loseTexts = false;

    // First repeat after 15 s; links are checked every 3 s.
    await Future<void>.delayed(const Duration(seconds: 17));
    expect(bob.conversationMessagesFor('alice-id'), hasLength(1));
    expect(alice.statusOf(lost.id), MessageDeliveryStatus.delivered);
    expect(alice.isNotDelivered(lost.id), isFalse);
    expect(
      alice.log.all.where((l) => l.message.startsWith('Sending again to Bob')),
      hasLength(1),
    );
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('a lost Nearby Chat message is sent again', () async {
    final bus = _InMemoryBus();
    MeshChatSession person(String id, String name) => createSession(
      bus: bus,
      prefs: MemoryKeyValueBackend({
        'mesh.chat.identity': id,
        'mesh.chat.displayName': name,
      }),
    );
    final alice = person('alice-id', 'Alice');
    final bob = person('bob-id', 'Bob');
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);
    // The link check that notices who is there runs every 3 s.
    await Future<void>.delayed(const Duration(milliseconds: 3500));

    bus.loseTexts = true;
    final lost = await alice.sendText('Anyone?');
    await Future<void>.delayed(const Duration(seconds: 3));
    expect(bob.lastNearbyMessage, isNull);
    bus.loseTexts = false;

    await Future<void>.delayed(const Duration(seconds: 17));
    expect(bob.lastNearbyMessage?.id, lost.id);
    expect(bob.unreadCountFor(null), 1);
    expect(alice.statusOf(lost.id), MessageDeliveryStatus.delivered);
    expect(
      alice.log.all.map((l) => l.message),
      contains('Sending again to Nearby Chat (try 2)'),
    );
  }, timeout: const Timeout(Duration(seconds: 60)));
}
