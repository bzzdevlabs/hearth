import CryptoKit
import Foundation

/// The end-to-end layer of docs/remote-control.md §6, host side: pairing browsers, opening a channel per relay
/// connection, and the encrypted frames. Nothing here trusts the relay: a request is looked at only once a frame
/// encrypted with keys derived from a paired device key has decrypted.
@MainActor
final class RemoteChannels {
    struct Pairing {
        let secret: Data
        let keys: RemoteCrypto.PairingKeys
        let expires: Date
        var failures = 0
    }

    final class Channel {
        let conn: String
        let deviceID: String
        let deviceName: String
        var cipher: FrameCipher
        /// Set once the first frame from the browser decrypted (only a holder of Kd can produce it).
        var authenticated = false
        var requestTimes: [Date] = []
        // What the API keeps per channel.
        var helloDone = false
        var sessionsFingerprint: Int?
        var watch: RemoteAPI.WatchState?

        init(conn: String, deviceID: String, deviceName: String, cipher: FrameCipher) {
            self.conn = conn
            self.deviceID = deviceID
            self.deviceName = deviceName
            self.cipher = cipher
        }
    }

    static let maxChannels = 8
    static let requestsPerSecond = 20
    static let pairingLifetime: TimeInterval = 600
    static let maxPairingFailures = 5

    let store: RemoteStore
    /// Sends a payload `d` to a browser connection.
    var send: (_ conn: String, _ d: [String: Any]) -> Void = { _, _ in }
    /// Asks the relay to drop a browser connection.
    var closeConn: (_ conn: String) -> Void = { _ in }
    /// A decrypted request from an authenticated channel.
    var onRequest: (_ channel: Channel, _ request: [String: Any]) -> Void = { _, _ in }
    /// The set of authenticated channels changed.
    var onChange: () -> Void = {}
    /// A pairing was used (pid, device name).
    var onPaired: (_ pid: String, _ name: String) -> Void = { _, _ in }
    // Injectable for the self-test's fixed vectors.
    var makeEphemeral: () -> P256.KeyAgreement.PrivateKey = { P256.KeyAgreement.PrivateKey() }
    var randomBytes: (Int) -> Data = { RemoteCrypto.randomBytes($0) }

    private(set) var pairings: [String: Pairing] = [:]
    private(set) var channels: [String: Channel] = [:]

    init(store: RemoteStore) {
        self.store = store
    }

    var authenticatedChannels: [Channel] {
        var out: [Channel] = []
        for c in channels.values where c.authenticated { out.append(c) }
        return out.sorted { $0.conn < $1.conn }
    }

    /// Names of the devices with an authenticated channel, without duplicates.
    var connectedDeviceNames: [String] {
        var names: [String] = []
        for c in authenticatedChannels where !names.contains(c.deviceName) { names.append(c.deviceName) }
        return names
    }

    // MARK: Pairing

    /// A new pairing secret S, valid 10 minutes, usable once.
    func createPairing(secret: Data? = nil) -> Pairing {
        purgeExpired()
        let s = secret ?? randomBytes(32)
        let p = Pairing(secret: s, keys: RemoteCrypto.pairingKeys(secret: s), expires: Date().addingTimeInterval(Self.pairingLifetime))
        pairings[p.keys.pid] = p
        return p
    }

    func cancelPairing(pid: String) { pairings[pid] = nil }

    private func purgeExpired() {
        let now = Date()
        for (pid, p) in pairings where p.expires <= now { pairings[pid] = nil }
    }

    // MARK: Relay events

    /// A `msg` from a browser connection.
    func handle(conn: String, d: [String: Any]) {
        switch d["k"] as? String {
        case "pair1": pair1(conn: conn, d)
        case "open": open(conn: conn, d)
        case "m": frame(conn: conn, d)
        default: fail(conn, "bad-frame")
        }
    }

    /// The relay says this browser went away.
    func connClosed(_ conn: String) {
        guard let c = channels.removeValue(forKey: conn) else { return }
        if c.authenticated { onChange() }
    }

    /// The relay connection is gone: no channel survives it.
    func dropAll() {
        let hadAuthenticated = channels.values.contains { $0.authenticated }
        channels = [:]
        if hadAuthenticated { onChange() }
    }

    /// Forget all pending pairings (sign-out).
    func dropPairings() { pairings = [:] }

    /// Closes the device's channels and deletes its key.
    func revoke(deviceID: String) {
        var changed = false
        for (conn, c) in channels where c.deviceID == deviceID {
            channels[conn] = nil
            send(conn, ["k": "err", "code": "unknown-device"])
            closeConn(conn)
            changed = changed || c.authenticated
        }
        store.removeDevice(deviceID)
        if changed { onChange() }
    }

    /// Encrypts and sends an application message on an authenticated channel.
    func sendMessage(_ channel: Channel, _ object: [String: Any]) {
        guard channels[channel.conn] === channel, let plain = RemoteJSON.data(object), plain.count <= FrameCipher.maxPlaintext,
              let d = try? channel.cipher.seal(plain) else { return }
        send(channel.conn, d)
    }

