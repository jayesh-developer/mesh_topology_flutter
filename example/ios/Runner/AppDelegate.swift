import Flutter
import Security
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var identityChannel: FlutterMethodChannel?

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let channel = FlutterMethodChannel(
      name: "mesh_chat/identity",
      binaryMessenger: engineBridge.applicationRegistrar.messenger()
    )
    channel.setMethodCallHandler { call, result in
      guard call.method == "resolve" else {
        return result(FlutterMethodNotImplemented)
      }
      guard let candidate = call.arguments as? String, !candidate.isEmpty,
            let group = Bundle.main.object(forInfoDictionaryKey: "MeshKeychainAccessGroup") as? String
      else {
        return result(FlutterError(code: "identity_configuration", message: nil, details: nil))
      }
      result(Self.resolveIdentity(candidate: candidate, group: group))
    }
    identityChannel = channel
  }

  private static func resolveIdentity(candidate: String, group: String) -> Any {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: "mesh-chat",
      kSecAttrAccount as String: "peer-id",
      kSecAttrAccessGroup as String: group,
    ]
    let lookup = query.merging([kSecReturnData as String: true]) { _, new in new }
    var existing: CFTypeRef?
    let status = SecItemCopyMatching(lookup as CFDictionary, &existing)
    if status == errSecSuccess,
       let data = existing as? Data,
       let identity = String(data: data, encoding: .utf8), !identity.isEmpty {
      return identity
    }
    if status == errSecItemNotFound {
      let entry = query.merging([
        kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        kSecValueData as String: Data(candidate.utf8),
      ]) { _, new in new }
      let added = SecItemAdd(entry as CFDictionary, nil)
      if added == errSecSuccess { return candidate }
      return FlutterError(code: "identity_store", message: nil, details: added)
    }
    return FlutterError(code: "identity_lookup", message: nil, details: status)
  }
}
