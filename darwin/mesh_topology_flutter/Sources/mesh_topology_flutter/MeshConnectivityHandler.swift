import Foundation
import MultipeerConnectivity
import Flutter

/// MultipeerConnectivity: the iOS counterpart of Android's Wi-Fi Aware
/// (opt-in `TransportType.nearby`; links iOS devices only).
///
/// Messages are opaque strings (base64 frames) produced and checked in
/// Dart. Bonjour discovery info carries only the user id — names and
/// positions travel inside (sealable) messages, never in clear-text
/// discovery records. All state is touched on the main queue.
final class MeshConnectivityHandler: NSObject {

    private static let peerPrefix = "MSH_"
    private static let defaultServiceType = "mesh-net"

    private var peerID: MCPeerID?
    private var peerUserId = ""
    /// One session per peer, by display name. A single shared MCSession
    /// holds at most 8 devices, which would leave the others without Wi-Fi.
    private var sessions: [String: MCSession] = [:]
    /// Beyond this many direct links the mesh relays instead.
    private static let maxLinks = 16
    /// An invitation unanswered for this long is dropped and tried again.
    private static let connectTimeout: TimeInterval = 15
    private var advertiser: MCNearbyServiceAdvertiser?
    private var browser: MCNearbyServiceBrowser?
    // Keep the wrapper alive for native-to-Dart events after registration.
    private var methodChannel: FlutterMethodChannel?

    private var serviceType = defaultServiceType
    private var userId = ""

    /// MCPeerID.displayName -> user id
    private var peerUserIds: [String: String] = [:]
    /// Peers the browser currently sees, by display name.
    private var visiblePeers: [String: MCPeerID] = [:]
    /// Peers with an open link, to tell a lost link from a failed attempt.
    private var linkedPeers: Set<String> = []
    private static let retryDelay: TimeInterval = 4
    /// How long the peer that should invite gets before this one does.
    private static let takeOverDelay: TimeInterval = 12
    /// The next invitation to each peer.
    private var attempts: [String: DispatchWorkItem] = [:]
    /// Attempts in a row that led to no link.
    private var failures: [String: Int] = [:]
    /// Peers whose current session was started by our own invitation.
    private var invited: Set<String> = []

    var logging = false

    func setMethodChannel(_ channel: FlutterMethodChannel) {
        methodChannel = channel
    }

    // MARK: - Public API

    func isAvailable() -> Bool { true }

    func startPublishing(serviceName: String, userId: String) -> Bool {
        if advertiser != nil { return true }
        self.userId = userId
        serviceType = Self.validServiceType(serviceName)
        let peer = ensurePeer()
        let advertiser = MCNearbyServiceAdvertiser(
            peer: peer,
            discoveryInfo: ["userId": String(userId.prefix(200))],
            serviceType: serviceType
        )
        advertiser.delegate = self
        advertiser.startAdvertisingPeer()
        self.advertiser = advertiser
        log("Advertising started")
        return true
    }

    func startSubscribing(serviceName: String) -> Bool {
        if browser != nil { return true }
        serviceType = Self.validServiceType(serviceName)
        let peer = ensurePeer()
        let browser = MCNearbyServiceBrowser(peer: peer, serviceType: serviceType)
        browser.delegate = self
        browser.startBrowsingForPeers()
        self.browser = browser
        log("Browsing started")
        return true
    }

    func sendMessage(peerId: String, data: String) -> Bool {
        guard let (_, session) = openLinks.first(where: { userId(of: $0.0) == peerId }),
              let payload = data.data(using: .utf8) else { return false }
        do {
            try session.send(payload, toPeers: session.connectedPeers, with: .reliable)
            return true
        } catch {
            fail("Send failed: \(error.localizedDescription)", peer: peerId)
            return false
        }
    }

    func broadcastMessage(data: String) -> Int {
        openLinks.filter { sendMessage(peerId: userId(of: $0.0), data: data) }.count
    }

    func getPeers() -> [[String: String]] {
        openLinks.map { ["id": userId(of: $0.0)] }
    }

    private var openLinks: [(String, MCSession)] {
        sessions.filter { !$0.value.connectedPeers.isEmpty }.map { ($0.key, $0.value) }
    }

    func stopPublish() {
        advertiser?.stopAdvertisingPeer()
        advertiser = nil
        closeIfIdle()
    }

    func stopSubscribe() {
        browser?.stopBrowsingForPeers()
        browser = nil
        closeIfIdle()
    }

    func stop() {
        stopPublish()
        stopSubscribe()
    }

