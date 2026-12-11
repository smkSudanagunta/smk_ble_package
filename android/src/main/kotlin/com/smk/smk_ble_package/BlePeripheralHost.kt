package com.smk.smk_ble_package

import android.annotation.SuppressLint
import android.bluetooth.*
import android.bluetooth.le.AdvertiseCallback
import android.bluetooth.le.AdvertiseData
import android.bluetooth.le.AdvertiseSettings
import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.ParcelUuid
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.ArrayDeque
import java.util.UUID

internal class PeripheralFailure(val code: String, message: String) : RuntimeException(message)

internal fun <T> MethodCall.requireArgument(key: String): T =
    argument<T>(key) ?: throw PeripheralFailure("invalid_argument", "Missing $key")

internal fun peripheralUuid(id: String): UUID = UUID.fromString(when (id.length) {
    4 -> "0000$id-0000-1000-8000-00805f9b34fb"
    8 -> "$id-0000-1000-8000-00805f9b34fb"
    else -> id
})

@SuppressLint("MissingPermission")
internal class BlePeripheralHost(
    private val context: Context,
    private val main: Handler,
    private val emit: (String, Map<String, Any?>) -> Unit,
) {
    private val bluetooth get() = context.getSystemService(BluetoothManager::class.java)
    private val cccd = peripheralUuid("2902")
    private var advertiser: AdvertiseCallback? = null
    private var advertiseResult: MethodChannel.Result? = null
    private var advertisingTimer: Runnable? = null
    private var server: BluetoothGattServer? = null
    private var generation: Any? = null
    private var serverResult: MethodChannel.Result? = null
    private var serverTimer: Runnable? = null
    private val pendingServices = ArrayDeque<BluetoothGattService>()
    private val attributes = mutableMapOf<AttributeId, Attribute>()
    private val peers = mutableMapOf<String, BluetoothDevice>()
    private val mtu = mutableMapOf<String, Int>()
    private var notification: Notification? = null

    fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "startAdvertising" -> startAdvertising(call, result)
            "stopAdvertising" -> {
                stopAdvertising("stopped")
                result.success(null)
            }
            "startGattServer" -> startServer(call, result)
            "stopGattServer" -> {
                stopServer("stopped")
                result.success(null)
            }
            "setServerValue" -> {
                val value = call.requireArgument<ByteArray>("value")
                checkSize(value)
                attribute(call).value = value
                result.success(null)
            }
            "notifyServerValue" -> startNotification(call, result)
        }
    }

    fun reset(reason: String) {
        stopAdvertising(reason)
        stopServer(reason)
    }

    private fun startAdvertising(call: MethodCall, result: MethodChannel.Result) {
        if (advertiser != null) throw PeripheralFailure("busy", "Advertising is already active")
        if (call.argument<String>("localName") != null) {
            throw PeripheralFailure("unsupported", "Android advertising uses the system Bluetooth name")
        }
        val native = bluetooth?.adapter?.bluetoothLeAdvertiser
            ?: throw PeripheralFailure("unsupported", "Bluetooth advertising is unavailable")
        val settings = AdvertiseSettings.Builder()
            .setAdvertiseMode(AdvertiseSettings.ADVERTISE_MODE_BALANCED)
            .setConnectable(call.requireArgument("connectable")).build()
        val data = AdvertiseData.Builder().setIncludeDeviceName(call.requireArgument("includeDeviceName"))
        call.requireArgument<List<String>>("serviceUuids").forEach {
            data.addServiceUuid(ParcelUuid(peripheralUuid(it)))
        }
        call.requireArgument<Map<Int, ByteArray>>("manufacturerData").forEach { (id, bytes) ->
            data.addManufacturerData(id, bytes)
        }
        val callback = object : AdvertiseCallback() {
            override fun onStartSuccess(settingsInEffect: AdvertiseSettings) {
                if (advertiser !== this) return
                advertisingTimer?.let(main::removeCallbacks)
                advertiseResult?.success(null)
                advertiseResult = null
                event("advertisingStarted")
            }

            override fun onStartFailure(errorCode: Int) {
                if (advertiser !== this) return
                advertisingTimer?.let(main::removeCallbacks)
                advertiser = null
                advertiseResult?.error("advertising_failed", "Android advertising error $errorCode", errorCode)
                advertiseResult = null
            }
        }
        native.startAdvertising(settings, data.build(), callback)
        advertiser = callback
        advertiseResult = result
        advertisingTimer = Runnable {
            advertiseResult?.error("timeout", "Advertising did not start", null)
            advertiseResult = null
            stopAdvertising("timeout")
        }.also { main.postDelayed(it, 10000) }
    }

    private fun stopAdvertising(reason: String) {
        val callback = advertiser ?: return
        advertiser = null
        advertisingTimer?.let(main::removeCallbacks)
        advertisingTimer = null
        runCatching { bluetooth?.adapter?.bluetoothLeAdvertiser?.stopAdvertising(callback) }
        advertiseResult?.error("cancelled", "Advertising ended before it started", reason)
        advertiseResult = null
        event("advertisingStopped", "reason" to reason)
    }

    private fun startServer(call: MethodCall, result: MethodChannel.Result) {
        if (server != null) throw PeripheralFailure("busy", "A GATT server is already running")
        val manager = bluetooth ?: throw PeripheralFailure("bluetooth_unavailable", "Bluetooth is unavailable")
        val definitions = call.requireArgument<List<Map<String, Any?>>>("services")
        val nextAttributes = mutableMapOf<AttributeId, Attribute>()
        val serviceIds = mutableSetOf<UUID>()
        val services = definitions.map { definition ->
            val uuid = peripheralUuid(definition["uuid"] as String)
            if (!serviceIds.add(uuid)) throw PeripheralFailure("invalid_argument", "Duplicate server service UUID")
            val service = BluetoothGattService(uuid, BluetoothGattService.SERVICE_TYPE_PRIMARY)
            @Suppress("UNCHECKED_CAST")
            val characteristics = definition["characteristics"] as List<Map<String, Any?>>
            characteristics.forEach { item ->
                val id = AttributeId(uuid, peripheralUuid(item["uuid"] as String))
                if (id in nextAttributes) throw PeripheralFailure("invalid_argument", "Duplicate server characteristic UUID")
                val properties = (item["properties"] as List<*>).fold(0) { bits, property ->
                    bits or when (property) {
                        "read" -> BluetoothGattCharacteristic.PROPERTY_READ
                        "write" -> BluetoothGattCharacteristic.PROPERTY_WRITE
                        "writeWithoutResponse" -> BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE
                        "notify" -> BluetoothGattCharacteristic.PROPERTY_NOTIFY
                        "indicate" -> BluetoothGattCharacteristic.PROPERTY_INDICATE
                        else -> throw PeripheralFailure("invalid_argument", "Unknown characteristic property")
                    }
                }
                val value = item["value"] as? ByteArray ?: byteArrayOf()
                checkSize(value)
                var permissions = 0
                if (properties and BluetoothGattCharacteristic.PROPERTY_READ != 0) {
                    permissions = permissions or BluetoothGattCharacteristic.PERMISSION_READ
                }
                if (properties and writable != 0) permissions = permissions or BluetoothGattCharacteristic.PERMISSION_WRITE
                val characteristic = BluetoothGattCharacteristic(id.characteristic, properties, permissions)
                if (properties and subscribable != 0) {
                    characteristic.addDescriptor(BluetoothGattDescriptor(
                        cccd, BluetoothGattDescriptor.PERMISSION_READ or BluetoothGattDescriptor.PERMISSION_WRITE,
                    ))
                }
                service.addCharacteristic(characteristic)
                nextAttributes[id] = Attribute(characteristic, value)
            }
            service
        }
        val token = Any()
        server = manager.openGattServer(context, callbacks(token))
            ?: throw PeripheralFailure("server_failed", "Android could not open the local GATT server")
        generation = token
        attributes.putAll(nextAttributes)
        pendingServices.addAll(services)
        serverResult = result
        serverTimer = Runnable {
            serverResult?.error("timeout", "GATT services were not registered in time", null)
            serverResult = null
            stopServer("timeout")
        }.also { main.postDelayed(it, 15000) }
        registerNextService()
    }

    private fun registerNextService() {
        val service = pendingServices.poll()
        if (service == null) {
            serverTimer?.let(main::removeCallbacks)
            serverTimer = null
            serverResult?.success(null)
            serverResult = null
            event("serverStarted")
        } else if (runCatching { server?.addService(service) }.getOrNull() != true) {
            serverResult?.error("server_failed", "Android rejected service ${service.uuid}", null)
            serverResult = null
            stopServer("registrationFailed")
        }
    }

    private fun stopServer(reason: String) {
        val native = server ?: return
        server = null
        generation = null
        serverTimer?.let(main::removeCallbacks)
        serverTimer = null
        serverResult?.error("cancelled", "GATT server stopped during registration", reason)
        serverResult = null
        finishNotification("GATT server stopped")
        peers.values.forEach { runCatching { native.cancelConnection(it) } }
        runCatching { native.close() }
        pendingServices.clear()
        attributes.clear()
        peers.clear()
        mtu.clear()
        event("serverStopped", "reason" to reason)
    }

    private fun callbacks(token: Any) = object : BluetoothGattServerCallback() {
        override fun onServiceAdded(status: Int, service: BluetoothGattService) = current(token) {
            if (status == BluetoothGatt.GATT_SUCCESS) registerNextService()
            else {
                serverResult?.error("server_failed", "Service registration failed", status)
                serverResult = null
                stopServer("registrationFailed")
            }
        }

        override fun onConnectionStateChange(device: BluetoothDevice, status: Int, newState: Int) = current(token) {
            if (status == BluetoothGatt.GATT_SUCCESS && newState == BluetoothProfile.STATE_CONNECTED) {
                peers[device.address] = device
                event("peerConnected", "peerId" to device.address)
            } else if (peers.remove(device.address) != null) {
                mtu.remove(device.address)
                attributes.values.forEach { it.subscriptions.remove(device.address) }
                event("peerDisconnected", "peerId" to device.address)
            }
        }

        override fun onMtuChanged(device: BluetoothDevice, newMtu: Int) = current(token) {
            mtu[device.address] = newMtu
        }

        override fun onCharacteristicReadRequest(
            device: BluetoothDevice, requestId: Int, offset: Int, characteristic: BluetoothGattCharacteristic
        ) = current(token) {
            val item = attributes[attributeId(characteristic)]
            val allowed = item != null && characteristic.properties and BluetoothGattCharacteristic.PROPERTY_READ != 0
            val status = when {
                !allowed -> BluetoothGatt.GATT_READ_NOT_PERMITTED
                offset > item.value.size || offset < 0 -> BluetoothGatt.GATT_INVALID_OFFSET
                else -> BluetoothGatt.GATT_SUCCESS
            }
            val value = if (status == BluetoothGatt.GATT_SUCCESS) {
                item!!.value.copyOfRange(offset, minOf(item.value.size, offset + (mtu[device.address] ?: 23) - 1))
            } else null
            respond(device, requestId, status, offset, value)
            if (value != null) attributeEvent("read", device, characteristic, value)
        }

        override fun onCharacteristicWriteRequest(
            device: BluetoothDevice, requestId: Int, characteristic: BluetoothGattCharacteristic,
            preparedWrite: Boolean, responseNeeded: Boolean, offset: Int, value: ByteArray
        ) = current(token) {
            val item = attributes[attributeId(characteristic)]
            val property = if (responseNeeded) BluetoothGattCharacteristic.PROPERTY_WRITE
                else BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE
            val status = when {
                preparedWrite -> BluetoothGatt.GATT_REQUEST_NOT_SUPPORTED
                item == null || characteristic.properties and property == 0 -> BluetoothGatt.GATT_WRITE_NOT_PERMITTED
                offset != 0 -> BluetoothGatt.GATT_INVALID_OFFSET
                value.size > 512 -> BluetoothGatt.GATT_INVALID_ATTRIBUTE_LENGTH
                else -> BluetoothGatt.GATT_SUCCESS
            }
            if (status == BluetoothGatt.GATT_SUCCESS) {
                item!!.value = value.copyOf()
                attributeEvent("write", device, characteristic, value)
            }
            if (responseNeeded) respond(device, requestId, status, 0, null)
        }

        override fun onExecuteWrite(device: BluetoothDevice, requestId: Int, execute: Boolean) = current(token) {
            respond(device, requestId, BluetoothGatt.GATT_REQUEST_NOT_SUPPORTED, 0, null)
        }

        override fun onDescriptorReadRequest(
            device: BluetoothDevice, requestId: Int, offset: Int, descriptor: BluetoothGattDescriptor
        ) = current(token) {
            val item = attributes[attributeId(descriptor.characteristic)]
            val mode = item?.subscriptions?.get(device.address) ?: 0
            val value = byteArrayOf(mode.toByte(), 0)
            if (descriptor.uuid != cccd || item == null) {
                respond(device, requestId, BluetoothGatt.GATT_READ_NOT_PERMITTED, offset, null)
            } else if (offset !in 0..value.size) {
                respond(device, requestId, BluetoothGatt.GATT_INVALID_OFFSET, offset, null)
            } else {
                respond(device, requestId, BluetoothGatt.GATT_SUCCESS, offset, value.copyOfRange(offset, value.size))
            }
        }

        override fun onDescriptorWriteRequest(
            device: BluetoothDevice, requestId: Int, descriptor: BluetoothGattDescriptor,
            preparedWrite: Boolean, responseNeeded: Boolean, offset: Int, value: ByteArray
        ) = current(token) {
            val characteristic = descriptor.characteristic
            val item = attributes[attributeId(characteristic)]
            val allowed = (if (characteristic.properties and BluetoothGattCharacteristic.PROPERTY_NOTIFY != 0) 1 else 0) or
                (if (characteristic.properties and BluetoothGattCharacteristic.PROPERTY_INDICATE != 0) 2 else 0)
            val mode = value.firstOrNull()?.toInt()?.and(255) ?: 0
            val status = when {
                preparedWrite -> BluetoothGatt.GATT_REQUEST_NOT_SUPPORTED
                item == null || descriptor.uuid != cccd -> BluetoothGatt.GATT_WRITE_NOT_PERMITTED
                offset != 0 -> BluetoothGatt.GATT_INVALID_OFFSET
                value.size != 2 -> BluetoothGatt.GATT_INVALID_ATTRIBUTE_LENGTH
                value[1] != 0.toByte() || mode and allowed != mode -> BluetoothGatt.GATT_REQUEST_NOT_SUPPORTED
                else -> BluetoothGatt.GATT_SUCCESS
            }
            if (status == BluetoothGatt.GATT_SUCCESS) {
                if (mode == 0) item!!.subscriptions.remove(device.address)
                else item!!.subscriptions[device.address] = mode
                attributeEvent(if (mode == 0) "unsubscribed" else "subscribed", device, characteristic)
            }
            if (responseNeeded) respond(device, requestId, status, 0, null)
        }

        override fun onNotificationSent(device: BluetoothDevice, status: Int) = current(token) {
            val pending = notification ?: return@current
            if (pending.activePeer != device.address) return@current
            if (status != BluetoothGatt.GATT_SUCCESS) finishNotification("Notification failed with GATT status $status")
            else {
                pending.sent++
                sendNextNotification()
            }
        }
    }

    private fun current(token: Any, work: () -> Unit) {
        main.post {
            if (generation === token) work()
        }
    }

    private fun respond(device: BluetoothDevice, requestId: Int, status: Int, offset: Int, data: ByteArray?) {
        runCatching { server?.sendResponse(device, requestId, status, offset, data) }
    }

    private fun startNotification(call: MethodCall, result: MethodChannel.Result) {
        val item = attribute(call)
        if (notification != null) throw PeripheralFailure("busy", "A server notification is already in progress")
        val peerId = call.argument<String>("peerId")?.uppercase(java.util.Locale.ROOT)
        val targets = item.subscriptions.filter { it.key in peers && (peerId == null || peerId == it.key) }
        if (targets.keys.any { item.value.size > (mtu[it] ?: 23) - 3 }) {
            throw PeripheralFailure("value_too_long", "Value exceeds the notification size for at least one peer")
        }
        notification = Notification(item.characteristic, item.value.copyOf(), ArrayDeque(targets.entries), result)
        sendNextNotification()
    }

    @Suppress("DEPRECATION")
    private fun sendNextNotification() {
        val pending = notification ?: return
        main.removeCallbacks(pending.timer)
        val target = pending.targets.poll()
        if (target == null) {
            finishNotification()
            return
        }
        val peer = peers[target.key]
        val native = server
        if (peer == null || native == null) {
            finishNotification("Target peer disconnected")
            return
        }
        val confirm = target.value and 1 == 0
        val sent = runCatching {
            if (Build.VERSION.SDK_INT >= 33) {
                native.notifyCharacteristicChanged(peer, pending.characteristic, confirm, pending.value) == BluetoothStatusCodes.SUCCESS
            } else {
                pending.characteristic.value = pending.value
                native.notifyCharacteristicChanged(peer, pending.characteristic, confirm)
            }
        }.getOrDefault(false)
        if (!sent) {
            finishNotification("Android did not queue the notification")
            return
        }
        pending.activePeer = peer.address
        pending.timer = Runnable {
            finishNotification("Notification completion timed out")
            // Late callbacks must not complete a subsequent notification.
            stopServer("notificationTimeout")
        }.also { main.postDelayed(it, 10000) }
    }

    private fun finishNotification(error: String? = null) {
        val pending = notification ?: return
        notification = null
        main.removeCallbacks(pending.timer)
        if (error == null) pending.result.success(pending.sent)
        else pending.result.error("notification_failed", error, pending.sent)
    }

    private fun attribute(call: MethodCall): Attribute {
        if (server == null || serverResult != null) throw PeripheralFailure("server_unavailable", "Start the GATT server first")
        val id = AttributeId(peripheralUuid(call.requireArgument("serviceUuid")), peripheralUuid(call.requireArgument("characteristicUuid")))
        return attributes[id] ?: throw PeripheralFailure("characteristic_unavailable", "No matching server characteristic")
    }

    private fun attributeId(characteristic: BluetoothGattCharacteristic) =
        AttributeId(characteristic.service.uuid, characteristic.uuid)

    private fun checkSize(value: ByteArray) {
        if (value.size > 512) throw PeripheralFailure("value_too_long", "A GATT attribute is limited to 512 bytes")
    }

    private fun attributeEvent(
        type: String, peer: BluetoothDevice, characteristic: BluetoothGattCharacteristic, value: ByteArray? = null
    ) {
        event(type, "peerId" to peer.address, "serviceUuid" to characteristic.service.uuid.toString(),
            "characteristicUuid" to characteristic.uuid.toString(), "value" to value)
    }

    private fun event(type: String, vararg fields: Pair<String, Any?>) =
        emit("peripheralEvent", mapOf("type" to type, *fields))

    private data class AttributeId(val service: UUID, val characteristic: UUID)

    private class Attribute(val characteristic: BluetoothGattCharacteristic, var value: ByteArray) {
        val subscriptions = mutableMapOf<String, Int>()
    }

    private class Notification(
        val characteristic: BluetoothGattCharacteristic, val value: ByteArray,
        val targets: ArrayDeque<Map.Entry<String, Int>>, val result: MethodChannel.Result
    ) {
        var timer = Runnable {}
        var activePeer: String? = null
        var sent = 0
    }

    private companion object {
        const val writable = BluetoothGattCharacteristic.PROPERTY_WRITE or BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE
        const val subscribable = BluetoothGattCharacteristic.PROPERTY_NOTIFY or BluetoothGattCharacteristic.PROPERTY_INDICATE
    }
}
