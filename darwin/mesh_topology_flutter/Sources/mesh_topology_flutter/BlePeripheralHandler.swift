import CoreBluetooth
import Flutter
import Foundation

/// BLE peripheral (CoreBluetooth): advertises this node and runs the GATT
/// service that peers write mesh frames to. Every chunk written to the TX
/// characteristic goes to Dart as raw bytes (`onBleData`); framing,
/// decryption and validation happen there, in one tested place.
///
/// iOS cannot put service data in an advertisement, so the node token rides
/// in the local name. While the app is in the background iOS drops the
/// local name and moves the service UUID into an "overflow" area that only
/// other iOS devices can see: a backgrounded iOS node is invisible to
/// Android peers. All state is touched on the main queue.
final class BlePeripheralHandler: NSObject {

    // Keep the wrapper alive for native-to-Dart events after registration.
    private var channel: FlutterMethodChannel?
    private var manager: CBPeripheralManager?
    private var service: CBMutableService?
    private var characteristic: CBMutableCharacteristic?
    private var subscribers: [UUID: CBCentral] = [:]
    private var outgoing: OutgoingFrame?
    private var sendTimeout: DispatchWorkItem?

    private final class OutgoingFrame {
        let recipient: CBCentral
        let data: Data
        let completion: FlutterResult
        var offset = 0

        init(recipient: CBCentral, data: Data, completion: @escaping FlutterResult) {
            self.recipient = recipient
            self.data = data
            self.completion = completion
        }
    }
    private var localName = ""
    private var advertising = false
    private var serving = false
    private var logging = false

    func setMethodChannel(_ channel: FlutterMethodChannel) {
        self.channel = channel
    }

    /// Returns `false` only when the arguments are unusable; whether the
    /// peripheral actually came up arrives through `onPeripheralState`.
    func start(arguments: [String: Any]) -> Bool {
        stop()
        guard let serviceId = arguments["serviceUuid"] as? String,
              let txId = arguments["txUuid"] as? String,
              let name = arguments["localName"] as? String,
              Self.isUuid(serviceId), Self.isUuid(txId) else { return false }
        logging = arguments["logging"] as? Bool ?? false
        localName = name
        let tx = CBMutableCharacteristic(
            type: CBUUID(string: txId),
            // Notify for speed (no acknowledgement per chunk); indicate
            // stays for centrals from 1.0.0, which subscribe to that.
            properties: [.write, .writeWithoutResponse, .notify, .indicate],
            value: nil,
            permissions: [.writeable]
        )
        let svc = CBMutableService(type: CBUUID(string: serviceId), primary: true)
        svc.characteristics = [tx]
        service = svc
        characteristic = tx
        manager = CBPeripheralManager(
            delegate: self,
            queue: nil,
            options: [CBPeripheralManagerOptionShowPowerAlertKey: false]
        )
        return true
    }

    func stop() {
        if let manager = manager {
            manager.delegate = nil
            if manager.isAdvertising { manager.stopAdvertising() }
            manager.removeAllServices()
        }
        manager = nil
        service = nil
        characteristic = nil
        subscribers.removeAll()
        completeSend(false)
        advertising = false
        serving = false
        report()
    }

