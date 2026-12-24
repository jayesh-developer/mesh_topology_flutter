## 1.2.0

- **Wi-Fi transport** (`TransportType.lan`, opt-in): phones on the same
  Wi-Fi network or hotspot chat directly, between Android and iOS, without
  internet. Same sealing, routing and store-and-forward as Bluetooth.
- `WifiHotspot` opens a hotspot without internet, or joins one (Android).
- `MeshNetwork.lanPeerCount` and `MeshNetwork.refreshLan`.
- `MeshNetwork.limitLan` keeps the Wi-Fi transport on chosen networks, such
  as a hotspot.
- `MeshConfig.nearbyConnections`: `TransportType.nearby` on Android over Google
  Nearby Connections (the app adds `play-services-nearby`).
- `WifiHotspot.join` works on iOS with the Hotspot Configuration entitlement.
- `MeshNetwork.isWaiting` tells whether a message still has no route.
- iOS: dropped `TransportType.nearby` links reconnect by themselves.
- Fixed: with more than about five phones in range, Bluetooth messages did not
  reach the others. Incoming links now count towards the radio's connection
  slots, and links take turns when there are more peers than slots.
- A peer whose relayed copy came back is not sent the same message again.
- `MeshNetwork.topology` lists every direct link in the mesh and what carries
  it; relayed presence announcements now carry the sender's links.
- `MeshLogger.entries` streams the log to the app, with native failures.
- iOS: `TransportType.nearby` opens one session per peer, so more than eight
  devices can link over Wi-Fi.
- Direct messages take the best known path first (Dijkstra's algorithm over
  `MeshNetwork.topology`, preferring Wi-Fi), and go to every peer when that
  path fails. Broadcasts and urgent messages still flood. `shortestPath` is
  exported.
- `MeshNetwork.resend`, `onResent` and `confirmDelivered`: repeat a
  message that was not confirmed, without duplicates.
- A Bluetooth peer that does not answer no longer delays messages to linked
  peers, and is retried less often. Wi-Fi is used before Bluetooth.
- iOS: either device can start a `TransportType.nearby` link, so a pair links
  even when only one of them sees the other.
- `MeshNetwork.reconnect` restarts every link and keeps waiting messages.
- Example: `quick_start/mesh_client.dart`, a small chat client with
  confirmations and retries to copy into an app.

## 1.0.1

- Faster Bluetooth transfers: chunks are written without a per-chunk
  acknowledgement when the peer allows it (falling back to acknowledged
  writes for a peer that stalls), and up to 512 bytes per chunk.
- The iOS return path offers notifications as well as indications;
  centrals subscribe to notifications, which need no acknowledgement.

## 1.0.0

First release as `mesh_topology_flutter`, a fork of `flutter_mesh_network`
0.2.0-beta.1 (MIT).

- Encrypted Bluetooth LE mesh (AES-256-GCM with a shared `networkKey`),
  store-and-forward flooding with relay, Android and iOS.
- `sendCommand` gains `waitForTransport`.
- iOS side compiles and runs alongside Android peers.
- Import path is now `package:mesh_topology_flutter/mesh_topology_flutter.dart`;
  the public API is otherwise unchanged from 0.2.0-beta.1.

## 0.2.0-beta.1

**Pre-release.** The Dart side is covered by 50 unit tests and the Android
side builds and runs, but the iOS (Swift) side has not been compiled yet and
this release has not been field-tested between real devices. 0.2.0 follows
once both are done; until then 0.1.3 stays the default version.

A rewrite of the wire protocol, routing and native layers. The public
surface (`MeshNetwork`, `MeshConfig`, `MeshMessage`, `MeshNode`) is kept;
0.2.0 devices do not talk to 0.1.x devices.

### Security and privacy

- **Network key** (`MeshConfig.networkKey`): every frame is sealed with
  AES-256-GCM. Devices with another key, or none, cannot read, forge, alter
  or inject messages, and are ignored. A keyed network never accepts
  plaintext frames. A key of the wrong length throws when the network is
  created instead of producing a silently dead mesh.
- **Replay bounded by age**: a message must have been created within
  `maxTtl + maxClockSkew` by the receiver's clock (and not in the future);
  its lifetime is capped by its age; ids are remembered — and stored rows
  kept — for that whole window, not just until the message expires.
- **Nothing personal on the air**: advertisements carry a 2-byte network
  tag and a 6-byte peer token, both `HMAC(networkKey, …)` when a key is set
  (plain hashes otherwise), never the display name or user id. Other
  networks' peers are not written to. The device's Bluetooth name is no
  longer renamed to `MSH_<name>` (which leaked into car kits and pairing
  lists and could outlive the app).
