import CoreBluetooth
import Foundation
#if os(macOS)
import FlutterMacOS
#else
import Flutter
#endif

final class BleAppleL2cap: NSObject, StreamDelegate {
    private let channel: FlutterMethodChannel
    private var links: [String: Link] = [:]
    private var streamLinks: [ObjectIdentifier: String] = [:]
    private var opening: [UUID: Opening] = [:]
    private var publication: Pending?
    private var publishing = false
    private var unpublication: Pending?
    private var listenerPSM: CBL2CAPPSM?

    init(channel: FlutterMethodChannel) {
        self.channel = channel
    }

    func handleListener(_ method: String, manager: CBPeripheralManager, args: [String: Any], result: @escaping FlutterResult) {
        if method == "listenL2cap" {
            guard manager.state == .poweredOn else {
                return result(failure("bluetooth_unavailable", "Peripheral Bluetooth is not powered on"))
            }
            guard listenerPSM == nil, !publishing, unpublication == nil else {
                return result(failure("busy", "An L2CAP listener is active or changing"))
            }
            publishing = true
            let timer = deadline { [weak self] in
                guard let self, let pending = self.publication else { return }
                self.publication = nil
                pending.result(self.failure("timeout", "L2CAP listener publication timed out"))
            }
            publication = Pending(result: result, timer: timer)
            manager.publishL2CAPChannel(withEncryption: args["encrypted"] as? Bool ?? true)
        } else if let psm = listenerPSM {
            guard unpublication == nil else { return result(failure("busy", "The L2CAP listener is stopping")) }
            let timer = deadline { [weak self] in
                guard let self, let pending = self.unpublication else { return }
                pending.result(self.failure("timeout", "L2CAP listener removal timed out"))
                // Keep a fence in place until the OS replies or Bluetooth resets.
                self.unpublication = Pending(result: { _ in }, timer: pending.timer)
            }
            unpublication = Pending(result: result, timer: timer)
            manager.unpublishL2CAPChannel(psm)
        } else {
            publication?.timer.cancel()
            publication?.result(failure("cancelled", "L2CAP publication cancelled"))
            publication = nil
            result(nil)
        }
    }

    func didPublish(_ psm: CBL2CAPPSM, manager: CBPeripheralManager, error: Error?) {
        publishing = false
        guard let pending = publication else {
            if error == nil, psm > 0 { manager.unpublishL2CAPChannel(psm) }
            return
        }
        publication = nil
        pending.timer.cancel()
        if let error { pending.result(failure("l2cap_listen_failed", error.localizedDescription)) }
        else if psm == 0 { pending.result(failure("l2cap_listen_failed", "Core Bluetooth returned an invalid PSM")) }
        else {
            listenerPSM = psm
            pending.result(Int(psm))
            peripheralEvent("l2capListening", ["psm": Int(psm)])
        }
    }

    func didUnpublish(_ psm: CBL2CAPPSM, error: Error?) {
        guard listenerPSM == psm, let pending = unpublication else { return }
        unpublication = nil
        pending.timer.cancel()
        if let error { pending.result(failure("l2cap_listen_failed", error.localizedDescription)) }
        else {
            listenerPSM = nil
            pending.result(nil)
            peripheralEvent("l2capListenerStopped", ["reason": "stopped"])
        }
    }

    func resetListener(manager: CBPeripheralManager?, reason: String) {
        publication?.timer.cancel()
        publication?.result(failure("cancelled", reason))
        publication = nil
        publishing = false
        unpublication?.timer.cancel()
        unpublication?.result(failure("cancelled", reason))
        unpublication = nil
        if let psm = listenerPSM {
            listenerPSM = nil
            if manager?.state == .poweredOn { manager?.unpublishL2CAPChannel(psm) }
            peripheralEvent("l2capListenerStopped", ["reason": reason])
        }
    }

    func accept(_ native: CBL2CAPChannel?, error: Error?) {
        guard let native else { return }
        guard error == nil, listenerPSM == native.psm, unpublication == nil, links.count < 8 else {
            native.inputStream.close()
            native.outputStream.close()
            return
        }
        _ = attach(native)
    }

