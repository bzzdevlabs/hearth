import CryptoKit
import Foundation

/// base64url without padding (docs/remote-control.md §2).
enum B64U {
    static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Strict: only the base64url alphabet, no padding, no whitespace.
    static func decode(_ string: String) -> Data? {
        var s = ""
        s.reserveCapacity(string.utf8.count + 3)
        for u in string.utf8 {
            switch u {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "0")...UInt8(ascii: "9"):
                s.unicodeScalars.append(Unicode.Scalar(u))
            case UInt8(ascii: "-"): s.append("+")
            case UInt8(ascii: "_"): s.append("/")
            default: return nil
            }
        }
        if s.count % 4 == 1 { return nil }
        while s.count % 4 != 0 { s.append("=") }
        return Data(base64Encoded: s)
    }
}

enum RemoteCryptoError: Error { case badKey, badInput, authentication }

/// The primitives and key schedules of docs/remote-control.md §2, §3 and §6, as pure functions so they can be
/// checked against fixed vectors (see RemoteSelfTest).
enum RemoteCrypto {
    static func utf8(_ s: String) -> Data { Data(s.utf8) }

    static func sha256(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    static func hkdf(ikm: Data, salt: Data, info: Data, count: Int) -> Data {
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: ikm), salt: salt, info: info, outputByteCount: count)
        return key.withUnsafeBytes { Data($0) }
    }

    static func hmac(key: Data, _ message: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: key)))
    }

    /// Constant-time check (CryptoKit compares in constant time).
    static func hmacValid(key: Data, _ message: Data, mac: Data) -> Bool {
        guard mac.count == 32 else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: message, using: SymmetricKey(data: key))
    }

    // MARK: ECDH

    /// A public key as it travels: b64u of the 65-byte uncompressed point.
    static func publicKey(_ b64: String) -> P256.KeyAgreement.PublicKey? {
        guard let raw = B64U.decode(b64), raw.count == 65, raw.first == 0x04 else { return nil }
        return try? P256.KeyAgreement.PublicKey(x963Representation: raw)
    }

    static func encodedPublicKey(_ key: P256.KeyAgreement.PrivateKey) -> String {
        B64U.encode(key.publicKey.x963Representation)
    }

    /// Z: the 32-byte X coordinate of the shared point.
    static func ecdh(_ privateKey: P256.KeyAgreement.PrivateKey, _ peer: P256.KeyAgreement.PublicKey) throws -> Data {
        let secret = try privateKey.sharedSecretFromKeyAgreement(with: peer)
        return secret.withUnsafeBytes { Data($0) }
    }

    // MARK: AEAD (§6.3)

    /// 4 zero bytes ‖ counter, 8 bytes big-endian.
    static func nonce(_ counter: UInt64) -> Data {
        var d = Data(count: 4)
        var be = counter.bigEndian
        withUnsafeBytes(of: &be) { d.append(contentsOf: $0) }
        return d
    }

    /// Returns ciphertext ‖ tag.
    static func seal(key: Data, counter: UInt64, aad: String, plaintext: Data) throws -> Data {
        let box = try AES.GCM.seal(plaintext, using: SymmetricKey(data: key), nonce: AES.GCM.Nonce(data: nonce(counter)),
                                   authenticating: utf8(aad))
        return box.ciphertext + box.tag
    }

    static func open(key: Data, counter: UInt64, aad: String, sealed: Data) throws -> Data {
        guard sealed.count >= 16 else { throw RemoteCryptoError.badInput }
        let ct = sealed.prefix(sealed.count - 16)
        let tag = sealed.suffix(16)
        let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonce(counter)), ciphertext: ct, tag: tag)
        do {
            return try AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: utf8(aad))
        } catch {
            throw RemoteCryptoError.authentication
        }
    }

    // MARK: Host identity (§3, §5.1)

    /// b64u(SHA-256(pub)[0..16]), pub = the 65-byte uncompressed point.
    static func hostID(publicKey x963: Data) -> String {
        B64U.encode(sha256(x963).prefix(16))
    }

    static func hostAuthMessage(origin: String, hostID: String, nonce: String) -> Data {
        utf8("hearth host auth\n" + origin + "\n" + hostID + "\n" + nonce)
    }

    /// ECDSA P-256 / SHA-256, 64-byte r ‖ s.
    static func sign(_ key: P256.Signing.PrivateKey, _ message: Data) throws -> Data {
        try key.signature(for: message).rawRepresentation
    }

    // MARK: Pairing (§6.1)

    struct PairingKeys {
        let pid: String
        let kp: Data
    }

    static func pairingKeys(secret s: Data) -> PairingKeys {
        let pid = B64U.encode(sha256(utf8("hearth pair id\n") + s).prefix(16))
        let kp = hkdf(ikm: s, salt: utf8("hearth-v1"), info: utf8("pair mac"), count: 32)
        return PairingKeys(pid: pid, kp: kp)
    }

    static func pair1Input(pid: String, epub: String, name: String) -> Data {
        utf8("pair1\n" + pid + "\n" + epub + "\n" + name)
    }

    static func pair2Input(pid: String, epubBrowser: String, epubHost: String, device: String) -> Data {
        utf8("pair2\n" + pid + "\n" + epubBrowser + "\n" + epubHost + "\n" + device)
    }

    static func deviceKey(z: Data, secret s: Data, device: String, epubBrowser: String, epubHost: String) -> Data {
        hkdf(ikm: z, salt: s, info: utf8("device key\n" + device + "\n" + epubBrowser + "\n" + epubHost), count: 32)
    }

    /// 1–64 characters (counted as Unicode scalars, so anything a browser counts as ≤ 64 UTF-16 units passes), no control characters.
    static func validDeviceName(_ name: String) -> Bool {
        let scalars = name.unicodeScalars
        guard !scalars.isEmpty, scalars.count <= 64 else { return false }
        for u in scalars where u.properties.generalCategory == .control { return false }
        return true
    }

    // MARK: Channel (§6.2)

    struct ChannelKeys {
        let psk: Data
        let th: Data
        let c2h: Data
        let h2c: Data
        let kcf: Data
        /// HMAC(Kcf, "host").
        let cf: Data
    }

    /// `cn` and `sn` are the b64u strings as sent; their decoded bytes form the psk salt.
    static func channelKeys(z: Data, kd: Data, device: String, epubBrowser: String, epubHost: String, cn: String, sn: String) -> ChannelKeys? {
        guard let cnBytes = B64U.decode(cn), let snBytes = B64U.decode(sn) else { return nil }
        let psk = hkdf(ikm: kd, salt: cnBytes + snBytes, info: utf8("channel psk"), count: 32)
        let th = sha256(utf8("hearth channel\n" + device + "\n" + epubBrowser + "\n" + epubHost + "\n" + cn + "\n" + sn))
        let okm = hkdf(ikm: z + psk, salt: th, info: utf8("channel keys"), count: 96)
        let kcf = Data(okm[okm.startIndex + 64 ..< okm.startIndex + 96])
        return ChannelKeys(psk: psk, th: th,
                           c2h: Data(okm[okm.startIndex ..< okm.startIndex + 32]),
                           h2c: Data(okm[okm.startIndex + 32 ..< okm.startIndex + 64]),
                           kcf: kcf, cf: hmac(key: kcf, utf8("host")))
    }

    static func randomBytes(_ n: Int) -> Data {
        var d = Data(count: n)
        let status = d.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, n, $0.baseAddress!) }
        precondition(status == errSecSuccess, "no randomness")
        return d
    }
}

