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

## Connecting devices

Devices in Bluetooth range connect automatically. Android phones also link
through Google Nearby Connections, and Apple devices directly over Wi-Fi. No internet or office Wi-Fi is needed. For more speed
with Android, use a hotspot:

1. On an Android phone tap the **Connection** icon, then **Open hotspot**.
2. Other Android phones (10+) in Bluetooth range tap **Connect to ...** on the same screen.
3. On iPhone and iPad tap **Connect to ...** too, when the build has the Hotspot Configuration capability. Otherwise scan the QR code with the Camera app, then open Mesh Chat. If it does not notice the hotspot, tap **I joined the hotspot**.

The hotspot has no internet and closes when the app does. To cover a large
area, keep devices with Mesh Chat open in between: they relay the messages.

## iPhone and iPad signing

Runner uses the bundle ID `com.jayeshdeveloper.meshTopologyFlutterExample` and no signing team. In Xcode, open `example/ios/Runner.xcworkspace`, pick your own team under Signing & Capabilities (change the bundle ID if Xcode asks), then run on a real device.

The iOS peer ID lives in the Keychain Sharing group for the current bundle ID. An existing install migrates its previous peer ID on first launch, so saved one-to-one conversations can still use the same ID.

Sending submits the message to the mesh for delivery. A bubble does not indicate a recipient delivery or read receipt. The router can carry unexpired messages to peers that come into range later.

The example uses the Flutter mesh protocol. Both phones need this app or compatible Flutter mesh clients. The demo key is public, and one-to-one chat addresses a message to a specific peer. Mesh members with the key can read relayed payloads. Use an independently distributed team key for a real deployment and recipient-specific encryption for private conversations.
