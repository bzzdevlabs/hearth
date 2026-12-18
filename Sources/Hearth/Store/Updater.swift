import AppKit
import CryptoKit
import Foundation
import Observation
import SwiftUI

/// A published release with a download for this Mac.
struct AppRelease: Equatable, Sendable {
    var version: String
    var notes: String
    var page: URL
    var asset: URL
    var assetName: String
    var size: Int64
    /// "sha256:<hex>" as reported by GitHub for the asset, when present.
    var digest: String?
    /// The release's SHA256SUMS.txt.
    var checksums: URL?
}

/// Looks for a newer release on GitHub, asks before installing it, and replaces the app once approved.
///
/// Nothing is installed without the user's yes. A download is used only if its SHA-256 matches the
/// one published with the release, the disk image holds a Hearth app with an intact signature, and
/// its bundle identifier and version are the expected ones.
@MainActor
@Observable
final class Updater {
    static let shared = Updater()
    nonisolated static let repository = "bzzdevlabs/hearth"

    enum Phase: Equatable {
        case idle, checking, upToDate
        case available(AppRelease)
        case downloading(AppRelease)
        case installing(AppRelease)
        case failed(String)
    }

    var phase: Phase = .idle
    var lastChecked: Date? = UserDefaults.standard.object(forKey: "updateLastCheck") as? Date

    /// Version of the running app (`--fake-version` overrides it, to test the update path).
    static let currentVersion: String = Automation.value("--fake-version")
        ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0"

    nonisolated static var architecture: String {
        #if arch(arm64)
        return "arm64"
        #else
        return "x86_64"
        #endif
    }

    private var busy: Bool {
        switch phase {
        case .checking, .downloading, .installing: return true
        default: return false
        }
    }

    // MARK: Checking

    /// Called at launch and every few hours: checks at most once a day, when automatic checks are on.
    func checkIfDue() async {
        if Automation.flag("--update-check") { return await check() }
        guard AppSettings.shared.v.autoUpdateCheck, !AppSettings.shared.v.offline, Bundle.main.bundleURL.pathExtension == "app" else { return }
        if let last = lastChecked, Date().timeIntervalSince(last) < 20 * 3600 { return }
        await check()
    }

    func check(userInitiated: Bool = false) async {
        guard !busy else { return }
        let previous = phase
        phase = .checking
        do {
            let release = try await Self.fetchLatest()
            lastChecked = Date()
            UserDefaults.standard.set(lastChecked, forKey: "updateLastCheck")
            guard let release, Self.isNewer(release.version, than: Self.currentVersion) else {
                phase = .upToDate
                if userInitiated {
                    await inform("Hearth is up to date", "Version \(Self.currentVersion) is the latest release.")
                }
                return
            }
            phase = .available(release)
            if Automation.flag("--update-install") { return await install(release) }
            if userInitiated || UserDefaults.standard.string(forKey: "updateSkippedVersion") != release.version {
                await prompt(release)
            }
        } catch {
            let message = (error as? UpdateError)?.message ?? error.localizedDescription
            if userInitiated {
                phase = .failed(message)
                await inform("Could not check for updates", message)
            } else {
                // A background check that fails (offline, rate limit) stays quiet.
                if case .available = previous { phase = previous } else { phase = .idle }
            }
        }
    }

    /// "0.10.1" > "0.9". A pre-release suffix ("-beta1") is ignored; GitHub's "latest" never is one.
    static func isNewer(_ a: String, than b: String) -> Bool {
        func parts(_ v: String) -> [Int] {
            let core = v.split(separator: "-").first.map(String.init) ?? v
            return core.split(separator: ".").map { Int($0.filter(\.isNumber)) ?? 0 }
        }
        let x = parts(a), y = parts(b)
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }

