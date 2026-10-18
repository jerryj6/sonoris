import SwiftUI
import AppKit
import ServiceManagement
import CoreImage.CIFilterBuiltins
import SonorisCore

// MARK: - View State (avoids SwiftUI @State macro so CommandLineTools swift build works cleanly)

@MainActor
final class AppUIState: ObservableObject {
    @Published var showQR = false
    @Published var selectedTab = 0 // 0: Setup, 1: Devices, 2: Now Playing
    @Published var editingDeviceID: String? = nil
    @Published var editingName: String = ""
    @Published var copiedToast = false
}

// MARK: - App

@main
struct SonorisApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var core = RelayCore.shared
    @StateObject private var ui = AppUIState()

    var body: some Scene {
        MenuBarExtra {
            MenuContent(ui: ui)
                .environmentObject(core)
        } label: {
            Image(nsImage: BrandArt.menuBarIcon())
        }
        .menuBarExtraStyle(.window)

        Window("Sonoris", id: "main") {
            MainWindow(ui: ui)
                .environmentObject(core)
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.presented)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        RelayCore.shared.start()
    }
}

// MARK: - Custom Brand Art (no SF Symbols)

enum BrandArt {
    static func menuBarIcon() -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let img = NSImage(size: size, flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let c = CGPoint(x: rect.midX, y: rect.midY)
            ctx.setStrokeColor(NSColor.black.cgColor)
            ctx.setFillColor(NSColor.black.cgColor)
            ctx.setLineCap(.round)

            // Outer harmonic arc
            let outer = CGMutablePath()
            outer.addArc(center: c, radius: 7.2, startAngle: .pi * 0.30, endAngle: .pi * 1.70, clockwise: false)
            ctx.setLineWidth(1.5)
            ctx.addPath(outer)
            ctx.strokePath()

            // Inner harmonic arc
            let inner = CGMutablePath()
            inner.addArc(center: c, radius: 4.9, startAngle: .pi * 0.40, endAngle: .pi * 1.60, clockwise: false)
            ctx.setLineWidth(1.3)
            ctx.addPath(inner)
            ctx.strokePath()

            // Center rounded play prism
            let pCenter = CGPoint(x: c.x + 1.1, y: c.y)
            let r: CGFloat = 3.2
            let pts = [0, 2 * .pi / 3, 4 * .pi / 3].map { a in
                CGPoint(x: pCenter.x + r * cos(a), y: pCenter.y + r * sin(a))
            }
            let tri = CGMutablePath()
            tri.move(to: pts[0]); tri.addLine(to: pts[1]); tri.addLine(to: pts[2]); tri.closeSubpath()
            ctx.addPath(tri)
            ctx.fillPath()
            return true
        }
        img.isTemplate = true
        return img
    }

    static func appMark(size: CGFloat = 44) -> NSImage {
        if let icns = Bundle.main.image(forResource: "AppIcon") {
            return icns
        }
        let img = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let path = CGPath(roundedRect: rect, cornerWidth: size * 0.24, cornerHeight: size * 0.24, transform: nil)
            ctx.addPath(path); ctx.clip()
            ctx.setFillColor(CGColor(red: 0.14, green: 0.08, blue: 0.18, alpha: 1))
            ctx.fill(rect)
            let c = CGPoint(x: rect.midX, y: rect.midY)
            ctx.setStrokeColor(CGColor(red: 1, green: 0.4, blue: 0.5, alpha: 0.9))
            ctx.setLineWidth(size * 0.055)
            ctx.setLineCap(.round)
            let arc = CGMutablePath()
            arc.addArc(center: c, radius: size * 0.30, startAngle: .pi * 0.32, endAngle: .pi * 1.68, clockwise: false)
            ctx.addPath(arc); ctx.strokePath()
            let tri = CGMutablePath()
            let pc = CGPoint(x: c.x + size * 0.03, y: c.y)
            let pr = size * 0.16
            tri.move(to: CGPoint(x: pc.x + pr, y: pc.y))
            tri.addLine(to: CGPoint(x: pc.x - pr * 0.65, y: pc.y + pr * 0.85))
            tri.addLine(to: CGPoint(x: pc.x - pr * 0.65, y: pc.y - pr * 0.85))
            tri.closeSubpath()
            ctx.setFillColor(.white)
            ctx.addPath(tri); ctx.fillPath()
            return true
        }
        return img
    }
}

// MARK: - Shared Views

struct QRImage: View {
    let string: String
    var size: CGFloat = 180

