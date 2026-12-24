import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:mesh_topology_flutter/mesh_topology_flutter.dart';

import 'features/mesh_chat/presentation/mesh_chat_page.dart';
import 'features/mesh_chat/presentation/mesh_chat_theme.dart';

export 'features/mesh_chat/presentation/mesh_chat_page.dart' show MeshChatPage;

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  // Crashes also show up on the Logs screen.
  final report = FlutterError.onError;
  FlutterError.onError = (details) {
    MeshLogger.failure('Crash', details.exceptionAsString());
    report?.call(details);
  };
  PlatformDispatcher.instance.onError = (error, stack) {
    MeshLogger.failure('Crash', '$error');
    return false;
  };
  runApp(const ExampleApp());
}

class ExampleApp extends StatelessWidget {
  const ExampleApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Mesh Chat',
    debugShowCheckedModeBanner: false,
    theme: meshChatTheme(Brightness.light),
    darkTheme: meshChatTheme(Brightness.dark),
    home: const MeshChatPage(),
  );
}
