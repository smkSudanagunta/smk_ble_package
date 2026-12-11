package com.smk.smk_ble_package

import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothServerSocket
import android.bluetooth.BluetoothSocket
import android.os.Build
import android.os.Handler
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.IOException
import java.util.UUID
import java.util.concurrent.Executors

@SuppressLint("MissingPermission")
internal class BleL2capHost(
    private val main: Handler,
    private val adapter: () -> BluetoothAdapter?,
    private val emit: (String, Map<String, Any?>) -> Unit,
) {
    private val workers = Executors.newCachedThreadPool()
    private val channels = mutableMapOf<String, Channel>()
    private val opening = mutableMapOf<String, Opening>()
    private var listener: BluetoothServerSocket? = null

    fun handle(call: MethodCall, result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < 29) throw PeripheralFailure("unsupported", "LE L2CAP requires Android 10 or newer")
        when (call.method) {
            "listenL2cap" -> listen(call.requireArgument("encrypted"), result)
            "stopL2capListener" -> {
                stopListener("stopped")
                result.success(null)
            }
            "openL2cap" -> open(call, result)
            "writeL2cap" -> write(call, result)
            "closeL2cap" -> {
                channels[call.requireArgument<String>("channelId")]?.let { close(it, "closed") }
                result.success(null)
            }
        }
    }

    fun reset(reason: String) {
        stopListener(reason)
        opening.values.toList().forEach { pending ->
            main.removeCallbacks(pending.timer)
            runCatching { pending.socket.close() }
            pending.result.error("cancelled", "L2CAP connection cancelled", reason)
        }
        opening.clear()
        channels.values.toList().forEach { close(it, reason) }
    }

    fun dispose() {
        reset("detached")
        workers.shutdown()
    }

    private fun listen(encrypted: Boolean, result: MethodChannel.Result) {
        if (listener != null) throw PeripheralFailure("busy", "An L2CAP listener is already active")
        val bluetooth = adapter() ?: throw PeripheralFailure("bluetooth_unavailable", "Bluetooth is unavailable")
        val socket = if (encrypted) bluetooth.listenUsingL2capChannel() else bluetooth.listenUsingInsecureL2capChannel()
        listener = socket
        val psm = socket.psm
        result.success(psm)
        emit("peripheralEvent", mapOf("type" to "l2capListening", "psm" to psm))
        workers.execute {
            try {
                while (true) {
                    val accepted = socket.accept()
                    main.post {
                        if (listener === socket && channels.size < 8) attach(accepted, psm)
                        else runCatching { accepted.close() }
                    }
                }
            } catch (failure: Exception) {
                main.post { if (listener === socket) stopListener(failure.message ?: "acceptFailed") }
            }
        }
    }

    private fun open(call: MethodCall, result: MethodChannel.Result) {
        if (channels.size + opening.size >= 8) throw PeripheralFailure("busy", "Too many L2CAP channels")
        val bluetooth = adapter() ?: throw PeripheralFailure("bluetooth_unavailable", "Bluetooth is unavailable")
        val device = bluetooth.getRemoteDevice(call.requireArgument<String>("deviceId").uppercase(java.util.Locale.ROOT))
        val psm = call.requireArgument<Int>("psm")
        if (psm !in 1..255) throw PeripheralFailure("invalid_argument", "Invalid LE L2CAP PSM")
        val socket = if (call.requireArgument<Boolean>("encrypted")) device.createL2capChannel(psm)
            else device.createInsecureL2capChannel(psm)
        val id = UUID.randomUUID().toString()
        val timer = Runnable {
            val pending = opening.remove(id) ?: return@Runnable
            runCatching { socket.close() }
            pending.result.error("timeout", "L2CAP connection timed out", null)
        }
        opening[id] = Opening(socket, result, timer)
        main.postDelayed(timer, 20000)
        workers.execute {
            val failure = runCatching { socket.connect() }.exceptionOrNull()
            main.post {
                val pending = opening.remove(id) ?: return@post
                main.removeCallbacks(pending.timer)
                if (failure != null || channels.size >= 8) {
                    runCatching { socket.close() }
                    pending.result.error("l2cap_open_failed", failure?.message ?: "Too many L2CAP channels", null)
                } else {
                    pending.result.success(attach(socket, psm))
                }
            }
        }
    }

    private fun attach(socket: BluetoothSocket, psm: Int): String {
        val link = Channel(UUID.randomUUID().toString(), socket, psm)
        channels[link.id] = link
        event(link, "opened")
        workers.execute {
            try {
                val buffer = ByteArray(maxOf(1024, socket.maxReceivePacketSize))
                while (true) {
                    val count = socket.inputStream.read(buffer)
                    if (count < 0) break
                    if (count == 0) continue
                    val bytes = buffer.copyOf(count)
                    // Bound native receive buffering even when the UI thread is busy.
                    if (!link.delivery.tryAcquire()) throw IOException("L2CAP receiver could not keep up")
                    main.post {
                        try {
                            if (channels[link.id] === link) event(link, "data", "data" to bytes)
                        } finally {
                            link.delivery.release()
                        }
                    }
                }
                main.post { close(link, "peerClosed") }
            } catch (failure: Exception) {
                main.post { close(link, failure.message ?: "readFailed") }
            }
        }
        return link.id
    }

    private fun write(call: MethodCall, result: MethodChannel.Result) {
        val link = channels[call.requireArgument<String>("channelId")]
            ?: throw PeripheralFailure("channel_closed", "L2CAP channel is closed")
        if (link.write != null) throw PeripheralFailure("busy", "One L2CAP write is already pending")
        val data = call.requireArgument<ByteArray>("data")
        if (data.size !in 1..65536) throw PeripheralFailure("invalid_argument", "Send between 1 and 65536 bytes")
        val timer = Runnable { close(link, "writeTimeout") }
        link.write = Write(result, timer)
        main.postDelayed(timer, 15000)
        workers.execute {
            val failure = runCatching {
                val packet = maxOf(1, link.socket.maxTransmitPacketSize)
                var offset = 0
                while (offset < data.size) {
                    val count = minOf(packet, data.size - offset)
                    link.socket.outputStream.write(data, offset, count)
                    offset += count
                }
            }.exceptionOrNull()
            main.post {
                if (channels[link.id] !== link) return@post
                if (failure != null) close(link, failure.message ?: "writeFailed")
                else {
                    main.removeCallbacks(timer)
                    link.write = null
                    result.success(null)
                }
            }
        }
    }

    private fun stopListener(reason: String) {
        val socket = listener ?: return
        listener = null
        runCatching { socket.close() }
        emit("peripheralEvent", mapOf("type" to "l2capListenerStopped", "reason" to reason))
    }

    private fun close(link: Channel, reason: String) {
        if (channels.remove(link.id) !== link) return
        runCatching { link.socket.close() }
        link.write?.let {
            main.removeCallbacks(it.timer)
            it.result.error("channel_closed", "L2CAP write did not complete", reason)
        }
        event(link, "closed", "reason" to reason)
    }

    private fun event(link: Channel, type: String, vararg values: Pair<String, Any?>) =
        emit("l2capEvent", mapOf(
            "type" to type, "channelId" to link.id, "peerId" to link.socket.remoteDevice.address,
            "psm" to link.psm, *values,
        ))

    private class Channel(val id: String, val socket: BluetoothSocket, val psm: Int) {
        var write: Write? = null
        val delivery = java.util.concurrent.Semaphore(32)
    }

    private data class Opening(val socket: BluetoothSocket, val result: MethodChannel.Result, val timer: Runnable)
    private data class Write(val result: MethodChannel.Result, val timer: Runnable)
}