    var body: some View {
        Image(nsImage: Self.qr(for: string, size: size))
            .interpolation(.none)
            .resizable()
            .frame(width: size, height: size)
            .cornerRadius(10)
    }

    static func qr(for string: String, size: CGFloat) -> NSImage {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return NSImage(size: NSSize(width: size, height: size)) }
        let ci = output.transformed(by: CGAffineTransform(scaleX: 12, y: 12))
        let rep = NSCIImageRep(ciImage: ci)
        let img = NSImage(size: NSSize(width: size, height: size))
        img.addRepresentation(rep)
        return img
    }
}

struct StatusDot: View {
    let ok: Bool
    var body: some View {
        Circle().fill(ok ? Color.green : Color.orange).frame(width: 8, height: 8)
    }
}

struct PermissionRow: View {
    let title: String
    let subtitle: String
    let ok: Bool
    let buttonTitle: String
    var action: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            StatusDot(ok: ok)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.callout).fontWeight(.medium)
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if !ok {
                Button(buttonTitle) { action() }
                    .controlSize(.small)
            } else {
                Text("Ready").font(.caption).foregroundStyle(.green)
            }
        }
    }
}

func openPrivacyPane(_ anchor: String) {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
        NSWorkspace.shared.open(url)
    }
}

// MARK: - Menu Bar Popover

struct MenuContent: View {
    @EnvironmentObject var core: RelayCore
    @ObservedObject var ui: AppUIState
    @Environment(\.openWindow) var openWindow
    @AppStorage("launchAtLogin") var launchAtLogin = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Now Playing
            HStack(spacing: 10) {
                Group {
                    if let img = core.currentArtwork {
                        Image(nsImage: img).resizable().aspectRatio(contentMode: .fill)
                    } else {
                        Image(nsImage: BrandArt.appMark(size: 44)).resizable()
                    }
                }
                .frame(width: 44, height: 44)
                .cornerRadius(8)

                VStack(alignment: .leading, spacing: 2) {
                    Text(core.snapshot.track?.name ?? "Nothing playing")
                        .font(.callout).fontWeight(.semibold).lineLimit(1)
                    Text(core.snapshot.track.map { "\($0.artist) — \($0.album)" }
                         ?? (core.musicRunning ? "Ready in Music.app" : "Music not running"))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                HStack(spacing: 12) {
                    Button { Task { await core.control("previous", value: nil) } } label: {
                        Text("⏮").font(.callout)
                    }
                    Button { Task { await core.control("playpause", value: nil) } } label: {
                        Text(core.snapshot.state == .playing ? "⏸" : "▶").font(.callout)
                    }
                    Button { Task { await core.control("next", value: nil) } } label: {
                        Text("⏭").font(.callout)
                    }
                }
                .buttonStyle(.plain)
            }

            Divider()

            // Connection & Pairing
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    StatusDot(ok: !core.endpoints.isEmpty)
                    Text("Sonoris Remote").font(.callout).fontWeight(.medium)
                    Spacer()
                    Text("\(core.clientCount) live · \(core.devices.filter { !$0.revoked }.count) paired")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text(core.activeURL)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack {
                    Text("Pair PIN:")
                        .font(.caption).foregroundStyle(.secondary)
                    Text(core.pairingCode)
                        .font(.system(.caption, design: .monospaced)).fontWeight(.semibold)
                    Spacer()
                    Button("New PIN") { core.rotatePairingCode() }.controlSize(.mini)
                }
                HStack(spacing: 8) {
                    Button(ui.copiedToast ? "Copied" : "Copy link") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(core.activeURL, forType: .string)
                        ui.copiedToast = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { ui.copiedToast = false }
                    }
                    Button("Open") {
                        if let url = URL(string: core.activeURL) { NSWorkspace.shared.open(url) }
                    }
                    Button(ui.showQR ? "Hide QR" : "QR") { ui.showQR.toggle() }
                    Spacer()
                    Button("Setup & Devices") {
                        openWindow(id: "main")
                        NSApp.activate(ignoringOtherApps: true)
                    }
                }
                .controlSize(.small)

                if ui.showQR {
                    HStack { Spacer(); QRImage(string: core.activeURL, size: 150); Spacer() }
                        .padding(.top, 4)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                PermissionRow(
                    title: "Music Automation",
                    subtitle: "Control playback & library",
                    ok: !core.automationDenied && core.musicRunning,
                    buttonTitle: core.musicRunning ? "Fix" : "Launch"
                ) {
                    if !core.musicRunning { core.music.ensureRunning() }
                    else { openPrivacyPane("Privacy_Automation") }
                }
                PermissionRow(
                    title: "Accessibility",
                    subtitle: "Catalog queue & EQ toggle",
                    ok: core.accessibilityOK,
                    buttonTitle: "Grant"
                ) {
                    _ = core.music.isAccessibilityTrusted(prompt: true)
                    openPrivacyPane("Privacy_Accessibility")
                }
            }

