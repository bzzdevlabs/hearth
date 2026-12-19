import CryptoKit
import Foundation
import Observation

struct RemoteAccount: Codable, Equatable {
    var sub: String
    var name: String
    var email: String
    var linkedAt: Date
}

struct RemoteDevice: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    /// Kd, b64u.
    var key: String
    var createdAt: Date
    var lastSeenAt: Date?
}

/// What remote control keeps on disk: `remote.json` (mode 0600) holds the host's private key, the linked account
/// and the paired browsers' device keys. Pending pairings live in memory only.
@MainActor
@Observable
final class RemoteStore {
    private struct FileData: Codable {
        var hostKey: String?
        var account: RemoteAccount?
        var devices: [RemoteDevice] = []
    }

    private(set) var account: RemoteAccount?
    private(set) var devices: [RemoteDevice] = []
    @ObservationIgnored private var hostKeyRaw: Data?
    @ObservationIgnored private let fileURL: URL?
    @ObservationIgnored private let logURL: URL?
    @ObservationIgnored private var pendingSave: Task<Void, Never>?

    /// nil folder: memory only (self-test).
    init(folder: URL?) {
        fileURL = folder?.appendingPathComponent("remote.json")
        logURL = folder?.appendingPathComponent("remote.log")
        guard let fileURL, let data = try? Data(contentsOf: fileURL) else { return }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        guard let f = try? dec.decode(FileData.self, from: data) else { return }
        account = f.account
        devices = f.devices
        hostKeyRaw = f.hostKey.flatMap(B64U.decode)
        // Tighten the mode of a file written by an older build or copied in.
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }

    // MARK: Host key

    var hostKey: P256.Signing.PrivateKey {
        if let raw = hostKeyRaw, let k = try? P256.Signing.PrivateKey(rawRepresentation: raw) { return k }
        let k = P256.Signing.PrivateKey()
        hostKeyRaw = k.rawRepresentation
        saveNow()
        return k
    }

    var hostPublicKey: Data { hostKey.publicKey.x963Representation }
    var hostID: String { RemoteCrypto.hostID(publicKey: hostPublicKey) }

    // MARK: Account and devices

    func setAccount(_ a: RemoteAccount?) {
        guard a != account else { return }
        account = a
        saveNow()
    }

    func device(_ id: String) -> RemoteDevice? { devices.first { $0.id == id } }

    func addDevice(_ d: RemoteDevice) {
        devices.removeAll { $0.id == d.id }
        devices.append(d)
        saveNow()
    }

    func removeDevice(_ id: String) {
        devices.removeAll { $0.id == id }
        saveNow()
    }

    func removeAllDevices() {
        guard !devices.isEmpty else { return }
        devices = []
        saveNow()
    }

    func markSeen(_ id: String) {
        guard let i = devices.firstIndex(where: { $0.id == id }) else { return }
        devices[i].lastSeenAt = Date()
        scheduleSave()
    }

    // MARK: Persistence

    private func scheduleSave() {
        pendingSave?.cancel()
        pendingSave = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }

    func saveNow() {
        pendingSave?.cancel()
        pendingSave = nil
        guard let fileURL else { return }
        let f = FileData(hostKey: hostKeyRaw.map(B64U.encode), account: account, devices: devices)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        guard let data = try? enc.encode(f) else { return }
        Self.writePrivate(data, to: fileURL)
    }

    /// Atomic write of a file only the owner can read: a temporary file is created with mode 0600 (never wider,
    /// whatever the umask), filled, synced, then renamed over the target.
    nonisolated static func writePrivate(_ data: Data, to url: URL) {
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        var ok = fchmod(fd, 0o600) == 0
        if ok {
            ok = data.withUnsafeBytes { buf -> Bool in
                var offset = 0
                while offset < buf.count {
                    let n = write(fd, buf.baseAddress! + offset, buf.count - offset)
                    if n <= 0 { return false }
                    offset += n
                }
                return true
            }
        }
        if ok { ok = fsync(fd) == 0 }
        close(fd)
        if ok, rename(tmp.path, url.path) == 0 { return }
        unlink(tmp.path)
    }

    // MARK: Log

    /// One line per remote event. Never holds secrets or message text.
    func log(device: String, _ what: String) {
        guard let logURL else { return }
        let clean = { (s: String) -> String in
            s.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\t", with: " ")
        }
        let line = ISO8601DateFormatter().string(from: Date()) + "\t" + clean(device) + "\t" + clean(what) + "\n"
        let fm = FileManager.default
        if let size = (try? fm.attributesOfItem(atPath: logURL.path))?[.size] as? NSNumber, size.intValue > 1_000_000 {
            let old = logURL.appendingPathExtension("1")
            try? fm.removeItem(at: old)
            try? fm.moveItem(at: logURL, to: old)
        }
        let fd = open(logURL.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        let bytes = Array(line.utf8)
        _ = bytes.withUnsafeBytes { write(fd, $0.baseAddress!, $0.count) }
        close(fd)
    }
}
