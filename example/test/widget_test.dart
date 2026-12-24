import 'dart:async';

import 'package:flutter/material.dart';
import 'package:mesh_topology_flutter/mesh_topology_flutter.dart';
import 'package:flutter_mesh_network_example/features/mesh_chat/application/background_mesh_service.dart';
import 'package:flutter_mesh_network_example/features/mesh_chat/application/mesh_chat_session.dart';
import 'package:flutter_mesh_network_example/features/mesh_chat/application/mesh_distances.dart';
import 'package:flutter_mesh_network_example/features/mesh_chat/application/message_receipts.dart';
import 'package:flutter_mesh_network_example/features/mesh_chat/data/chat_archive.dart';
import 'package:flutter_mesh_network_example/features/mesh_chat/data/chat_profile.dart';
import 'package:flutter_mesh_network_example/features/mesh_chat/presentation/mesh_chat_page.dart';
import 'package:flutter_mesh_network_example/features/mesh_chat/presentation/widgets/mesh_peers_sheet.dart';
import 'package:flutter_mesh_network_example/features/mesh_chat/presentation/widgets/message_bubble.dart';
import 'package:flutter_test/flutter_test.dart';

class _IdleTransport implements MeshTransport {
  final _messages = StreamController<MeshMessage>.broadcast();
  final _sightings = StreamController<PeerSighting>.broadcast();
  final _activity = StreamController<bool>.broadcast();
  bool _active = false;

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

  @override
  Future<bool> start({
    required String userId,
    required String userName,
    double? latitude,
    double? longitude,
  }) async {
    _active = true;
    _activity.add(true);
    return true;
  }

  @override
  Future<Set<String>> broadcast(
    MeshMessage message, {
    Set<String> delivered = const {},
  }) async => const {};

  @override
  Future<void> updateLocation(double latitude, double longitude) async {}

  @override
  void setUrgentDiscovery(bool urgent) {}

  @override
  Future<void> stop() async {
    _active = false;
  }

  @override
  Future<void> dispose() async {
    await stop();
    await _messages.close();
    await _sightings.close();
    await _activity.close();
  }
}

MeshChatSession _buildSession({Map<String, String>? prefs}) {
  const config = MeshConfig(persistData: false);
  return MeshChatSession(
    profiles: ChatProfileStore(backend: MemoryKeyValueBackend(prefs)),
    archive: MemoryChatArchive(),
    background: BackgroundMeshService(),
    mesh: MeshNetwork.custom(
      config: config,
      transports: [_IdleTransport()],
      store: MemoryMeshStore(),
    ),
    requestPermissions: () async => true,
  );
}

void main() {
  testWidgets('first launch asks for display name and opens chats list', (
    WidgetTester tester,
  ) async {
    final session = _buildSession();
    addTearDown(() async {
      session.dispose();
      await tester.pump();
    });

    await tester.pumpWidget(MaterialApp(home: MeshChatPage(session: session)));
    await tester.pumpAndSettle();

    expect(find.text('Welcome to Mesh Chat'), findsOneWidget);
    expect(find.text('Start Chatting'), findsOneWidget);

    await tester.enterText(find.byType(TextField), 'Hari');
    await tester.pump();
    await tester.tap(find.text('Start Chatting'));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pumpAndSettle();

    expect(find.text('Chats'), findsOneWidget);
    expect(find.text('Chatting as Hari'), findsOneWidget);
    expect(find.text('Nearby Chat'), findsOneWidget);
  });

  testWidgets('saved name skips prompt, shows chats list, opens Nearby Chat', (
    WidgetTester tester,
  ) async {
    final session = _buildSession(
      prefs: {'mesh.chat.identity': 'hari-id', 'mesh.chat.displayName': 'Hari'},
    );
    addTearDown(() async {
      session.dispose();
      await tester.pump();
    });

    await tester.pumpWidget(MaterialApp(home: MeshChatPage(session: session)));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pumpAndSettle();

    expect(find.text('Welcome to Mesh Chat'), findsNothing);
    expect(find.text('Chats'), findsOneWidget);
    expect(find.text('Nearby Chat'), findsOneWidget);

    await tester.tap(find.text('Nearby Chat'));
    await tester.pumpAndSettle();

    expect(session.isRunning, isTrue);
    expect(find.text('No messages yet'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'Hello mesh!');
    await tester.pump();
    await tester.tap(find.byTooltip('Send message'));
    await tester.pumpAndSettle();

    expect(find.text('Hello mesh!'), findsOneWidget);
    expect(find.text('Sent'), findsOneWidget);
  });

  testWidgets('message bubble displays Sent, Delivered, and Read statuses', (
    WidgetTester tester,
  ) async {
    final now = DateTime(2026, 12, 15, 15, 0);
    MeshMessage msg(String id) => MeshMessage(
      id: id,
      senderId: 'me',
      senderName: 'Hari',
      type: MessageType.text,
      priority: MessagePriority.normal,
      payload: 'Msg $id',
      createdAt: now,
      expiresAt: now.add(const Duration(hours: 1)),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Column(
            children: [
              MessageBubble(
                message: msg('1'),
                mine: true,
                showSender: false,
                status: MessageDeliveryStatus.sent,
              ),
              MessageBubble(
                message: msg('2'),
                mine: true,
                showSender: false,
                status: MessageDeliveryStatus.delivered,
              ),
              MessageBubble(
                message: msg('3'),
                mine: true,
                showSender: false,
                status: MessageDeliveryStatus.read,
              ),
            ],
          ),
        ),
      ),
    );

    expect(find.text('Sent'), findsOneWidget);
    expect(find.text('Delivered'), findsOneWidget);
    expect(find.text('Read'), findsOneWidget);
  });

  testWidgets('the mesh peer sheet separates devices from distances', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(360, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MeshPeersSheet(
            peers: const [],
            localId: 'local',
            distances: MeshDistances(),
            onShareLocation: () {},
            sharingLocation: false,
          ),
        ),
      ),
    );
    expect(find.text('No devices heard recently.'), findsOneWidget);
    await tester.tap(find.text('Distances'));
    await tester.pumpAndSettle();
    expect(find.text('Share my location'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('an undelivered message can be sent again', (tester) async {
    var retries = 0;
    final now = DateTime.now();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MessageBubble(
            message: MeshMessage(
              id: 'x',
              senderId: 'me',
              senderName: 'Me',
              targetId: 'you',
              type: MessageType.text,
              priority: MessagePriority.normal,
              payload: 'Hello',
              createdAt: now,
              expiresAt: now.add(const Duration(hours: 1)),
            ),
            mine: true,
            showSender: false,
            notDelivered: true,
            onRetry: () => retries++,
          ),
        ),
      ),
    );
    await tester.tap(find.text('Not delivered · Tap to retry'));
    expect(retries, 1);
  });
}