- Wi-Fi Aware / MultipeerConnectivity discovery records carry only the user
  id (previously name and coordinates in clear text).
- **Untrusted input**: everything received is validated (types, sizes,
  coordinate ranges, hop and lifetime bounds); unknown message types are
  rejected instead of being mistaken for text; oversized frames are dropped
  before they are buffered; Wi-Fi Aware reassembly buffers and queues are
  bounded. Decoding never throws.
- Logging is off outside debug builds and never contains payloads, names,
  ids or positions — including storage errors (sqflite's exception text
  contains the row) and native logs.
- `MeshConfig.persistData: false` keeps everything in memory: no plaintext
  copies of messages, names or positions on disk.

### Fixed

- Messages split by BLE chunking were reassembled by guessing when the
  bytes "looked like complete JSON"; a payload containing `}` at a chunk
  boundary broke it. Frames are now length-prefixed.
- Two copies of one message arriving over two links at once were both
  processed (the duplicate check was asynchronous). Duplicate detection is
  now synchronous.
- A received message was only relayed at the next periodic sweep (up to a
  minute); it is relayed immediately.
- Store-and-forward forgot a message after its first acceptance and lost
  the queue on `stop()`/restart. Messages now stay queued until they expire
  and are offered to each peer that appears later, exactly once per peer;
  live messages are restored from the store on `start()`.
- A device of another network (or a rogue) accepting a GATT write counted
  as delivery and could swallow an SOS. Other networks are now filtered by
  tag, unidentified peers do not count as reaching anyone, and an address
  that fails a write is backed off (30 s doubling to 10 min) instead of
  stalling the radio for everyone.
- The same phone appeared as several nodes (rotating BLE addresses were
  used as node ids and ghost-merged by display name, so two people with the
  same name became one node). Nodes are keyed by user id; a BLE sighting is
  matched to its user through the token, learnt from relayed messages; a
  peer seen on two transports is one neighbour.
- Relays sent messages back to the peer they came from.
- A late copy of an old SOS overwrote its newer cancellation; SOS status
  now follows the newest SOS/cancel by the sender's clock.
- A node with a smaller `maxHops` rejected messages that had travelled
  further even when it was the recipient; it now delivers them and merely
  stops relaying.
- `onlineNodeCount` treated a 6-hour-old relayed copy as "just heard";
  relayed messages date the sender by their creation time.
- `MeshNetwork.start()` threw when Bluetooth was unavailable instead of
  running without transports; `isActive` reported BLE up while the adapter
  was off or the scan had failed to start. Overlapping
  `start()`/`stop()`/`dispose()` calls are serialised, and radio work in
  flight stops at `stop()` instead of opening new links.
- Scans were restarted after every write and on every urgency change, which
  trips Android's five-starts-per-30 s limit and silently blinds
  discovery; restarts are now spaced ≥ 6 s apart, coalesced and never fired
  during radio work. Scan-failure events are handled instead of crashing
  the stream.
- `bluetoothState` emitted an error (instead of `false`) where there is no
  Bluetooth stack.
- Cancelling a `radioState`/`bluetoothState` subscription never completed
  while the adapter state stayed the same (an `async*` generator waiting in
  `await for` only finishes cancelling at its next event), so an app that
  awaited the cancel — e.g. to reconfigure — hung. The streams are now built
  from stream operators and cancel at once.
- A peer sighted within two seconds of the previous delivery flush was not
  served until its next sighting (the trigger was dropped); such sightings are
  now coalesced into one flush when the gap ends. A peer that appears while a
  flush is still writing gets another round, so it does not miss the
  messages offered before it showed up.
- Android: a received frame keeps the CPU awake for a few seconds (partial
  wake lock), so a device with the screen off decodes, delivers and relays it
  before suspending. The plugin declares `WAKE_LOCK`.
- Android: when the Flutter engine detaches, the plugin stops advertising
  and the GATT server without reporting to the detached engine.
- Android: Wi-Fi Aware publish/subscribe threw inside framework callbacks
  (e.g. `SecurityException` without `NEARBY_WIFI_DEVICES`) and crashed the
  app; peer handles were used with sessions that did not produce them; a
  send reported success before the framework acknowledged it; departed
  peers were never pruned.
