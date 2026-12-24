import 'dart:io';

import 'package:flutter_mesh_network_example/features/mesh_chat/application/app_log.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_topology_flutter/mesh_topology_flutter.dart';

void main() {
  test('library failures are listed with the device name', () {
    final log = AppLog(nameOf: (peer) => peer == 'token' ? 'iPad M3' : null);
    addTearDown(log.dispose);
    MeshLogger.failure('Wi-Fi', 'Wi-Fi link lost', peer: 'token');
    MeshLogger.failure('Wi-Fi', 'Wi-Fi link lost', peer: 'stranger');
    expect(log.failures.map((l) => l.message), [
      'Wi-Fi link lost',
      'iPad M3: Wi-Fi link lost',
    ]);
  });

  test('repeats are counted instead of listed', () {
    final log = AppLog();
    addTearDown(log.dispose);
    log
      ..add('A', 'one', isFailure: true)
      ..add('A', 'two', isFailure: true)
      ..add('A', 'one', isFailure: true)
      ..add('A', 'one');
    expect(log.failures.map((l) => (l.message, l.count)), [
      ('one', 2),
      ('two', 1),
    ]);
    expect(log.all, hasLength(3));
  });

  test('failures survive a restart; clearing removes them', () async {
    final folder = await Directory.systemTemp.createTemp('mesh_log');
    addTearDown(() => folder.delete(recursive: true));
    final file = File('${folder.path}/log.json');

    final first = AppLog(file: () async => file);
    first.add('A', 'kept', isFailure: true);
    await Future<void>.delayed(const Duration(milliseconds: 2300));
    first.dispose();

    final second = AppLog(file: () async => file);
    addTearDown(second.dispose);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(second.failures.single.message, 'kept');
    second.clear();
    expect(second.all, isEmpty);
  });
}
