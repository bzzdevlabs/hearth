import CryptoKit
import Foundation

/// `--remote-selftest`: runs pairing and a channel with both roles in this process (the browser's side written
/// here with CryptoKit, the host's through `RemoteChannels`), prints the derived values for fixed inputs so other
/// implementations can be compared, and exits 0 when every step passed.
enum RemoteSelfTest {
    static func runIfRequested() {
        guard CommandLine.arguments.contains("--remote-selftest") else { return }
        let ok = MainActor.assumeIsolated { run() }
        print(ok ? "remote selftest: ok" : "remote selftest: FAILED")
        fflush(stdout)
        exit(ok ? 0 : 1)
    }

    private static func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }
    private static func bytes(_ range: ClosedRange<UInt8>) -> Data { Data(range) }

    @MainActor
    private static func run() -> Bool {
        var failed = false
        func check(_ ok: Bool, _ step: String) {
            if !ok {
                failed = true
                print("FAILED: \(step)")
            }
        }

        // Fixed inputs.
        let s = bytes(0x00...0x1f)
        guard let browserEph = try? P256.KeyAgreement.PrivateKey(rawRepresentation: Data(repeating: 0x01, count: 32)),
              let hostEph = try? P256.KeyAgreement.PrivateKey(rawRepresentation: Data(repeating: 0x02, count: 32)) else {
            print("FAILED: fixed ephemeral keys")
            return false
        }
        let cnBytes = bytes(0xa0...0xaf)
        let snBytes = bytes(0xb0...0xbf)
        let cn = B64U.encode(cnBytes)
        let epubB = RemoteCrypto.encodedPublicKey(browserEph)
        let name = "Test browser"

        // b64u round trip and strictness.
        check(B64U.decode(B64U.encode(Data([0xfb, 0xff, 0xfe]))) == Data([0xfb, 0xff, 0xfe]), "b64u round trip")
        check(B64U.decode("AA==") == nil && B64U.decode("A+") == nil, "b64u rejects padding and the standard alphabet")

        // Relay addresses: https only, or http on this Mac.
        check(RelayEndpoint.parse("https://Hearth.Example.org/") == .success(RelayEndpoint(origin: "https://hearth.example.org", socketBase: "wss://hearth.example.org")),
              "https relay origin")
        check(RelayEndpoint.parse("http://localhost:8787") == .success(RelayEndpoint(origin: "http://localhost:8787", socketBase: "ws://localhost:8787")),
              "local http relay")
        if case .success = RelayEndpoint.parse("http://hearth.example.org") { check(false, "plain http relay refused") }

        // Host identity: signature verifies, host ID is 22 characters.
        let store = RemoteStore(folder: nil)
        let hostKey = store.hostKey
        let msg = RemoteCrypto.hostAuthMessage(origin: "https://hearth.example.org", hostID: store.hostID, nonce: "bm9uY2U")
        if let sig = try? RemoteCrypto.sign(hostKey, msg), let parsed = try? P256.Signing.ECDSASignature(rawRepresentation: sig) {
            check(sig.count == 64 && hostKey.publicKey.isValidSignature(parsed, for: msg), "host signature")
        } else {
            check(false, "host signature")
        }
        check(store.hostID.count == 22, "host ID length")

        // Host side, with the fixed values injected: device = 16 zero bytes, sn = 0xb0..0xbf.
        let channels = RemoteChannels(store: store)
        var queue: [Data] = [Data(repeating: 0, count: 16), snBytes, snBytes, snBytes, snBytes]
        channels.randomBytes = { n in queue.isEmpty ? RemoteCrypto.randomBytes(n) : queue.removeFirst() }
        channels.makeEphemeral = { hostEph }
        var outbox: [(conn: String, d: [String: Any])] = []
        channels.send = { conn, d in outbox.append((conn, d)) }
        var requests: [[String: Any]] = []
        channels.onRequest = { c, request in
            requests.append(request)
            channels.sendMessage(c, ["re": RemoteJSON.int(request["id"]) ?? -1, "ok": true])
        }
        func last() -> [String: Any] { outbox.last?.d ?? [:] }

        // 6.1 pairing.
        let pairing = channels.createPairing(secret: s)
        let pk = RemoteCrypto.pairingKeys(secret: s)
        check(pairing.keys.pid == pk.pid, "pid")
        let mac1 = RemoteCrypto.hmac(key: pk.kp, RemoteCrypto.pair1Input(pid: pk.pid, epub: epubB, name: name))
        let pair1: [String: Any] = ["k": "pair1", "pid": pk.pid, "epub": epubB, "name": name, "mac": B64U.encode(mac1)]

        var bad = pair1
        bad["mac"] = B64U.encode(Data(repeating: 0, count: 32))
        channels.handle(conn: "c1", d: bad)
        check(last()["code"] as? String == "pairing-failed", "pair1 with a wrong MAC is refused")
        channels.handle(conn: "c1", d: ["k": "pair1", "pid": "nope", "epub": epubB, "name": name, "mac": B64U.encode(mac1)])
        check(last()["code"] as? String == "pairing-unknown", "pair1 with an unknown pid is refused")

        channels.handle(conn: "c1", d: pair1)
        let pair2 = last()
        check(pair2["k"] as? String == "pair2", "pair2 answered")
        let device = pair2["device"] as? String ?? ""
        let epubH = pair2["epub"] as? String ?? ""
        let mac2 = B64U.decode(pair2["mac"] as? String ?? "") ?? Data()
        check(device == "AAAAAAAAAAAAAAAAAAAAAA", "device ID")
        check(RemoteCrypto.hmacValid(key: pk.kp, RemoteCrypto.pair2Input(pid: pk.pid, epubBrowser: epubB, epubHost: epubH, device: device), mac: mac2),
              "browser checks the pair2 MAC")
        guard let hostPub = RemoteCrypto.publicKey(epubH), let zPair = try? RemoteCrypto.ecdh(browserEph, hostPub) else {
            print("FAILED: browser ECDH")
            return false
        }
        let kd = RemoteCrypto.deviceKey(z: zPair, secret: s, device: device, epubBrowser: epubB, epubHost: epubH)
        check(store.device(device)?.key == B64U.encode(kd), "both sides derive the same Kd")
        channels.handle(conn: "c1", d: pair1)
        check(last()["code"] as? String == "pairing-unknown", "a pairing works once")

        // 6.2 channel.
        func openChannel(_ conn: String) -> FrameCipher? {
            channels.handle(conn: conn, d: ["k": "open", "device": device, "epub": epubB, "cn": cn])
            let a = last()
            guard a["k"] as? String == "accept", let e = a["epub"] as? String, let sn = a["sn"] as? String,
                  let cf = (a["cf"] as? String).flatMap(B64U.decode), let pub = RemoteCrypto.publicKey(e),
                  let z = try? RemoteCrypto.ecdh(browserEph, pub),
                  let keys = RemoteCrypto.channelKeys(z: z, kd: kd, device: device, epubBrowser: epubB, epubHost: e, cn: cn, sn: sn),
                  RemoteCrypto.hmacValid(key: keys.kcf, RemoteCrypto.utf8("host"), mac: cf) else { return nil }
            return FrameCipher.browser(keys)
        }
        guard var browser = openChannel("c2") else {
            print("FAILED: open / accept / cf")
            return false
        }
        let hello = Data(#"{"id":1,"op":"hello"}"#.utf8)
        guard let frame0 = try? browser.seal(hello) else {
            print("FAILED: browser seal")
            return false
        }
        channels.handle(conn: "c2", d: frame0)
        check(requests.count == 1 && requests.first?["op"] as? String == "hello", "host decrypts the browser's frame")
        check(channels.authenticatedChannels.count == 1, "channel authenticated after the first frame")
        let reply = last()
        if let plain = browser.open(reply), let o = RemoteJSON.object(plain) {
            check(RemoteJSON.int(o["re"]) == 1 && o["ok"] as? Bool == true, "browser reads the host's answer")
        } else {
            check(false, "browser decrypts the host's frame")
        }
        if let frame1 = try? browser.seal(Data(#"{"id":2,"op":"unwatch"}"#.utf8)) {
            channels.handle(conn: "c2", d: frame1)
            check(requests.count == 2, "second frame accepted")
        }
        channels.handle(conn: "c2", d: frame0)
        check(last()["code"] as? String == "bad-frame" && channels.channels["c2"] == nil, "a replayed counter ends the channel")

        if var b2 = openChannel("c3"), var f = try? b2.seal(hello), var sealed = B64U.decode(f["c"] as? String ?? "") {
            sealed[sealed.startIndex] ^= 0x01
            f["c"] = B64U.encode(sealed)
            channels.handle(conn: "c3", d: f)
            check(last()["code"] as? String == "bad-frame" && channels.channels["c3"] == nil, "a wrong MAC ends the channel")
        } else {
            check(false, "second channel")
        }

        channels.revoke(deviceID: device)
        channels.handle(conn: "c4", d: ["k": "open", "device": device, "epub": epubB, "cn": cn])
        check(last()["code"] as? String == "unknown-device", "a revoked device cannot open a channel")

        // Vectors for the other implementations.
        guard let vz = try? RemoteCrypto.ecdh(hostEph, browserEph.publicKey),
              let v = RemoteCrypto.channelKeys(z: vz, kd: kd, device: device, epubBrowser: epubB, epubHost: epubH, cn: cn, sn: B64U.encode(snBytes)),
              let c0 = try? RemoteCrypto.seal(key: v.c2h, counter: 0, aad: "c2h", plaintext: hello) else {
            print("FAILED: vectors")
            return false
        }
        print("vectors (S = 00..1f, browser scalar = 01*32, host scalar = 02*32, cn = a0..af, sn = b0..bf):")
        print("  pid        \(pk.pid)")
        print("  Kp         \(hex(pk.kp))")
        print("  epub_b     \(epubB)")
        print("  epub_h     \(epubH)")
        print("  device     \(device)")
        print("  pair1 mac  \(hex(mac1))  (name \"\(name)\")")
        print("  pair2 mac  \(hex(mac2))")
        print("  Kd         \(hex(kd))")
        print("  cn         \(cn)")
        print("  sn         \(B64U.encode(snBytes))")
        print("  psk        \(hex(v.psk))")
        print("  th         \(hex(v.th))")
        print("  Kc2h       \(hex(v.c2h))")
        print("  Kh2c       \(hex(v.h2c))")
        print("  Kcf        \(hex(v.kcf))")
        print("  cf         \(hex(v.cf))")
        print("  c (n=0, {\"id\":1,\"op\":\"hello\"}, Kc2h)  \(hex(c0))")
        check(B64U.encode(c0) == frame0["c"] as? String, "vector frame matches the frame sent")
        return !failed
    }
}
