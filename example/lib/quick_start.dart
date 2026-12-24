// A complete chat in one screen, to start from:
//
//     flutter run -t lib/quick_start.dart
import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:mesh_topology_flutter/mesh_topology_flutter.dart';

import 'quick_start/mesh_client.dart';

void main() => runApp(const MaterialApp(home: QuickStartPage()));

class QuickStartPage extends StatefulWidget {
  const QuickStartPage({super.key});

  @override
  State<QuickStartPage> createState() => _QuickStartPageState();
}

class _QuickStartPageState extends State<QuickStartPage> {
  // No networkKey: fine for a try-out, not for real users.
  final _client = MeshClient.create(serviceName: 'mesh-demo');
  final _input = TextEditingController();
  final _messages = <MeshMessage>[];
  final _status = <String, SendStatus>{};
  String? _to; // null sends to everyone
  bool _allowed = true;

  // A real app uses its account id, or a random id saved once per install.
  final _me = 'user-${Random().nextInt(1 << 32)}';

  @override
  void initState() {
    super.initState();
    _client.incoming.listen((m) => _update(() => _messages.add(m)));
    _client.status.listen((s) => _update(() => _status[s.$1] = s.$2));
    _client.mesh.onNodeChanged.listen((_) => _update(() {}));
    unawaited(_start());
  }

  void _update(VoidCallback change) {
    if (mounted) setState(change);
  }

  Future<void> _start() async {
    final allowed = await _client.start(
      userId: _me,
      userName: 'User ${_me.substring(_me.length - 4)}',
    );
    _update(() => _allowed = allowed);
  }

  @override
  void dispose() {
    unawaited(_client.dispose());
    _input.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    final text = _input.text.trim();
    if (text.isEmpty || !_client.mesh.isRunning) return;
    _input.clear();
    final to = _to;
    final message = to == null
        ? await _client.sendToAll(text)
        : await _client.sendTo(to, text);
    _update(() => _messages.add(message));
  }

  @override
  Widget build(BuildContext context) {
    final people = _client.mesh.meshPeers;
    return Scaffold(
      appBar: AppBar(title: Text('${people.length} people in the mesh')),
      body: SafeArea(
        child: Column(
          children: [
            if (!_allowed)
              const ListTile(title: Text('Allow Bluetooth access in Settings')),
            Wrap(
              spacing: 8,
              children: [
                ChoiceChip(
                  label: const Text('Everyone'),
                  selected: _to == null,
                  onSelected: (_) => setState(() => _to = null),
                ),
                for (final person in people)
                  ChoiceChip(
                    label: Text(person.node.name),
                    selected: _to == person.node.id,
                    onSelected: (_) => setState(() => _to = person.node.id),
                  ),
              ],
            ),
            Expanded(
              child: ListView(
                children: [
                  for (final m in _messages)
                    ListTile(
                      title: Text(m.payload),
                      subtitle: Text(
                        m.senderId == _me
                            ? 'Me ${_status[m.id]?.name ?? ''}'
                            : m.senderName,
                      ),
                      onTap: _status[m.id] == SendStatus.failed
                          ? () => _client.retry(m)
                          : null,
                    ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.all(8),
              child: TextField(
                controller: _input,
                decoration: const InputDecoration(hintText: 'Message'),
                onSubmitted: (_) => _send(),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
