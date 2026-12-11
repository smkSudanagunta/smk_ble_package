import CoreBluetooth
#if os(macOS)
import FlutterMacOS
#else
import Flutter
#endif

public final class SmkBlePackagePlugin: NSObject, FlutterPlugin {
    private let channel: FlutterMethodChannel
    private lazy var l2cap = BleAppleL2cap(channel: channel)
    private lazy var peripheralHost = BlePeripheralHost(channel: channel, l2cap: l2cap)
    private var manager: CBCentralManager?
    private var restoreIdentifier: String?
    private var links: [UUID: Link] = [:]
    private var seen: Set<UUID> = []
    private var allowDuplicates = false
    private var scanTimer: DispatchWorkItem?
    private var scanActive = false
    private var permissionResult: FlutterResult?

    private init(channel: FlutterMethodChannel) {
        self.channel = channel
    }

    public static func register(with registrar: FlutterPluginRegistrar) {
        #if os(macOS)
        let messenger = registrar.messenger
        #else
        let messenger = registrar.messenger()
        #endif
        let channel = FlutterMethodChannel(name: "com.smk.smk_ble_package/ble", binaryMessenger: messenger)
        registrar.addMethodCallDelegate(SmkBlePackagePlugin(channel: channel), channel: channel)
    }

    public func detachFromEngine(for registrar: FlutterPluginRegistrar) {
        stopScan()
        peripheralHost.dispose()
        l2cap.closeChannels(reason: "detached")
        permissionResult?(error("detached", "Flutter engine detached"))
        permissionResult = nil
        for link in Array(links.values) {
            manager?.cancelPeripheralConnection(link.peripheral)
            remove(link, reason: "Flutter engine detached")
        }
        manager?.delegate = nil
        manager = nil
    }

    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let args = call.arguments as? [String: Any] ?? [:]
        switch call.method {
        case "requestPeripheralPermissions", "startAdvertising", "stopAdvertising",
             "startGattServer", "stopGattServer", "notifyServerValue", "setServerValue",
             "listenL2cap", "stopL2capListener":
            peripheralHost.handle(call.method, args: args, result: result)
            return
        case "writeL2cap", "closeL2cap":
            l2cap.handleChannel(call.method, args: args, result: result)
            return
        case "openL2cap":
            guard let value = args["deviceId"] as? String, let id = UUID(uuidString: value),
                  let link = links[id], link.disconnectTimer == nil else {
                return result(error("disconnected", "Connect the peripheral before opening L2CAP"))
            }
            l2cap.open(link.peripheral, args: args, result: result)
            return
        default:
            break
        }
        if call.method == "initialize" {
            let identifier = args["restoreIdentifier"] as? String
            if manager != nil && identifier != restoreIdentifier {
                result(error("already_initialized", "Set the restoration identifier before using Bluetooth"))
                return
            }
            _ = central(identifier: identifier)
            result(nil)
            return
        }