    func open(_ peripheral: CBPeripheral, args: [String: Any], result: @escaping FlutterResult) {
        guard peripheral.state == .connected else {
            return result(failure("disconnected", "Connect the peripheral before opening L2CAP"))
        }
        guard let psm = args["psm"] as? Int, (1...255).contains(psm) else {
            return result(failure("invalid_argument", "Invalid L2CAP PSM"))
        }
        // The listener sets the Apple-side encryption requirement.
        guard args["encrypted"] as? Bool != false else {
            return result(failure("unsupported", "Core Bluetooth does not expose an outgoing encryption override"))
        }
        let id = peripheral.identifier
        guard links.count + opening.count < 8, opening[id] == nil else {
            return result(failure("busy", "Too many channels or an L2CAP open is already pending for this peer"))
        }
        let timer = deadline(seconds: 20) { [weak self] in
            guard let self, let item = self.opening[id] else { return }
            item.pending.result(self.failure("timeout", "L2CAP open timed out; disconnect before retrying"))
            // The late callback still belongs to this request.
            self.opening[id]?.pending = Pending(result: { _ in }, timer: item.pending.timer)
            self.opening[id]?.expired = true
        }
        opening[id] = Opening(peripheral: peripheral, pending: Pending(result: result, timer: timer))
        peripheral.openL2CAPChannel(CBL2CAPPSM(psm))
    }

    func didOpen(_ peripheral: CBPeripheral, native: CBL2CAPChannel?, error: Error?) {
        guard let item = opening[peripheral.identifier], item.peripheral === peripheral else {
            native?.inputStream.close()
            native?.outputStream.close()
            return
        }
        opening.removeValue(forKey: peripheral.identifier)
        item.pending.timer.cancel()
        if let native, error == nil, !item.expired, links.count < 8 {
            item.pending.result(attach(native))
        } else {
            native?.inputStream.close()
            native?.outputStream.close()
            item.pending.result(failure("l2cap_open_failed", error?.localizedDescription ?? "Channel could not be opened"))
        }
    }

    func centralDisconnected(_ peripheral: CBPeripheral) {
        if let item = opening.removeValue(forKey: peripheral.identifier) {
            item.pending.timer.cancel()
            item.pending.result(failure("disconnected", "Peer disconnected during L2CAP open"))
        }
        for link in Array(links.values) where link.channel.peer === peripheral {
            close(link, reason: "peerDisconnected")
        }
    }

    func closeChannels(reason: String) {
        for item in opening.values {
            item.pending.timer.cancel()
            item.pending.result(failure("cancelled", reason))
        }
        opening.removeAll()
        for link in Array(links.values) { close(link, reason: reason) }
    }

    func handleChannel(_ method: String, args: [String: Any], result: @escaping FlutterResult) {
        guard let id = args["channelId"] as? String else {
            return result(failure("invalid_argument", "A channel ID is required"))
        }
        guard let link = links[id] else {
            return result(method == "closeL2cap" ? nil : failure("channel_closed", "L2CAP channel is closed"))
        }
        if method == "closeL2cap" {
            close(link, reason: "closed")
            result(nil)
            return
        }
        guard link.write == nil else { return result(failure("busy", "One L2CAP write is already pending")) }
        guard let data = args["data"] as? FlutterStandardTypedData, (1...65536).contains(data.data.count) else {
            return result(failure("invalid_argument", "Send between 1 and 65536 bytes"))
        }
        let timer = deadline { [weak self, weak link] in
            if let self, let link { self.close(link, reason: "writeTimeout") }
        }
        link.write = Write(data: data.data, pending: Pending(result: result, timer: timer))
        flush(link)
    }

    func stream(_ stream: Stream, handle eventCode: Stream.Event) {
        guard let id = streamLinks[ObjectIdentifier(stream)], let link = links[id] else { return }
        if eventCode.contains(.hasBytesAvailable) { read(link) }
        if eventCode.contains(.hasSpaceAvailable) { flush(link) }
        if eventCode.contains(.errorOccurred) { close(link, reason: stream.streamError?.localizedDescription ?? "streamError") }
        else if eventCode.contains(.endEncountered) { close(link, reason: "peerClosed") }
    }