    nonisolated private static func fetchLatest() async throws -> AppRelease? {
        var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("Hearth", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 20
        req.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 404 { return nil }   // no release published yet
        guard status == 200 else { throw UpdateError("GitHub answered with status \(status).") }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String else { throw UpdateError("The release information could not be read.") }
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        let assets = (json["assets"] as? [[String: Any]]) ?? []
        func asset(_ name: String) -> [String: Any]? { assets.first { ($0["name"] as? String) == name } }
        let name = "Hearth-\(version)-\(architecture).dmg"
        guard let dmg = asset(name), let link = (dmg["browser_download_url"] as? String).flatMap(URL.init(string:)),
              link.scheme == "https" else {
            throw UpdateError("Release \(version) has no download for this Mac (\(architecture)).")
        }
        let sums = (asset("SHA256SUMS.txt")?["browser_download_url"] as? String).flatMap(URL.init(string:))
        let page = (json["html_url"] as? String).flatMap(URL.init(string:))
            ?? URL(string: "https://github.com/\(repository)/releases")!
        return AppRelease(version: version, notes: (json["body"] as? String) ?? "", page: page, asset: link, assetName: name,
                          size: (dmg["size"] as? NSNumber)?.int64Value ?? 0, digest: dmg["digest"] as? String, checksums: sums)
    }

    // MARK: Asking

    private var window: NSWindow? {
        NSApp.mainWindow ?? NSApp.keyWindow ?? NSApp.windows.first { $0.isVisible && $0.frame.width > 400 }
    }

    private func inform(_ title: String, _ text: String) async {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        if let window { _ = await alert.beginSheetModal(for: window) } else { alert.runModal() }
    }

    /// Ask whether to install. Declining keeps the offer in the sidebar; skipping silences this version.
    func prompt(_ release: AppRelease) async {
        let working = SessionStore.shared.sessions.filter(\.isBusy).count
        let alert = NSAlert()
        alert.messageText = "Hearth \(release.version) is available"
        var text = "You have \(Self.currentVersion). Hearth downloads the update"
        if release.size > 0 { text += " (\(ByteCountFormatter.string(fromByteCount: release.size, countStyle: .file)))" }
        text += ", checks it against the published checksum, installs it and reopens."
        if working > 0 {
            text += "\n\n\(working == 1 ? "One session is" : "\(working) sessions are") working and will be stopped."
        }
        // Release notes are Markdown; an alert shows plain text.
        let notes = release.notes.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "## ", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !notes.isEmpty { text += "\n\nWhat is new:\n" + String(notes.prefix(600)) }
        alert.informativeText = text
        alert.addButton(withTitle: "Install and Reopen")
        alert.addButton(withTitle: "Later")
        alert.addButton(withTitle: "Skip This Version")
        let answer: NSApplication.ModalResponse
        if let window { answer = await alert.beginSheetModal(for: window) } else { answer = alert.runModal() }
        switch answer {
        case .alertFirstButtonReturn: await install(release)
        case .alertThirdButtonReturn: UserDefaults.standard.set(release.version, forKey: "updateSkippedVersion")
        default: break
        }
    }

    // MARK: Installing

    func install(_ release: AppRelease) async {
        guard !busy else { return }
        let bundle = Bundle.main.bundleURL
        let fm = FileManager.default
        guard bundle.pathExtension == "app" else {
            return phase = .failed("This copy of Hearth is not an app bundle, so it cannot replace itself.")
        }
        guard !bundle.path.contains("/AppTranslocation/") else {
            return phase = .failed("Move Hearth to the Applications folder, open it from there, then update.")
        }
        guard fm.isWritableFile(atPath: bundle.deletingLastPathComponent().path), fm.isWritableFile(atPath: bundle.path) else {
            NSWorkspace.shared.open(release.page)
            return phase = .failed("Hearth may not change \(bundle.deletingLastPathComponent().path). The release page is open: install the update from there.")
        }
        phase = .downloading(release)
        let bundleID = Bundle.main.bundleIdentifier ?? "local.hearth.app"
        do {
            let staged = try await Task.detached(priority: .userInitiated) {
                try await Self.downloadAndStage(release, bundleID: bundleID)
            }.value
            phase = .installing(release)
            try Self.startSwap(staged: staged, target: bundle)
            UserDefaults.standard.removeObject(forKey: "updateSkippedVersion")
            NSApp.terminate(nil)
        } catch {
            phase = .failed((error as? UpdateError)?.message ?? error.localizedDescription)
        }
    }

    /// Download the disk image, verify it, and copy the app it holds to a staging folder.
    nonisolated private static func downloadAndStage(_ release: AppRelease, bundleID: String) async throws -> URL {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("HearthUpdate-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        var keep = false
        defer { if !keep { try? fm.removeItem(at: work) } }

        var req = URLRequest(url: release.asset)
        req.setValue("Hearth", forHTTPHeaderField: "User-Agent")
        let (temp, response) = try await URLSession.shared.download(for: req)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw UpdateError("The download failed.") }
        let dmg = work.appendingPathComponent(release.assetName)
        try fm.moveItem(at: temp, to: dmg)

        // Checksum: the published SHA256SUMS.txt and, when GitHub reports one, the asset's own digest.
        let actual = SHA256.hash(data: try Data(contentsOf: dmg, options: .mappedIfSafe)).map { String(format: "%02x", $0) }.joined()
        var expected: [String] = []
        if let d = release.digest?.lowercased(), d.hasPrefix("sha256:") { expected.append(String(d.dropFirst(7))) }
        if let url = release.checksums {
            var sumsRequest = URLRequest(url: url)
            sumsRequest.setValue("Hearth", forHTTPHeaderField: "User-Agent")
            let (data, _) = try await URLSession.shared.data(for: sumsRequest)
            for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
                let fields = line.split(separator: " ", omittingEmptySubsequences: true)
                if fields.count >= 2, fields.last.map({ $0.trimmingCharacters(in: CharacterSet(charactersIn: "*")) }) == release.assetName {
                    expected.append(fields[0].lowercased())
                }
            }
        }
        guard !expected.isEmpty else { throw UpdateError("The release publishes no checksum for \(release.assetName); not installing it.") }
        guard expected.allSatisfy({ $0 == actual }) else { throw UpdateError("The download does not match the published checksum; not installing it.") }

        // Mount, check the app inside, copy it out.
        let mount = work.appendingPathComponent("mount", isDirectory: true)
        try fm.createDirectory(at: mount, withIntermediateDirectories: true)
        try run("/usr/bin/hdiutil", ["attach", "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mount.path, dmg.path],
                failure: "The disk image could not be opened.")
        defer { _ = try? run("/usr/bin/hdiutil", ["detach", mount.path, "-force"], failure: "") }
        let app = mount.appendingPathComponent("Hearth.app", isDirectory: true)
        guard let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) else {
            throw UpdateError("The disk image holds no Hearth app.")
        }
        guard info["CFBundleIdentifier"] as? String == bundleID, info["CFBundleShortVersionString"] as? String == release.version else {
            throw UpdateError("The app in the download is not Hearth \(release.version); not installing it.")
        }
        try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path], failure: "The downloaded app's signature is broken; not installing it.")
        let staged = work.appendingPathComponent("Hearth.app", isDirectory: true)
        try run("/usr/bin/ditto", [app.path, staged.path], failure: "The update could not be copied.")
        keep = true
        return staged
    }

    @discardableResult
    nonisolated private static func run(_ tool: String, _ arguments: [String], failure: String) throws -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = arguments
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        if p.terminationStatus != 0 { throw UpdateError(failure) }
        return p.terminationStatus
    }

    /// Start the helper that waits for this process to quit, swaps the bundles (putting the old one
    /// back if the copy fails) and opens the new app.
    @MainActor private static func startSwap(staged: URL, target: URL) throws {
        let work = staged.deletingLastPathComponent()
        let script = work.appendingPathComponent("swap.sh")
        let text = """
        #!/bin/sh
        pid="$1"; staged="$2"; target="$3"; work="$4"
        i=0
        while kill -0 "$pid" 2>/dev/null; do
          i=$((i+1))
          if [ "$i" -gt 300 ]; then exit 1; fi
          sleep 0.2
        done
        old="$target.previous"
        rm -rf "$old"
        if mv "$target" "$old"; then
          if /usr/bin/ditto "$staged" "$target"; then
            rm -rf "$old"
          else
            rm -rf "$target"
            mv "$old" "$target"
          fi
        fi
        if [ "$5" != "no-reopen" ]; then /usr/bin/open "$target"; fi
        rm -rf "$work"

        """
        try text.write(to: script, atomically: true, encoding: .utf8)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = [script.path, String(ProcessInfo.processInfo.processIdentifier), staged.path, target.path, work.path,
                       Automation.flag("--update-no-reopen") ? "no-reopen" : "reopen"]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
    }
}

