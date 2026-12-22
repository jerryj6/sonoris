import SwiftUI
import AppKit
import CoreImage.CIFilterBuiltins
import ServiceManagement

@MainActor
final class AppUIState: ObservableObject {
    @Published var tab = 0
    @Published var copiedMsg: String?
    @Published var editingID: String?
    @Published var editingName = ""
    @Published var loginItem = (SMAppService.mainApp.status == .enabled)
    private var toastTask: Task<Void, Never>?

    func copy(_ text: String, label: String = "Copied") {
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
        copiedMsg = label
        toastTask?.cancel()
        toastTask = Task { try? await Task.sleep(nanoseconds: 1_500_000_000); if !Task.isCancelled { self.copiedMsg = nil } }
    }
    func toggleLogin(_ on: Bool) {
        loginItem = on
        do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
        catch { NSLog("[Sonoris] login item: \(error)") }
    }
}

@main
struct SonorisApp: App {
    @StateObject private var core: RelayCore
    @StateObject private var ui = AppUIState()
    init() { let c = RelayCore(); _core = StateObject(wrappedValue: c); c.start() }

    var body: some Scene {
        MenuBarExtra {
            MenuContent(core: core, ui: ui)
        } label: {
            Image(nsImage: BrandArt.menuBarIcon(connected: core.musicRunning && !core.automationDenied))
        }
        .menuBarExtraStyle(.window)

        Window("Sonoris", id: "main") {
            MainWindow(core: core, ui: ui).frame(minWidth: 560, minHeight: 500)
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.presented)
    }
}

enum BrandArt {
    static func menuBarIcon(connected: Bool) -> NSImage {
        let img = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            NSColor.black.set()
            let t = NSBezierPath()
            t.move(to: .init(x: 6.0, y: 4.5)); t.line(to: .init(x: 6.0, y: 13.5)); t.line(to: .init(x: 13.0, y: 9.0)); t.close(); t.fill()
            let arc = NSBezierPath(); arc.lineWidth = 1.6; arc.lineCapStyle = .round
            arc.appendArc(withCenter: .init(x: 9, y: 9), radius: 7.1, startAngle: 35, endAngle: 325)
            arc.stroke()
            if !connected { NSBezierPath(ovalIn: .init(x: 13.2, y: 12.6, width: 3.4, height: 3.4)).fill() }
            return true
        }
        img.isTemplate = true; return img
    }

    static func appMark(size: CGFloat) -> NSImage {
        NSImage(size: NSSize(width: size, height: size), flipped: false) { r in
            let path = NSBezierPath(roundedRect: r, xRadius: size * 0.22, yRadius: size * 0.22)
            NSGradient(colors: [.init(red:0.06,green:0.07,blue:0.12,alpha:1), .init(red:0.11,green:0.09,blue:0.20,alpha:1)])?.draw(in: path, angle: -45)
            let c = NSPoint(x: size / 2, y: size / 2)
            for (rad, alpha) in [(0.34, 0.35), (0.25, 0.55)] {
                let a = NSBezierPath(); a.lineWidth = max(1.5, size * 0.045); a.lineCapStyle = .round
                a.appendArc(withCenter: c, radius: size * rad, startAngle: 36, endAngle: 324)
                NSColor.white.withAlphaComponent(alpha).setStroke(); a.stroke()
            }
            let p = NSBezierPath()
            p.move(to: .init(x: size * 0.44, y: size * 0.37)); p.line(to: .init(x: size * 0.44, y: size * 0.63)); p.line(to: .init(x: size * 0.65, y: size * 0.50)); p.close()
            NSColor.white.setFill(); p.fill()
            return true
        }
    }
}

struct QRImage: View {
    let string: String
    private var image: NSImage? {
        let f = CIFilter.qrCodeGenerator()
        f.message = Data(string.utf8); f.correctionLevel = "M"
        guard let out = f.outputImage?.transformed(by: .init(scaleX: 7, y: 7)),
              let cg = CIContext().createCGImage(out, from: out.extent) else { return nil }
        return NSImage(cgImage: cg, size: .init(width: cg.width, height: cg.height))
    }
    var body: some View {
        if let ns = image {
            Image(nsImage: ns).interpolation(.none).resizable().scaledToFit()
        } else { Color.gray.opacity(0.2) }
    }
}

func openPrivacyPane(_ anchor: String) {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") { NSWorkspace.shared.open(url) }
}

struct StatusDot: View { let ok: Bool; var body: some View { Circle().fill(ok ? Color.green : Color.orange).frame(width: 8, height: 8) } }

struct NowPlayingBlock: View {
    @ObservedObject var core: RelayCore
    let compact: Bool