    // MARK: Steps

    private func fail(_ conn: String, _ code: String) {
        if let c = channels.removeValue(forKey: conn), c.authenticated { onChange() }
        send(conn, ["k": "err", "code": code])
    }

    private func pair1(conn: String, _ d: [String: Any]) {
        purgeExpired()
        guard let pid = d["pid"] as? String, var p = pairings[pid] else {
            send(conn, ["k": "err", "code": "pairing-unknown"])
            return
        }
        guard let epub = d["epub"] as? String, let name = d["name"] as? String, let macText = d["mac"] as? String,
              let mac = B64U.decode(macText),
              RemoteCrypto.hmacValid(key: p.keys.kp, RemoteCrypto.pair1Input(pid: pid, epub: epub, name: name), mac: mac),
              RemoteCrypto.validDeviceName(name),
              let browserKey = RemoteCrypto.publicKey(epub) else {
            p.failures += 1
            pairings[pid] = p.failures >= Self.maxPairingFailures ? nil : p
            send(conn, ["k": "err", "code": "pairing-failed"])
            return
        }
        let eph = makeEphemeral()
        let epubHost = RemoteCrypto.encodedPublicKey(eph)
        let device = B64U.encode(randomBytes(16))
        guard let z = try? RemoteCrypto.ecdh(eph, browserKey) else {
            send(conn, ["k": "err", "code": "pairing-failed"])
            return
        }
        let kd = RemoteCrypto.deviceKey(z: z, secret: p.secret, device: device, epubBrowser: epub, epubHost: epubHost)
        pairings[pid] = nil
        store.addDevice(RemoteDevice(id: device, name: name, key: B64U.encode(kd), createdAt: Date(), lastSeenAt: nil))
        store.log(device: name, "paired")
        let mac2 = RemoteCrypto.hmac(key: p.keys.kp, RemoteCrypto.pair2Input(pid: pid, epubBrowser: epub, epubHost: epubHost, device: device))
        send(conn, ["k": "pair2", "pid": pid, "device": device, "epub": epubHost, "mac": B64U.encode(mac2)])
        onPaired(pid, name)
    }

    private func open(conn: String, _ d: [String: Any]) {
        guard let deviceID = d["device"] as? String, let epub = d["epub"] as? String, let cn = d["cn"] as? String else {
            fail(conn, "bad-frame")
            return
        }
        guard let device = store.device(deviceID), let kd = B64U.decode(device.key), kd.count == 32 else {
            fail(conn, "unknown-device")
            return
        }
        guard let browserKey = RemoteCrypto.publicKey(epub), let cnBytes = B64U.decode(cn), cnBytes.count == 16 else {
            fail(conn, "bad-frame")
            return
        }
        var others = 0
        for c in channels.keys where c != conn { others += 1 }
        guard others < Self.maxChannels else {
            fail(conn, "too-many")
            return
        }
        let eph = makeEphemeral()
        let epubHost = RemoteCrypto.encodedPublicKey(eph)
        let sn = B64U.encode(randomBytes(16))
        guard let z = try? RemoteCrypto.ecdh(eph, browserKey),
              let keys = RemoteCrypto.channelKeys(z: z, kd: kd, device: deviceID, epubBrowser: epub, epubHost: epubHost, cn: cn, sn: sn) else {
            fail(conn, "bad-frame")
            return
        }
        // A new open on the same connection replaces its channel.
        let previous = channels[conn]
        channels[conn] = Channel(conn: conn, deviceID: deviceID, deviceName: device.name, cipher: FrameCipher.host(keys))
        if previous?.authenticated == true { onChange() }
        send(conn, ["k": "accept", "epub": epubHost, "sn": sn, "cf": B64U.encode(keys.cf)])
    }

    private func frame(conn: String, _ d: [String: Any]) {
        guard let c = channels[conn], let plain = c.cipher.open(d), let request = RemoteJSON.object(plain) else {
            fail(conn, "bad-frame")
            return
        }
        if !c.authenticated {
            // The device may have been revoked between `open` and this frame.
            guard store.device(c.deviceID) != nil else {
                fail(conn, "unknown-device")
                return
            }
            c.authenticated = true
            store.markSeen(c.deviceID)
            store.log(device: c.deviceName, "opened a channel")
            onChange()
        }
        let now = Date()
        c.requestTimes = c.requestTimes.filter { now.timeIntervalSince($0) < 1 }
        if c.requestTimes.count >= Self.requestsPerSecond {
            var answer: [String: Any] = ["ok": false, "error": "Too many requests. Try again in a moment."]
            if let id = RemoteJSON.int(request["id"]) { answer["re"] = id }
            sendMessage(c, answer)
            return
        }
        c.requestTimes.append(now)
        onRequest(c, request)
    }
}
