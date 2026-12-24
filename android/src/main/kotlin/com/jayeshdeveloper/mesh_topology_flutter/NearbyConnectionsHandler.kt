package com.jayeshdeveloper.mesh_topology_flutter

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Base64
import android.util.Log
import com.google.android.gms.common.ConnectionResult
import com.google.android.gms.common.GoogleApiAvailabilityLight
import com.google.android.gms.nearby.Nearby
import com.google.android.gms.nearby.connection.AdvertisingOptions
import com.google.android.gms.nearby.connection.ConnectionInfo
import com.google.android.gms.nearby.connection.ConnectionLifecycleCallback
import com.google.android.gms.nearby.connection.ConnectionResolution
import com.google.android.gms.nearby.connection.ConnectionsClient
import com.google.android.gms.nearby.connection.DiscoveredEndpointInfo
import com.google.android.gms.nearby.connection.DiscoveryOptions
import com.google.android.gms.nearby.connection.EndpointDiscoveryCallback
import com.google.android.gms.nearby.connection.Payload
import com.google.android.gms.nearby.connection.PayloadCallback
import com.google.android.gms.nearby.connection.PayloadTransferUpdate
import com.google.android.gms.nearby.connection.Strategy
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Google Nearby Connections: links Android phones over Bluetooth and Wi-Fi
 * with no router, no pairing and no taps.
 *
 * Speaks the same channel protocol as [WifiAwareHandler]. Links are accepted
 * without asking: frames are sealed and checked in Dart, like on every other
 * transport. All callbacks and calls run on the main thread.
 *
 * The app supplies `play-services-nearby`; this class must only be touched
 * after the Dart side asked for it.
 */
class NearbyConnectionsHandler(private val context: Context, private val channel: MethodChannel) {

    companion object {
        private const val RETRY_MS = 5_000L
        private const val SEND_TIMEOUT_MS = 10_000L

        /** Nearby limits the advertised info to 131 bytes. */
        private const val MAX_INFO_BYTES = 120
    }

    private class PendingSend(val endpoint: String, val result: MethodChannel.Result)

    private val main = Handler(Looper.getMainLooper())
    private val client: ConnectionsClient by lazy { Nearby.getConnectionsClient(context) }

    private var userId = ""
    private var advertising = false
    private var discovering = false
    private var logging = false

    /** Endpoint id -> user id, for endpoints in sight and for open links. */
    private val visible = mutableMapOf<String, String>()
    private val connecting = mutableMapOf<String, String>()
    private val connected = mutableMapOf<String, String>()
    private val sends = mutableMapOf<Long, PendingSend>()

    fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "isAvailable" -> {
                logging = call.argument<Boolean>("logging") == true
                result.success(
                    GoogleApiAvailabilityLight.getInstance()
                        .isGooglePlayServicesAvailable(context) == ConnectionResult.SUCCESS
                )
            }
            "publish" -> publish(
                call.argument<String>("serviceName").orEmpty(),
                call.argument<String>("userId").orEmpty(),
                result,
            )
            "subscribe" -> subscribe(call.argument<String>("serviceName").orEmpty(), result)
            "sendMessage" -> send(
                call.argument<String>("peerId").orEmpty(),
                call.argument<String>("data").orEmpty(),
                result,
            )
            "getPeers" -> result.success(connected.values.distinct().map { mapOf("id" to it) })
            "measureDistance" -> result.success(null)
            "stopPublish" -> {
                if (advertising) client.stopAdvertising()
                advertising = false
                closeIfIdle()
                result.success(null)
            }
            "stopSubscribe" -> {
                if (discovering) client.stopDiscovery()
                discovering = false
                visible.clear()
                closeIfIdle()
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun serviceId(name: String) = "mesh_topology_flutter.$name"

    // =========================================================================
    // Discovery
    // =========================================================================

    private fun publish(service: String, id: String, result: MethodChannel.Result) {
        val info = id.toByteArray()
        if (info.isEmpty() || info.size > MAX_INFO_BYTES) return result.success(false)
        userId = id
        client.startAdvertising(
            info, serviceId(service), lifecycle,
            AdvertisingOptions.Builder().setStrategy(Strategy.P2P_CLUSTER).build(),
        ).addOnCompleteListener {
            advertising = it.isSuccessful
            if (!it.isSuccessful) fail("Could not become visible to other phones: ${it.exception?.message}")
            result.success(it.isSuccessful)
        }
    }

    private fun subscribe(service: String, result: MethodChannel.Result) {
        val callback = object : EndpointDiscoveryCallback() {
            override fun onEndpointFound(endpoint: String, info: DiscoveredEndpointInfo) {
                val peer = String(info.endpointInfo)
                if (peer.isEmpty() || peer == userId) return
                visible[endpoint] = peer
                connect(endpoint)
            }

            override fun onEndpointLost(endpoint: String) {
                visible.remove(endpoint)
            }
        }
        client.startDiscovery(
            serviceId(service), callback,
            DiscoveryOptions.Builder().setStrategy(Strategy.P2P_CLUSTER).build(),
        ).addOnCompleteListener {
            discovering = it.isSuccessful
            if (!it.isSuccessful) fail("Could not look for other phones: ${it.exception?.message}")
            result.success(it.isSuccessful)
        }
    }

    // =========================================================================
    // Links
    // =========================================================================

    /**
     * Both sides see each other; if both asked, the requests would collide.
     * The one with the smaller id asks, and keeps trying while the other is
     * in sight: a dropped link is not reported as found again.
     */
    private fun connect(endpoint: String) {
        val peer = visible[endpoint] ?: return
        if (!discovering || userId >= peer) return
        if (peer in connected.values || endpoint in connecting) return
        connecting[endpoint] = peer
        client.requestConnection(userId.toByteArray(), endpoint, lifecycle)
            .addOnFailureListener {
                fail("Could not connect: ${it.message}", visible[endpoint])
                connecting.remove(endpoint)
                retry(endpoint)
            }
    }

    private fun retry(endpoint: String) {
        main.postDelayed({ connect(endpoint) }, RETRY_MS)
    }

    private val lifecycle = object : ConnectionLifecycleCallback() {
        override fun onConnectionInitiated(endpoint: String, info: ConnectionInfo) {
            val peer = String(info.endpointInfo)
            if (peer.isEmpty() || !(advertising || discovering)) {
                client.rejectConnection(endpoint)
                return
            }
            connecting[endpoint] = peer
            client.acceptConnection(endpoint, payloads)
        }

        override fun onConnectionResult(endpoint: String, resolution: ConnectionResolution) {
            val peer = connecting.remove(endpoint)
            if (peer != null && resolution.status.isSuccess) {
                connected[endpoint] = peer
                log("Link open")
                channel.invokeMethod("onPeerDiscovered", mapOf("id" to peer))
            } else {
                fail("Could not connect", peer)
                retry(endpoint)
            }
        }

        override fun onDisconnected(endpoint: String) {
            fail("Link lost", connected.remove(endpoint))
            sends.filterValues { it.endpoint == endpoint }.keys.forEach { finish(it, false) }
            retry(endpoint)
        }
    }

    // =========================================================================
    // Messages
    // =========================================================================

    private val payloads = object : PayloadCallback() {
        override fun onPayloadReceived(endpoint: String, payload: Payload) {
            val bytes = payload.asBytes() ?: return
            channel.invokeMethod("onMessageReceived", Base64.encodeToString(bytes, Base64.NO_WRAP))
        }

        override fun onPayloadTransferUpdate(endpoint: String, update: PayloadTransferUpdate) {
            when (update.status) {
                PayloadTransferUpdate.Status.SUCCESS -> finish(update.payloadId, true)
                PayloadTransferUpdate.Status.FAILURE,
                PayloadTransferUpdate.Status.CANCELED -> finish(update.payloadId, false)
            }
        }
    }

    private fun send(peer: String, data: String, result: MethodChannel.Result) {
        val endpoint = connected.entries.firstOrNull { it.value == peer }?.key
        val bytes = try {
            Base64.decode(data, Base64.DEFAULT)
        } catch (_: IllegalArgumentException) {
            null
        }
        // A larger frame goes over another transport.
        if (endpoint == null || bytes == null || bytes.size > ConnectionsClient.MAX_BYTES_DATA_SIZE) {
            return result.success(false)
        }
        val payload = Payload.fromBytes(bytes)
        sends[payload.id] = PendingSend(endpoint, result)
        client.sendPayload(endpoint, payload).addOnFailureListener { finish(payload.id, false) }
        main.postDelayed({ finish(payload.id, false) }, SEND_TIMEOUT_MS)
    }

    private fun finish(id: Long, ok: Boolean) {
        sends.remove(id)?.result?.success(ok)
    }

    // =========================================================================
    // Lifecycle
    // =========================================================================

    private fun closeIfIdle() {
        if (advertising || discovering) return
        main.removeCallbacksAndMessages(null)
        client.stopAllEndpoints()
        connecting.clear()
        connected.clear()
        sends.keys.toList().forEach { finish(it, false) }
    }

    fun dispose() {
        if (advertising) client.stopAdvertising()
        if (discovering) client.stopDiscovery()
        advertising = false
        discovering = false
        visible.clear()
        closeIfIdle()
    }

    /** Reported to Dart for the app's log screen. */
    private fun fail(message: String, peer: String? = null) {
        log(message)
        channel.invokeMethod("onLog", mapOf("message" to message, "peer" to peer))
    }

    private fun log(message: String) {
        if (logging) Log.d("MeshNearby", message)
    }
}