    /// Sends a frame back over an existing central connection. CoreBluetooth
    /// resumes the same frame when its update queue has room again.
    func send(arguments: [String: Any], result: @escaping FlutterResult) {
        guard outgoing == nil, manager?.state == .poweredOn,
              let address = arguments["deviceId"] as? String,
              let id = UUID(uuidString: address), let central = subscribers[id],
              let data = (arguments["data"] as? FlutterStandardTypedData)?.data,
              !data.isEmpty, data.count <= 65_542 else {
            result(false)
            return
        }
        outgoing = OutgoingFrame(recipient: central, data: data, completion: result)
        let deadline = DispatchWorkItem { [weak self] in self?.completeSend(false) }
        sendTimeout = deadline
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: deadline)
        drainSend()
    }

    private func drainSend() {
        guard let manager, let characteristic, let frame = outgoing else { return }
        while frame.offset < frame.data.count {
            let limit = max(1, frame.recipient.maximumUpdateValueLength)
            let end = min(frame.offset + limit, frame.data.count)
            let chunk = frame.data.subdata(in: frame.offset..<end)
            guard manager.updateValue(chunk, for: characteristic, onSubscribedCentrals: [frame.recipient])
            else { return }
            frame.offset = end
        }
        completeSend(true)
    }

    private func completeSend(_ sent: Bool) {
        sendTimeout?.cancel()
        sendTimeout = nil
        let frame = outgoing
        outgoing = nil
        frame?.completion(sent)
    }

    // MARK: - Helpers

    /// Adds the service once the radio is on, then advertises once the
    /// service is in place (each step continues from its delegate callback).
    private func bringUp() {
        guard let manager = manager, manager.state == .poweredOn, let service = service else { return }
        if !serving {
            manager.add(service)
        } else if !advertising, !manager.isAdvertising {
            manager.startAdvertising([
                CBAdvertisementDataLocalNameKey: localName,
                CBAdvertisementDataServiceUUIDsKey: [service.uuid],
            ])
        }
    }

    private func report() {
        channel?.invokeMethod(
            "onPeripheralState",
            arguments: ["advertising": advertising, "serving": serving]
        )
    }

    /// Reported to Dart for the app's log screen.
    private func fail(_ message: String) {
        log(message)
        channel?.invokeMethod("onLog", arguments: ["message": message])
    }

    private func log(_ message: String) {
        if logging { NSLog("[MeshBle] %@", message) }
    }

    /// CBUUID(string:) raises an Objective-C exception on malformed input,
    /// which would take the app down; check first.
    private static func isUuid(_ s: String) -> Bool {
        let hex = s.replacingOccurrences(of: "-", with: "")
        return [4, 8, 32].contains(hex.count) && hex.allSatisfy { $0.isHexDigit }
    }
}

// MARK: - CBPeripheralManagerDelegate

extension BlePeripheralHandler: CBPeripheralManagerDelegate {

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        guard peripheral === manager else { return }
        if peripheral.state == .poweredOn {
            log("Powered on")
            bringUp()
        } else {
            log("Radio unavailable (state \(peripheral.state.rawValue))")
            // Services and advertising die with the radio; bringUp() restores
            // them when it comes back.
            serving = false
            advertising = false
            subscribers.removeAll()
            completeSend(false)
            report()
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        guard peripheral === manager else { return }
        if let error = error {
            fail("Bluetooth service failed: \(error.localizedDescription)")
            serving = false
            report()
            return
        }
        serving = true
        bringUp()
    }

    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        guard peripheral === manager else { return }
        advertising = error == nil
        if let error = error {
            fail("Could not become visible over Bluetooth: \(error.localizedDescription)")
        } else {
            log("Advertising")
        }
        report()
    }

    func peripheralManager(
        _ peripheral: CBPeripheralManager,
        central: CBCentral,
        didSubscribeTo characteristic: CBCharacteristic
    ) {
        guard peripheral === manager, characteristic.uuid == self.characteristic?.uuid,
              subscribers.count < 64 else { return }
        subscribers[central.identifier] = central
        channel?.invokeMethod("onBleSubscriber", arguments: ["deviceId": central.identifier.uuidString])
    }

    func peripheralManager(
        _ peripheral: CBPeripheralManager,
        central: CBCentral,
        didUnsubscribeFrom characteristic: CBCharacteristic
    ) {
        guard peripheral === manager, characteristic.uuid == self.characteristic?.uuid else { return }
        subscribers.removeValue(forKey: central.identifier)
        if outgoing?.recipient.identifier == central.identifier { completeSend(false) }
        channel?.invokeMethod("onBleDisconnected", arguments: ["deviceId": central.identifier.uuidString])
    }

    func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        if peripheral === manager { drainSend() }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        guard peripheral === manager, let first = requests.first else { return }
        // A long (prepared) write arrives as several requests with offsets,
        // in order; a normal write as one. Either way exactly one response
        // goes out, to the first request.
        let valid = requests.allSatisfy { $0.characteristic.uuid == characteristic?.uuid && $0.value != nil }
        guard valid else {
            peripheral.respond(to: first, withResult: .requestNotSupported)
            return
        }
        for request in requests {
            guard let value = request.value, !value.isEmpty else { continue }
            channel?.invokeMethod("onBleData", arguments: [
                "deviceId": request.central.identifier.uuidString,
                "data": FlutterStandardTypedData(bytes: value),
            ])
        }
        peripheral.respond(to: first, withResult: .success)
    }
}