    /// Links outlive discovery only while one half of it still runs.
    private func closeIfIdle() {
        guard advertiser == nil, browser == nil else { return }
        let open = sessions
        sessions.removeAll() // first: their disconnects are not failures
        open.values.forEach { $0.disconnect() }
        // peerID is kept: recreating it on every start makes peers see a new
        // device each time and triggers reconnect churn.
        visiblePeers.removeAll()
        linkedPeers.removeAll()
        attempts.values.forEach { $0.cancel() }
        attempts.removeAll()
        failures.removeAll()
        invited.removeAll()
        peerUserIds.removeAll()
    }

    // MARK: - Helpers

    private func userId(of displayName: String) -> String {
        peerUserIds[displayName] ?? String(displayName.dropFirst(Self.peerPrefix.count))
    }

    /// Both sides browse and advertise. The peer with the smaller name
    /// invites at once; the other only when no link came of that, because
    /// often just one of the two sees the other. Tries again for as long as
    /// the peer is in sight: a dropped link is not reported as found again.
    private func connect(to displayName: String) {
        guard visiblePeers[displayName] != nil, sessions[displayName] == nil else { return }
        let failed = min(failures[displayName] ?? 0, 3)
        // 0, 4, 8, 16 s. The random part keeps two peers that both invite
        // from colliding every time.
        var delay = failed == 0 ? 0 : Self.retryDelay * pow(2, Double(failed - 1))
        if failed > 0 { delay += .random(in: 0...Self.retryDelay) }
        if !invitesFirst(displayName) { delay += Self.takeOverDelay }
        attempts[displayName]?.cancel()
        let attempt = DispatchWorkItem { [weak self] in self?.invite(displayName) }
        attempts[displayName] = attempt
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: attempt)
    }

    private func invite(_ displayName: String) {
        guard let browser = browser, let peer = visiblePeers[displayName],
              sessions[displayName] == nil, sessions.count < Self.maxLinks else { return }
        browser.invitePeer(
            peer, to: openSession(for: displayName), withContext: nil, timeout: 10)
        invited.insert(displayName)
    }

    private func invitesFirst(_ displayName: String) -> Bool {
        (peerID?.displayName ?? "") < displayName
    }

    private func openSession(for displayName: String) -> MCSession {
        let session = MCSession(
            peer: ensurePeer(), securityIdentity: nil, encryptionPreference: .required)
        session.delegate = self
        let previous = sessions.updateValue(session, forKey: displayName)
        invited.remove(displayName)
        previous?.disconnect()
        // A peer that vanishes mid-invitation may never report a state.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.connectTimeout) {
            [weak self, weak session] in
            guard let self = self, let session = session,
                  self.sessions[displayName] === session,
                  session.connectedPeers.isEmpty else { return }
            self.close(session, to: displayName)
        }
        return session
    }

    /// Ends a link and tries again shortly.
    private func close(_ session: MCSession, to displayName: String) {
        guard sessions[displayName] === session else { return }
        sessions.removeValue(forKey: displayName)
        session.disconnect()
        invited.remove(displayName)
        failures[displayName, default: 0] += 1
        fail(
            linkedPeers.remove(displayName) != nil
                ? "Wi-Fi link lost" : "Could not connect over Wi-Fi",
            peer: userId(of: displayName)
        )
        connect(to: displayName)
    }

    private func ensurePeer() -> MCPeerID {
        if let existing = peerID, peerUserId == userId { return existing }
        // MCPeerID rejects display names over 63 UTF-8 bytes (it throws an
        // Objective-C exception that would crash the app): keep it short.
        let shortId = String(decoding: userId.utf8.prefix(40), as: UTF8.self)
        let peer = MCPeerID(displayName: Self.peerPrefix + shortId)
        peerUserId = userId
        peerID = peer
        return peer
    }

    /// Bonjour service types are 1–15 lowercase letters, digits or hyphens.
    private static func validServiceType(_ name: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-")
        let ok = !name.isEmpty && name.count <= 15 &&
            name.unicodeScalars.allSatisfy { allowed.contains($0) }
        return ok ? name : defaultServiceType
    }

    private func invokeFlutter(_ method: String, arguments: Any?) {
        methodChannel?.invokeMethod(method, arguments: arguments)
    }

    /// Reported to Dart for the app's log screen.
    private func fail(_ message: String, peer: String? = nil) {
        log(message)
        var arguments = ["message": message]
        arguments["peer"] = peer
        invokeFlutter("onLog", arguments: arguments)
    }

    /// Something worth a line on the log screen that is not a failure.
    private func event(_ message: String, peer: String) {
        log(message)
        invokeFlutter("onLog", arguments: ["message": message, "peer": peer, "event": true])
    }

    private func log(_ message: String) {
        if logging { NSLog("[MeshNet] MPC: %@", message) }
    }
}

