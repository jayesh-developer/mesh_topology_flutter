import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

@immutable
class BackgroundMeshStatus {
  const BackgroundMeshStatus({
    required this.supported,
    required this.notificationsGranted,
    required this.backgroundLocationGranted,
    required this.batteryOptimizationIgnored,
    required this.serviceRunning,
  });

  const BackgroundMeshStatus.unsupported()
    : supported = false,
      notificationsGranted = true,
      backgroundLocationGranted = true,
      batteryOptimizationIgnored = true,
      serviceRunning = false;

  final bool supported;
  final bool notificationsGranted;
  final bool backgroundLocationGranted;
  final bool batteryOptimizationIgnored;
  final bool serviceRunning;

  bool get needsPermissions =>
      supported && (!notificationsGranted || !backgroundLocationGranted);

  bool get needsBatteryExemption => supported && !batteryOptimizationIgnored;

  bool get isFullyEnabled =>
      !supported ||
      (notificationsGranted &&
          backgroundLocationGranted &&
          batteryOptimizationIgnored &&
          serviceRunning);

  factory BackgroundMeshStatus.fromMap(Map<Object?, Object?>? map) {
    if (map == null) return const BackgroundMeshStatus.unsupported();
    return BackgroundMeshStatus(
      supported: map['supported'] == true,
      notificationsGranted: map['notificationsGranted'] != false,
      backgroundLocationGranted: map['backgroundLocationGranted'] != false,
      batteryOptimizationIgnored: map['batteryOptimizationIgnored'] != false,
      serviceRunning: map['serviceRunning'] == true,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is BackgroundMeshStatus &&
          other.supported == supported &&
          other.notificationsGranted == notificationsGranted &&
          other.backgroundLocationGranted == backgroundLocationGranted &&
          other.batteryOptimizationIgnored == batteryOptimizationIgnored &&
          other.serviceRunning == serviceRunning;

  @override
  int get hashCode => Object.hash(
    supported,
    notificationsGranted,
    backgroundLocationGranted,
    batteryOptimizationIgnored,
    serviceRunning,
  );
}

/// Bridges Android foreground service & background permission controls.
/// On iOS, CoreBluetooth background modes (`bluetooth-central`,
/// `bluetooth-peripheral`) are enabled via `Info.plist`.
class BackgroundMeshService {
  static const _channel = MethodChannel('mesh_chat/background');

  Future<BackgroundMeshStatus> getStatus() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return const BackgroundMeshStatus.unsupported();
    }
    try {
      final raw = await _channel.invokeMapMethod<Object?, Object?>('getStatus');
      return BackgroundMeshStatus.fromMap(raw);
    } on MissingPluginException {
      return const BackgroundMeshStatus.unsupported();
    } catch (_) {
      return const BackgroundMeshStatus.unsupported();
    }
  }

  Future<BackgroundMeshStatus> requestPermissions() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return const BackgroundMeshStatus.unsupported();
    }
    try {
      final raw = await _channel.invokeMapMethod<Object?, Object?>(
        'requestPermissions',
      );
      return BackgroundMeshStatus.fromMap(raw);
    } on MissingPluginException {
      return const BackgroundMeshStatus.unsupported();
    } catch (_) {
      return const BackgroundMeshStatus.unsupported();
    }
  }

  Future<BackgroundMeshStatus> requestBatteryOptimizationExemption() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return const BackgroundMeshStatus.unsupported();
    }
    try {
      final raw = await _channel.invokeMapMethod<Object?, Object?>(
        'requestBatteryOptimizationExemption',
      );
      return BackgroundMeshStatus.fromMap(raw);
    } on MissingPluginException {
      return const BackgroundMeshStatus.unsupported();
    } catch (_) {
      return const BackgroundMeshStatus.unsupported();
    }
  }

  Future<bool> startService() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return false;
    try {
      return await _channel.invokeMethod<bool>('startService') ?? false;
    } on MissingPluginException {
      return false;
    } catch (_) {
      return false;
    }
  }

  Future<void> stopService() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    try {
      await _channel.invokeMethod<void>('stopService');
    } catch (_) {}
  }
}
