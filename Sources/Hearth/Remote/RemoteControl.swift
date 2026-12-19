import AppKit
import Foundation
import Network
import Observation

/// Where the relay is, from the URL in Settings.
struct RelayEndpoint: Equatable {
    /// `https://host[:port]`, no trailing slash: what the host signs and what links start with.
    let origin: String
    /// `wss://host[:port]`.
    let socketBase: String

    /// Only https, or http on this Mac for tests.
    static func parse(_ text: String) -> Result<RelayEndpoint, RemoteError> {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(RemoteError("Enter the address of the relay.")) }
        guard let c = URLComponents(string: trimmed), let scheme = c.scheme?.lowercased(),
              let host = c.host?.lowercased(), !host.isEmpty, c.user == nil, c.password == nil else {
            return .failure(RemoteError("The relay address is not a valid URL."))
        }
        let local = host == "localhost" || host == "127.0.0.1"
        guard scheme == "https" || (scheme == "http" && local) else {
            return .failure(RemoteError("The relay address must start with https://."))
        }
        var authority = host
        if let port = c.port, !(scheme == "https" && port == 443), !(scheme == "http" && port == 80) {
            authority += ":\(port)"
        }
        return .success(RelayEndpoint(origin: scheme + "://" + authority,
                                      socketBase: (scheme == "https" ? "wss" : "ws") + "://" + authority))
    }
}

struct RemoteError: Error, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
}

/// The connection to the relay (docs/remote-control.md §5): one outbound WebSocket, opened only while signing in,
/// or while signed in with remote control on, and never in offline mode.
@MainActor
@Observable
final class RemoteControl {
    static let shared = RemoteControl()

    enum Phase: Equatable {
        case off, connecting, online
        case error(String)
    }

    struct PairingOffer: Equatable {
        let pid: String
        /// Holds the pairing secret: shown to the user only.
        let link: String
        let expires: Date
        var pairedName: String?
    }

    private(set) var phase: Phase = .off
    /// Sign-in in progress: the code from the relay and when it expires.
    private(set) var linking = false
    private(set) var linkCode: String?
    private(set) var linkExpires: Date?
    private(set) var linkError: String?
    private(set) var connectedDevices: [String] = []
    private(set) var pairing: PairingOffer?

    let store: RemoteStore
    @ObservationIgnored let channels: RemoteChannels
    @ObservationIgnored let api: RemoteAPI

    var account: RemoteAccount? { store.account }
    var devices: [RemoteDevice] { store.devices }
    var hostID: String { store.hostID }

    static let macName: String = Host.current().localizedName ?? ProcessInfo.processInfo.hostName

    // Launch options (testing; never saved).
    @ObservationIgnored private let relayOverride = Automation.value("--relay-url")
    @ObservationIgnored private let linkFile = Automation.value("--remote-link-file")
    @ObservationIgnored private let pairFile = Automation.value("--remote-pair-file")
    @ObservationIgnored private var pairFileWritten = false

