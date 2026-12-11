import CoreBluetooth
import Foundation
#if os(macOS)
import FlutterMacOS
#else
import Flutter
#endif

final class BlePeripheralHost: NSObject, CBPeripheralManagerDelegate {
    private let channel: FlutterMethodChannel
    private var manager: CBPeripheralManager?
    private var permissionResult: FlutterResult?
    private var advertiseResult: FlutterResult?
    private var advertiseTimer: DispatchWorkItem?
    private var advertising = false
    private var advertisingStarting = false
    private var services: [CBMutableService] = []
    private var registrationIndex = 0
    private var registering: CBMutableService?
    private var serverResult: FlutterResult?
    private var serverTimer: DispatchWorkItem?
    private var attributes: [AttributeID: Attribute] = [:]
    private let l2cap: BleAppleL2cap

    init(channel: FlutterMethodChannel, l2cap: BleAppleL2cap) {
        self.channel = channel
        self.l2cap = l2cap
    }

    func handle(_ method: String, args: [String: Any], result: @escaping FlutterResult) {
        let manager = peripheralManager()
        switch method {
        case "requestPeripheralPermissions":
            if manager.state == .unknown || manager.state == .resetting ||
                (CBManager.authorization == .notDetermined && manager.state != .unsupported) {
                guard permissionResult == nil else { return result(failure("busy", "Permission request in progress")) }
                permissionResult = result
            } else {
                result(CBManager.authorization == .allowedAlways && manager.state != .unsupported)
            }
        case "startAdvertising":
            startAdvertising(args, manager, result)
        case "stopAdvertising":
            stopAdvertising("stopped")
            result(nil)
        case "startGattServer":
            startServer(args, manager, result)
        case "stopGattServer":
            stopServer("stopped")
            result(nil)
        case "listenL2cap", "stopL2capListener":
            l2cap.handleListener(method, manager: manager, args: args, result: result)
        case "setServerValue", "notifyServerValue":
            guard serverResult == nil, let item = attribute(args) else {
                return result(failure("characteristic_unavailable", "Start the GATT server and select a characteristic"))
            }
            if method == "setServerValue" {
                guard let bytes = args["value"] as? FlutterStandardTypedData, bytes.data.count <= 512 else {
                    return result(failure("value_too_long", "A GATT attribute must contain at most 512 bytes"))
                }
                item.value = bytes.data
                result(nil)
            } else {
                let requested = (args["peerId"] as? String).flatMap { UUID(uuidString: $0) }
                if args["peerId"] is String && requested == nil {
                    return result(failure("invalid_argument", "Expected a central UUID"))
                }
                let targets = item.subscribers.values.filter { requested == nil || $0.identifier == requested }
                guard !targets.isEmpty else { return result(0) }
                guard targets.allSatisfy({ item.value.count <= $0.maximumUpdateValueLength }) else {
                    return result(failure("value_too_long", "Value exceeds the notification size for at least one peer"))
                }
                guard manager.updateValue(item.value, for: item.characteristic, onSubscribedCentrals: targets) else {
                    return result(failure("busy", "Core Bluetooth's update queue is full; retry when ready"))
                }
                result(targets.count)
            }
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    func dispose() {
        reset("detached")
        permissionResult?(failure("detached", "Flutter engine detached"))
        permissionResult = nil
        manager?.delegate = nil
        manager = nil
    }

    private func peripheralManager() -> CBPeripheralManager {
        if let manager { return manager }
        let instance = CBPeripheralManager(delegate: self, queue: nil)
        manager = instance
        return instance
    }

    private func reset(_ reason: String) {
        stopAdvertising(reason)
        stopServer(reason)
        l2cap.resetListener(manager: manager, reason: reason)
        advertisingStarting = false
    }

    private func startAdvertising(
        _ args: [String: Any], _ manager: CBPeripheralManager, _ result: @escaping FlutterResult
    ) {
        guard manager.state == .poweredOn else {
            return result(failure("bluetooth_unavailable", "Peripheral Bluetooth is not powered on"))
        }
        guard !advertising, !advertisingStarting else {
            return result(failure("busy", "Advertising is already active"))
        }
        let manufacturer = args["manufacturerData"] as? [AnyHashable: Any] ?? [:]
        if !manufacturer.isEmpty || args["includeDeviceName"] as? Bool == true || args["connectable"] as? Bool == false {
            return result(failure("unsupported", "Core Bluetooth accepts a local name and service UUIDs"))
        }
        guard let uuids = (args["serviceUuids"] as? [String] ?? []).mapUuids() else {
            return result(failure("invalid_argument", "Invalid advertising service UUID"))
        }
        var advertisement: [String: Any] = [:]
        if !uuids.isEmpty { advertisement[CBAdvertisementDataServiceUUIDsKey] = uuids }
        if let name = args["localName"] as? String { advertisement[CBAdvertisementDataLocalNameKey] = name }
        advertiseResult = result
        advertisingStarting = true
        let timer = DispatchWorkItem { [weak self] in
            guard let self, let pending = self.advertiseResult else { return }
            self.advertiseResult = nil
            pending(self.failure("timeout", "Advertising did not start"))
            self.manager?.stopAdvertising()
            self.event("advertisingStopped", ["reason": "timeout"])
        }
        advertiseTimer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(10), execute: timer)
        manager.startAdvertising(advertisement)
    }

    private func stopAdvertising(_ reason: String) {
        guard advertising || advertiseResult != nil else { return }
        manager?.stopAdvertising()
        advertising = false
        advertiseTimer?.cancel()
        advertiseTimer = nil
        advertiseResult?(failure("cancelled", "Advertising stopped before it started"))
        advertiseResult = nil
        event("advertisingStopped", ["reason": reason])
    }

    private func startServer(
        _ args: [String: Any], _ manager: CBPeripheralManager, _ result: @escaping FlutterResult
    ) {
        guard manager.state == .poweredOn else {
            return result(failure("bluetooth_unavailable", "Peripheral Bluetooth is not powered on"))
        }
        guard services.isEmpty, serverResult == nil else {
            return result(failure("busy", "A GATT server is already running"))
        }
        guard let definitions = args["services"] as? [[String: Any]], !definitions.isEmpty else {
            return result(failure("invalid_argument", "Provide at least one GATT service"))
        }
        var newServices: [CBMutableService] = []
        var newAttributes: [AttributeID: Attribute] = [:]
        var serviceIDs: Set<String> = []
        for definition in definitions {
            guard let uuid = (definition["uuid"] as? String).flatMap(bleUuid),
                  serviceIDs.insert(bleUuidString(uuid)).inserted,
                  let definitions = definition["characteristics"] as? [[String: Any]], !definitions.isEmpty else {
                return result(failure("invalid_argument", "Services need unique UUIDs and characteristics"))
            }
            let service = CBMutableService(type: uuid, primary: true)
            var characteristics: [CBMutableCharacteristic] = []
            for definition in definitions {
                guard let characteristicUuid = (definition["uuid"] as? String).flatMap(bleUuid),
                      let names = definition["properties"] as? [String], !names.isEmpty else {
                    return result(failure("invalid_argument", "Invalid characteristic definition"))
                }
                let id = AttributeID(service: bleUuidString(uuid), characteristic: bleUuidString(characteristicUuid))
                guard newAttributes[id] == nil else {
                    return result(failure("invalid_argument", "Duplicate server characteristic UUID"))
                }
                var properties: CBCharacteristicProperties = []
                for name in names {
                    switch name {
                    case "read": properties.insert(.read)
                    case "write": properties.insert(.write)
                    case "writeWithoutResponse": properties.insert(.writeWithoutResponse)
                    case "notify": properties.insert(.notify)
                    case "indicate": properties.insert(.indicate)
                    default: return result(failure("invalid_argument", "Unknown characteristic property"))
                    }
                }
                let value = (definition["value"] as? FlutterStandardTypedData)?.data ?? Data()
                guard value.count <= 512 else { return result(failure("value_too_long", "A GATT attribute is limited to 512 bytes")) }
                var permissions: CBAttributePermissions = []
                if properties.contains(.read) { permissions.insert(.readable) }
                if !properties.intersection([.write, .writeWithoutResponse]).isEmpty { permissions.insert(.writeable) }
                let item = CBMutableCharacteristic(type: characteristicUuid, properties: properties, value: nil, permissions: permissions)
                characteristics.append(item)
                newAttributes[id] = Attribute(characteristic: item, value: value)
            }
            service.characteristics = characteristics
            newServices.append(service)
        }
        services = newServices
        attributes = newAttributes
        serverResult = result
        registrationIndex = 0
        let timer = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.serverResult?(self.failure("timeout", "GATT services were not registered in time"))
            self.serverResult = nil
            self.stopServer("timeout")
        }
        serverTimer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(15), execute: timer)
        registerNextService(manager)
    }

    private func registerNextService(_ manager: CBPeripheralManager) {
        if registrationIndex == services.count {
            registering = nil
            serverTimer?.cancel()
            serverTimer = nil
            serverResult?(nil)
            serverResult = nil
            event("serverStarted")
            return
        }
        let service = services[registrationIndex]
        registrationIndex += 1
        registering = service
        manager.add(service)
    }

    private func stopServer(_ reason: String) {
        guard !services.isEmpty else { return }
        manager?.removeAllServices()
        services.removeAll()
        registering = nil
        attributes.removeAll()
        serverTimer?.cancel()
        serverTimer = nil
        serverResult?(failure("cancelled", "GATT server stopped during registration"))
        serverResult = nil
        event("serverStopped", ["reason": reason])
    }

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        if peripheral.state != .unknown && peripheral.state != .resetting &&
            (CBManager.authorization != .notDetermined || peripheral.state == .unsupported) {
            permissionResult?(CBManager.authorization == .allowedAlways && peripheral.state != .unsupported)
            permissionResult = nil
        }
        switch peripheral.state {
        case .poweredOff, .unauthorized, .unsupported, .resetting:
            reset("adapterUnavailable")
            l2cap.closeChannels(reason: "adapterUnavailable")
        default:
            break
        }
    }

    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        advertisingStarting = false
        guard let result = advertiseResult else {
            if error == nil { peripheral.stopAdvertising() }
            return
        }
        advertiseResult = nil
        advertiseTimer?.cancel()
        advertiseTimer = nil
        if let error { result(failure("advertising_failed", error.localizedDescription)) }
        else {
            advertising = true
            result(nil)
            event("advertisingStarted")
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        guard registering === service else { return }
        if let error {
            serverResult?(failure("server_failed", error.localizedDescription))
            serverResult = nil
            stopServer("registrationFailed")
        } else {
            registerNextService(peripheral)
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        guard let id = id(request.characteristic), let attribute = attributes[id],
              attribute.characteristic === request.characteristic,
              attribute.characteristic.properties.contains(.read) else {
            return peripheral.respond(to: request, withResult: .readNotPermitted)
        }
        guard request.offset <= attribute.value.count else {
            return peripheral.respond(to: request, withResult: .invalidOffset)
        }
        let data = Data(attribute.value.dropFirst(request.offset))
        request.value = data
        peripheral.respond(to: request, withResult: .success)
        attributeEvent("read", id: id, central: request.central, value: data)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        guard let first = requests.first else { return }
        var staged: [AttributeID: Data] = [:]
        for request in requests {
            guard let id = id(request.characteristic), let attribute = attributes[id],
                  attribute.characteristic === request.characteristic,
                  !attribute.characteristic.properties.intersection([.write, .writeWithoutResponse]).isEmpty else {
                return peripheral.respond(to: first, withResult: .writeNotPermitted)
            }
            guard let value = request.value else {
                return peripheral.respond(to: first, withResult: .invalidAttributeValueLength)
            }
            var updated = staged[id] ?? Data()
            guard request.offset == 0 || request.offset == updated.count else {
                return peripheral.respond(to: first, withResult: .invalidOffset)
            }
            if request.offset == 0 { updated = value }
            else { updated.append(value) }
            guard updated.count <= 512 else {
                return peripheral.respond(to: first, withResult: .invalidAttributeValueLength)
            }
            staged[id] = updated
        }
        for (id, value) in staged {
            attributes[id]?.value = value
            attributeEvent("write", id: id, central: first.central, value: value)
        }
        peripheral.respond(to: first, withResult: .success)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didSubscribeTo characteristic: CBCharacteristic) {
        guard let id = id(characteristic), let item = attributes[id], item.characteristic === characteristic else { return }
        item.subscribers[central.identifier] = central
        attributeEvent("subscribed", id: id, central: central)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom characteristic: CBCharacteristic) {
        guard let id = id(characteristic), let item = attributes[id], item.characteristic === characteristic else { return }
        item.subscribers.removeValue(forKey: central.identifier)
        attributeEvent("unsubscribed", id: id, central: central)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didPublishL2CAPChannel PSM: CBL2CAPPSM, error: Error?) {
        l2cap.didPublish(PSM, manager: peripheral, error: error)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didUnpublishL2CAPChannel PSM: CBL2CAPPSM, error: Error?) {
        l2cap.didUnpublish(PSM, error: error)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didOpen channel: CBL2CAPChannel?, error: Error?) {
        l2cap.accept(channel, error: error)
    }

    private func attribute(_ args: [String: Any]) -> Attribute? {
        guard let service = (args["serviceUuid"] as? String).flatMap(bleUuid),
              let item = (args["characteristicUuid"] as? String).flatMap(bleUuid) else { return nil }
        return attributes[AttributeID(service: bleUuidString(service), characteristic: bleUuidString(item))]
    }

    private func id(_ characteristic: CBCharacteristic) -> AttributeID? {
        guard let service = characteristic.service else { return nil }
        return AttributeID(service: bleUuidString(service.uuid), characteristic: bleUuidString(characteristic.uuid))
    }

    private func attributeEvent(_ type: String, id: AttributeID, central: CBCentral, value: Data? = nil) {
        var data: [String: Any] = [
            "peerId": central.identifier.uuidString, "serviceUuid": id.service, "characteristicUuid": id.characteristic
        ]
        data["value"] = value.map { FlutterStandardTypedData(bytes: $0) }
        event(type, data)
    }

    private func event(_ type: String, _ details: [String: Any] = [:]) {
        var data = details
        data["type"] = type
        channel.invokeMethod("peripheralEvent", arguments: data)
    }

    private func failure(_ code: String, _ message: String) -> FlutterError {
        FlutterError(code: code, message: message, details: nil)
    }

    private struct AttributeID: Hashable {
        let service: String
        let characteristic: String
    }

    private final class Attribute {
        let characteristic: CBMutableCharacteristic
        var value: Data
        var subscribers: [UUID: CBCentral] = [:]

        init(characteristic: CBMutableCharacteristic, value: Data) {
            self.characteristic = characteristic
            self.value = value
        }
    }
}

func bleUuid(_ value: String) -> CBUUID? {
    let hex = CharacterSet(charactersIn: "0123456789abcdefABCDEF")
    if (value.count == 4 || value.count == 8) && value.unicodeScalars.allSatisfy({ hex.contains($0) }) {
        return CBUUID(string: value)
    }
    return UUID(uuidString: value).map { _ in CBUUID(string: value) }
}

func bleUuidString(_ uuid: CBUUID) -> String {
    let value = uuid.uuidString.lowercased()
    if value.count == 4 { return "0000\(value)-0000-1000-8000-00805f9b34fb" }
    if value.count == 8 { return "\(value)-0000-1000-8000-00805f9b34fb" }
    return value
}

private extension Array where Element == String {
    func mapUuids() -> [CBUUID]? {
        let mapped = compactMap(bleUuid)
        return mapped.count == count ? mapped : nil
    }
}
