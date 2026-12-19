import AppKit
import SwiftUI

/// Entry point. `Hearth plugin …` is a command line tool and must finish before any window or Dock icon exists.
@main
enum Launcher {
    static func main() {
        RemoteSelfTest.runIfRequested()
        PluginCLI.runIfRequested()
        HearthApp.main()
    }
}

struct HearthApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("Hearth", id: "main") {
            RootView()
                .frame(minWidth: 860, minHeight: 540)
        }
        .defaultSize(width: 1280, height: 820)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Session") { SessionStore.shared.newSessionLikeSelected() }
                    .keyboardShortcut("n")
            }
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { Task { await Updater.shared.check(userInitiated: true) } }
            }
            CommandMenu("Session") {
                Button("Stop") { SessionStore.shared.selected?.stop() }
                    .keyboardShortcut(".", modifiers: .command)
                Button("Toggle Files") { Self.toggle(.files) }
                    .keyboardShortcut("f", modifiers: [.command, .shift])
                Button("Toggle Browser") { Self.toggle(.browser) }
                    .keyboardShortcut("b", modifiers: [.command, .shift])
                Button("Toggle Tasks") { Self.toggle(.tasks) }
                    .keyboardShortcut("t", modifiers: [.command, .shift])
                Button("Toggle Environment") { Self.toggle(.environment) }
                    .keyboardShortcut("e", modifiers: [.command, .shift])
                Divider()
                ModelsMenuButton()
            }
        }

        Window("Models", id: "models") {
            ModelManagerView()
                .frame(minWidth: 640, minHeight: 480)
        }
        .defaultSize(width: 820, height: 640)

        Settings {
            SettingsView()
        }
    }
}

extension HearthApp {
    @MainActor static func toggle(_ tab: WorkspaceTab) {
        guard let s = SessionStore.shared.selected else { return }
        s.setShown(tab, !s.isShown(tab))
    }
}

private struct ModelsMenuButton: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("Models…") { openWindow(id: "models") }
            .keyboardShortcut("m", modifiers: [.command, .shift])
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var termSource: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Automation.printModelNameAndExit()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        // Quit cleanly on SIGTERM too, so an Ollama server started by the app never outlives it.
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { NSApp.terminate(nil) }
        source.resume()
        termSource = source
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        for s in SessionStore.shared.sessions { s.stop() }
        SessionStore.shared.saveAllNow()
        AppSettings.shared.save()
        OMLXServer.shared.stopIfOwned()
        MCPManager.shared.stopAll()
        RemoteControl.shared.shutdown()
        // A helper model pinned in an Ollama that Hearth did not start would otherwise stay loaded for ever.
        if !OllamaServer.shared.startedByApp { OllamaClient.shared.unloadNow(ChatRequest.pinned) }
        OllamaServer.shared.stopIfOwned()
    }
}

/// Start-up: make sure Ollama is reachable, load models, pick sensible defaults.
@MainActor
enum AppBoot {
    static func run() async {
        let store = ModelStore.shared
        await store.bootstrap()
        applyDefaults()
    }

    /// Choose a default model when none is set (or the saved one is gone) and repair sessions without a model.
    static func applyDefaults() {
        let store = ModelStore.shared
        let settings = AppSettings.shared
        // A cloud model is never chosen for the user: only local models are candidates.
        let installed = store.installed.filter { !MistralClient.isMistral($0.name) }
        guard !installed.isEmpty else { return }

        if settings.v.defaultModel.isEmpty || (!store.isInstalled(settings.v.defaultModel) && !MistralClient.isMistral(settings.v.defaultModel)) {
            let withTools = installed.filter { store.detailsByName[$0.name]?.supportsTools ?? true }
            let pool = withTools.isEmpty ? installed : withTools
            settings.v.defaultModel = pool.first { $0.name == ModelCatalog.defaultMain }?.name
                ?? pool.max { $0.size < $1.size }?.name ?? ""
        }
        // A helper model is loaded next to the main one. Only pick one automatically when the
        // main model leaves room for it (main model no larger than half of the Mac's memory).
        let mainBytes = installed.first { $0.name == settings.v.defaultModel }?.size ?? 0
        let roomForHelper = Double(mainBytes) / 1_073_741_824 <= Double(ModelCatalog.machineMemoryGB) / 2
        if settings.v.utilityModel.isEmpty, roomForHelper, store.isInstalled(ModelCatalog.defaultSmall),
           settings.v.defaultModel != ModelCatalog.defaultSmall {
            settings.v.utilityModel = ModelCatalog.defaultSmall
        }
        // Sessions whose model is gone (deleted, or its server is not there) continue on the default model.
        if store.isInstalled(settings.v.defaultModel) {
            // A Mistral session keeps its model while offline or without a key: it says why it cannot send instead.
            for s in SessionStore.shared.sessions where s.model.isEmpty || (!store.isInstalled(s.model) && !s.isBusy && !MistralClient.isMistral(s.model)) {
                s.model = settings.v.defaultModel
            }
        }
        settings.save()
    }
}

enum ImageUtil {
    /// Load an image file, downscale to fit `maxSide`, return base64 JPEG.
    static func base64JPEG(_ url: URL, maxSide: CGFloat = 1568) -> String? {
        guard let image = NSImage(contentsOf: url), let rep = image.representations.first else { return nil }
        let w = CGFloat(rep.pixelsWide > 0 ? rep.pixelsWide : Int(image.size.width))
        let h = CGFloat(rep.pixelsHigh > 0 ? rep.pixelsHigh : Int(image.size.height))
        guard w > 0, h > 0 else { return nil }
        let scale = min(1, maxSide / max(w, h))
        let size = NSSize(width: floor(w * scale), height: floor(h * scale))
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        bitmap.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSColor.white.setFill()
        NSRect(origin: .zero, size: size).fill()
        image.draw(in: NSRect(origin: .zero, size: size), from: .zero, operation: .sourceOver, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        return bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.8])?.base64EncodedString()
    }

    static func image(base64: String) -> NSImage? {
        guard let data = Data(base64Encoded: base64) else { return nil }
        return NSImage(data: data)
    }
}

extension Int64 {
    var gigabytes: String { String(format: "%.1f GB", Double(self) / 1_073_741_824) }
}
