package com.smk.smk_ble_package

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.bluetooth.*
import android.bluetooth.le.*
import android.content.*
import android.content.pm.PackageManager
import android.os.*
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import java.util.Locale
import java.util.UUID

@SuppressLint("MissingPermission")
class SmkBlePackagePlugin : FlutterPlugin, MethodChannel.MethodCallHandler, ActivityAware,
    PluginRegistry.RequestPermissionsResultListener {
    private lateinit var context: Context
    private lateinit var channel: MethodChannel
    private lateinit var peripheral: BlePeripheralHost
    private lateinit var l2cap: BleL2capHost
    private val main = Handler(Looper.getMainLooper())
    private val links = mutableMapOf<String, Link>()
    private var activityBinding: ActivityPluginBinding? = null
    private var permissionRequest: MethodChannel.Result? = null
    private var requestedPermissions = emptyArray<String>()
    private var scan: ScanCallback? = null
    private var scanTimer: Runnable? = null

    private val adapter: BluetoothAdapter?
        get() = context.getSystemService(BluetoothManager::class.java)?.adapter

    private val adapterChanges = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            if (intent.action == BluetoothDevice.ACTION_BOND_STATE_CHANGED) {
                @Suppress("DEPRECATION")
                val device = intent.getParcelableExtra<BluetoothDevice>(BluetoothDevice.EXTRA_DEVICE)
                val state = intent.getIntExtra(BluetoothDevice.EXTRA_BOND_STATE, BluetoothDevice.ERROR)
                if (device != null && state in BluetoothDevice.BOND_NONE..BluetoothDevice.BOND_BONDED) {
                    emit("bondState", mapOf("deviceId" to device.address, "state" to bondName(state)))
                }
                return
            }
            val state = status()
            if (state == "off" || state == "turningOff") {
                stopScan("adapterUnavailable")
                peripheral.reset("adapterUnavailable")
                l2cap.reset("adapterUnavailable")
                links.values.toList().forEach { closeLink(it, "Bluetooth was turned off") }
            }
            emit("status", mapOf("status" to state))
        }
    }

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, "com.smk.smk_ble_package/ble")
        channel.setMethodCallHandler(this)
        peripheral = BlePeripheralHost(context, main, ::emit)
        l2cap = BleL2capHost(main, { adapter }, ::emit)
        val filter = IntentFilter(BluetoothAdapter.ACTION_STATE_CHANGED).apply {
            addAction(BluetoothDevice.ACTION_BOND_STATE_CHANGED)
        }
        if (Build.VERSION.SDK_INT >= 33) {
            context.registerReceiver(adapterChanges, filter, Context.RECEIVER_EXPORTED)
        } else {
            context.registerReceiver(adapterChanges, filter)
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        stopScan()
        links.values.toList().forEach { closeLink(it, "Flutter engine detached") }
        peripheral.reset("detached")
        l2cap.dispose()
        context.unregisterReceiver(adapterChanges)
        channel.setMethodCallHandler(null)
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activityBinding = binding
        binding.addRequestPermissionsResultListener(this)
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) =
        onAttachedToActivity(binding)

    override fun onDetachedFromActivityForConfigChanges() {
        activityBinding?.removeRequestPermissionsResultListener(this)
        activityBinding = null
    }

    override fun onDetachedFromActivity() {
        onDetachedFromActivityForConfigChanges()
        permissionRequest?.error("no_activity", "Android activity detached", null)
        permissionRequest = null
    }

    private fun hasPermission(permission: String) =
        context.checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED

    private fun permissions() = if (Build.VERSION.SDK_INT >= 31) {
        arrayOf(
            Manifest.permission.BLUETOOTH_SCAN,
            Manifest.permission.BLUETOOTH_CONNECT,
            Manifest.permission.ACCESS_FINE_LOCATION
        )
    } else {
        arrayOf(Manifest.permission.ACCESS_FINE_LOCATION)
    }

    private fun requestPermissions(result: MethodChannel.Result, required: Array<String> = permissions()) {
        val missing = required.filterNot(::hasPermission)
        if (missing.isEmpty()) {
            result.success(true)
            return
        }
        val activity: Activity = activityBinding?.activity
            ?: throw BleFailure("no_activity", "An Android activity is required to request permissions")
        if (permissionRequest != null) throw BleFailure("busy", "A permission request is already active")
        val prompt = if (Build.VERSION.SDK_INT >= 31 && Manifest.permission.ACCESS_FINE_LOCATION in missing) {
            (missing + Manifest.permission.ACCESS_COARSE_LOCATION).toTypedArray()
        } else {
            missing.toTypedArray()
        }
        activity.requestPermissions(prompt, 8412)
        permissionRequest = result
        requestedPermissions = required
    }

    override fun onRequestPermissionsResult(
        requestCode: Int, permissions: Array<out String>, grantResults: IntArray
    ): Boolean {
        if (requestCode != 8412) return false
        val request = permissionRequest ?: return false
        permissionRequest = null
        request.success(requestedPermissions.all(::hasPermission))
        emit("status", mapOf("status" to status()))
        return true
    }

    private fun status(): String {
        val bluetooth = adapter ?: return "unsupported"
        if (Build.VERSION.SDK_INT >= 31 && !hasPermission(Manifest.permission.BLUETOOTH_CONNECT)) {
            return "unauthorized"
        }
        return when (bluetooth.state) {
            BluetoothAdapter.STATE_ON -> "on"
            BluetoothAdapter.STATE_OFF -> "off"
            BluetoothAdapter.STATE_TURNING_ON -> "turningOn"
            BluetoothAdapter.STATE_TURNING_OFF -> "turningOff"
            else -> "unknown"
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "initialize" -> result.success(null)
                "status" -> result.success(status())
                "requestPermissions" -> requestPermissions(result)
                "requestPeripheralPermissions" -> requestPermissions(
                    result, if (Build.VERSION.SDK_INT >= 31) arrayOf(
                        Manifest.permission.BLUETOOTH_ADVERTISE, Manifest.permission.BLUETOOTH_CONNECT
                    ) else emptyArray()
                )
                "startAdvertising", "stopAdvertising", "startGattServer", "stopGattServer",
                "setServerValue", "notifyServerValue" -> peripheral.handle(call, result)
                "listenL2cap", "stopL2capListener", "openL2cap", "writeL2cap",
                "closeL2cap" -> l2cap.handle(call, result)
                "isScanning" -> result.success(scan != null)
                "startScan" -> {
                    startScan(call)
                    result.success(null)
                }
                "stopScan" -> {
                    stopScan()
                    result.success(null)
                }
                "connect" -> connect(deviceId(call), call.required<Int>("timeoutMs"), result)
                "disconnect" -> {
                    links[deviceId(call)]?.let {
                        connection(it, "disconnecting")
                        closeLink(it)
                    }
                    result.success(null)
                }
                "connectedDevices" -> result.success(links.values.filter { it.connected }.map { it.id })
                "bondState" -> result.success(bondName(remoteDevice(deviceId(call)).bondState))
                "createBond" -> {
                    val device = remoteDevice(deviceId(call))
                    if (device.bondState == BluetoothDevice.BOND_NONE && !device.createBond()) {
                        throw BleFailure("bond_rejected", "Android rejected the pairing request")
                    }
                    result.success(null)
                }
                "discoverServices", "read", "write", "setNotifications", "readRssi",
                "requestMtu", "maximumWriteLength", "readDescriptor", "writeDescriptor",
                "requestConnectionPriority", "readPhy", "setPreferredPhy" -> operate(call, result)
                else -> result.notImplemented()
            }
        } catch (failure: PeripheralFailure) {
            result.error(failure.code, failure.message, null)
        } catch (failure: java.io.IOException) {
            result.error("l2cap_failed", failure.message, null)
        } catch (failure: BleFailure) {
            result.error(failure.code, failure.message, null)
        } catch (failure: SecurityException) {
            result.error("unauthorized", failure.message, null)
        } catch (failure: IllegalArgumentException) {
            result.error("invalid_argument", failure.message, null)
        } catch (failure: IllegalStateException) {
            result.error("bluetooth_unavailable", failure.message, null)
        }
    }

    private fun startScan(call: MethodCall) {
        if (scan != null) throw BleFailure("busy", "A BLE scan is already running")
        if (!permissions().all(::hasPermission)) {
            throw BleFailure("unauthorized", "Scanning requires Bluetooth access and precise location permission.")
        }
        val bluetooth = adapter
        val scanner = bluetooth?.bluetoothLeScanner
            ?: throw BleFailure("bluetooth_unavailable", "Bluetooth scanning is unavailable")
        val filters = call.required<List<String>>("serviceUuids").map {
            ScanFilter.Builder().setServiceUuid(ParcelUuid(uuid(it))).build()
        }
        val seen = mutableSetOf<String>()
        val duplicates = call.required<Boolean>("allowDuplicates")
        val callback = object : ScanCallback() {
            override fun onScanResult(callbackType: Int, result: ScanResult) {
                main.post {
                    if (scan !== this) return@post
                    val id = result.device.address
                    if (!duplicates && !seen.add(id)) return@post
                    val record = result.scanRecord
                    val manufacturer = record?.manufacturerSpecificData
                    val bytes = if (manufacturer != null && manufacturer.size() > 0) {
                        val company = manufacturer.keyAt(0)
                        byteArrayOf(company.toByte(), (company shr 8).toByte()) + manufacturer.valueAt(0)
                    } else null
                    emit("advertisement", mapOf(
                        "deviceId" to id, "rssi" to result.rssi, "name" to record?.deviceName,
                        "serviceUuids" to record?.serviceUuids.orEmpty().map { it.uuid.toString() },
                        "serviceData" to record?.serviceData.orEmpty().mapKeys { it.key.uuid.toString() },
                        "manufacturerData" to bytes,
                        "manufacturerEntries" to (0 until (manufacturer?.size() ?: 0)).associate {
                            manufacturer!!.keyAt(it) to manufacturer.valueAt(it)
                        },
                        "rawBytes" to record?.bytes,
                        "txPower" to record?.txPowerLevel?.takeUnless { it == Int.MIN_VALUE },
                        "connectable" to if (Build.VERSION.SDK_INT >= 26) result.isConnectable else null
                    ))
                }
            }

            override fun onScanFailed(errorCode: Int) {
                main.post {
                    if (scan !== this) return@post
                    stopScan("failed")
                    emit("scanError", mapOf("message" to "Android scan error $errorCode"))
                }
            }
        }
        val settings = ScanSettings.Builder().setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY)
        if (Build.VERSION.SDK_INT >= 26 && bluetooth.isLeExtendedAdvertisingSupported) {
            settings.setLegacy(false).setPhy(ScanSettings.PHY_LE_ALL_SUPPORTED)
        }
        scanner.startScan(filters, settings.build(), callback)
        scan = callback
        emit("scanState", mapOf("isScanning" to true))
        call.argument<Int>("timeoutMs")?.let { timeout ->
            scanTimer = Runnable { stopScan("timeout") }.also { main.postDelayed(it, timeout.toLong()) }
        }
    }

    private fun stopScan(reason: String = "stopped") {
        scanTimer?.let(main::removeCallbacks)
        scanTimer = null
        val callback = scan ?: return
        scan = null
        runCatching { adapter?.bluetoothLeScanner?.stopScan(callback) }
        emit("scanState", mapOf("isScanning" to false, "reason" to reason))
    }

    private fun connect(id: String, timeout: Int, result: MethodChannel.Result) {
        links[id]?.let {
            if (it.connected) result.success(null)
            else result.error("busy", "Connection already in progress", null)
            return
        }
        val bluetooth = adapter?.takeIf { it.isEnabled }
            ?: throw BleFailure("bluetooth_unavailable", "Bluetooth is off or unavailable")
        val device = bluetooth.getRemoteDevice(id)
        val link = Link(id)
        val gatt = device.connectGatt(context, false, callbacks(link), BluetoothDevice.TRANSPORT_LE)
            ?: throw BleFailure("connect_failed", "Android did not open a GATT connection")
        link.gatt = gatt
        links[id] = link
        connection(link, "connecting")
        awaitCallback(link, "connect", result, timeout)
    }

    private fun callbacks(link: Link) = object : BluetoothGattCallback() {
        override fun onConnectionStateChange(gatt: BluetoothGatt, status: Int, newState: Int) {
            main.post {
                if (links[link.id] !== link) return@post
                if (status != BluetoothGatt.GATT_SUCCESS ||
                    newState == BluetoothProfile.STATE_DISCONNECTED) {
                    closeLink(link, if (status == 0) null else "Android GATT status $status")
                } else if (newState == BluetoothProfile.STATE_CONNECTED && !link.connected) {
                    link.connected = true
                    connection(link, "connected")
                    finish(link, "connect", status)
                }
            }
        }

        override fun onServicesDiscovered(gatt: BluetoothGatt, status: Int) {
            main.post {
                if (links[link.id] !== link || link.pending?.method != "discoverServices") return@post
                val services = if (status == BluetoothGatt.GATT_SUCCESS) {
                    link.characteristics.clear()
                    link.discovered = true
                    gatt.services.map { service ->
                        mapOf(
                            "uuid" to service.uuid.toString(),
                            "characteristics" to service.characteristics.map { characteristic ->
                                val handle = UUID.randomUUID().toString()
                                link.characteristics[handle] = characteristic
                                characteristicData(link, characteristic, handle)
                            }
                        )
                    }
                } else null
                finish(link, "discoverServices", status, services)
            }
        }

        override fun onServiceChanged(gatt: BluetoothGatt) {
            main.post {
                if (links[link.id] !== link) return@post
                link.discovered = false
                link.characteristics.clear()
                emit("servicesChanged", mapOf("deviceId" to link.id))
                if (link.pending != null) closeLink(link, "GATT database changed during an operation")
            }
        }

        @Suppress("DEPRECATION", "OVERRIDE_DEPRECATION")
        override fun onCharacteristicRead(
            gatt: BluetoothGatt, characteristic: BluetoothGattCharacteristic, status: Int
        ) {
            val value = characteristic.value?.copyOf() ?: byteArrayOf()
            main.post { finish(link, "read", status, value) }
        }

        override fun onCharacteristicRead(
            gatt: BluetoothGatt, characteristic: BluetoothGattCharacteristic, value: ByteArray, status: Int
        ) {
            main.post { finish(link, "read", status, value) }
        }

        override fun onCharacteristicWrite(
            gatt: BluetoothGatt, characteristic: BluetoothGattCharacteristic, status: Int
        ) {
            main.post { finish(link, "write", status) }
        }

        @Suppress("DEPRECATION", "OVERRIDE_DEPRECATION")
        override fun onDescriptorRead(gatt: BluetoothGatt, descriptor: BluetoothGattDescriptor, status: Int) {
            val value = descriptor.value?.copyOf() ?: byteArrayOf()
            main.post { finish(link, "readDescriptor", status, value) }
        }

        override fun onDescriptorRead(
            gatt: BluetoothGatt, descriptor: BluetoothGattDescriptor, status: Int, value: ByteArray
        ) {
            main.post { finish(link, "readDescriptor", status, value) }
        }

        override fun onPhyRead(gatt: BluetoothGatt, txPhy: Int, rxPhy: Int, status: Int) {
            main.post { finish(link, "readPhy", status, phyData(txPhy, rxPhy)) }
        }

        override fun onPhyUpdate(gatt: BluetoothGatt, txPhy: Int, rxPhy: Int, status: Int) {
            main.post { finish(link, "setPreferredPhy", status, phyData(txPhy, rxPhy)) }
        }

        override fun onDescriptorWrite(gatt: BluetoothGatt, descriptor: BluetoothGattDescriptor, status: Int) {
            main.post {
                val method = if (descriptor.uuid == uuid("2902")) "setNotifications" else "writeDescriptor"
                finish(link, method, status)
            }
        }

        @Suppress("DEPRECATION", "OVERRIDE_DEPRECATION")
        override fun onCharacteristicChanged(gatt: BluetoothGatt, characteristic: BluetoothGattCharacteristic) {
            characteristic.value?.copyOf()?.let { notify(link, characteristic, it) }
        }

        override fun onCharacteristicChanged(
            gatt: BluetoothGatt, characteristic: BluetoothGattCharacteristic, value: ByteArray
        ) = notify(link, characteristic, value)

        override fun onReadRemoteRssi(gatt: BluetoothGatt, rssi: Int, status: Int) {
            main.post { finish(link, "readRssi", status, rssi) }
        }

        override fun onMtuChanged(gatt: BluetoothGatt, mtu: Int, status: Int) {
            main.post {
                if (status == BluetoothGatt.GATT_SUCCESS) link.mtu = mtu
                finish(link, "requestMtu", status, mtu)
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun operate(call: MethodCall, result: MethodChannel.Result) {
        val link = links[deviceId(call)]?.takeIf { it.connected }
            ?: throw BleFailure("disconnected", "Device is disconnected")
        val gatt = link.gatt
        if (call.method == "maximumWriteLength") {
            result.success(minOf(512, link.mtu - 3))
            return
        }
        if (link.pending != null) throw BleFailure("busy", "A GATT request is already in progress")
        if (call.method == "requestConnectionPriority") {
            val priority = when (call.required<String>("priority")) {
                "balanced" -> BluetoothGatt.CONNECTION_PRIORITY_BALANCED
                "high" -> BluetoothGatt.CONNECTION_PRIORITY_HIGH
                "lowPower" -> BluetoothGatt.CONNECTION_PRIORITY_LOW_POWER
                else -> throw BleFailure("invalid_argument", "Invalid connection priority")
            }
            if (!gatt.requestConnectionPriority(priority)) {
                throw BleFailure("gatt_rejected", "Android rejected the connection priority")
            }
            result.success(null)
            return
        }
        val started = when (call.method) {
            "readDescriptor" -> gatt.readDescriptor(descriptor(link, call))
            "writeDescriptor" -> {
                val descriptor = descriptor(link, call)
                if (descriptor.uuid == uuid("2902")) {
                    throw BleFailure("invalid_argument", "Use setNotifications to write the client configuration")
                }
                val bytes = call.required<ByteArray>("value")
                if (Build.VERSION.SDK_INT >= 33) {
                    gatt.writeDescriptor(descriptor, bytes) == BluetoothStatusCodes.SUCCESS
                } else {
                    descriptor.value = bytes
                    gatt.writeDescriptor(descriptor)
                }
            }
            "readPhy", "setPreferredPhy" -> {
                if (Build.VERSION.SDK_INT < 26) {
                    throw BleFailure("unsupported", "PHY control requires Android 8 or newer")
                }
                if (call.method == "readPhy") gatt.readPhy()
                else gatt.setPreferredPhy(
                    phyMask(call.required("transmit")), phyMask(call.required("receive")),
                    BluetoothDevice.PHY_OPTION_NO_PREFERRED
                )
                true
            }
            "discoverServices" -> gatt.discoverServices().also { started ->
                if (started) link.discovered = false
            }
            "readRssi" -> gatt.readRemoteRssi()
            "requestMtu" -> gatt.requestMtu(call.required("mtu"))
            "read" -> gatt.readCharacteristic(characteristic(link, call))
            "write" -> {
                val characteristic = characteristic(link, call)
                val value = call.required<ByteArray>("value")
                val type = if (call.required<Boolean>("withResponse")) {
                    BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT
                } else {
                    BluetoothGattCharacteristic.WRITE_TYPE_NO_RESPONSE
                }
                if (value.size > minOf(512, link.mtu - 3)) {
                    throw BleFailure("value_too_long", "Value exceeds the current write length")
                }
                if (Build.VERSION.SDK_INT >= 33) {
                    gatt.writeCharacteristic(characteristic, value, type) == BluetoothStatusCodes.SUCCESS
                } else {
                    characteristic.writeType = type
                    characteristic.value = value
                    gatt.writeCharacteristic(characteristic)
                }
            }
            "setNotifications" -> setNotifications(link, characteristic(link, call), call.required("enabled"))
            else -> throw BleFailure("unsupported", "Unsupported GATT operation")
        }
        if (!started) throw BleFailure("gatt_rejected", "Android rejected ${call.method}")
        awaitCallback(link, call.method, result, 15000)
    }

    @Suppress("DEPRECATION")
    private fun setNotifications(
        link: Link, characteristic: BluetoothGattCharacteristic, enabled: Boolean
    ): Boolean {
        val descriptor = characteristic.getDescriptor(uuid("2902"))
            ?: throw BleFailure("unsupported", "Characteristic has no notification descriptor")
        val value = when {
            !enabled -> BluetoothGattDescriptor.DISABLE_NOTIFICATION_VALUE
            characteristic.properties and BluetoothGattCharacteristic.PROPERTY_NOTIFY != 0 ->
                BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE
            characteristic.properties and BluetoothGattCharacteristic.PROPERTY_INDICATE != 0 ->
                BluetoothGattDescriptor.ENABLE_INDICATION_VALUE
            else -> throw BleFailure("unsupported", "Characteristic cannot notify or indicate")
        }
        val key = attributeKey(characteristic)
        val previous = key in link.notifying
        if (enabled && !link.gatt.setCharacteristicNotification(characteristic, true)) return false
        val started = if (Build.VERSION.SDK_INT >= 33) {
            link.gatt.writeDescriptor(descriptor, value) == BluetoothStatusCodes.SUCCESS
        } else {
            descriptor.value = value
            link.gatt.writeDescriptor(descriptor)
        }
        if (started) {
            link.notificationChange = { success ->
                if (success) {
                    if (enabled) link.notifying.add(key)
                    else {
                        link.notifying.remove(key)
                        link.gatt.setCharacteristicNotification(characteristic, false)
                    }
                } else if (enabled && !previous) {
                    link.gatt.setCharacteristicNotification(characteristic, false)
                }
            }
        } else if (enabled && !previous) {
            link.gatt.setCharacteristicNotification(characteristic, false)
        }
        return started
    }

    private fun characteristic(link: Link, call: MethodCall): BluetoothGattCharacteristic {
        if (!link.discovered) throw BleFailure("services_required", "Discover services before accessing attributes")
        val serviceId = uuid(call.required("serviceUuid"))
        val characteristicId = uuid(call.required("characteristicUuid"))
        val handle = call.argument<String>("handle")
        if (handle != null) {
            return link.characteristics[handle]?.takeIf {
                it.service.uuid == serviceId && it.uuid == characteristicId
            } ?: throw BleFailure("stale_attribute", "Use a characteristic from the latest discovery")
        }
        val matches = link.characteristics.values.filter {
            it.service.uuid == serviceId && it.uuid == characteristicId
        }
        return matches.singleOrNull() ?: throw BleFailure(
            "characteristic_unavailable",
            "Select a discovered characteristic instance when UUIDs repeat"
        )
    }

    private fun descriptor(link: Link, call: MethodCall): BluetoothGattDescriptor {
        val id = uuid(call.required("descriptorUuid"))
        return characteristic(link, call).descriptors.singleOrNull { it.uuid == id }
            ?: throw BleFailure("descriptor_unavailable", "Descriptor is missing or ambiguous")
    }

    private fun remoteDevice(id: String): BluetoothDevice =
        adapter?.getRemoteDevice(id)
            ?: throw BleFailure("bluetooth_unavailable", "Bluetooth is unavailable")

    private fun bondName(state: Int) = when (state) {
        BluetoothDevice.BOND_BONDING -> "bonding"
        BluetoothDevice.BOND_BONDED -> "bonded"
        else -> "none"
    }

    private fun phyMask(name: String) = when (name) {
        "le1M" -> BluetoothDevice.PHY_LE_1M_MASK
        "le2M" -> BluetoothDevice.PHY_LE_2M_MASK
        "leCoded" -> BluetoothDevice.PHY_LE_CODED_MASK
        else -> throw BleFailure("invalid_argument", "Invalid PHY")
    }

    private fun phyName(phy: Int) = when (phy) {
        BluetoothDevice.PHY_LE_1M -> "le1M"
        BluetoothDevice.PHY_LE_2M -> "le2M"
        BluetoothDevice.PHY_LE_CODED -> "leCoded"
        else -> "unknown"
    }

    private fun phyData(txPhy: Int, rxPhy: Int) =
        mapOf("transmit" to phyName(txPhy), "receive" to phyName(rxPhy))

    private fun characteristicData(
        link: Link, characteristic: BluetoothGattCharacteristic, handle: String
    ): Map<String, Any> {
        val properties = mapOf(
            "read" to BluetoothGattCharacteristic.PROPERTY_READ,
            "write" to BluetoothGattCharacteristic.PROPERTY_WRITE,
            "writeWithoutResponse" to BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE,
            "notify" to BluetoothGattCharacteristic.PROPERTY_NOTIFY,
            "indicate" to BluetoothGattCharacteristic.PROPERTY_INDICATE
        )
        return mapOf(
            "deviceId" to link.id, "handle" to handle, "serviceUuid" to characteristic.service.uuid.toString(),
            "characteristicUuid" to characteristic.uuid.toString(),
            "properties" to properties.filterValues { characteristic.properties and it != 0 }.keys.toList(),
            "descriptorUuids" to characteristic.descriptors.map { it.uuid.toString() },
            "isNotifying" to (attributeKey(characteristic) in link.notifying)
        )
    }

    private fun attributeKey(characteristic: BluetoothGattCharacteristic): String {
        val service = characteristic.service
        return "${service.uuid}/${service.instanceId}/${characteristic.uuid}/${characteristic.instanceId}"
    }

    private fun notify(link: Link, characteristic: BluetoothGattCharacteristic, value: ByteArray) {
        main.post {
            if (links[link.id] !== link || !link.discovered) return@post
            val key = attributeKey(characteristic)
            val handle = link.characteristics.entries.firstOrNull { attributeKey(it.value) == key }?.key
                ?: return@post
            emit("notification", characteristicData(link, characteristic, handle) + ("value" to value))
        }
    }

    private fun awaitCallback(link: Link, method: String, result: MethodChannel.Result, timeout: Int) {
        val timer = Runnable {
            val pending = link.pending ?: return@Runnable
            link.pending = null
            pending.result.error("timeout", "$method timed out", null)
            closeLink(link, "$method timed out")
        }
        link.pending = Pending(method, result, timer)
        main.postDelayed(timer, timeout.toLong())
    }

    private fun finish(link: Link, method: String, status: Int, value: Any? = null) {
        if (links[link.id] !== link) return
        val pending = link.pending?.takeIf { it.method == method } ?: return
        link.pending = null
        main.removeCallbacks(pending.timer)
        val success = status == BluetoothGatt.GATT_SUCCESS
        if (method == "setNotifications") {
            runCatching { link.notificationChange?.invoke(success) }
            link.notificationChange = null
        }
        if (success) pending.result.success(value)
        else pending.result.error("gatt_failed", "Android GATT status $status", status)
    }

    private fun closeLink(link: Link, error: String? = null) {
        if (links.remove(link.id) !== link) return
        link.pending?.let {
            main.removeCallbacks(it.timer)
            it.result.error("disconnected", error ?: "Device disconnected", null)
        }
        runCatching { link.gatt.disconnect() }
        runCatching { link.gatt.close() }
        connection(link, "disconnected", error)
    }

    private fun connection(link: Link, state: String, error: String? = null) =
        emit("connection", mapOf("deviceId" to link.id, "state" to state, "error" to error))

    private fun emit(method: String, value: Map<String, Any?>) = channel.invokeMethod(method, value)

    private fun deviceId(call: MethodCall) = call.required<String>("deviceId").uppercase(Locale.ROOT)

    private fun uuid(value: String): UUID = UUID.fromString(when (value.length) {
        4 -> "0000$value-0000-1000-8000-00805f9b34fb"
        8 -> "$value-0000-1000-8000-00805f9b34fb"
        else -> value
    })

    private fun <T> MethodCall.required(key: String): T = argument<T>(key)
        ?: throw BleFailure("invalid_argument", "Missing $key")

    private class Link(val id: String) {
        lateinit var gatt: BluetoothGatt
        var connected = false
        var discovered = false
        val characteristics = mutableMapOf<String, BluetoothGattCharacteristic>()
        var mtu = 23
        var pending: Pending? = null
        val notifying = mutableSetOf<String>()
        var notificationChange: ((Boolean) -> Unit)? = null
    }

    private data class Pending(val method: String, val result: MethodChannel.Result, val timer: Runnable)
    private class BleFailure(val code: String, message: String) : RuntimeException(message)
}