    private func attach(_ native: CBL2CAPChannel) -> String {
        let link = Link(channel: native)
        links[link.id] = link
        for stream in [native.inputStream as Stream, native.outputStream as Stream] {
            streamLinks[ObjectIdentifier(stream)] = link.id
            stream.delegate = self
            stream.schedule(in: .main, forMode: .common)
            stream.open()
        }
        event(link, "opened")
        return link.id
    }

    private func read(_ link: Link) {
        guard links[link.id] === link else { return }
        let input = link.channel.inputStream!
        var buffer = [UInt8](repeating: 0, count: 4096)
        for _ in 0..<16 {
            guard input.hasBytesAvailable else { return }
            let count = input.read(&buffer, maxLength: buffer.count)
            if count < 0 {
                close(link, reason: input.streamError?.localizedDescription ?? "readFailed")
                return
            }
            if count == 0 { return }
            event(link, "data", ["data": FlutterStandardTypedData(bytes: Data(buffer.prefix(count)))])
        }
        if input.hasBytesAvailable {
            DispatchQueue.main.async { [weak self, weak link] in
                if let self, let link { self.read(link) }
            }
        }
    }

    private func flush(_ link: Link) {
        guard links[link.id] === link, let write = link.write else { return }
        let output = link.channel.outputStream!
        while output.hasSpaceAvailable && write.offset < write.data.count {
            let count = write.data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                let bytes = raw.bindMemory(to: UInt8.self)
                return output.write(bytes.baseAddress!.advanced(by: write.offset),
                                    maxLength: min(4096, write.data.count - write.offset))
            }
            if count < 0 {
                close(link, reason: output.streamError?.localizedDescription ?? "writeFailed")
                return
            }
            if count == 0 { return }
            write.offset += count
        }
        if write.offset == write.data.count {
            link.write = nil
            write.pending.timer.cancel()
            write.pending.result(nil)
        }
    }

    private func close(_ link: Link, reason: String) {
        guard links.removeValue(forKey: link.id) != nil else { return }
        for stream in [link.channel.inputStream as Stream, link.channel.outputStream as Stream] {
            streamLinks.removeValue(forKey: ObjectIdentifier(stream))
            stream.delegate = nil
            stream.remove(from: .main, forMode: .common)
            stream.close()
        }
        link.write?.pending.timer.cancel()
        link.write?.pending.result(failure("channel_closed", reason))
        link.write = nil
        event(link, "closed", ["reason": reason])
    }

    private func event(_ link: Link, _ type: String, _ details: [String: Any] = [:]) {
        var data = details
        data["type"] = type
        data["channelId"] = link.id
        data["peerId"] = link.channel.peer.identifier.uuidString
        data["psm"] = Int(link.channel.psm)
        channel.invokeMethod("l2capEvent", arguments: data)
    }

    private func peripheralEvent(_ type: String, _ details: [String: Any]) {
        var data = details
        data["type"] = type
        channel.invokeMethod("peripheralEvent", arguments: data)
    }

    private func deadline(seconds: Int = 15, _ work: @escaping () -> Void) -> DispatchWorkItem {
        let timer = DispatchWorkItem(block: work)
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(seconds), execute: timer)
        return timer
    }

    private func failure(_ code: String, _ message: String) -> FlutterError {
        FlutterError(code: code, message: message, details: nil)
    }

    private final class Link {
        let id = UUID().uuidString
        let channel: CBL2CAPChannel
        var write: Write?
        init(channel: CBL2CAPChannel) { self.channel = channel }
    }

    private final class Write {
        let data: Data
        let pending: Pending
        var offset = 0
        init(data: Data, pending: Pending) { self.data = data; self.pending = pending }
    }

    private struct Opening {
        let peripheral: CBPeripheral
        var pending: Pending
        var expired = false
    }

    private struct Pending {
        let result: FlutterResult
        let timer: DispatchWorkItem
    }
}