        let manager = central()
        switch call.method {
        case "status":
            result(status(manager.state))
        case "requestPermissions":
            switch CBCentralManager.authorization {
            case .allowedAlways: result(true)
            case .denied, .restricted: result(false)
            case .notDetermined:
                guard permissionResult == nil else {
                    return result(error("busy", "A permission request is already active"))
                }
                permissionResult = result
            @unknown default: result(false)
            }
        case "isScanning":
            result(manager.isScanning)
        case "startScan":
            startScan(args, manager: manager, result: result)
        case "stopScan":
            stopScan()
            result(nil)
        case "connectedDevices":
            result(links.values.filter { $0.peripheral.state == .connected }.map { $0.id.uuidString })
        case "requestMtu", "bondState", "createBond", "requestConnectionPriority", "readPhy", "setPreferredPhy":
            result(error("unsupported", "Core Bluetooth manages this operation internally"))
        case "connect", "disconnect", "discoverServices", "read", "write", "setNotifications",
             "readRssi", "maximumWriteLength", "readDescriptor", "writeDescriptor":
            guard let rawId = args["deviceId"] as? String, let id = UUID(uuidString: rawId) else {
                return result(error("invalid_argument", "Expected a peripheral UUID"))
            }
            if call.method == "connect" {
                connect(id, timeout: args["timeoutMs"] as? Int ?? 20_000, manager: manager, result: result)
            } else if call.method == "disconnect" {
                disconnect(id, manager: manager, result: result)
            } else if let link = links[id], link.peripheral.state == .connected,
                      link.disconnectResult == nil, link.disconnectTimer == nil {
                operate(call.method, args: args, link: link, result: result)
            } else {
                result(error("disconnected", "Device is disconnected"))
            }
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    private func central(identifier: String? = nil) -> CBCentralManager {
        if let manager { return manager }
        restoreIdentifier = identifier
        var options: [String: Any] = [CBCentralManagerOptionShowPowerAlertKey: false]
        #if os(iOS)
        if let identifier { options[CBCentralManagerOptionRestoreIdentifierKey] = identifier }
        #endif
        let central = CBCentralManager(delegate: self, queue: nil, options: options)
        manager = central
        return central
    }

    private func startScan(_ args: [String: Any], manager: CBCentralManager, result: FlutterResult) {
        guard manager.state == .poweredOn else {
            return result(error("bluetooth_unavailable", "Bluetooth is not powered on"))
        }
        guard !manager.isScanning else {
            return result(error("busy", "A BLE scan is already running"))
        }
        let filters = args["serviceUuids"] as? [String] ?? []
        guard filters.allSatisfy(validUuid) else {
            return result(error("invalid_argument", "Invalid scan service UUID"))
        }
        let services = filters.map { CBUUID(string: $0) }
        seen.removeAll()
        allowDuplicates = args["allowDuplicates"] as? Bool ?? false
        manager.scanForPeripherals(
            withServices: services.isEmpty ? nil : services,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: allowDuplicates]
        )
        scanActive = true
        channel.invokeMethod("scanState", arguments: ["isScanning": true])
        if let milliseconds = args["timeoutMs"] as? Int {
            let timer = DispatchWorkItem { [weak self] in self?.stopScan(reason: "timeout") }
            scanTimer = timer
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(milliseconds), execute: timer)
        }
        result(nil)
    }

    private func stopScan(reason: String = "stopped") {
        scanTimer?.cancel()
        scanTimer = nil
        if manager?.isScanning == true { manager?.stopScan() }
        seen.removeAll()
        if scanActive {
            scanActive = false
            channel.invokeMethod("scanState", arguments: ["isScanning": false, "reason": reason])
        }
    }

    private func connect(
        _ id: UUID, timeout: Int, manager: CBCentralManager, result: @escaping FlutterResult
    ) {
        guard manager.state == .poweredOn else {
            return result(error("bluetooth_unavailable", "Bluetooth is not powered on"))
        }
        if let link = links[id] {
            if link.peripheral.state == .connected && link.disconnectResult == nil &&
                link.disconnectTimer == nil { result(nil) }
            else { result(error("busy", "Connection state is changing")) }
            return
        }
        guard let peripheral = manager.retrievePeripherals(withIdentifiers: [id]).first else {
            return result(error("device_not_found", "Scan for the peripheral before connecting"))
        }
        let link = adopt(peripheral)
        if peripheral.state == .connected {
            connection(link, "connected")
            result(nil)
            return
        }
        connection(link, "connecting")
        begin("connect", link: link, result: result, timeout: timeout)
        manager.connect(peripheral)
    }

    private func disconnect(_ id: UUID, manager: CBCentralManager, result: @escaping FlutterResult) {
        guard let link = links[id] else { return result(nil) }
        guard link.disconnectResult == nil else {
            return result(error("busy", "Disconnection is already in progress"))
        }
        link.disconnectResult = result
        connection(link, "disconnecting")
        cancel(link, manager: manager)
    }

    private func cancel(_ link: Link, manager: CBCentralManager) {
        if link.peripheral.state == .disconnected {
            remove(link)
            return
        }
        manager.cancelPeripheralConnection(link.peripheral)
        link.disconnectTimer?.cancel()
        let timer = DispatchWorkItem { [weak self, weak link] in
            guard let self, let link, self.links[link.id] === link else { return }
            link.disconnectResult?(self.error("timeout", "Disconnection timed out"))
            link.disconnectResult = nil
            self.remove(link, reason: "Disconnection timed out")
        }
        link.disconnectTimer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(10), execute: timer)
    }

    private func operate(_ method: String, args: [String: Any], link: Link, result: @escaping FlutterResult) {
        let peripheral = link.peripheral
        let writeType: CBCharacteristicWriteType = (args["withResponse"] as? Bool ?? true)
            ? .withResponse : .withoutResponse
        if method == "maximumWriteLength" {
            return result(peripheral.maximumWriteValueLength(for: writeType))
        }
        guard link.operation == nil else {
            return result(error("busy", "A GATT request is already in progress"))
        }
        switch method {
        case "discoverServices":
            link.discovered = false
            link.characteristics.removeAll()
            link.servicesToDiscover.removeAll()
            link.descriptorsToDiscover.removeAll()
            begin(method, link: link, result: result)
            peripheral.discoverServices(nil)
        case "readRssi":
            begin(method, link: link, result: result)
            peripheral.readRSSI()
        default:
            guard link.discovered else {
                return result(error("services_required", "Discover services before accessing attributes"))
            }
            guard let service = args["serviceUuid"] as? String, validUuid(service),
                  let uuid = args["characteristicUuid"] as? String, validUuid(uuid) else {
                return result(error("invalid_argument", "Expected service and characteristic UUIDs"))
            }
            let handle = args["handle"] as? String
            guard let characteristic = findCharacteristic(service, uuid, handle: handle, link: link) else {
                if handle != nil {
                    return result(error("stale_attribute", "Use a characteristic from the latest discovery"))
                }
                return result(error("characteristic_unavailable", "Select a discovered characteristic instance when UUIDs repeat"))
            }
            switch method {
            case "read":
                guard characteristic.properties.contains(.read) else {
                    return result(error("unsupported", "Characteristic is not readable"))
                }
                // Core Bluetooth uses the same callback for reads and notifications.
                guard !characteristic.isNotifying else {
                    return result(error("busy", "Disable notifications on this characteristic before reading"))
                }
                begin(method, link: link, result: result, characteristic: characteristic)
                peripheral.readValue(for: characteristic)
            case "write":
                guard let value = args["value"] as? FlutterStandardTypedData else {
                    return result(error("invalid_argument", "Expected write bytes"))
                }
                let property: CBCharacteristicProperties = writeType == .withResponse ? .write : .writeWithoutResponse
                guard characteristic.properties.contains(property) else {
                    return result(error("unsupported", "Characteristic does not support the selected write mode"))
                }
                guard value.data.count <= peripheral.maximumWriteValueLength(for: writeType) else {
                    return result(error("value_too_long", "Value exceeds the current write length"))
                }
                if writeType == .withResponse {
                    begin(method, link: link, result: result, characteristic: characteristic)
                    peripheral.writeValue(value.data, for: characteristic, type: writeType)
                } else if peripheral.canSendWriteWithoutResponse {
                    peripheral.writeValue(value.data, for: characteristic, type: writeType)
                    result(nil)
                } else {
                    begin(method, link: link, result: result, characteristic: characteristic)
                    link.queuedWrite = value.data
                }
            case "readDescriptor", "writeDescriptor":
                guard let uuid = args["descriptorUuid"] as? String, validUuid(uuid),
                      let descriptor = findDescriptor(uuid, characteristic: characteristic) else {
                    return result(error("descriptor_unavailable", "Descriptor was not discovered"))
                }
                if method == "readDescriptor" {
                    begin(method, link: link, result: result, descriptor: descriptor)
                    peripheral.readValue(for: descriptor)
                } else {
                    guard descriptor.uuid != CBUUID(string: "2902") else {
                        return result(error("invalid_argument", "Use setNotifications to write the client configuration"))
                    }
                    guard let value = args["value"] as? FlutterStandardTypedData else {
                        return result(error("invalid_argument", "Expected descriptor bytes"))
                    }
                    begin(method, link: link, result: result, descriptor: descriptor)
                    peripheral.writeValue(value.data, for: descriptor)
                }
            case "setNotifications":
                guard let enabled = args["enabled"] as? Bool else {
                    return result(error("invalid_argument", "Expected an enabled flag"))
                }
                guard !characteristic.properties.intersection([.notify, .indicate]).isEmpty else {
                    return result(error("unsupported", "Characteristic cannot notify or indicate"))
                }
                if characteristic.isNotifying == enabled { return result(nil) }
                begin(method, link: link, result: result, characteristic: characteristic)
                peripheral.setNotifyValue(enabled, for: characteristic)
            default:
                result(FlutterMethodNotImplemented)
            }
        }
    }

    private func begin(
        _ method: String, link: Link, result: @escaping FlutterResult,
        characteristic: CBCharacteristic? = nil, descriptor: CBDescriptor? = nil, timeout: Int = 15_000
    ) {
        let timer = DispatchWorkItem { [weak self, weak link] in
            guard let self, let link, let operation = link.operation else { return }
            link.operation = nil
            operation.result(self.error("timeout", "\(method) timed out"))
            if let manager = self.manager {
                self.connection(link, "disconnecting")
                self.cancel(link, manager: manager)
            }
        }
        link.operation = Operation(method: method, characteristic: characteristic, descriptor: descriptor, result: result, timer: timer)
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(timeout), execute: timer)
    }

    private func finish(
        _ link: Link, method: String, characteristic: CBCharacteristic? = nil,
        descriptor: CBDescriptor? = nil, value: Any? = nil, failure: Error? = nil
    ) {
        guard let pending = link.operation, pending.method == method,
              pending.characteristic === characteristic, pending.descriptor === descriptor else { return }
        link.operation = nil
        pending.timer.cancel()
        if let failure { pending.result(error("gatt_failed", failure.localizedDescription)) }
        else { pending.result(value) }
    }

    private func adopt(_ peripheral: CBPeripheral) -> Link {
        let link = Link(peripheral)
        links[link.id] = link
        peripheral.delegate = self
        return link
    }

    private func remove(_ link: Link, reason: String? = nil) {
        guard links[link.id] === link else { return }
        links.removeValue(forKey: link.id)
        l2cap.centralDisconnected(link.peripheral)
        link.peripheral.delegate = nil
        link.operation?.timer.cancel()
        link.operation?.result(error("disconnected", reason ?? "Device disconnected"))
        link.disconnectTimer?.cancel()
        link.disconnectResult?(nil)
        connection(link, "disconnected", reason)
    }

    private func connection(_ link: Link, _ state: String, _ reason: String? = nil) {
        var data = ["deviceId": link.id.uuidString, "state": state]
        data["error"] = reason
        channel.invokeMethod("connection", arguments: data)
    }

    private func status(_ state: CBManagerState) -> String {
        switch state {
        case .poweredOn: return "on"
        case .poweredOff: return "off"
        case .unauthorized: return "unauthorized"
        case .unsupported: return "unsupported"
        case .resetting: return "resetting"
        case .unknown: return "unknown"
        @unknown default: return "unknown"
        }
    }

    private func validUuid(_ value: String) -> Bool {
        if value.count == 4 || value.count == 8 {
            return value.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
        }
        return UUID(uuidString: value) != nil
    }

    private func uuidString(_ uuid: CBUUID) -> String {
        let value = uuid.uuidString.lowercased()
        switch value.count {
        case 4: return "0000\(value)-0000-1000-8000-00805f9b34fb"
        case 8: return "\(value)-0000-1000-8000-00805f9b34fb"
        default: return value
        }
    }

    private func findCharacteristic(
        _ serviceId: String, _ id: String, handle: String?, link: Link
    ) -> CBCharacteristic? {
        let serviceUuid = uuidString(CBUUID(string: serviceId))
        let characteristicUuid = uuidString(CBUUID(string: id))
        let matchesUuid: (CBCharacteristic) -> Bool = {
            $0.service.map { self.uuidString($0.uuid) } == serviceUuid &&
                self.uuidString($0.uuid) == characteristicUuid
        }
        if let handle {
            return link.characteristics[handle].flatMap { matchesUuid($0) ? $0 : nil }
        }
        let matches = link.characteristics.values.filter(matchesUuid)
        return matches.count == 1 ? matches.first : nil
    }

    private func findDescriptor(_ uuid: String, characteristic: CBCharacteristic) -> CBDescriptor? {
        let id = uuidString(CBUUID(string: uuid))
        let descriptors = (characteristic.descriptors ?? []).filter { uuidString($0.uuid) == id }
        return descriptors.count == 1 ? descriptors.first : nil
    }

    private func characteristicData(
        _ characteristic: CBCharacteristic, link: Link, handle: String?
    ) -> [String: Any] {
        let properties: [(CBCharacteristicProperties, String)] = [
            (.read, "read"), (.write, "write"), (.writeWithoutResponse, "writeWithoutResponse"),
            (.notify, "notify"), (.indicate, "indicate")
        ]
        var data: [String: Any] = [
            "deviceId": link.id.uuidString,
            "serviceUuid": characteristic.service.map { uuidString($0.uuid) } ?? "",
            "characteristicUuid": uuidString(characteristic.uuid),
            "properties": properties.filter { characteristic.properties.contains($0.0) }.map { $0.1 },
            "descriptorUuids": (characteristic.descriptors ?? []).map { uuidString($0.uuid) },
            "isNotifying": characteristic.isNotifying
        ]
        data["handle"] = handle
        return data
    }

    private func error(_ code: String, _ message: String) -> FlutterError {
        FlutterError(code: code, message: message, details: nil)
    }

    private final class Link {
        let peripheral: CBPeripheral
        var id: UUID { peripheral.identifier }
        var operation: Operation?
        var disconnectResult: FlutterResult?
        var disconnectTimer: DispatchWorkItem?
        var discovered = false
        var characteristics: [String: CBCharacteristic] = [:]
        var servicesToDiscover: Set<ObjectIdentifier> = []
        var descriptorsToDiscover: Set<ObjectIdentifier> = []
        var queuedWrite: Data?

        init(_ peripheral: CBPeripheral) { self.peripheral = peripheral }
    }

    private struct Operation {
        let method: String
        let characteristic: CBCharacteristic?
        let descriptor: CBDescriptor?
        let result: FlutterResult
        let timer: DispatchWorkItem
    }
}