- iOS: the nearby (MultipeerConnectivity) channel never answered — the
  plugin registration replaced its handler with a stub. Both sides invited
  each other (connect/disconnect flapping); only the peer with the smaller
  name invites now, and the `MCPeerID` is reused across restarts.
- iOS: a display name over 63 bytes crashed `MCPeerID`; `CBUUID(string:)`
  with a malformed UUID would have crashed the app.
- iOS: the CocoaPods spec lived in `ios/` while the plugin declares
  `sharedDarwinSource`, so CocoaPods builds could not find it. It now lives
  in `darwin/` next to the Swift package; the duplicate `ios/` sources are
  gone.
- Android: the manifest's deprecated `package` attribute is removed; the
  plugin declares `BLUETOOTH_ADVERTISE` and `BLUETOOTH_CONNECT` itself; a
  stale unit test that no longer compiled is removed.

### Changed (breaking)

- `TransportType.wifiDirect` and the TCP transport are removed (it was never
  reachable: nothing established Wi-Fi Direct groups). `MeshConfig` lost
  `wifiDirectPort`, `bleRxCharUuid` and `locationBroadcastInterval`.
- BLE is the only transport on by default; `TransportType.nearby` is opt-in
  via `MeshConfig.transports` (it links same-platform devices only).
- `MeshNetwork.onMessage` reports messages addressed to this node or to
  everyone, plus the node's own messages; relayed directed messages are no
  longer reported to relays.
- `cancelSos()` now floods a `sosCancel` message (previously it only changed
  the local strategy, so other nodes kept showing the SOS forever) and
  returns the message. `broadcastLocation()` returns the beacon message.
- `pendingCount` counts messages no identified peer has accepted yet.
- `MeshMessage.maxHops` is the sender's limit; each relay applies its own
  `MeshConfig.maxHops`. `toJson()` is the local form; `toWire()`/`fromWire()`
  the validated wire form. `MeshNode.connectionType` indices changed; the
  node table is recreated on upgrade (messages are kept).
- `MeshTransport.broadcast` returns the keys of the peers that accepted
  the message and takes the keys already delivered; transports also report
  `activity` (every change of `isActive`).
- Only one `MeshNetwork` may exist at a time (the native channels are
  shared); creating a second throws.
- `MeshConfig.enableLogging` defaults to `kDebugMode`.
- Requires `flutter_blue_plus` ≥ 2.3.4 (`License.nonprofit`). Dropped the
  `uuid` dependency; added `cryptography`.

### Added

- `MeshNetwork.requestPermissions({nearby})`: the runtime permission
  request the transports need on Android, so apps need no extra permission
  package.
- `MeshNetwork.onActiveTransportsChanged`: the mesh is reachable again
  seconds after Bluetooth comes back on (advertising and discovery are
  re-established), so a "listening" indicator follows this stream rather
  than the adapter state.
- `MeshNetwork.radioState` (on / off / unauthorized / unavailable),
  `neighborCount`, `pendingCount`, `userId`, `strategy`, `isSealed`;
  `MeshConfig.commandTtl`, `maxClockSkew`, `maxPayloadBytes`, `persistData`,
  `transports`, `networkKey`.
- `MeshStore` / `MemoryMeshStore`, `MeshCodec`, `Frame`/`FrameReader` and
  `MeshNetwork.custom(...)` (with an optional `clock`, to simulate devices
  whose clocks disagree) for custom transports, tests and simulations;
  `test/support/fake_air.dart` shows a simulated radio medium.
- 50 unit tests: framing, sealing, validation, replay bounds, clock skew
  between devices, flooding, gossip and restart recovery, flush coalescing,
  SOS ordering, key isolation, node tracking, lifecycle races, transport
  activity, radio-state cancellation against a stand-in Bluetooth stack.

## 0.1.4 (not published; part of 0.2.0-beta.1)

- Add `sendCommand()` — application-defined coordination messages at high
  priority with a short TTL.
- Add raw BLE sighting passthrough (`startDeviceScan()` / `stopDeviceScan()`,
  `onDeviceSighted`).
- Fix Android BLE discovery never finding peers (advertisement too large).
- Negotiate ATT MTU before GATT writes.
- Survive Bluetooth adapter cycles.
- Add `MeshNetwork.activeTransports`, `isBluetoothOn()`.

## 0.1.3

- Fix BLE advertising crash on Android SDK 36.

## 0.1.2

- Add Swift Package Manager support.
- Complete API documentation.

## 0.1.1

- Upgrade flutter_blue_plus to ^2.2.1.

## 0.1.0

- Initial release.
