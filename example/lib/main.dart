import 'package:flutter/material.dart';

import 'features/mesh_chat/presentation/mesh_chat_page.dart';
import 'features/mesh_chat/presentation/mesh_chat_theme.dart';

export 'features/mesh_chat/presentation/mesh_chat_page.dart' show MeshChatPage;

void main() => runApp(const ExampleApp());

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