    var body: some View {
        HStack(spacing: compact ? 10 : 20) {
            Group {
                if let img = core.currentArtwork { Image(nsImage: img).resizable().scaledToFill() }
                else { Image(nsImage: BrandArt.appMark(size: compact ? 44 : 180)).resizable() }
            }
            .frame(width: compact ? 44 : 180, height: compact ? 44 : 180)
            .clipShape(RoundedRectangle(cornerRadius: compact ? 9 : 16))
            .shadow(radius: compact ? 2 : 12, y: compact ? 1 : 6)

            VStack(alignment: .leading, spacing: compact ? 1 : 6) {
                if let t = core.snapshot.track {
                    Text(t.name).font(compact ? .callout : .title2).fontWeight(compact ? .semibold : .bold).lineLimit(compact ? 1 : 2)
                    Text(compact ? t.artist : "\(t.artist) — \(t.album)").font(compact ? .caption : .title3).foregroundStyle(.secondary).lineLimit(1)
                    if !compact && core.eq.enabled {
                        Text("EQ: \(core.eq.profileName)\(core.eqAutoEnabled ? " (Auto)" : "")")
                            .font(.caption).padding(.horizontal, 10).padding(.vertical, 4)
                            .background(.blue.opacity(0.14), in: Capsule())
                    }
                } else {
                    Text(core.musicRunning ? "Nothing playing" : "Music not running").font(compact ? .callout : .title3).foregroundStyle(.secondary)
                    if !compact { Text("Start playback from Music.app or your paired iPhone.").font(.callout).foregroundStyle(.tertiary) }
                }
                if !compact {
                    HStack(spacing: 12) {
                        transportButtons
                    }.padding(.top, 8)
                }
            }
            Spacer()
            if compact { transportButtons }
        }
    }

    @ViewBuilder private var transportButtons: some View {
        Button { Task { await core.control("previous", value: nil) } } label: { Image(systemName: "backward.fill") }
        Button { Task { await core.control("playpause", value: nil) } } label: { Image(systemName: core.snapshot.state == .playing ? "pause.fill" : "play.fill") }
        Button { Task { await core.control("next", value: nil) } } label: { Image(systemName: "forward.fill") }
    }
}

struct PermissionsSection: View {
    @ObservedObject var core: RelayCore
    let includeStream: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            permRow(title: "Music Automation", ok: core.automationOK,
                    detail: core.automationDenied ? "Denied — enable Sonoris under Music Automation" : (core.musicRunning ? "Verified" : "Launch Music.app to verify"),
                    actionLabel: core.automationDenied ? "Open Settings" : "Verify") {
                if core.automationDenied { openPrivacyPane("Privacy_Automation") }
                else { core.music.ensureRunning(); Task { core.automationOK = await Task.detached { core.music.probeAutomation() }.value } }
            }
            permRow(title: "Accessibility", ok: core.accessibilityOK,
                    detail: "Required to play/queue unowned Apple Music catalog songs",
                    actionLabel: "Grant") {
                _ = core.music.isAccessibilityTrusted(prompt: true)
            }
            if includeStream {
                permRow(title: "Audio Restreaming", ok: AudioStreamer.hasPermission() || core.isDemoMode,
                        detail: "Stream 48 kHz audio to iPhone (relaunch Sonoris after toggling)",
                        actionLabel: "Grant") {
                    _ = AudioStreamer.requestPermission()
                }
            }
        }
    }

    private func permRow(title: String, ok: Bool, detail: String, actionLabel: String, action: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            StatusDot(ok: ok)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.callout).fontWeight(.medium)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if !ok { Button(actionLabel, action: action).controlSize(.small) }
        }
        .padding(.vertical, 3)
    }
}

struct MenuContent: View {
    @ObservedObject var core: RelayCore
    @ObservedObject var ui: AppUIState
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(nsImage: BrandArt.appMark(size: 28))
                VStack(alignment: .leading, spacing: 0) {
                    Text("Sonoris Remote").font(.callout).fontWeight(.semibold)
                    Text("\(core.clientCount) live · \(core.devices.count) paired").font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Open Setup") { openWindow(id: "main"); NSApp.activate(ignoringOtherApps: true) }.controlSize(.small)
            }
            Divider()
            NowPlayingBlock(core: core, compact: true).buttonStyle(.borderless)
            Divider()
            HStack(alignment: .center, spacing: 12) {
                QRImage(string: core.activeURL).frame(width: 82, height: 82).padding(4).background(.white, in: RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text("PIN").font(.caption).foregroundStyle(.secondary)
                        Text(core.pairingCode).font(.system(.title3, design: .monospaced)).fontWeight(.bold)
                        Button("New") { core.rotatePairingCode() }.controlSize(.mini)
                    }
                    HStack(spacing: 6) {
                        Button(ui.copiedMsg == "URL" ? "Copied" : "Copy Link") { ui.copy(core.activeURL, label: "URL") }.controlSize(.small)
                        Button("Key") { ui.copy(core.accessKey, label: "Key") }.controlSize(.small)
                    }
                }
            }
            Divider()
            PermissionsSection(core: core, includeStream: true)
            Divider()
            HStack {
                Toggle("Launch at login", isOn: Binding(get: { ui.loginItem }, set: ui.toggleLogin)).font(.caption).toggleStyle(.switch).controlSize(.mini)
                Spacer()
                Button("Quit") { NSApplication.shared.terminate(nil) }.controlSize(.small)
            }
        }
        .padding(14).frame(width: 340)
    }
}

