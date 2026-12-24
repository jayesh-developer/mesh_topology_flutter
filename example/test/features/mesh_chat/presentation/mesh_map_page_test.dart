import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_mesh_network_example/features/mesh_chat/application/app_log.dart';
import 'package:flutter_mesh_network_example/features/mesh_chat/application/mesh_chat_session.dart';
import 'package:flutter_mesh_network_example/features/mesh_chat/data/chat_archive.dart';
import 'package:flutter_mesh_network_example/features/mesh_chat/data/chat_profile.dart';
import 'package:flutter_mesh_network_example/features/mesh_chat/presentation/connection_page.dart';
import 'package:flutter_mesh_network_example/features/mesh_chat/presentation/mesh_chat_theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_topology_flutter/mesh_topology_flutter.dart';

/// A radio with fixed links whose messages the test makes up.
class _Radio implements MeshTransport, LinkReporting {
  _Radio(this.type, this.linked);

  @override
  final TransportType type;
  final Set<String> linked;
  final incoming = StreamController<MeshMessage>.broadcast();
  bool _active = false;

  @override
  Future<Set<String>> linkedPeers() async => linked;
  @override
  bool get isActive => _active;
  @override
  Stream<bool> get activity => const Stream.empty();
  @override
  Stream<MeshMessage> get messages => incoming.stream;
  @override
  Stream<PeerSighting> get sightings => const Stream.empty();
  @override
  Future<bool> start({
    required String userId,
    required String userName,
    double? latitude,
    double? longitude,
  }) async => _active = true;
  @override
  Future<Set<String>> broadcast(
    MeshMessage message, {
    Set<String> delivered = const {},
    Set<String>? only,
  }) async => const {};
  @override
  Future<void> updateLocation(double latitude, double longitude) async {}
  @override
  void setUrgentDiscovery(bool urgent) {}
  @override
  Future<void> stop() async => _active = false;
  @override
  Future<void> dispose() => incoming.close();
}

/// Set MESH_SHOTS to a folder to keep pictures of the screens.
Future<void> _shot(WidgetTester tester, String name) async {
  final folder = Platform.environment['MESH_SHOTS'];
  if (folder == null) return;
  final view = tester.binding.renderViews.first;
  await tester.runAsync(() async {
    final layer = view.debugLayer! as OffsetLayer;
    final image = await layer.toImage(view.paintBounds);
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    File('$folder/$name.png').writeAsBytesSync(data!.buffer.asUint8List());
  });
}

Future<void> _loadFonts() async {
  final root = Platform.environment['MESH_FONTS'];
  if (root == null) return;
  for (final (family, file) in [
    ('Roboto', 'Roboto-Regular.ttf'),
    ('MaterialIcons', 'MaterialIcons-Regular.otf'),
  ]) {
    final bytes = File('$root/$file').readAsBytesSync();
    await (FontLoader(
      family,
    )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
  }
}

void main() {
  testWidgets('ten devices: map, own links and logs', (tester) async {
    await tester.runAsync(_loadFonts);
    tester.view
      ..physicalSize = const Size(780, 1688)
      ..devicePixelRatio = 2;
    addTearDown(tester.view.reset);

    const names = [
      'iPad blue',
      'iPad M3',
      'iPad M2',
      'iPad testing',
      'iPhone 12',
      'Raj iPhone',
      'Priya iPhone',
      'Amit iPad',
      'Neha iPhone',
    ];
    String id(int i) => 'user-$i';
    final wifi = _Radio(TransportType.nearby, {id(0), id(1), id(2)});
    final ble = _Radio(TransportType.ble, {id(2), id(4)});
    final log = AppLog();
    final session = MeshChatSession(
      profiles: ChatProfileStore(
        backend: MemoryKeyValueBackend({
          'mesh.chat.identity': 'me',
          'mesh.chat.displayName': 'Tester',
        }),
      ),
      archive: MemoryChatArchive(),
      log: log,
      mesh: MeshNetwork.custom(
        config: const MeshConfig(persistData: false),
        transports: [wifi, ble],
        store: MemoryMeshStore(),
      ),
      requestPermissions: () async => true,
    );
    await tester.pump(const Duration(seconds: 1));
    if (session.needsNameSetup) await session.saveInitialName('Tester');
    await tester.pump(const Duration(seconds: 1));
    expect(session.isRunning, isTrue);

    final now = DateTime.now();
    for (var i = 0; i < names.length; i++) {
      wifi.incoming.add(
        MeshMessage(
          id: 'p$i',
          senderId: id(i),
          senderName: names[i],
          type: MessageType.presence,
          priority: MessagePriority.low,
          payload: MeshMessage.relayedPresencePayload,
          createdAt: now,
          expiresAt: now.add(const Duration(seconds: 45)),
          visitedNodes: [id(i)],
          links: {
            TransportType.nearby: [id((i + 1) % 9), id((i + 3) % 9)],
            if (i.isEven) TransportType.ble: [id((i + 4) % 9)],
          },
        ),
      );
    }
    MeshLogger.failure(
      'Bluetooth',
      'Could not connect (Timed out after 10s, code 1)',
    );
    // Past the periodic check that collects links.
    await tester.pump(const Duration(seconds: 4));
    await tester.pump();

    expect(
      session.meshLinks.where((l) => l.touches(session.userId!)),
      hasLength(4),
    );

    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: meshChatTheme(Brightness.light),
        home: ConnectionPage(session: session),
      ),
    );
    await tester.pump();
    expect(
      find.text('Linked to 3 over Wi-Fi, 2 over Bluetooth'),
      findsOneWidget,
    );
    expect(find.text('Direct · Wi-Fi + Bluetooth'), findsOneWidget);
    await _shot(tester, 'connection');

    Future<void> open(String title) async {
      await tester.tap(find.text(title));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
    }

    await open('Mesh map');
    expect(find.textContaining('10 devices'), findsOneWidget);
    expect(find.text('This device is linked to'), findsOneWidget);
    for (final name in names) {
      expect(find.text(name), findsWidgets, reason: name);
    }
    await _shot(tester, 'map');

    await tester.tap(find.text('iPad M3').first);
    await tester.pump();
    expect(find.text('This device → iPad M3'), findsOneWidget);
    expect(find.text('iPad M3 is linked to'), findsOneWidget);
    await _shot(tester, 'map_selected');

    await tester.pageBack();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await open('Logs');
    expect(find.textContaining('Could not connect'), findsOneWidget);
    expect(find.text('iPad blue joined the mesh'), findsNothing);
    await tester.tap(find.text('Everything'));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('iPad blue joined the mesh'), findsOneWidget);
    await _shot(tester, 'logs');

    await tester.pumpWidget(const SizedBox());
    session.dispose();
    await tester.pump(const Duration(seconds: 1));
  });
}