    @ObservationIgnored private var started = false
    @ObservationIgnored private var socket: URLSessionWebSocketTask?
    @ObservationIgnored private var endpoint: RelayEndpoint?
    @ObservationIgnored private var ready = false
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var backoff: TimeInterval = 1
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var pingTask: Task<Void, Never>?
    @ObservationIgnored private var linkExpiryTask: Task<Void, Never>?
    @ObservationIgnored private var settingsDebounce: Task<Void, Never>?
    @ObservationIgnored private var lastHeard = Date()
    @ObservationIgnored private var linkOpenedBrowser = false
    @ObservationIgnored private var lastSettings: SettingsKey?
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var networkUp = true
    @ObservationIgnored private let urlSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.httpShouldSetCookies = false
        return URLSession(configuration: config)
    }()

    private struct SettingsKey: Equatable {
        var relay: String
        var enabled: Bool
        var offline: Bool
    }

    private init() {
        store = RemoteStore(folder: AppSettings.supportDirectory)
        channels = RemoteChannels(store: store)
        api = RemoteAPI(channels: channels)
        channels.send = { [weak self] conn, d in self?.sendFrame(["t": "msg", "conn": conn, "d": d]) }
        channels.closeConn = { [weak self] conn in self?.sendFrame(["t": "close", "conn": conn]) }
        channels.onRequest = { [weak self] c, request in self?.api.handle(c, request) }
        channels.onChange = { [weak self] in
            guard let self else { return }
            self.connectedDevices = self.channels.connectedDeviceNames
            self.api.channelsChanged()
        }
        channels.onPaired = { [weak self] pid, name in
            guard let self, self.pairing?.pid == pid else { return }
            self.pairing?.pairedName = name
        }
    }

    // MARK: Settings

    var relayText: String { relayOverride ?? AppSettings.shared.v.relayURL }
    /// `--remote-pair-file` behaves as if remote control were on, for this launch.
    var enabled: Bool { AppSettings.shared.v.remoteEnabled || pairFile != nil }
    var offline: Bool { AppSettings.shared.v.offline }

    private var currentSettings: SettingsKey {
        SettingsKey(relay: relayText, enabled: enabled, offline: offline)
    }

    var relayEndpoint: Result<RelayEndpoint, RemoteError> { RelayEndpoint.parse(relayText) }

    private var wanted: Bool {
        guard !offline, case .success = relayEndpoint else { return false }
        return linking || (store.account != nil && enabled)
    }

    // MARK: Lifecycle

    func start() {
        guard !started else { return }
        started = true
        lastSettings = currentSettings
        observeSettings()
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reconnectNow(dropCurrent: true) }
        }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let up = path.status == .satisfied
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.networkChanged(up: up) }
            }
        }
        monitor.start(queue: .main)
        pathMonitor = monitor
        if linkFile != nil { signIn() }
        reconcile()
    }

    /// Quit: close the socket.
    func shutdown() {
        guard started else { return }
        disconnect()
        pathMonitor?.cancel()
    }

    private func observeSettings() {
        withObservationTracking {
            _ = AppSettings.shared.v
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.settingsChanged()
                    self?.observeSettings()
                }
            }
        }
    }

    private func settingsChanged() {
        let now = currentSettings
        guard now != lastSettings else { return }
        let before = lastSettings
        lastSettings = now
        settingsDebounce?.cancel()
        if now.offline && before?.offline != true {
            // Offline mode drops the connection at once.
            cancelSignIn()
            reconcile()
            return
        }
        settingsDebounce = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled, let self else { return }
            if let current = self.endpoint, case .success(let e) = self.relayEndpoint, e != current {
                self.disconnect()
            }
            self.reconcile()
        }
    }

    private func networkChanged(up: Bool) {
        let wasUp = networkUp
        networkUp = up
        if up && !wasUp { reconnectNow(dropCurrent: false) }
    }

    /// Wake or network back: try now instead of waiting for the backoff.
    private func reconnectNow(dropCurrent: Bool) {
        guard started, wanted else { return }
        if socket != nil {
            guard dropCurrent else { return }
            // After sleep the socket is usually dead without having said so.
            teardown()
        }
        retryTask?.cancel()
        retryTask = nil
        backoff = 1
        connect()
    }

    /// Connects or disconnects to match what is wanted.
    func reconcile() {
        guard started else { return }
        if wanted {
            if socket == nil && retryTask == nil { connect() }
        } else {
            disconnect()
            if !offline, linking || (store.account != nil && enabled), case .failure(let e) = relayEndpoint {
                phase = .error(e.message)
            }
        }
    }

    // MARK: Connection

    private func connect() {
        guard socket == nil, case .success(let e) = relayEndpoint,
              let url = URL(string: e.socketBase + "/api/host/connect?host=" + hostID) else { return }
        generation += 1
        let gen = generation
        endpoint = e
        ready = false
        phase = .connecting
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        let task = urlSession.webSocketTask(with: request)
        task.maximumMessageSize = 1 << 20
        socket = task
        lastHeard = Date()
        task.resume()
        Task { [weak self] in
            while true {
                do {
                    let message = try await task.receive()
                    guard let self, self.generation == gen else { return }
                    self.lastHeard = Date()
                    switch message {
                    case .string(let text): self.received(text)
                    case .data: break
                    @unknown default: break
                    }
                } catch {
                    guard let self, self.generation == gen else { return }
                    self.lost(self.ready ? "Lost the connection to the relay." : "Cannot reach the relay.")
                    return
                }
            }
        }
        pingTask?.cancel()
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard !Task.isCancelled, let self, self.generation == gen else { return }
                if Date().timeIntervalSince(self.lastHeard) > 75 {
                    self.lost("The relay stopped answering.")
                    return
                }
                self.socket?.send(.string("ping")) { _ in }
            }
        }
    }

    /// Closes the socket without retrying.
    private func disconnect() {
        retryTask?.cancel()
        retryTask = nil
        teardown()
        phase = .off
    }

    private func teardown() {
        generation += 1
        pingTask?.cancel()
        pingTask = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        endpoint = nil
        ready = false
        channels.dropAll()
        api.stop()
    }

    /// The connection failed: retry with backoff (1 s → 60 s) while it is still wanted.
    private func lost(_ reason: String) {
        teardown()
        guard wanted else {
            phase = .off
            return
        }
        phase = .error(reason)
        let delay = backoff
        backoff = min(backoff * 2, 60)
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.retryTask = nil
            self.reconcile()
        }
    }

    private func sendFrame(_ object: [String: Any]) {
        guard let socket, let text = RemoteJSON.string(object) else { return }
        socket.send(.string(text)) { _ in }
    }

    // MARK: Relay frames (§5.1)

    private func received(_ text: String) {
        if text == "pong" || text == "ping" { return }
        guard let f = RemoteJSON.object(text), let t = f["t"] as? String else { return }
        if !ready {
            switch t {
            case "challenge": answerChallenge(f)
            case "ready": becameReady(f)
            default: break
            }
            return
        }
        switch t {
        case "ready": becameReady(f)
        case "link-code": gotLinkCode(f)
        case "linked":
            if let a = Self.account(f["account"]) { adopt(a) }
            endSignIn()
            reconcile()
            writePairFileIfAsked()
        case "unlinked":
            forgetAccount()
            reconcile()
        case "msg":
            // Browsers reach the Mac only while signed in with remote control on.
            guard store.account != nil, enabled, let conn = f["conn"] as? String, let d = f["d"] as? [String: Any] else { return }
            channels.handle(conn: conn, d: d)
        case "close":
            if let conn = f["conn"] as? String { channels.connClosed(conn) }
        default:
            break   // "open": nothing to do until the browser speaks.
        }
    }

    private func answerChallenge(_ f: [String: Any]) {
        guard let nonce = f["nonce"] as? String, let e = endpoint else { return }
        let key = store.hostKey
        let id = RemoteCrypto.hostID(publicKey: key.publicKey.x963Representation)
        guard let sig = try? RemoteCrypto.sign(key, RemoteCrypto.hostAuthMessage(origin: e.origin, hostID: id, nonce: nonce)) else {
            lost("Could not sign in to the relay.")
            return
        }
        sendFrame(["t": "auth", "pub": B64U.encode(key.publicKey.x963Representation), "sig": B64U.encode(sig),
                   "name": Self.macName, "version": Updater.currentVersion])
    }

    private func becameReady(_ f: [String: Any]) {
        ready = true
        backoff = 1
        phase = .online
        let linked = (f["linked"] as? Bool) ?? false
        if linked, let a = Self.account(f["account"]) {
            adopt(a)
            if linking { endSignIn() }
        } else if store.account != nil {
            forgetAccount()
        }
        if linking { sendFrame(["t": "link-open"]) }
        reconcile()
        writePairFileIfAsked()
    }

    private static func account(_ value: Any?) -> RemoteAccount? {
        guard let a = value as? [String: Any], let sub = a["sub"] as? String, !sub.isEmpty else { return nil }
        return RemoteAccount(sub: sub, name: a["name"] as? String ?? "", email: a["email"] as? String ?? "", linkedAt: Date())
    }

    /// Stores the account the relay reports. Browsers paired under another account are forgotten.
    private func adopt(_ a: RemoteAccount) {
        if let current = store.account, current.sub == a.sub {
            var updated = a
            updated.linkedAt = current.linkedAt
            store.setAccount(updated)
            return
        }
        if store.account != nil || !store.devices.isEmpty {
            dropAllDevices()
        }
        store.setAccount(a)
        store.log(device: "-", "linked to \(a.email.isEmpty ? a.name : a.email)")
    }

    /// The relay says this Mac is no longer linked: the account and the browsers paired under it go.
    private func forgetAccount() {
        guard store.account != nil else { return }
        store.setAccount(nil)
        dropAllDevices()
        store.log(device: "-", "unlinked by the relay")
    }

    private func dropAllDevices() {
        for d in store.devices { channels.revoke(deviceID: d.id) }
        store.removeAllDevices()
        channels.dropPairings()
        pairing = nil
    }

    // MARK: Signing in (§5.2)

    func signIn() {
        linkError = nil
        if offline {
            linkError = "Offline mode is on."
            return
        }
        if case .failure(let e) = relayEndpoint {
            linkError = e.message
            return
        }
        linking = true
        linkCode = nil
        linkExpires = nil
        linkOpenedBrowser = false
        if ready {
            sendFrame(["t": "link-open"])
        } else {
            reconcile()
        }
    }

    func cancelSignIn() {
        guard linking else { return }
        endSignIn()
        reconcile()
    }

    private func endSignIn() {
        linking = false
        linkCode = nil
        linkExpires = nil
        linkExpiryTask?.cancel()
        linkExpiryTask = nil
    }

    private func gotLinkCode(_ f: [String: Any]) {
        guard linking, let code = f["code"] as? String, let e = endpoint else { return }
        let expires = RemoteJSON.int(f["expires"]).map { Date(timeIntervalSince1970: Double($0) / 1000) } ?? Date().addingTimeInterval(600)
        linkCode = code
        linkExpires = expires
        linkExpiryTask?.cancel()
        linkExpiryTask = Task { [weak self] in
            let wait = max(0, expires.timeIntervalSinceNow)
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled, let self, self.linking else { return }
            self.endSignIn()
            self.linkError = "The code expired. Sign in again."
            self.reconcile()
        }
        guard !linkOpenedBrowser else { return }
        linkOpenedBrowser = true
        var allowed = CharacterSet.alphanumerics
        allowed.insert("-")
        let safeCode = code.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        let link = e.origin + "/link#host=" + hostID + "&code=" + safeCode
        if let linkFile {
            RemoteStore.writePrivate(Data((link + "\n").utf8), to: URL(fileURLWithPath: (linkFile as NSString).expandingTildeInPath))
        } else if let url = URL(string: link) {
            NSWorkspace.shared.open(url)
        }
    }

    /// Forgets the account and every paired browser. Tells the relay first, when it can.
    func signOut() {
        endSignIn()
        let socketNow = ready ? socket : nil
        store.setAccount(nil)
        dropAllDevices()
        store.log(device: "-", "signed out")
        guard let socketNow, let text = RemoteJSON.string(["t": "unlink"]) else {
            reconcile()
            return
        }
        Task { [weak self] in
            try? await socketNow.send(.string(text))
            self?.reconcile()
        }
    }

    // MARK: Browsers

    var canPair: Bool { phase == .online && store.account != nil && enabled }

    func pairBrowser() {
        guard canPair, let e = endpoint else { return }
        if let old = pairing { channels.cancelPairing(pid: old.pid) }
        let p = channels.createPairing()
        let link = e.origin + "/#pair=" + B64U.encode(p.secret) + "&host=" + hostID
        pairing = PairingOffer(pid: p.keys.pid, link: link, expires: p.expires)
    }

    func closePairing() {
        if let p = pairing, p.pairedName == nil { channels.cancelPairing(pid: p.pid) }
        pairing = nil
    }

    func revoke(_ device: RemoteDevice) {
        channels.revoke(deviceID: device.id)
        store.log(device: device.name, "revoked")
    }

    private func writePairFileIfAsked() {
        guard let pairFile, !pairFileWritten, phase == .online, store.account != nil else { return }
        pairBrowser()
        guard let p = pairing else { return }
        pairFileWritten = true
        RemoteStore.writePrivate(Data((p.link + "\n").utf8), to: URL(fileURLWithPath: (pairFile as NSString).expandingTildeInPath))
    }

    /// One line for Settings and the sidebar.
    var statusText: String {
        switch phase {
        case .off: return offline ? "Off while offline mode is on" : "Off"
        case .connecting: return "Connecting…"
        case .online:
            if linking { return "Waiting for the code to be confirmed" }
            return connectedDevices.isEmpty ? "Online" : "Online · " + connectedDevices.joined(separator: ", ") + " connected"
        case .error(let m): return m
        }
    }
}