// MARK: - MCNearbyServiceAdvertiserDelegate

extension MeshConnectivityHandler: MCNearbyServiceAdvertiserDelegate {

    func advertiser(
        _ advertiser: MCNearbyServiceAdvertiser,
        didReceiveInvitationFromPeer peerID: MCPeerID,
        withContext context: Data?,
        invitationHandler: @escaping (Bool, MCSession?) -> Void
    ) {
        DispatchQueue.main.async { [weak self] in
            let name = peerID.displayName
            // An invitation from a peer we still hold a link to means its
            // end is gone (the app restarted): the new link replaces it.
            guard let self = self, self.advertiser != nil,
                  name.hasPrefix(Self.peerPrefix),
                  self.sessions[name] != nil || self.sessions.count < Self.maxLinks else {
                invitationHandler(false, nil)
                return
            }
            // Both invited at once: the first one's invitation counts.
            if self.invited.contains(name), !self.linkedPeers.contains(name),
               self.invitesFirst(name) {
                invitationHandler(false, nil)
                return
            }
            self.linkedPeers.remove(name)
            invitationHandler(true, self.openSession(for: name))
        }
    }

    func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didNotStartAdvertisingPeer error: Error) {
        DispatchQueue.main.async { [weak self] in
            self?.fail("Could not become visible over Wi-Fi: \(error.localizedDescription)")
        }
    }
}

// MARK: - MCNearbyServiceBrowserDelegate

extension MeshConnectivityHandler: MCNearbyServiceBrowserDelegate {

    func browser(
        _ browser: MCNearbyServiceBrowser,
        foundPeer peerID: MCPeerID,
        withDiscoveryInfo info: [String: String]?
    ) {
        let displayName = peerID.displayName
        let peerUserId = info?["userId"] ?? displayName
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.browser != nil,
                  displayName.hasPrefix(Self.peerPrefix), !peerUserId.isEmpty else { return }
            self.peerUserIds[displayName] = peerUserId
            if self.visiblePeers.updateValue(peerID, forKey: displayName) == nil {
                self.event("Seen over Wi-Fi", peer: peerUserId)
            }
            self.failures[displayName] = nil
            self.connect(to: displayName)
            self.invokeFlutter("onPeerDiscovered", arguments: ["id": peerUserId])
        }
    }

    func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {
        let displayName = peerID.displayName
        DispatchQueue.main.async { [weak self] in
            guard let self = self,
                  self.visiblePeers.removeValue(forKey: displayName) != nil else { return }
            self.event("No longer seen over Wi-Fi", peer: self.userId(of: displayName))
        }
    }

    func browser(_ browser: MCNearbyServiceBrowser, didNotStartBrowsingForPeers error: Error) {
        DispatchQueue.main.async { [weak self] in
            self?.fail("Could not look for devices over Wi-Fi: \(error.localizedDescription)")
        }
    }
}

// MARK: - MCSessionDelegate

extension MeshConnectivityHandler: MCSessionDelegate {

    func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {
        let displayName = peerID.displayName
        DispatchQueue.main.async { [weak self] in
            guard let self = self, session === self.sessions[displayName] else { return }
            switch state {
            case .connected:
                self.linkedPeers.insert(displayName)
                self.failures[displayName] = nil
                self.event("Wi-Fi link open", peer: self.userId(of: displayName))
                // Only now can waiting messages go out.
                self.invokeFlutter("onPeerDiscovered", arguments: ["id": self.userId(of: displayName)])
            case .notConnected:
                self.close(session, to: displayName)
            default:
                break
            }
        }
    }

    func session(_ session: MCSession, didReceive data: Data, fromPeer peerID: MCPeerID) {
        // Frames are base64 text; anything larger than a frame can be is junk.
        guard data.count <= 96 * 1024, let message = String(data: data, encoding: .utf8) else {
            return
        }
        DispatchQueue.main.async { [weak self] in
            self?.invokeFlutter("onMessageReceived", arguments: message)
        }
    }

    func session(
        _ session: MCSession,
        didReceive stream: InputStream,
        withName streamName: String,
        fromPeer peerID: MCPeerID
    ) {}

    func session(
        _ session: MCSession,
        didStartReceivingResourceWithName resourceName: String,
        fromPeer peerID: MCPeerID,
        with progress: Progress
    ) {}

    func session(
        _ session: MCSession,
        didFinishReceivingResourceWithName resourceName: String,
        fromPeer peerID: MCPeerID,
        at localURL: URL?,
        withError error: Error?
    ) {}
}
