# mesh_topology_flutter

By **Hardasani Jayeshkumar** ([@jayesh-developer](https://github.com/jayesh-developer))

**Chat between phones with no internet, no Wi-Fi and no SIM signal.**
Phones talk to each other over Bluetooth LE, and every phone passes
messages on to the next — so a message can reach someone far outside
Bluetooth range by hopping through the phones in between.

Works between **Android and iOS**. Messages can be **end-to-end sealed**
with a shared network key.

> A fork of [flutter_mesh_network](https://pub.dev/packages/flutter_mesh_network)
> (MIT) with a rewritten, encrypted Bluetooth LE mesh. Not wire-compatible
> with `flutter_mesh_network` 0.1.x.

---

## Contents

- [What is a mesh?](#what-is-a-mesh)
- [Features](#features)
- [Install](#install)
- [Platform setup (Android / iOS)](#platform-setup)
- [Quick start](#quick-start)
- [Step-by-step guide](#step-by-step-guide)
- [Recipes](#recipes)
- [API reference](#api-reference)
- [Configuration](#configuration)
- [How it works](#how-it-works)
- [Security](#security)
- [Limits you should know](#limits-you-should-know)
- [Testing without phones](#testing-without-phones)
- [Troubleshooting / FAQ](#troubleshooting--faq)
- [License](#license)

---

## What is a mesh?

Bluetooth reaches roughly 10–50 m. In a normal app, if Bob is 200 m away
from Alice, they cannot talk. In a mesh, every phone running your app is
also a **relay**:

```
  Alice ──BT──▶ Phone 1 ──BT──▶ Phone 2 ──BT──▶ Bob
  (sender)       (relay)         (relay)       (receiver)
```

- Alice sends "hi" to Bob.
- Phone 1 and Phone 2 receive it, see it is not for them, and **pass it
  on** without showing it to their users.
- Bob receives it two hops later.

If nobody is in range, the message **waits on the phone** (store-and-forward)
and goes out as soon as someone comes near — until it expires.

## Features

| | |
|---|---|
| 📶 **Multi-hop relay** | Up to 10 hops by default (configurable 1–32). |
| 🔐 **Sealed traffic** | With a 32-byte `networkKey`, every frame is AES-256-GCM encrypted and authenticated. |
| 🧭 **Best path** | Direct messages follow the cheapest route (Dijkstra, Wi-Fi before Bluetooth) and fall back to flooding. |
| 🔁 **Resend** | Send an unconfirmed message again; the recipient never sees it twice. |
| 📦 **Store-and-forward** | Undelivered messages wait and are offered to every new phone in range until they expire. |
| 🤝 **Android ⇄ iOS** | Both phones scan, advertise and accept connections. |
| 🕵️ **Nothing personal on air** | Bluetooth advertisements carry only a network tag and a keyed token — never names or ids. |
| 👥 **Who's around** | `meshPeers` lists people heard in the last 90 s, with how many phones are in between. |
| 💬 **Text, commands, SOS, location** | Plus your own JSON commands (read receipts, typing, …). |
| 🧪 **Testable without radios** | Simulate whole networks in unit tests. |

## Install

```yaml
dependencies:
  mesh_topology_flutter: ^1.2.0
```

```dart
import 'package:mesh_topology_flutter/mesh_topology_flutter.dart';
```

Minimum: **Android 8.0 (SDK 26)**, **iOS 13**. Bluetooth needs **real
devices** — emulators and simulators have none.

## Platform setup

### Android

Set `minSdk = 26` in `android/app/build.gradle.kts`.

The plugin already declares `BLUETOOTH_ADVERTISE`, `BLUETOOTH_CONNECT` and
`WAKE_LOCK`. Add these to `android/app/src/main/AndroidManifest.xml`:

```xml
<uses-permission android:name="android.permission.BLUETOOTH" android:maxSdkVersion="30" />
<uses-permission android:name="android.permission.BLUETOOTH_ADMIN" android:maxSdkVersion="30" />
<uses-permission android:name="android.permission.ACCESS_FINE_LOCATION" android:maxSdkVersion="30" />
<uses-permission android:name="android.permission.BLUETOOTH_SCAN"
    android:usesPermissionFlags="neverForLocation" />

<!-- Only if you enable TransportType.nearby. Also raise maxSdkVersion of
     ACCESS_FINE_LOCATION above to 32: Android 12 needs it for this. -->
<uses-permission android:name="android.permission.ACCESS_COARSE_LOCATION" android:maxSdkVersion="32" />
<uses-permission android:name="android.permission.NEARBY_WIFI_DEVICES"
    android:usesPermissionFlags="neverForLocation" />
<uses-permission android:name="android.permission.ACCESS_WIFI_STATE" />
<uses-permission android:name="android.permission.CHANGE_WIFI_STATE" />
<uses-feature android:name="android.hardware.wifi.aware" android:required="false" />
```

To keep the mesh alive while the app is in the background, run a
**foreground service** of type `connectedDevice` (for example with
`flutter_foreground_task`). This package does not start one for you.

#### Wi-Fi and hotspot (`TransportType.lan`)

```xml
<uses-permission android:name="android.permission.INTERNET" />
<!-- Only for WifiHotspot -->
<uses-permission android:name="android.permission.ACCESS_NETWORK_STATE" />
<uses-permission android:name="android.permission.CHANGE_NETWORK_STATE" />
<uses-permission android:name="android.permission.ACCESS_WIFI_STATE" />
<uses-permission android:name="android.permission.CHANGE_WIFI_STATE" />
<uses-permission android:name="android.permission.NEARBY_WIFI_DEVICES"
    android:usesPermissionFlags="neverForLocation" />
```

On iOS add only `NSLocalNetworkUsageDescription` to `Info.plist`.

### iOS

Add to `ios/Runner/Info.plist`:

```xml
<key>NSBluetoothAlwaysUsageDescription</key>
<string>Lets you chat with people nearby without internet.</string>
<key>UIBackgroundModes</key>
<array>
  <string>bluetooth-central</string>
  <string>bluetooth-peripheral</string>
</array>

<!-- Only if you enable TransportType.nearby (MultipeerConnectivity) -->
<key>NSLocalNetworkUsageDescription</key>
<string>Finds nearby devices.</string>
<key>NSBonjourServices</key>
<array>
  <string>_my-app._tcp</string>
  <string>_my-app._udp</string>
</array>
```

`my-app` must be the `serviceName` in your `MeshConfig`; with another name
iOS finds nobody over Wi-Fi.

No extra capability or entitlement is needed in Xcode. iOS asks for
Bluetooth permission the first time the mesh starts.

Works with CocoaPods (`darwin/mesh_topology_flutter.podspec`) and Swift
Package Manager (`darwin/mesh_topology_flutter/Package.swift`).

## Quick start

```dart
import 'dart:convert';
import 'package:mesh_topology_flutter/mesh_topology_flutter.dart';

final mesh = MeshNetwork(
  config: MeshConfig(
    serviceName: 'my-app',
    networkKey: utf8.encode('change-me-to-32-bytes-secret-key'), // exactly 32 bytes
  ),
);

Future<void> main() async {
  // 1. Permissions (Android runtime prompts; iOS prompts on first use).
  if (!await MeshNetwork.requestPermissions()) return;

  // 2. Listen before starting.
  mesh.onMessage.listen((m) {
    if (m.senderId == mesh.userId) return; // my own message, echoed back
    print('${m.senderName}: ${m.payload}');
  });

  // 3. Start with a stable, unique id for this device/user.
  await mesh.start(userId: 'user-42', userName: 'Alice');

  // 4. Send.
  await mesh.sendText('Hello everyone');            // broadcast
  await mesh.sendText('Hi Bob', targetId: 'user-7'); // only Bob sees it
}
```

### A complete chat to copy

[`example/lib/quick_start/mesh_client.dart`](example/lib/quick_start/mesh_client.dart)
adds "delivered" confirmations and automatic retry to the above, in one
file. [`quick_start.dart`](example/lib/quick_start.dart) is a one-screen chat
on top of it: `cd example && flutter run -t lib/quick_start.dart`.

```dart
final chat = MeshClient.create(serviceName: 'my-app', networkKey: key);
chat.incoming.listen((m) => print('${m.senderName}: ${m.payload}'));
chat.status.listen((s) => print('${s.$1}: ${s.$2.name}')); // sending, delivered, failed

if (!await chat.start(userId: 'user-42', userName: 'Alice')) return; // no permission
await chat.sendTo('user-7', 'Hi Bob');
await chat.sendToAll('Hello everyone');
```

## Step-by-step guide

### 1. Choose ids and a key

- **`userId`** — unique in the mesh and stable while peers should recognise
  you. Your backend user id (e.g. `user-42`) or a random id saved once
  per install both work.
- **`userName`** — display name shown to others. Travels only inside
  (sealed) messages.
- **`networkKey`** — 32 bytes shared by everyone who should be able to
  talk. Phones with a different key ignore each other. Distribute it from
  your server or a QR code; **don't hard-code a real secret in the app**.

### 2. Check Bluetooth before starting

```dart
final granted = await MeshNetwork.requestPermissions();
if (!granted) { /* show "Allow Nearby devices" + open settings */ }

if (!await MeshNetwork.isBluetoothOn()) {
  await MeshNetwork.requestBluetoothOn(); // Android shows the system dialog
}

// Detailed reason: on / off / unauthorized / unavailable
MeshNetwork.radioState.listen((state) => print('radio: $state'));
```

### 3. Start, and react to the radio

```dart
await mesh.start(userId: myId, userName: myName);

mesh.onActiveTransportsChanged.listen((transports) {
  final reachable = transports.isNotEmpty; // false → BT off / not allowed
});
```

`activeTransports` is empty while Bluetooth is off. When Bluetooth comes
back, the mesh restarts advertising and discovery on its own — a few
seconds later.

### 4. Show who is around

```dart
void refresh() {
  for (final p in mesh.meshPeers) {
    final where = p.relayCount == 0
        ? 'direct'
        : p.relayCount == null ? 'nearby' : 'via ${p.relayCount} phones';
    print('${p.node.name} ($where, rssi ${p.rssi})');
  }
}

mesh.onNodeChanged.listen((_) => refresh());
mesh.onNeighborDiscovered.listen((_) => mesh.announcePresence(relay: true));
```

Peers appear once they have sent something. Call
`announcePresence(relay: true)` periodically (e.g. every 30 s) so others
see you even when you are not chatting.

### 5. Send and receive

```dart
mesh.onMessage.listen((m) {
  if (m.senderId == mesh.userId) return;
  switch (m.type) {
    case MessageType.text:    showChat(m);       // broadcast or for me
    case MessageType.command: handleCommand(m);  // your own JSON
    case MessageType.sos:     showSos(m);
    default: break;
  }
});

await mesh.sendText('On my way', targetId: bobId, waitForTransport: false);
```

`waitForTransport: false` returns as soon as the message is queued, so your
UI never waits on the radio.

### 6. Stop

```dart
await mesh.stop();    // can start() again later
await mesh.dispose(); // final; create a new MeshNetwork afterwards
```

Only **one** `MeshNetwork` may exist at a time (the radios are shared).

## Recipes

### Read receipts / delivered ticks

Use commands for anything that is not a chat message:

```dart
// Receiver: tell the sender we read their message.
await mesh.sendCommand(
  jsonEncode({'kind': 'receipt', 'status': 'read', 'ids': [msg.id]}),
  targetId: msg.senderId,
);

// Sender: update ticks.
mesh.onMessage.where((m) => m.type == MessageType.command).listen((m) {
  final body = jsonDecode(m.payload);
  if (body['kind'] == 'receipt') markRead(body['ids']);
});
```

### Send again until confirmed

A phone can take a message and walk away with it. Keep what `sendText`
returned, and send it again if no receipt comes back:

```dart
final sent = await mesh.sendText('Hi Bob', targetId: bobId);
// No receipt after a while: same message, every path. false = expired.
await mesh.resend(sent);
// Receipt arrived: stop offering it.
mesh.confirmDelivered([sent.id]);

// Recipient: a repeat means our receipt got lost, so send it once more.
mesh.onResent.listen(sendReceipt);
```

### Show the mesh and the best path

```dart
final links = await mesh.topology();
final path = shortestPath(links, from: mesh.userId!, to: bobId); // null = none known
```

Phones report their links in `announcePresence(relay: true)`, and a report
expires after 75 seconds: announce every 30 seconds, or there is no path to
calculate and direct messages are flooded.

### Keep your own message format

`payload` is any string up to `maxPayloadBytes` (16 KiB default). Put JSON
in it (`{"text": "...", "clientId": "...", "roomId": ...}`) and parse on
receive.

### Google Nearby Connections on Android

`TransportType.nearby` uses Wi-Fi Aware on Android by default. With
`nearbyConnections: true` in `MeshConfig` it uses Google Nearby Connections,
which most phones with Google Play services support. Add the library to
`android/app/build.gradle.kts`, or Android phones link over Bluetooth only:

```kotlin
dependencies { implementation("com.google.android.gms:play-services-nearby:19.5.1") }
```

It links Android phones only; use BLE or a hotspot between Android and iOS.

### Chat over Wi-Fi or a hotspot

```dart
final mesh = MeshNetwork(
  config: MeshConfig(transports: {TransportType.ble, TransportType.lan}),
);

final hotspot = WifiHotspot();
hotspot.events.listen((_) => mesh.refreshLan());
await hotspot.followWifi(); // keep sockets on Wi-Fi that has no internet
await MeshNetwork.requestPermissions(nearby: true);
final credentials = await hotspot.host(); // show credentials.qrData as a QR code
```

Phones on the same network find each other by themselves. Joining with
`hotspot.join(credentials)` needs Android 10+, or on iOS the Hotspot
Configuration capability (`com.apple.developer.networking.HotspotConfiguration`);
without it the user scans the QR code with the Camera app. iOS lets no app
open a hotspot: the user turns on Personal Hotspot. Discovery covers the local /24 (254 addresses),
and some public Wi-Fi networks block phone-to-phone traffic.

### Resume after the app comes back

```dart
AppLifecycleListener(onResume: () {
  mesh.refreshDiscovery();
  mesh.announcePresence(relay: true);
});
```

### SOS and location

```dart
await mesh.sendSos(latitude: 51.5, longitude: -0.12);
await mesh.cancelSos();
await mesh.broadcastLocation(latitude: 51.5, longitude: -0.12); // 3 hops
```

## API reference

### `MeshNetwork` — static (no instance needed)

| Member | What it does |
|---|---|
| `requestPermissions({nearby})` | Asks for Bluetooth (and Wi-Fi Aware) permissions. Returns `true` if granted. |
| `isBluetoothOn()` | Whether the adapter is on. |
| `requestBluetoothOn()` | Asks the user to turn Bluetooth on (Android dialog). |
| `bluetoothState` | `Stream<bool>` on/off. |
| `radioState` | `Stream<RadioState>`: `on`, `off`, `unauthorized`, `unavailable`. |

### Lifecycle

| Member | What it does |
|---|---|
| `MeshNetwork({config})` | Creates the mesh. Nothing runs until `start`. |
| `start({userId, userName})` | Starts scanning, advertising and relaying. |
| `stop()` | Stops radios; can start again. |
| `dispose()` | Releases everything. |
| `updateUserName(name)` | Changes the display name while running. |
| `refreshDiscovery()` | Re-arms scanning (call on app resume). |
| `reconnect()` | Restarts every link; waiting messages are kept. |

### Sending

| Member | What it does |
|---|---|
| `sendText(text, {targetId, waitForTransport})` | Chat message to everyone or one user. |
| `sendCommand(payload, {targetId, priority, waitForTransport})` | App-defined data (receipts, typing…). Lives `commandTtl`. |
| `resend(message)` | Sends an own message again under the same id, over every path. |
| `confirmDelivered(ids)` | The recipient has them: stop offering. |
| `announcePresence({relay})` | "I'm here". `relay: true` crosses multiple hops. |
| `sendSos` / `cancelSos` | Distress signal with position. |
| `broadcastLocation` / `sharePosition` | Position beacons. |

### Listening

| Member | What it does |
|---|---|
| `onMessage` | Messages for me or for everyone — **and my own sends** (filter by `senderId`). |
| `onResent` | A message already reported came again: repeat your receipt. |
| `onNodeChanged` | A user was discovered or updated. |
| `onNeighborDiscovered` | A phone came into direct Bluetooth range. |
| `onActiveTransportsChanged` | Radio became usable / unusable. |

### State

| Member | What it does |
|---|---|
| `isRunning`, `userId`, `isSealed` | Basic state. |
| `meshPeers` | People heard in the last 90 s with `relayCount` (0 = direct) and `rssi`. |
| `meshPeerCount`, `neighborCount` | Counts of the above / of phones in direct range. |
| `knownNodes` | Every user ever heard, by id. |
| `pendingCount`, `isWaiting(id)` | Messages nobody has accepted yet. |
| `topology()` | Every direct link in the mesh and what carries it. |
| `activeTransports` | Transports currently up (empty = unreachable). |
| `getMessages()`, `getNodes()` | Stored history (when `persistData` is on). |

### `MeshMessage`

`id`, `senderId`, `senderName`, `targetId` (null = broadcast), `type`,
`payload`, `hopCount`, `createdAt`, `latitude`, `longitude`.

## Configuration

```dart
const MeshConfig(
  serviceName: 'mesh-net',           // ≤ 15 chars, lowercase + hyphens
  networkKey: null,                  // 32 bytes → sealed network
  transports: {TransportType.ble},   // add .nearby (Wi-Fi, same platform) or .lan (same network)
  maxHops: 10,                       // how far THIS phone relays (1–32)
  messageTtl: Duration(hours: 6),    // how long a text waits to be delivered
  commandTtl: Duration(minutes: 10), // same for commands
  sosTtl: Duration(hours: 24),
  maxPayloadBytes: 16 * 1024,
  strategy: TransportStrategy.balanced,
  bleContinuousDiscovery: false,     // true → scan non-stop (faster, more battery)
  persistData: true,                 // false → nothing written to disk
  maxClockSkew: Duration(hours: 1),  // tolerated clock difference
  enableLogging: kDebugMode,         // never logs payloads, names or ids
);
```

| Strategy | Transports | Retry every |
|---|---|---|
| `lowPower` | BLE only | 60 s |
| `balanced` | all running | 30 s |
| `maxPerformance` | all running | 15 s |
| `emergency` | all running (set by `sendSos`) | 10 s |

Below 15 % battery (`setBatteryLevel`) non-critical traffic uses BLE only
and retries every 120 s.

**Chat apps:** `strategy: TransportStrategy.maxPerformance` and
`bleContinuousDiscovery: true` find people fastest.

## How it works

1. **Discovery.** Each phone advertises the mesh service UUID with a
   2-byte network tag and a 6-byte peer token (both derived from the key
   and user id). Phones scan for the UUID and ignore other networks.
2. **Delivery.** A message is written to each phone in range over a GATT
   link, in MTU-sized chunks.
3. **Best path.** A direct message goes to the next phone on the cheapest
   route: Dijkstra's algorithm over `topology()`, where a Wi-Fi link costs 1
   and a Bluetooth link 3. Each relay calculates again from where it stands.
   With no known path, or a next phone that cannot take it, the message is
   relayed as below. Broadcasts and SOS always are.
4. **Relay.** Each receiver drops duplicates (by message id), shows the
   message if it is for everyone or for itself, then passes it to its own
   neighbours — except those that already have it.
5. **Store-and-forward.** A message stays queued until it expires and is
   offered once to every new phone that comes into range. Lifetimes travel
   as a *remaining duration*, so wrong clocks cannot stretch or cut them.

## Security

With a `networkKey`:

- Every message is **confidential and tamper-proof** to anyone without the
  key. Frames with another key, or unsealed frames, are ignored.
- **Replays are rejected**: message ids are remembered for
  `maxTtl + maxClockSkew` (25 h by default).
- **No per-user authentication**: anyone with the key is a full member and
  could send in another user's name. If you need "only X can do Y", sign
  payloads with your own key pair on top.
- **Advertisements are unauthenticated**: a copied token can fake presence,
  but a user is only *named* after sealed traffic from them is seen.
- **Key distribution is your job** (server, QR code, …).

Without a key, traffic is plain JSON readable by any Bluetooth device in
range. Use a key for anything beyond demos.

## Limits you should know

- **Range** — tens of metres in the open, a few through concrete. Hops only
  help where phones are actually spread along the way.
- **Speed** — a few KB/s per link. Send text and small JSON, not files.
- **iOS in the background** — iOS hides the advertisement from Android
  phones while the app is backgrounded. Keep the app open for mixed
  Android/iOS groups.
- **Android in the background** — needs a `connectedDevice` foreground
  service, otherwise Android freezes the app within seconds.
- **Clocks** — phones whose clocks differ by more than `maxClockSkew`
  cannot exchange messages.
- **Licensing** — `flutter_blue_plus` (used internally) is free for
  non-commercial use and needs a licence for commercial apps; check its
  terms.

## Testing without phones

```dart
final mesh = MeshNetwork.custom(
  config: const MeshConfig(),
  transports: [myFakeTransport], // implements MeshTransport
  store: MemoryMeshStore(),
);
```

`test/support/fake_air.dart` is a complete simulated radio;
`test/mesh_network_test.dart` shows multi-hop delivery, late peers,
restart recovery and key isolation running on it.

## Troubleshooting / FAQ

**Phone A sees phone B, but B doesn't see A.**
Peers show up after they send something. Call
`announcePresence(relay: true)` every ~30 s and on `onNeighborDiscovered`.
Also check both use the **same `networkKey` and `serviceName`**, and that
the iPhone app is in the **foreground**.

**`activeTransports` is empty.**
Bluetooth is off or permission was denied. Check `MeshNetwork.radioState`.

**`MissingPluginException` after adding the package.**
Do a full rebuild (`flutter run`), not a hot restart.

**Messages arrive late.**
Nobody was in range; they were stored and sent on contact. Use
`maxPerformance` + `bleContinuousDiscovery: true` for chat.

**Does it work through 9 phones?**
Yes — `maxHops` defaults to 10. Every phone in the chain must run the app
with the same key, and each must be in Bluetooth range of the next.

**Can it talk to `flutter_mesh_network` 0.1.x?**
No. The wire protocol was rewritten.

## License

MIT © 2026 Hardasani Jayeshkumar — see [LICENSE](LICENSE).

Originally based on
[flutter_mesh_network](https://github.com/salihyildirim/flutter_mesh_network)
(MIT); its copyright notice is kept in LICENSE as the licence requires.