extension SmkBlePackagePlugin: CBCentralManagerDelegate {
    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        channel.invokeMethod("status", arguments: ["status": status(central.state)])
        let authorization = CBCentralManager.authorization
        if authorization != .notDetermined || central.state == .unsupported {
            permissionResult?(authorization == .allowedAlways)
            permissionResult = nil
        }
        switch central.state {
        case .poweredOff, .unauthorized, .unsupported, .resetting:
            stopScan(reason: "adapterUnavailable")
            for link in Array(links.values) { remove(link, reason: "Bluetooth became unavailable") }
        default: break
        }
    }

    public func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        if central.isScanning {
            scanActive = true
            channel.invokeMethod("scanState", arguments: ["isScanning": true, "reason": "restored"])
        }
        let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        for peripheral in peripherals {
            let link = adopt(peripheral)
            switch peripheral.state {
            case .connected: connection(link, "connected")
            case .connecting: connection(link, "connecting")
            case .disconnecting: connection(link, "disconnecting")
            case .disconnected: remove(link)
            @unknown default: remove(link)
            }
        }
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard let link = links[peripheral.identifier], link.peripheral === peripheral,
              link.disconnectTimer == nil else { return }
        connection(link, "connected")
        finish(link, method: "connect")
    }

    public func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard let link = links[peripheral.identifier], link.peripheral === peripheral else { return }
        remove(link, reason: error?.localizedDescription ?? "Connection failed")
    }

    public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard let link = links[peripheral.identifier], link.peripheral === peripheral else { return }
        remove(link, reason: error?.localizedDescription)
    }

    public func centralManager(
        _ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any], rssi RSSI: NSNumber
    ) {
        guard central.isScanning, allowDuplicates || seen.insert(peripheral.identifier).inserted else { return }
        var data: [String: Any] = ["deviceId": peripheral.identifier.uuidString, "rssi": RSSI.intValue]
        data["name"] = advertisementData[CBAdvertisementDataLocalNameKey] ?? peripheral.name
        data["serviceUuids"] = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []).map(uuidString)
        let services = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data] ?? [:]
        data["serviceData"] = services.reduce(into: [String: FlutterStandardTypedData]()) {
            $0[uuidString($1.key)] = FlutterStandardTypedData(bytes: $1.value)
        }
        data["txPower"] = advertisementData[CBAdvertisementDataTxPowerLevelKey]
        data["connectable"] = (advertisementData[CBAdvertisementDataIsConnectable] as? NSNumber)?.boolValue
        if let bytes = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data {
            data["manufacturerData"] = FlutterStandardTypedData(bytes: bytes)
            if bytes.count >= 2 {
                let companyId = Int(bytes[bytes.startIndex]) | (Int(bytes[bytes.startIndex + 1]) << 8)
                data["manufacturerEntries"] = [companyId: FlutterStandardTypedData(bytes: Data(bytes.dropFirst(2)))]
            }
        }
        channel.invokeMethod("advertisement", arguments: data)
    }
}

