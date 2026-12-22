# Mesh Chat

Run this example on two physical Android or iOS devices. The iOS example uses CocoaPods to resolve the local plugin. After the first Flutter build, open `ios/Runner.xcworkspace` when building from Xcode.

```sh
flutter pub get
flutter run
```

1. Enable Bluetooth and open Mesh Chat on both devices. Allow Bluetooth access when prompted. The app joins automatically and looks for peers whenever it returns to the foreground. Tap your display name to edit it. Your one-to-one conversations stay tied to the same peer ID when you rename yourself. Keep both apps in the foreground. Internet and Wi-Fi can be off.
2. Send a message in **Mesh Chat** and check that it appears on the other device. The **in mesh** count includes peers heard over a relay in the last 90 seconds.
3. Open **Conversations** and select the other device's peer name. Presence announcements identify peers automatically. Send a one-to-one message and check the matching conversation on the recipient. A one-to-one message can reach the recipient through another mesh device.
4. On a third device, verify that the nearby chat is visible and the first two devices' directed conversation stays out of its chat UI.
5. Quit and reopen an app to verify that it keeps its peer ID and restores saved conversations from local storage.
6. Open Mesh Chat on a fresh device near a participant. It requests missing messages from the participant’s latest 100 Mesh Chat entries. One-to-one history stays on the participating devices.

## Chat over Wi-Fi or a hotspot

Phones on the same Wi-Fi connect automatically. With no router around:

1. On an Android phone tap the Wi-Fi icon, then **Create hotspot**.
2. Other Android phones (10+) in Bluetooth range see it on the same screen: tap **Join**. Without Bluetooth, scan the QR code with the camera.
3. On iPhone, scan the QR code with the Camera app, then open Mesh Chat. To host from an iPhone, turn on Personal Hotspot in Settings.

The hotspot has no internet and closes when the app does.

## iPhone and iPad signing

Runner uses the bundle ID `com.jayeshdeveloper.meshTopologyFlutterExample` and no signing team. In Xcode, open `example/ios/Runner.xcworkspace`, pick your own team under Signing & Capabilities (change the bundle ID if Xcode asks), then run on a real device.

The iOS peer ID lives in the Keychain Sharing group for the current bundle ID. An existing install migrates its previous peer ID on first launch, so saved one-to-one conversations can still use the same ID.

Sending submits the message to the mesh for delivery. A bubble does not indicate a recipient delivery or read receipt. The router can carry unexpired messages to peers that come into range later.

The example uses the Flutter mesh protocol. Both phones need this app or compatible Flutter mesh clients. The demo key is public, and one-to-one chat addresses a message to a specific peer. Mesh members with the key can read relayed payloads. Use an independently distributed team key for a real deployment and recipient-specific encryption for private conversations.