            Divider()

            HStack {
                Toggle("Launch at login", isOn: $launchAtLogin)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .onChange(of: launchAtLogin) { _, on in
                        do {
                            if on { try SMAppService.mainApp.register() }
                            else { try SMAppService.mainApp.unregister() }
                        } catch { NSLog("[Sonoris] login item: \(error)") }
                    }
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }.controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 340)
    }
}

// MARK: - Main Setup & Devices Window

struct MainWindow: View {
    @EnvironmentObject var core: RelayCore
    @ObservedObject var ui: AppUIState

    var body: some View {
        VStack(spacing: 16) {
            // Header
            HStack(spacing: 14) {
                Image(nsImage: BrandArt.appMark(size: 48))
                    .resizable()
                    .frame(width: 48, height: 48)
                    .cornerRadius(11)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Sonoris").font(.title2).fontWeight(.bold)
                    Text("Hands-off Apple Music remote & Smart Auto-EQ")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Picker("", selection: $ui.selectedTab) {
                    Text("Setup").tag(0)
                    Text("Devices (\(core.devices.filter { !$0.revoked }.count))").tag(1)
                    Text("Now Playing").tag(2)
                }
                .pickerStyle(.segmented)
                .frame(width: 260)
            }

            Divider()

            if ui.selectedTab == 0 {
                setupView
            } else if ui.selectedTab == 1 {
                devicesView
            } else {
                nowPlayingView
            }
        }
        .padding(22)
        .frame(width: 640)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var setupView: some View {
        HStack(alignment: .top, spacing: 24) {
            VStack(spacing: 10) {
                QRImage(string: core.activeURL, size: 196)
                Text("Scan with iPhone Camera")
                    .font(.caption).fontWeight(.medium)
                HStack(spacing: 6) {
                    Text("PIN:")
                        .font(.caption).foregroundStyle(.secondary)
                    Text(core.pairingCode)
                        .font(.system(.callout, design: .monospaced)).fontWeight(.bold)
                }
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(.quaternary.opacity(0.6), in: Capsule())

                HStack(spacing: 6) {
                    StatusDot(ok: core.clientCount > 0)
                    Text(core.clientCount > 0
                         ? "\(core.clientCount) device connected"
                         : "Waiting for iPhone…")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 14) {
                // Step 1: Permissions
                VStack(alignment: .leading, spacing: 8) {
                    Text("1. Mac Permissions").font(.headline)
                    PermissionRow(
                        title: "Music Automation",
                        subtitle: core.musicRunning ? "Controls playback & reads library" : "Music.app is not running",
                        ok: !core.automationDenied && core.musicRunning,
                        buttonTitle: core.musicRunning ? "Open Settings" : "Launch Music"
                    ) {
                        if !core.musicRunning { core.music.ensureRunning() }
                        else { openPrivacyPane("Privacy_Automation") }
                    }
                    PermissionRow(
                        title: "Accessibility",
                        subtitle: "Enables catalog queuing & EQ power",
                        ok: core.accessibilityOK,
                        buttonTitle: "Grant Access"
                    ) {
                        _ = core.music.isAccessibilityTrusted(prompt: true)
                        openPrivacyPane("Privacy_Accessibility")
                    }
                    PermissionRow(
                        title: "Audio Restreaming",
                        subtitle: "Lossless 48 kHz / 24-bit Mac → iPhone",
                        ok: AudioStreamer.hasPermission(),
                        buttonTitle: "Grant Access"
                    ) {
                        _ = AudioStreamer.requestPermission()
                        openPrivacyPane("Privacy_ScreenCapture")
                    }
                }

                Divider()

                // Step 2: Network endpoint picker
                VStack(alignment: .leading, spacing: 6) {
                    Text("2. Choose Connection").font(.headline)
                    Picker("Network", selection: $core.selectedKind) {
                        Text("Auto (Best)").tag("auto")
                        ForEach(core.endpoints) { ep in
                            Text("\(ep.label) (\(ep.detail))").tag(ep.kind)
                        }
                    }
                    .labelsHidden()

                    Text(core.activeURL)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    HStack(spacing: 8) {
                        Button(ui.copiedToast ? "Copied!" : "Copy Link") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(core.activeURL, forType: .string)
                            ui.copiedToast = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { ui.copiedToast = false }
                        }
                        Button("Open in Browser") {
                            if let url = URL(string: core.activeURL) { NSWorkspace.shared.open(url) }
                        }
                        Button("Refresh Network") { core.refreshNetworkEndpoints() }
                    }
                    .controlSize(.small)
                }

                Divider()

                // Step 3: iPhone install instructions
                VStack(alignment: .leading, spacing: 4) {
                    Text("3. Install on iPhone").font(.headline)
                    Text("Scan the QR code on iPhone (same Wi-Fi or Tailscale), then tap Share → Add to Home Screen for the full-screen native app.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var devicesView: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Paired & Connected Devices").font(.headline)
                Spacer()
                Button("Rotate Access Key") {
                    core.rotateAccessKey()
                }
                .controlSize(.small)
            }

            if core.devices.isEmpty {
                VStack(spacing: 8) {
                    Text("No devices paired yet")
                        .font(.callout).fontWeight(.medium)
                    Text("Open Sonoris on your iPhone or browser via the Setup tab to see it appear here.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 160)
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(core.devices) { dev in
                            HStack(spacing: 12) {
                                StatusDot(ok: dev.online && !dev.revoked)
                                VStack(alignment: .leading, spacing: 2) {
                                    if ui.editingDeviceID == dev.id {
                                        HStack {
                                            TextField("Device name", text: $ui.editingName)
                                                .textFieldStyle(.roundedBorder)
                                                .frame(width: 180)
                                            Button("Save") {
                                                core.renameDevice(id: dev.id, name: ui.editingName)
                                                ui.editingDeviceID = nil
                                            }.controlSize(.small)
                                        }
                                    } else {
                                        HStack(spacing: 6) {
                                            Text(dev.name).font(.callout).fontWeight(.semibold)
                                            if dev.pwa {
                                                Text("PWA").font(.caption2).padding(.horizontal, 6).padding(.vertical, 1)
                                                    .background(.blue.opacity(0.15), in: Capsule())
                                            }
                                            if dev.revoked {
                                                Text("Revoked").font(.caption2).padding(.horizontal, 6).padding(.vertical, 1)
                                                    .background(.red.opacity(0.15), in: Capsule())
                                            }
                                        }
                                    }
                                    Text("\(dev.platform) · \(dev.browser) · \(dev.transport) (\(dev.ip))")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Rename") {
                                    ui.editingDeviceID = dev.id
                                    ui.editingName = dev.name
                                }.controlSize(.small)
                                if !dev.revoked {
                                    Button("Revoke") {
                                        core.revokeDevice(id: dev.id)
                                    }.controlSize(.small)
                                } else {
                                    Button("Remove") {
                                        core.removeDevice(id: dev.id)
                                    }.controlSize(.small)
                                }
                            }
                            .padding(10)
                            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
                        }
                    }
                }
                .frame(height: 220)
            }
        }
    }

    private var nowPlayingView: some View {
        HStack(spacing: 20) {
            Group {
                if let img = core.currentArtwork {
                    Image(nsImage: img).resizable().aspectRatio(contentMode: .fill)
                } else {
                    Image(nsImage: BrandArt.appMark(size: 140)).resizable()
                }
            }
            .frame(width: 140, height: 140)
            .cornerRadius(14)

            VStack(alignment: .leading, spacing: 8) {
                Text(core.snapshot.track?.name ?? "Nothing Playing")
                    .font(.title3).fontWeight(.bold).lineLimit(1)
                Text(core.snapshot.track.map { "\($0.artist) — \($0.album)" } ?? "Start playback from your iPhone or Music.app")
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1)

                HStack(spacing: 8) {
                    Text("EQ:")
                        .font(.caption).foregroundStyle(.secondary)
                    Text(core.eq.enabled ? "\(core.eq.profileName) (\(core.eq.autoEQ ? "Auto" : "Manual"))" : "Off")
                        .font(.caption).fontWeight(.medium)
                }
                if !core.eq.autoReason.isEmpty {
                    Text(core.eq.autoReason)
                        .font(.caption2).foregroundStyle(.secondary)
                }

                HStack(spacing: 14) {
                    Button("Previous") { Task { await core.control("previous", value: nil) } }
                    Button(core.snapshot.state == .playing ? "Pause" : "Play") {
                        Task { await core.control("playpause", value: nil) }
                    }
                    Button("Next") { Task { await core.control("next", value: nil) } }
                }
                .controlSize(.regular)
                .padding(.top, 4)

                Text("\(core.libraryCount) library tracks indexed")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.vertical, 12)
    }
}
