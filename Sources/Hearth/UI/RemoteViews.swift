import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

/// Settings › Account: the relay, signing in, remote control and paired browsers.
struct AccountSettings: View {
    @State private var relayDraft = AppSettings.shared.v.relayURL
    @State private var confirmingSignOut = false
    private var remote: RemoteControl { RemoteControl.shared }

    private var relayChanged: Bool {
        relayDraft.trimmingCharacters(in: .whitespacesAndNewlines) != AppSettings.shared.v.relayURL
    }

    var body: some View {
        @Bindable var settings = AppSettings.shared
        Form {
            Section("Relay") {
                HStack {
                    TextField("Address", text: $relayDraft, prompt: Text("https://hearth.example.org"))
                        .autocorrectionDisabled()
                        .onSubmit(applyRelay)
                        .disabled(remote.account != nil)
                    if relayChanged && remote.account == nil {
                        Button("Save", action: applyRelay)
                    }
                }
                Text(remote.account != nil
                     ? "Sign out to use another relay."
                     : "The relay passes encrypted messages between your browsers and this Mac. It cannot read them. Hearth only connects out to it; nothing on this Mac is reachable from the network.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Account") {
                if let account = remote.account {
                    LabeledContent("Signed in as") {
                        VStack(alignment: .trailing, spacing: 1) {
                            Text(account.name.isEmpty ? account.email : account.name)
                            if !account.name.isEmpty { Text(account.email).font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                    HStack {
                        Spacer()
                        Button("Sign Out…") { confirmingSignOut = true }
                    }
                } else if remote.linking {
                    LabeledContent("Code") {
                        HStack {
                            if let code = remote.linkCode {
                                Text(code).font(.system(.title3, design: .monospaced)).textSelection(.enabled)
                            } else {
                                ProgressView().controlSize(.small)
                            }
                            Button("Cancel") { remote.cancelSignIn() }
                        }
                    }
                    if let expires = remote.linkExpires {
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            Text("Confirm this code in the browser page that opened. It expires in \(Self.countdown(expires, now: context.date)).")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    } else {
                        Text(remote.statusText).font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    HStack {
                        Text("Not signed in").foregroundStyle(.secondary)
                        Spacer()
                        Button("Sign In…") { remote.signIn() }
                            .disabled(settings.v.offline || settings.v.relayURL.isEmpty)
                    }
                    if let error = remote.linkError {
                        Text(error).font(.caption).foregroundStyle(.red)
                    } else {
                        Text("Signing in links this Mac to your account: a page opens in your browser, you sign in there and confirm the code shown here.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }

            Section("Remote control") {
                Toggle("Allow remote control", isOn: $settings.v.remoteEnabled)
                    .disabled(remote.account == nil || settings.v.offline)
                if settings.v.offline {
                    Text("Off while offline mode is on.").font(.caption).foregroundStyle(.secondary)
                } else if remote.account == nil {
                    Text("Sign in first.").font(.caption).foregroundStyle(.secondary)
                } else {
                    LabeledContent("Status") { Text(remote.statusText).foregroundStyle(.secondary).lineLimit(2) }
                    Text("Paired browsers can read sessions, send messages, stop a run, answer permission prompts and start sessions. Permission modes, tools, models, folders and settings can only be changed here.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            Section("Browsers") {
                if remote.devices.isEmpty {
                    Text("No browser paired.").foregroundStyle(.secondary)
                }
                ForEach(remote.devices) { device in
                    HStack {
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 6) {
                                Text(device.name)
                                if remote.connectedDevices.contains(device.name) {
                                    Text("connected").font(.caption2).foregroundStyle(.green)
                                }
                            }
                            Text(Self.deviceDates(device)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Revoke") { remote.revoke(device) }
                    }
                }
                HStack {
                    Spacer()
                    Button("Pair a Browser…") { remote.pairBrowser() }
                        .disabled(!remote.canPair)
                        .help(remote.canPair ? "" : "Needs remote control on and online.")
                }
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: Binding(get: { remote.pairing != nil }, set: { if !$0 { remote.closePairing() } })) {
            PairingSheet()
        }
        .confirmationDialog("Sign out?", isPresented: $confirmingSignOut) {
            Button("Sign Out", role: .destructive) { remote.signOut() }
        } message: {
            Text("This Mac is unlinked from the account and every paired browser is forgotten.")
        }
    }

    private func applyRelay() {
        guard remote.account == nil else { return }
        AppSettings.shared.v.relayURL = relayDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func countdown(_ end: Date, now: Date) -> String {
        let left = max(0, Int(end.timeIntervalSince(now)))
        return String(format: "%d:%02d", left / 60, left % 60)
    }

    private static func deviceDates(_ d: RemoteDevice) -> String {
        let paired = "Paired " + d.createdAt.formatted(date: .abbreviated, time: .omitted)
        guard let seen = d.lastSeenAt else { return paired + " · never used" }
        return paired + " · last used " + seen.formatted(.relative(presentation: .named))
    }
}

private struct PairingSheet: View {
    @Environment(\.dismiss) private var dismiss
    private var remote: RemoteControl { RemoteControl.shared }

    var body: some View {
        VStack(spacing: 14) {
            Text("Pair a Browser").font(.headline)
            if let offer = remote.pairing {
                if let name = offer.pairedName {
                    Image(systemName: "checkmark.circle").font(.system(size: 40)).foregroundStyle(.green)
                    Text("Paired with \(name).")
                } else {
                    if let image = QRCode.image(offer.link, size: 220) {
                        Image(nsImage: image).interpolation(.none).resizable().frame(width: 220, height: 220)
                    }
                    HStack {
                        Text(offer.link).font(.system(size: 11, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                            .textSelection(.enabled)
                        Button("Copy") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(offer.link, forType: .string)
                        }
                    }
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        let left = offer.expires.timeIntervalSince(context.date)
                        Text(left > 0 ? "Expires in \(AccountSettings.countdown(offer.expires, now: context.date))" : "Expired")
                            .font(.caption).foregroundStyle(left > 0 ? Color.secondary : Color.red)
                    }
                    Text("The link works once, for 10 minutes, and must be opened in a browser signed in to the same account.")
                        .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack {
                Spacer()
                Button(remote.pairing?.pairedName == nil ? "Cancel" : "Done") {
                    remote.closePairing()
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 380)
    }
}

/// QR code drawn with whole-pixel modules so it stays sharp at any size.
enum QRCode {
    static func image(_ text: String, size: CGFloat) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage, output.extent.width > 0 else { return nil }
        let scale = max(1, floor(size * 2 / output.extent.width))
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cg = CIContext(options: [.useSoftwareRenderer: false]).createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: scaled.extent.width / 2, height: scaled.extent.height / 2))
    }
}

/// Sidebar footer line, shown only while remote control is online.
struct RemoteIndicator: View {
    private var remote: RemoteControl { RemoteControl.shared }

    var body: some View {
        if remote.phase == .online && remote.account != nil && !remote.linking {
            let names = remote.connectedDevices
            HStack(spacing: 6) {
                Image(systemName: "dot.radiowaves.left.and.right")
                    .foregroundStyle(names.isEmpty ? Color.secondary : Color.green)
                Text(names.isEmpty ? "Remote control on" : names.joined(separator: ", ") + " connected")
                    .lineLimit(1).truncationMode(.tail)
                Spacer()
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .help(names.isEmpty ? "Remote control is online. No browser is connected." : "Connected: " + names.joined(separator: ", "))
        }
    }
}