struct UpdateError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

// MARK: - Sidebar banner

/// The update offer and its progress, shown at the foot of the sidebar while there is something to say.
struct UpdateBanner: View {
    private var updater: Updater { Updater.shared }

    var body: some View {
        switch updater.phase {
        case .available(let release):
            row(icon: "arrow.down.circle.fill", tint: .accentColor,
                title: "Hearth \(release.version) is available", detail: "You have \(Updater.currentVersion)") {
                Button("Install") { Task { await updater.prompt(release) } }.controlSize(.small)
            }
        case .downloading(let release):
            row(icon: nil, tint: .secondary, title: "Downloading Hearth \(release.version)…", detail: "Checking it before installing") { EmptyView() }
        case .installing(let release):
            row(icon: nil, tint: .secondary, title: "Installing Hearth \(release.version)…", detail: "Hearth reopens in a moment") { EmptyView() }
        case .failed(let message):
            row(icon: "exclamationmark.triangle.fill", tint: .orange, title: "Update not installed", detail: message) {
                Button("Dismiss") { updater.phase = .idle }.controlSize(.small)
            }
        case .idle, .checking, .upToDate:
            EmptyView()
        }
    }

    private func row<Trailing: View>(icon: String?, tint: Color, title: String, detail: String,
                                     @ViewBuilder trailing: () -> Trailing) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider()
            HStack(alignment: .top, spacing: 8) {
                if let icon {
                    Image(systemName: icon).foregroundStyle(tint)
                } else {
                    ProgressView().controlSize(.small).scaleEffect(0.75).frame(width: 16, height: 16)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.callout.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                    Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    trailing().padding(.top, 2)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }
}
