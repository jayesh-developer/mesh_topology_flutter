package com.jayeshdeveloper.mesh_topology_flutter_example

import android.Manifest
import android.annotation.SuppressLint
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {

    companion object {
        private const val BACKGROUND_CHANNEL = "mesh_chat/background"
        private const val BACKGROUND_PERMISSION_REQUEST = 0x4D54
    }

    private var pendingPermissionResult: MethodChannel.Result? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, BACKGROUND_CHANNEL)
            .setMethodCallHandler(::onBackgroundCall)
    }

    private fun onBackgroundCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "getStatus" -> result.success(currentStatus())
            "requestPermissions" -> requestBackgroundPermissions(result)
            "requestBatteryOptimizationExemption" -> {
                requestBatteryOptimizationExemption()
                result.success(currentStatus())
            }
            "startService" -> {
                result.success(startForegroundMesh())
            }
            "stopService" -> {
                MeshForegroundService.stop(this)
                result.success(true)
            }
            else -> result.notImplemented()
        }
    }

    private fun currentStatus(): Map<String, Any> {
        val notificationsGranted = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) ==
                PackageManager.PERMISSION_GRANTED
        } else {
            true
        }
        val backgroundLocationGranted = if (
            Build.VERSION.SDK_INT in Build.VERSION_CODES.Q..Build.VERSION_CODES.R
        ) {
            checkSelfPermission(Manifest.permission.ACCESS_BACKGROUND_LOCATION) ==
                PackageManager.PERMISSION_GRANTED
        } else {
            true
        }
        val powerManager = getSystemService(POWER_SERVICE) as? PowerManager
        val batteryIgnored = powerManager?.isIgnoringBatteryOptimizations(packageName) ?: true
        return mapOf(
            "supported" to true,
            "notificationsGranted" to notificationsGranted,
            "backgroundLocationGranted" to backgroundLocationGranted,
            "batteryOptimizationIgnored" to batteryIgnored,
            "serviceRunning" to MeshForegroundService.isRunning,
        )
    }

    private fun requestBackgroundPermissions(result: MethodChannel.Result) {
        val missing = mutableListOf<String>()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            missing.add(Manifest.permission.POST_NOTIFICATIONS)
        }
        // On Android 10-11, background BLE scanning requires ACCESS_BACKGROUND_LOCATION
        // (requested after fine location is already granted).
        if (Build.VERSION.SDK_INT in Build.VERSION_CODES.Q..Build.VERSION_CODES.R &&
            checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) ==
            PackageManager.PERMISSION_GRANTED &&
            checkSelfPermission(Manifest.permission.ACCESS_BACKGROUND_LOCATION) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            missing.add(Manifest.permission.ACCESS_BACKGROUND_LOCATION)
        }

        if (missing.isEmpty()) {
            result.success(currentStatus())
            return
        }
        pendingPermissionResult?.success(currentStatus())
        pendingPermissionResult = result
        requestPermissions(missing.toTypedArray(), BACKGROUND_PERMISSION_REQUEST)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode != BACKGROUND_PERMISSION_REQUEST) return
        pendingPermissionResult?.success(currentStatus())
        pendingPermissionResult = null
    }

    private fun startForegroundMesh(): Boolean {
        return try {
            MeshForegroundService.start(this)
            true
        } catch (_: Exception) {
            false
        }
    }

    @SuppressLint("BatteryLife")
    private fun requestBatteryOptimizationExemption() {
        val powerManager = getSystemService(POWER_SERVICE) as? PowerManager
        if (powerManager?.isIgnoringBatteryOptimizations(packageName) == true) return
        try {
            val intent = Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS).apply {
                data = Uri.parse("package:$packageName")
            }
            startActivity(intent)
        } catch (_: Exception) {
            try {
                startActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
            } catch (_: Exception) {
            }
        }
    }
}