/// One direction pair of an encrypted channel, with strict counters (§6.3).
struct FrameCipher {
    let sendKey: Data
    let receiveKey: Data
    let sendAAD: String
    let receiveAAD: String
    private(set) var sendCounter: UInt64 = 0
    private(set) var receiveCounter: UInt64 = 0

    static let maxPlaintext = 256 * 1024

    static func host(_ k: RemoteCrypto.ChannelKeys) -> FrameCipher {
        FrameCipher(sendKey: k.h2c, receiveKey: k.c2h, sendAAD: "h2c", receiveAAD: "c2h")
    }

    static func browser(_ k: RemoteCrypto.ChannelKeys) -> FrameCipher {
        FrameCipher(sendKey: k.c2h, receiveKey: k.h2c, sendAAD: "c2h", receiveAAD: "h2c")
    }

    init(sendKey: Data, receiveKey: Data, sendAAD: String, receiveAAD: String) {
        self.sendKey = sendKey
        self.receiveKey = receiveKey
        self.sendAAD = sendAAD
        self.receiveAAD = receiveAAD
    }

    /// The `d` of an `m` frame.
    mutating func seal(_ plaintext: Data) throws -> [String: Any] {
        let n = sendCounter
        let sealed = try RemoteCrypto.seal(key: sendKey, counter: n, aad: sendAAD, plaintext: plaintext)
        sendCounter += 1
        return ["k": "m", "n": NSNumber(value: n), "c": B64U.encode(sealed)]
    }

    /// nil when the counter is not the next expected one or the frame does not authenticate. The counter only
    /// advances on success; the caller ends the channel on failure anyway.
    mutating func open(_ d: [String: Any]) -> Data? {
        guard let n = RemoteJSON.uint(d["n"]), n == receiveCounter,
              let c = d["c"] as? String, let sealed = B64U.decode(c),
              sealed.count <= Self.maxPlaintext + 16,
              let plain = try? RemoteCrypto.open(key: receiveKey, counter: n, aad: receiveAAD, sealed: sealed) else { return nil }
        receiveCounter += 1
        return plain
    }
}

/// JSON helpers for the frames, which are handled as dictionaries.
enum RemoteJSON {
    static func object(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func object(_ text: String) -> [String: Any]? { object(Data(text.utf8)) }

    static func data(_ object: [String: Any]) -> Data? {
        try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
    }

    static func string(_ object: [String: Any]) -> String? {
        data(object).map { String(decoding: $0, as: UTF8.self) }
    }

    /// A non-negative integer (not a Bool, not a fraction).
    static func uint(_ value: Any?) -> UInt64? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let d = n.doubleValue
        guard d >= 0, d <= 9_007_199_254_740_991, d.rounded() == d else { return nil }
        return UInt64(d)
    }

    static func int(_ value: Any?) -> Int? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let d = n.doubleValue
        guard abs(d) <= 9_007_199_254_740_991, d.rounded() == d else { return nil }
        return Int(d)
    }
}
