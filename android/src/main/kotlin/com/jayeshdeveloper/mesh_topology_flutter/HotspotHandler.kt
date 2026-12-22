package com.jayeshdeveloper.mesh_topology_flutter

import android.content.Context
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.wifi.WifiManager
import android.net.wifi.WifiNetworkSpecifier
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Local-only hotspot (host) and Wi-Fi network request (join).
 *
 * Channel: `flutter_mesh_network/hotspot`
 *
 * Neither side has internet, so Android keeps mobile data as the default
 * network and would send this app's sockets there. [updateBinding] ties the
 * process to the Wi-Fi network while that is the case. All callbacks and
 * calls run on the main thread.
 */
class HotspotHandler(private val context: Context, private val channel: MethodChannel) {

    companion object {
        private const val JOIN_TIMEOUT_MS = 60_000
    }

    private val main = Handler(Looper.getMainLooper())
    private val wifi = context.getSystemService(Context.WIFI_SERVICE) as? WifiManager
    private val connectivity =
        context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager

    private var reservation: WifiManager.LocalOnlyHotspotReservation? = null
    private var hosting = false

    /** Bumped when hosting stops, so a late start callback is discarded. */
    private var hostAttempt = 0
    private var pendingHost: MethodChannel.Result? = null

    private var joinCallback: ConnectivityManager.NetworkCallback? = null
    private var pendingJoin: MethodChannel.Result? = null
    private var joined: Network? = null

    private var wifiCallback: ConnectivityManager.NetworkCallback? = null
    private var defaultCallback: ConnectivityManager.NetworkCallback? = null
    private val wifiNetworks = linkedSetOf<Network>()
    private var defaultNetwork: Network? = null
    private var bound: Network? = null
    private var disposed = false

    fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "support" -> {
                    val hasWifi =
                        context.packageManager.hasSystemFeature(PackageManager.FEATURE_WIFI)
                    result.success(
                        mapOf(
                            "canHost" to hasWifi,
                            "canJoin" to
                                (hasWifi && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q),
                        )
                    )
                }
                "followWifi" -> {
                    followWifi()
                    result.success(null)
                }
                "host" -> host(result)
                "stopHosting" -> {
                    stopHosting()
                    result.success(null)
                }
                "join" -> join(
                    call.argument<String>("ssid").orEmpty(),
                    call.argument<String>("password").orEmpty(),
                    result,
                )
                "leave" -> {
                    leave()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        } catch (e: SecurityException) {
            fail(result, "permission")
        } catch (e: Exception) {
            fail(result, "failed")
        }
    }

    private fun fail(result: MethodChannel.Result, code: String) {
        if (pendingHost === result) pendingHost = null
        if (pendingJoin === result) {
            pendingJoin = null
            joinCallback = null
        }
        result.error(code, null, null)
    }

    // =========================================================================
    // Host
    // =========================================================================

    private fun host(result: MethodChannel.Result) {
        val manager = wifi ?: return result.error("unavailable", null, null)
        if (pendingHost != null) return result.error("busy", null, null)
        leave()
        reservation?.let { return result.success(credentials(it)) }
        pendingHost = result
        val attempt = ++hostAttempt
        manager.startLocalOnlyHotspot(object : WifiManager.LocalOnlyHotspotCallback() {
            override fun onStarted(started: WifiManager.LocalOnlyHotspotReservation) {
                if (disposed || attempt != hostAttempt) {
                    started.close()
                    return
                }
                reservation = started
                hosting = true
                updateBinding()
                val answer = pendingHost
                pendingHost = null
                val found = credentials(started)
                if (found == null) {
                    stopHosting()
                    answer?.error("failed", null, null)
                } else {
                    answer?.success(found)
                }
            }

            override fun onStopped() {
                if (disposed || attempt != hostAttempt) return
                reservation = null
                hosting = false
                updateBinding()
                channel.invokeMethod("onHotspotStopped", null)
            }

            override fun onFailed(reason: Int) {
                if (disposed || attempt != hostAttempt) return
                val answer = pendingHost
                pendingHost = null
                answer?.error(
                    when (reason) {
                        ERROR_TETHERING_DISALLOWED, ERROR_INCOMPATIBLE_MODE -> "tethering"
                        ERROR_NO_CHANNEL -> "unavailable"
                        else -> "failed"
                    },
                    null, null,
                )
            }
        }, main)
    }

    private fun credentials(r: WifiManager.LocalOnlyHotspotReservation): Map<String, String>? {
        val ssid: String?
        val password: String?
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            @Suppress("DEPRECATION")
            ssid = r.softApConfiguration.ssid
            password = r.softApConfiguration.passphrase
        } else {
            @Suppress("DEPRECATION")
            ssid = r.wifiConfiguration?.SSID
            @Suppress("DEPRECATION")
            password = r.wifiConfiguration?.preSharedKey
        }
        if (ssid == null || password == null) return null
        return mapOf("ssid" to ssid.removeSurrounding("\""), "password" to password.removeSurrounding("\""))
    }

    private fun stopHosting() {
        hostAttempt++
        pendingHost?.error("failed", null, null)
        pendingHost = null
        reservation?.close()
        reservation = null
        hosting = false
        updateBinding()
    }

    // =========================================================================
    // Join
    // =========================================================================

    private fun join(ssid: String, password: String, result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
            return result.error("unsupported", null, null)
        }
        if (ssid.isEmpty() || password.length !in 8..63) {
            return result.error("failed", null, null)
        }
        if (pendingJoin != null) return result.error("busy", null, null)
        stopHosting()
        leave()
        val request = NetworkRequest.Builder()
            .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
            .removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            .setNetworkSpecifier(
                WifiNetworkSpecifier.Builder().setSsid(ssid).setWpa2Passphrase(password).build()
            )
            .build()
        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                if (joinCallback !== this) return
                joined = network
                updateBinding()
                val answer = pendingJoin
                pendingJoin = null
                answer?.success(null)
            }

            // Declined in the system dialog, or not found in time.
            override fun onUnavailable() {
                if (joinCallback !== this) return
                joinCallback = null
                val answer = pendingJoin
                pendingJoin = null
                answer?.error("unavailable", null, null)
            }

            override fun onLost(network: Network) {
                if (joinCallback !== this) return
                leave()
                channel.invokeMethod("onLeft", null)
            }
        }
        pendingJoin = result
        joinCallback = callback
        connectivity.requestNetwork(request, callback, main, JOIN_TIMEOUT_MS)
    }

    private fun leave() {
        val callback = joinCallback
        joinCallback = null
        joined = null
        pendingJoin?.error("failed", null, null)
        pendingJoin = null
        if (callback != null) unregister(callback)
        updateBinding()
    }

    // =========================================================================
    // Process network
    // =========================================================================

    private fun followWifi() {
        if (wifiCallback != null) return
        val onWifi = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                wifiNetworks.add(network)
                updateBinding()
            }

            override fun onLost(network: Network) {
                wifiNetworks.remove(network)
                updateBinding()
            }
        }
        val onDefault = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                defaultNetwork = network
                updateBinding()
            }

            override fun onLost(network: Network) {
                if (defaultNetwork == network) defaultNetwork = null
                updateBinding()
            }
        }
        val request = NetworkRequest.Builder()
            .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
            .removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            .build()
        connectivity.registerNetworkCallback(request, onWifi, main)
        wifiCallback = onWifi
        connectivity.registerDefaultNetworkCallback(onDefault, main)
        defaultCallback = onDefault
    }

    /**
     * Picks the network for this app's sockets. A host must stay unbound: a
     * process bound to one network cannot reach its own hotspot's clients.
     */
    private fun updateBinding() {
        if (disposed) return
        val target = joined ?: when {
            hosting || wifiCallback == null -> null
            defaultNetwork in wifiNetworks -> null
            else -> wifiNetworks.lastOrNull()
        }
        if (target == bound) return
        // Fails for a network that vanished meanwhile; its onLost follows.
        if (!connectivity.bindProcessToNetwork(target)) return
        bound = target
        channel.invokeMethod("onNetworkChanged", null)
    }

    private fun unregister(callback: ConnectivityManager.NetworkCallback) {
        try {
            connectivity.unregisterNetworkCallback(callback)
        } catch (_: IllegalArgumentException) {
            // Already released by the system.
        }
    }

    fun dispose() {
        stopHosting()
        leave()
        disposed = true
        wifiCallback?.let(::unregister)
        defaultCallback?.let(::unregister)
        wifiCallback = null
        defaultCallback = null
        if (bound != null) connectivity.bindProcessToNetwork(null)
        bound = null
    }
}
