import Flutter
import Foundation
import NetworkExtension

/// Joins a nearby phone's hotspot after one system prompt. iOS lets no app
/// open one.
///
/// Needs the `com.apple.developer.networking.HotspotConfiguration`
/// entitlement; without it `join` answers `unsupported` and the user joins
/// with the QR code or in Settings.
final class HotspotHandler {

    private var joinedSsid: String?

    func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let args = call.arguments as? [String: Any] ?? [:]
        switch call.method {
        case "support":
            result(["canHost": false, "canJoin": true])
        case "followWifi", "stopHosting":
            result(nil)
        case "join":
            join(
                ssid: args["ssid"] as? String ?? "",
                password: args["password"] as? String ?? "",
                result: result
            )
        case "leave":
            leave()
            result(nil)
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    private func join(ssid: String, password: String, result: @escaping FlutterResult) {
        guard !ssid.isEmpty, (8...63).contains(password.count) else {
            return result(FlutterError(code: "failed", message: nil, details: nil))
        }
        leave()
        let configuration = NEHotspotConfiguration(ssid: ssid, passphrase: password, isWEP: false)
        // `true` would drop the link shortly after the app leaves the screen.
        configuration.joinOnce = false
        NEHotspotConfigurationManager.shared.apply(configuration) { [weak self] error in
            DispatchQueue.main.async {
                let code = (error as NSError?).map(Self.code(for:)) ?? nil
                if let code {
                    result(FlutterError(code: code, message: nil, details: nil))
                } else {
                    self?.joinedSsid = ssid
                    result(nil)
                }
            }
        }
    }

    /// `nil` when the device is on that network already.
    private static func code(for error: NSError) -> String? {
        guard error.domain == NEHotspotConfigurationErrorDomain else { return "failed" }
        switch NEHotspotConfigurationError(rawValue: error.code) {
        case .alreadyAssociated: return nil
        case .userDenied: return "declined"
        case .internal: return "unsupported" // missing entitlement
        default: return "failed"
        }
    }

    func leave() {
        guard let ssid = joinedSsid else { return }
        joinedSsid = nil
        NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: ssid)
    }
}
