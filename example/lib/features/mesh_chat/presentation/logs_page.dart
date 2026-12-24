import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../application/app_log.dart';

/// Failures (and, on request, everything else) this device logged.
class LogsPage extends StatefulWidget {
  const LogsPage({super.key, required this.log});

  final AppLog log;

  @override
  State<LogsPage> createState() => _LogsPageState();
}

class _LogsPageState extends State<LogsPage> {
  bool _failuresOnly = true;

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: widget.log.toText()));
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('Logs copied')));
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.log,
    builder: (context, _) {
      final log = widget.log;
      final lines = _failuresOnly ? log.failures : log.all;
      final empty = log.all.isEmpty;
      return Scaffold(
        appBar: AppBar(
          title: const Text('Logs'),
          actions: [
            IconButton(
              tooltip: 'Copy logs',
              onPressed: empty ? null : () => unawaited(_copy()),
              icon: const Icon(Icons.copy),
            ),
            IconButton(
              tooltip: 'Clear logs',
              onPressed: empty ? null : log.clear,
              icon: const Icon(Icons.delete_outline),
            ),
          ],
        ),
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 720),
              child: Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                    child: SegmentedButton<bool>(
                      segments: [
                        ButtonSegment(
                          value: true,
                          label: Text('Failures (${log.failures.length})'),
                        ),
                        const ButtonSegment(
                          value: false,
                          label: Text('Everything'),
                        ),
                      ],
                      selected: {_failuresOnly},
                      onSelectionChanged: (value) =>
                          setState(() => _failuresOnly = value.single),
                    ),
                  ),
                  Expanded(
                    child: lines.isEmpty
                        ? Center(
                            child: Text(
                              _failuresOnly ? 'No failures' : 'Nothing yet',
                            ),
                          )
                        : ListView.builder(
                            itemCount: lines.length,
                            itemBuilder: (_, i) => _LogTile(lines[i]),
                          ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    },
  );
}

class _LogTile extends StatelessWidget {
  const _LogTile(this.line);

  final LogLine line;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final l = MaterialLocalizations.of(context);
    final time = line.time;
    final clock = [
      time.hour,
      time.minute,
      time.second,
    ].map((n) => '$n'.padLeft(2, '0')).join(':');
    final day = DateUtils.isSameDay(time, DateTime.now())
        ? ''
        : '${l.formatShortMonthDay(time)} ';
    return ListTile(
      dense: true,
      leading: Icon(
        line.isFailure ? Icons.error_outline : Icons.info_outline,
        color: line.isFailure ? colors.error : colors.onSurfaceVariant,
      ),
      title: Text(line.message),
      subtitle: Text(
        '$day$clock · ${line.tag}'
        '${line.count > 1 ? ' · ${line.count} times' : ''}',
      ),
    );
  }
}