extension SmkBlePackagePlugin: CBPeripheralDelegate {
    public func peripheral(_ peripheral: CBPeripheral, didOpen channel: CBL2CAPChannel?, error: Error?) {
        l2cap.didOpen(peripheral, native: channel, error: error)
    }

    public func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        guard let link = activeLink(peripheral), !invalidatedServices.isEmpty else { return }
        link.discovered = false
        link.characteristics.removeAll()
        channel.invokeMethod("servicesChanged", arguments: ["deviceId": link.id.uuidString])
        if link.operation != nil, let manager { cancel(link, manager: manager) }
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let link = activeLink(peripheral), link.operation?.method == "discoverServices" else { return }
        let services = (peripheral.services ?? [])
        if error != nil || services.isEmpty {
            link.discovered = error == nil
            finish(link, method: "discoverServices", value: [[String: Any]](), failure: error)
            return
        }
        link.servicesToDiscover = Set(services.map { ObjectIdentifier($0) })
        for service in services { peripheral.discoverCharacteristics(nil, for: service) }
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let link = activeLink(peripheral), link.operation?.method == "discoverServices",
              link.servicesToDiscover.remove(ObjectIdentifier(service)) != nil else { return }
        if error != nil {
            finish(link, method: "discoverServices", failure: error)
            // Other discovery callbacks may still arrive. Retire the link so a retry cannot consume them.
            if let manager { cancel(link, manager: manager) }
            return
        }
        for characteristic in service.characteristics ?? [] {
            link.descriptorsToDiscover.insert(ObjectIdentifier(characteristic))
            peripheral.discoverDescriptors(for: characteristic)
        }
        finishDiscoveryIfReady(link)
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverDescriptorsFor characteristic: CBCharacteristic, error: Error?) {
        guard let link = activeLink(peripheral), link.operation?.method == "discoverServices",
              link.descriptorsToDiscover.remove(ObjectIdentifier(characteristic)) != nil else { return }
        if let error {
            finish(link, method: "discoverServices", failure: error)
            if let manager { cancel(link, manager: manager) }
            return
        }
        finishDiscoveryIfReady(link)
    }

    private func finishDiscoveryIfReady(_ link: Link) {
        guard link.servicesToDiscover.isEmpty, link.descriptorsToDiscover.isEmpty else { return }
        let peripheral = link.peripheral
        let services: [[String: Any]] = (peripheral.services ?? []).map { item in
            let characteristics = (item.characteristics ?? []).map { characteristic in
                let handle = UUID().uuidString
                link.characteristics[handle] = characteristic
                return characteristicData(characteristic, link: link, handle: handle)
            }
            return ["uuid": uuidString(item.uuid), "characteristics": characteristics]
        }
        link.discovered = true
        finish(link, method: "discoverServices", value: services)
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let link = activeLink(peripheral) else { return }
        let value = characteristic.value.map { FlutterStandardTypedData(bytes: $0) }
        if link.operation?.method == "read" && link.operation?.characteristic === characteristic {
            if error == nil && value == nil {
                finish(link, method: "read", characteristic: characteristic, value: FlutterStandardTypedData(bytes: Data()))
            } else {
                finish(link, method: "read", characteristic: characteristic, value: value, failure: error)
            }
        } else if characteristic.isNotifying, error == nil, let value {
            let handle = link.characteristics.first { $0.value === characteristic }?.key
            var event = characteristicData(characteristic, link: link, handle: handle)
            event["value"] = value
            channel.invokeMethod("notification", arguments: event)
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor descriptor: CBDescriptor, error: Error?) {
        guard let link = activeLink(peripheral) else { return }
        let value: Any
        switch descriptor.value {
        case let data as Data: value = FlutterStandardTypedData(bytes: data)
        case let text as String: value = text
        case let number as NSNumber: value = number
        default: value = FlutterStandardTypedData(bytes: Data())
        }
        finish(link, method: "readDescriptor", descriptor: descriptor, value: value, failure: error)
    }

    public func peripheral(_ peripheral: CBPeripheral, didWriteValueFor descriptor: CBDescriptor, error: Error?) {
        guard let link = activeLink(peripheral) else { return }
        finish(link, method: "writeDescriptor", descriptor: descriptor, failure: error)
    }

    public func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let link = activeLink(peripheral) else { return }
        finish(link, method: "write", characteristic: characteristic, failure: error)
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard let link = activeLink(peripheral) else { return }
        finish(link, method: "setNotifications", characteristic: characteristic, failure: error)
    }

    public func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        guard let link = activeLink(peripheral) else { return }
        finish(link, method: "readRssi", value: RSSI.intValue, failure: error)
    }

    public func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        guard let link = activeLink(peripheral), let data = link.queuedWrite,
              let characteristic = link.operation?.characteristic else { return }
        link.queuedWrite = nil
        peripheral.writeValue(data, for: characteristic, type: .withoutResponse)
        finish(link, method: "write", characteristic: characteristic)
    }

    private func activeLink(_ peripheral: CBPeripheral) -> Link? {
        guard let link = links[peripheral.identifier], link.peripheral === peripheral,
              link.disconnectTimer == nil else { return nil }
        return link
    }
}