struct MainWindow: View {
    @ObservedObject var core: RelayCore
    @ObservedObject var ui: AppUIState

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(nsImage: BrandArt.appMark(size: 42))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Sonoris").font(.title2).fontWeight(.bold)
                    Text("\(core.libraryCount) songs · \(core.playlistCount) playlists · \(core.clientCount) live").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Picker("", selection: $ui.tab) {
                    Text("Setup").tag(0); Text("Devices (\(core.devices.count))").tag(1); Text("Now Playing").tag(2)
                }.pickerStyle(.segmented).frame(width: 280)
            }
            .padding(16)
            Divider()
            Group {
                if ui.tab == 0 { setupView }
                else if ui.tab == 1 { devicesView }
                else { NowPlayingBlock(core: core, compact: false).buttonStyle(.bordered).frame(maxHeight: .infinity) }
            }
            .padding(18)
        }
    }

    private var setupView: some View {
        VStack(alignment: .leading, spacing: 14) {
            PermissionsSection(core: core, includeStream: true)
            Divider()
            HStack(alignment: .top, spacing: 18) {
                QRImage(string: core.activeURL).frame(width: 136, height: 136).padding(8).background(.white, in: RoundedRectangle(cornerRadius: 12)).shadow(color: .black.opacity(0.08), radius: 6, y: 2)
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Network").font(.headline)
                        Picker("", selection: $core.selectedKind) {
                            Text("Auto (Best)").tag("auto")
                            ForEach(core.endpoints) { ep in Text("\(ep.label) (\(ep.detail))").tag(ep.kind) }
                        }.frame(width: 230)
                    }
                    Text("Bonjour (.local) stays stable across DHCP changes. Tailscale works away from home.").font(.caption2).foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        Text("PIN").font(.caption).foregroundStyle(.secondary)
                        Text(core.pairingCode).font(.system(.title2, design: .monospaced)).fontWeight(.bold)
                        Button("New PIN") { core.rotatePairingCode() }.controlSize(.small)
                        Spacer()
                        StatusDot(ok: !core.devices.isEmpty)
                        Text(core.devices.isEmpty ? "Ready to pair" : "\(core.devices.count) paired").font(.caption).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 8) {
                        Button(ui.copiedMsg == "URL" ? "Copied URL" : "Copy Link") { ui.copy(core.activeURL, label: "URL") }.buttonStyle(.borderedProminent).controlSize(.small)
                        Button(ui.copiedMsg == "Key" ? "Copied Key" : "Copy Access Key") { ui.copy(core.accessKey, label: "Key") }.controlSize(.small)
                        Button("Preview on Mac") { if let u = URL(string: core.activeURL) { NSWorkspace.shared.open(u) } }.controlSize(.small)
                    }
                    Text("iPhone: Open in Safari → Share → Add to Home Screen, then launch and enter PIN once.").font(.caption).foregroundStyle(.secondary)
                }
            }
            Divider()
            HStack {
                Toggle("Launch at login", isOn: Binding(get: { ui.loginItem }, set: ui.toggleLogin)).font(.caption).toggleStyle(.switch).controlSize(.mini)
                Spacer()
                Button("Open Privacy Settings") { openPrivacyPane("Privacy_Automation") }.controlSize(.small)
            }
        }
    }

    private var devicesView: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Paired & Connected Devices").font(.headline); Spacer()
                Button("Rotate Access Key") { core.rotateAccessKey() }.controlSize(.small)
            }
            if core.devices.isEmpty {
                Text("No devices paired yet. Scan the QR code in Setup using iPhone Safari.").font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 160)
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(core.devices) { dev in
                            HStack(spacing: 10) {
                                StatusDot(ok: dev.online)
                                VStack(alignment: .leading, spacing: 2) {
                                    if ui.editingID == dev.id {
                                        HStack {
                                            TextField("Device name", text: $ui.editingName).textFieldStyle(.roundedBorder).frame(width: 170)
                                                .onSubmit { core.renameDevice(id: dev.id, name: ui.editingName); ui.editingID = nil }
                                            Button("Save") { core.renameDevice(id: dev.id, name: ui.editingName); ui.editingID = nil }.controlSize(.small)
                                            Button("Cancel") { ui.editingID = nil }.controlSize(.small)
                                        }
                                    } else {
                                        HStack(spacing: 6) {
                                            Text(dev.name).font(.callout).fontWeight(.semibold)
                                            if dev.pwa { Text("PWA").font(.caption2).padding(.horizontal, 6).padding(.vertical, 1).background(.blue.opacity(0.15), in: Capsule()) }
                                        }
                                    }
                                    Text("\(dev.platform) · \(dev.browser) · \(dev.transport) (\(dev.ip))").font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Rename") { ui.editingID = dev.id; ui.editingName = dev.name }.controlSize(.small)
                                Button("Remove") { core.removeDevice(id: dev.id) }.controlSize(.small)
                            }
                            .padding(10).background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
                        }
                    }
                }.frame(height: 240)
            }
        }
    }
}
