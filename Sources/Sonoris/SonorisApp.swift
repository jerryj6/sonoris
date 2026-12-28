import SwiftUI
import AppKit
import CoreImage.CIFilterBuiltins
import ServiceManagement

@MainActor
final class AppUIState: ObservableObject {
    @Published var tab = 0
    @Published var popoverTab = 0
    @Published var popoverInit = false
    @Published var copiedMsg: String?
    @Published var confirmRotateKey = false
    @Published var editingID: String?
    @Published var editingName = ""
    @Published var scrubPos: Double?
    @Published var dragVol: Double?
    @Published var confirmRemoveID: String?
    @Published var loginItem = (SMAppService.mainApp.status == .enabled)
    private var toastTask: Task<Void, Never>?
    private var rotateTask: Task<Void, Never>?
    private var removeArmTask: Task<Void, Never>?
    private var lastVolSend = Date.distantPast

    func refreshLoginItem() {
        loginItem = (SMAppService.mainApp.status == .enabled)
    }

    func sendVolumeThrottled(_ v: Double, core: RelayCore, force: Bool = false) {
        let now = Date()
        guard force || now.timeIntervalSince(lastVolSend) >= 0.05 else { return }
        lastVolSend = now
        Task { await core.control("volume", value: v) }
    }

    func armRemoveDevice(_ id: String, execute: () -> Void) {
        if confirmRemoveID == id {
            confirmRemoveID = nil
            removeArmTask?.cancel()
            execute()
        } else {
            confirmRemoveID = id
            removeArmTask?.cancel()
            removeArmTask = Task {
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                if !Task.isCancelled && self.confirmRemoveID == id { self.confirmRemoveID = nil }
            }
        }
    }

    func copy(_ text: String, label: String = "Copied") {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedMsg = label
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if !Task.isCancelled { self.copiedMsg = nil }
        }
    }

    func armRotateKey(execute: () -> Void) {
        if confirmRotateKey {
            confirmRotateKey = false
            rotateTask?.cancel()
            execute()
        } else {
            confirmRotateKey = true
            rotateTask?.cancel()
            rotateTask = Task {
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                if !Task.isCancelled { self.confirmRotateKey = false }
            }
        }
    }

    func toggleLogin(_ on: Bool) {
        loginItem = on
        do {
            if on { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch {
            NSLog("[Sonoris] login item: \(error)")
        }
    }
}

@main
struct SonorisApp: App {
    @StateObject private var core: RelayCore
    @StateObject private var ui = AppUIState()

    init() {
        let c = RelayCore()
        _core = StateObject(wrappedValue: c)
        c.start()
    }

    var body: some Scene {
        MenuBarExtra {
            MenuContent(core: core, ui: ui)
        } label: {
            Image(nsImage: BrandArt.menuBarIcon(connected: core.musicRunning && !core.automationDenied))
        }
        .menuBarExtraStyle(.window)

        Window("Sonoris", id: "main") {
            MainWindow(core: core, ui: ui)
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)
    }
}

// MARK: - Brand & Helpers

enum BrandArt {
    static let accent = Color(red: 0.91, green: 0.23, blue: 0.29)

    static func color(fromHex hex: String) -> Color {
        let s = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        guard s.count == 6, let v = UInt64(s, radix: 16) else { return accent }
        return Color(red: Double((v >> 16) & 0xFF) / 255.0, green: Double((v >> 8) & 0xFF) / 255.0, blue: Double(v & 0xFF) / 255.0)
    }

    static func scheme(from mode: String) -> ColorScheme? {
        switch mode {
        case "dark": return .dark
        case "light": return .light
        default: return nil
        }
    }

    static let appIcon: NSImage = {
        if let url = Bundle.main.url(forResource: "icon-512", withExtension: "png", subdirectory: "Web"),
           let img = NSImage(contentsOf: url) {
            return img
        }
        if let img = NSApp?.applicationIconImage, img.isValid { return img }
        return NSImage(size: NSSize(width: 64, height: 64))
    }()

    // Centered 5-bar harmonic acoustic wave template icon matching the app icon.
    static func menuBarIcon(connected: Bool) -> NSImage {
        let s: CGFloat = 18
        let img = NSImage(size: NSSize(width: s, height: s), flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let heights: [CGFloat] = [4.0, 8.6, 12.6, 8.6, 4.0]
            let step: CGFloat = 3.0
            let startX = s * 0.5 - step * 2.0
            ctx.setStrokeColor(NSColor.black.cgColor)
            ctx.setLineWidth(1.8)
            ctx.setLineCap(.round)
            for (i, h) in heights.enumerated() {
                let x = startX + CGFloat(i) * step
                let y0 = (s - h) * 0.5
                ctx.move(to: CGPoint(x: x, y: y0))
                ctx.addLine(to: CGPoint(x: x, y: y0 + h))
            }
            ctx.strokePath()
            if !connected {
                ctx.setFillColor(NSColor.black.cgColor)
                ctx.fillEllipse(in: CGRect(x: 13.8, y: 12.8, width: 2.8, height: 2.8))
            }
            return true
        }
        img.isTemplate = true
        return img
    }
}

private func formatPIN(_ code: String) -> String {
    let d = code.filter(\.isNumber)
    guard d.count == 6 else { return code }
    let i = d.index(d.startIndex, offsetBy: 3)
    return "\(d[..<i]) \(d[i...])"
}

private func formatTime(_ seconds: Double) -> String {
    let t = max(0, Int(seconds.rounded()))
    return String(format: "%d:%02d", t / 60, t % 60)
}

@MainActor
private func activeNetLabel(_ core: RelayCore) -> String {
    if core.selectedKind != "auto", let ep = core.endpoints.first(where: { $0.kind == core.selectedKind }) {
        return ["wifi": "Wi-Fi", "bonjour": "Bonjour", "tailscale": "Tailscale", "localhost": "Local"][ep.kind] ?? "Wi-Fi"
    }
    if core.activeURL.contains("100.") { return "Tailscale" }
    if core.activeURL.contains(".local") { return "Bonjour" }
    if core.activeURL.contains("127.0.0.1") { return "Local" }
    return "Wi-Fi"
}

private func displayURL(_ raw: String) -> String {
    if let idx = raw.range(of: "?key=")?.lowerBound { return String(raw[..<idx]) }
    return raw
}

private func deviceSymbol(_ platform: String) -> String {
    let p = platform.lowercased()
    if p.contains("iphone") || p.contains("android") { return "iphone" }
    if p.contains("ipad") { return "ipad" }
    if p.contains("mac") { return "laptopcomputer" }
    return "globe"
}

private func volumeSymbol(_ volume: Int, muted: Bool) -> String {
    if muted || volume <= 0 { return "speaker.slash.fill" }
    if volume < 35 { return "speaker.wave.1.fill" }
    if volume < 72 { return "speaker.wave.2.fill" }
    return "speaker.wave.3.fill"
}

func openPrivacyPane(_ anchor: String) {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
        NSWorkspace.shared.open(url)
    }
}

// MARK: - Shared Views

struct AppIconView: View {
    let size: CGFloat
    var body: some View {
        let r = size * 0.23
        Image(nsImage: BrandArt.appIcon)
            .resizable()
            .interpolation(.high)
            .scaledToFill()
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: r, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: r, style: .continuous).strokeBorder(.primary.opacity(0.12), lineWidth: 0.5))
    }
}

struct ArtworkView: View {
    let image: NSImage?
    let size: CGFloat
    let radius: CGFloat

    var body: some View {
        Group {
            if let img = image {
                Image(nsImage: img).resizable().interpolation(.high).scaledToFill()
            } else {
                ZStack {
                    Color.primary.opacity(0.07)
                    Image(systemName: "music.note")
                        .font(.system(size: max(14, size * 0.34), weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(.primary.opacity(0.10), lineWidth: 0.5))
        .shadow(color: .black.opacity(size > 100 ? 0.20 : 0.12), radius: size > 100 ? 12 : 4, y: size > 100 ? 5 : 2)
    }
}

struct StatusDot: View {
    let ok: Bool
    var size: CGFloat = 7
    var body: some View { Circle().fill(ok ? Color.green : Color.orange).frame(width: size, height: size) }
}

struct QRImage: View {
    let string: String
    private static let ctx = CIContext()

    private var image: NSImage? {
        let f = CIFilter.qrCodeGenerator()
        f.message = Data(string.utf8)
        f.correctionLevel = "M"
        guard let out = f.outputImage?.transformed(by: .init(scaleX: 7, y: 7)),
              let cg = Self.ctx.createCGImage(out, from: out.extent) else { return nil }
        return NSImage(cgImage: cg, size: .init(width: cg.width, height: cg.height))
    }

    var body: some View {
        if let ns = image { Image(nsImage: ns).interpolation(.none).resizable().scaledToFit() }
        else { Color.gray.opacity(0.15) }
    }
}

// MARK: - Menu Bar Popover (Native macOS 26 Liquid Glass, Fixed Height)

struct MenuContent: View {
    @ObservedObject var core: RelayCore
    @ObservedObject var ui: AppUIState
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss

    private var accent: Color { BrandArt.color(fromHex: core.accentHex) }

    private var missingCount: Int {
        var n = 0
        if !core.automationOK { n += 1 }
        if !core.accessibilityOK { n += 1 }
        if !(core.streamPermissionOK || core.isDemoMode) { n += 1 }
        return n
    }

    private var statusText: String {
        let net = activeNetLabel(core)
        if core.clientCount > 0 { return "\(core.clientCount) live · \(net)" }
        if !core.devices.isEmpty { return "\(core.devices.count) paired · \(net)" }
        return "Ready · \(net)"
    }

    private func openMain(tab: Int = 0) {
        ui.tab = tab
        dismiss()
        for w in NSApp.windows where w.className.contains("MenuBarExtra") || w.level == .popUpMenu || w.level == .statusBar {
            w.orderOut(nil)
        }
        DispatchQueue.main.async {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    var body: some View {
        VStack(spacing: 12) {
            // Header
            HStack(spacing: 8) {
                AppIconView(size: 26)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Sonoris").font(.system(size: 13.5, weight: .semibold))
                    HStack(spacing: 4) {
                        StatusDot(ok: core.musicRunning && !core.automationDenied, size: 6)
                        Text(statusText).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                Picker("", selection: $ui.popoverTab) {
                    Text("Remote").tag(0)
                    Text("Pair").tag(1)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 116)
            }

            Divider()

            Group {
                if ui.popoverTab == 0 {
                    remotePane
                } else {
                    pairPane
                }
            }
            .frame(minHeight: 248, alignment: .top)

            Divider()

            // Footer
            HStack(spacing: 6) {
                Toggle("Launch at login", isOn: Binding(get: { ui.loginItem }, set: ui.toggleLogin))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                Spacer()
                Button("Setup…") { openMain(tab: 0) }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                Button("Quit") { NSApplication.shared.terminate(nil) }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .keyboardShortcut("q")
            }
        }
        .padding(14)
        .frame(width: 316)
        .fixedSize(horizontal: false, vertical: true)
        .tint(accent)
        .preferredColorScheme(BrandArt.scheme(from: core.themeMode))
        .onAppear {
            ui.refreshLoginItem()
            core.refreshPermissions()
            if !ui.popoverInit {
                ui.popoverInit = true
                ui.popoverTab = core.devices.isEmpty ? 1 : 0
            }
        }
    }

    private var remotePane: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                ArtworkView(image: core.currentArtwork, size: 58, radius: 12)
                VStack(alignment: .leading, spacing: 3) {
                    if let t = core.snapshot.track {
                        Text(t.name).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                        Text(t.artist).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                        Button {
                            Task { await core.applyEQ(enabled: !core.eq.enabled) }
                        } label: {
                            Label(core.eq.enabled ? core.eq.profileName : "EQ Off", systemImage: "waveform")
                                .font(.system(size: 10.5, weight: .medium))
                        }
                        .buttonStyle(.glass)
                        .controlSize(.mini)
                        .tint(core.eq.enabled ? accent : nil)
                    } else {
                        Text(core.musicRunning ? "Nothing playing" : "Music not running")
                            .font(.system(size: 13.5, weight: .semibold)).foregroundStyle(.secondary)
                        Text("Start playback on Mac or iPhone")
                            .font(.system(size: 11)).foregroundStyle(.tertiary).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }

            // Scrubbable progress bar
            if let t = core.snapshot.track, t.duration > 0 {
                let shownPos = ui.scrubPos ?? core.snapshot.position
                VStack(spacing: 3) {
                    Slider(
                        value: Binding(
                            get: { max(0, min(t.duration, ui.scrubPos ?? core.snapshot.position)) },
                            set: { ui.scrubPos = $0 }
                        ),
                        in: 0...max(1, t.duration),
                        onEditingChanged: { editing in
                            if !editing, let target = ui.scrubPos {
                                ui.scrubPos = nil
                                Task { await core.control("seek", value: target) }
                            }
                        }
                    )
                    .controlSize(.mini)
                    .tint(accent)
                    .accessibilityLabel("Playback position")
                    HStack {
                        Text(formatTime(shownPos))
                        Spacer()
                        Text("-\(formatTime(max(0, t.duration - shownPos)))")
                    }
                    .font(.system(size: 10, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
                }
            }

            // Native circular Liquid Glass transport controls
            GlassEffectContainer(spacing: 16) {
                HStack(spacing: 16) {
                    Spacer()
                    Button { Task { await core.control("previous", value: nil) } } label: {
                        Image(systemName: "backward.end.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .frame(width: 34, height: 34)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .help("Previous")
                    .accessibilityLabel("Previous track")

                    Button { Task { await core.control("playpause", value: nil) } } label: {
                        Image(systemName: core.snapshot.state == .playing ? "pause.fill" : "play.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .offset(x: core.snapshot.state == .playing ? 0 : 1.5)
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.circle)
                    .tint(accent)
                    .help(core.snapshot.state == .playing ? "Pause" : "Play")
                    .accessibilityLabel(core.snapshot.state == .playing ? "Pause" : "Play")

                    Button { Task { await core.control("next", value: nil) } } label: {
                        Image(systemName: "forward.end.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .frame(width: 34, height: 34)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .help("Next")
                    .accessibilityLabel("Next track")
                    Spacer()
                }
            }

            // Volume (or honest lossless stream lock status when Mac is muted for iPhone playback)
            if !core.activeStreamSummary.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "waveform")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(accent)
                    Text("\(core.activeStreamSummary) · Mac muted")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.quaternary.opacity(0.55), in: Capsule())
            } else {
                HStack(spacing: 8) {
                    Button {
                        Task { await core.control("mute", value: core.snapshot.mute ? 0 : 1) }
                    } label: {
                        Image(systemName: volumeSymbol(core.snapshot.volume, muted: core.snapshot.mute))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .frame(width: 18)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(core.snapshot.mute ? "Unmute" : "Mute")
                    Slider(
                        value: Binding(
                            get: { ui.dragVol ?? Double(core.snapshot.mute ? 0 : core.snapshot.volume) },
                            set: { v in
                                ui.dragVol = v
                                ui.sendVolumeThrottled(v, core: core)
                            }
                        ),
                        in: 0...100,
                        onEditingChanged: { editing in
                            if !editing, let v = ui.dragVol {
                                ui.dragVol = nil
                                ui.sendVolumeThrottled(v, core: core, force: true)
                            }
                        }
                    )
                    .controlSize(.small)
                    .tint(accent)
                    .accessibilityLabel("Volume")
                    Image(systemName: "speaker.wave.3.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
            }

            // Compact pairing / permission strip
            HStack(spacing: 8) {
                if missingCount > 0 {
                    Button { openMain(tab: 0) } label: {
                        Label("\(missingCount) permission\(missingCount == 1 ? "" : "s") needed", systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.orange)
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                } else {
                    Text("PIN")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                    Text(formatPIN(core.pairingCode))
                        .font(.system(size: 13.5, weight: .bold, design: .monospaced))
                }
                Spacer()
                Button { ui.copy(core.activeURL, label: "URL") } label: {
                    Label(ui.copiedMsg == "URL" ? "Copied" : "Copy Link", systemImage: ui.copiedMsg == "URL" ? "checkmark" : "link")
                        .font(.system(size: 11))
                }
                .buttonStyle(.glass)
                .controlSize(.small)
            }
        }
    }

    private var pairPane: some View {
        VStack(spacing: 10) {
            QRImage(string: core.activeURL)
                .frame(width: 124, height: 124)
                .padding(7)
                .background(.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .shadow(color: .black.opacity(0.08), radius: 4, y: 1)

            HStack(spacing: 8) {
                Text(formatPIN(core.pairingCode))
                    .font(.system(size: 19, weight: .bold, design: .monospaced))
                    .tracking(0.6)
                Button { core.rotatePairingCode() } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.glass)
                .controlSize(.small)
                .help("New PIN")
                .accessibilityLabel("Generate new pairing PIN")
            }

            Text(displayURL(core.activeURL))
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 10)
                .padding(.vertical, 3)
                .background(.quaternary.opacity(0.5), in: Capsule())

            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    Button(ui.copiedMsg == "URL" ? "Copied" : "Copy Link") {
                        ui.copy(core.activeURL, label: "URL")
                    }
                    .buttonStyle(.glassProminent)
                    .tint(accent)
                    .controlSize(.small)

                    Button(ui.copiedMsg == "Key" ? "Copied" : "Copy Key") {
                        ui.copy(core.accessKey, label: "Key")
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)

                    Button {
                        if let u = URL(string: core.activeURL) { NSWorkspace.shared.open(u) }
                    } label: {
                        Image(systemName: "safari")
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .help("Open in browser")
                    .accessibilityLabel("Open Sonoris in browser")
                }
            }
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Main Companion Window (Setup, Devices, Now Playing)

struct PermissionsCard: View {
    @ObservedObject var core: RelayCore

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                permRow(
                    "Music Automation",
                    ok: core.automationOK,
                    detail: core.automationDenied ? "Enable Sonoris in Privacy & Security → Automation." : "Open Music.app to verify playback control.",
                    actionLabel: core.automationDenied ? "Open Settings" : "Verify"
                ) {
                    if core.automationDenied { openPrivacyPane("Privacy_Automation") }
                    else {
                        let m = core.music
                        m.ensureRunning()
                        Task { core.automationOK = await Task.detached { m.probeAutomation() }.value }
                    }
                }
                Divider()
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Apple Music Remote").font(.system(size: 12.5, weight: .medium))
                        if let pin = core.dacpPairingPIN {
                            Text("In Music sidebar → Devices → Sonoris → enter \(pin)")
                                .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        } else if !core.dacpPaired {
                            Text("Pair once so drag, remove, jump & clear edit Music's queue in the background.")
                                .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        } else if !core.dacpConnected {
                            Text("Paired. Connects automatically when Music is open.")
                                .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: 6)
                    if let pin = core.dacpPairingPIN {
                        HStack(spacing: 6) {
                            Text(pin)
                                .font(.system(size: 13, weight: .bold, design: .monospaced))
                                .padding(.horizontal, 8).padding(.vertical, 3)
                                .background(.quaternary.opacity(0.7), in: Capsule())
                            Button("Cancel") { core.cancelDACPPairing() }
                                .buttonStyle(.glass)
                                .controlSize(.small)
                        }
                    } else if core.dacpConnected {
                        HStack(spacing: 6) {
                            Label("Connected", systemImage: "checkmark.circle.fill")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.green)
                            Button("Unpair") { core.unpairDACP() }
                                .buttonStyle(.plain)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.tertiary)
                        }
                    } else if core.dacpPaired {
                        HStack(spacing: 6) {
                            Label("Paired", systemImage: "checkmark.circle")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                            Button("Unpair") { core.unpairDACP() }
                                .buttonStyle(.plain)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.tertiary)
                        }
                    } else {
                        Button("Pair") { core.startDACPPairing() }
                            .buttonStyle(.glassProminent)
                            .controlSize(.small)
                    }
                }
                Divider()
                permRow(
                    "Studio Audio & Streaming",
                    ok: core.dspEngineLive || core.streamPermissionOK || core.isDemoMode,
                    detail: "Powers the built-in parametric EQ, live DJ deck, and 24-bit lossless iPhone stream.",
                    actionLabel: "Grant"
                ) {
                    _ = AudioStreamer.requestPermission()
                    _ = CoreAudioTap.shared.ensureStarted()
                    core.refreshPermissions()
                }
                Divider()
                permRow(
                    "Accessibility",
                    ok: core.accessibilityOK,
                    detail: "Optional: enables playing and queuing songs from Apple Music catalog search.",
                    actionLabel: "Grant"
                ) {
                    _ = core.music.isAccessibilityTrusted(prompt: true)
                }
            }
            .padding(4)
        } label: {
            Text("Setup & Permissions").font(.subheadline).fontWeight(.semibold).foregroundStyle(.secondary)
        }
    }

    private func permRow(_ title: String, ok: Bool, detail: String, actionLabel: String, action: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 12.5, weight: .medium))
                if !ok {
                    Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 6)
            if ok {
                Label("Granted", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.green)
            } else {
                Button(actionLabel, action: action)
                    .buttonStyle(.glass)
                    .controlSize(.small)
            }
        }
    }
}

struct MainWindow: View {
    @ObservedObject var core: RelayCore
    @ObservedObject var ui: AppUIState
    private var accent: Color { BrandArt.color(fromHex: core.accentHex) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                AppIconView(size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Sonoris").font(.system(size: 18, weight: .bold))
                    Text("\(core.libraryCount) songs · \(core.devices.count) paired · \(core.clientCount) live")
                        .font(.system(size: 11.5)).monospacedDigit().foregroundStyle(.secondary)
                }
                Spacer()
                Picker("", selection: $ui.tab) {
                    Text("Setup").tag(0)
                    Text(core.devices.isEmpty ? "Devices" : "Devices (\(core.devices.count))").tag(1)
                    Text("Now Playing").tag(2)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 304)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Divider()

            Group {
                if ui.tab == 0 { setupView }
                else if ui.tab == 1 { devicesView }
                else { nowPlayingView }
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(width: 680, height: 536)
        .tint(accent)
        .preferredColorScheme(BrandArt.scheme(from: core.themeMode))
        .onAppear {
            ui.refreshLoginItem()
            core.refreshPermissions()
        }
    }

    private var setupView: some View {
        VStack(spacing: 14) {
            HStack(alignment: .top, spacing: 16) {
                GroupBox {
                    VStack(spacing: 12) {
                        QRImage(string: core.activeURL)
                            .frame(width: 152, height: 152)
                            .padding(8)
                            .background(.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .shadow(color: .black.opacity(0.08), radius: 4, y: 1)

                        HStack(spacing: 6) {
                            Text(formatPIN(core.pairingCode))
                                .font(.system(size: 20, weight: .bold, design: .monospaced))
                                .tracking(0.6)
                            Button { core.rotatePairingCode() } label: { Image(systemName: "arrow.clockwise") }
                                .buttonStyle(.glass)
                                .controlSize(.small)
                                .help("Generate new PIN")
                                .accessibilityLabel("Generate new pairing PIN")
                        }

                        VStack(alignment: .leading, spacing: 5) {
                            stepRow("1", "Scan with iPhone Safari")
                            stepRow("2", "Share → Add to Home Screen")
                            stepRow("3", "Enter the PIN once")
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(6)
                }
                .frame(width: 224)

                ScrollView {
                VStack(spacing: 12) {
                    GroupBox {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text("Network").font(.system(size: 12.5, weight: .medium))
                                Spacer()
                                Picker("", selection: $core.selectedKind) {
                                    Text("Auto (Best)").tag("auto")
                                    ForEach(core.endpoints) { ep in
                                        Text("\(ep.label) (\(ep.detail))").tag(ep.kind)
                                    }
                                }
                                .labelsHidden()
                                .controlSize(.small)
                                .frame(width: 230)
                            }

                            Text(displayURL(core.activeURL))
                                .font(.system(size: 11.5, design: .monospaced))
                                .textSelection(.enabled)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                            GlassEffectContainer(spacing: 8) {
                                HStack(spacing: 8) {
                                    Button(ui.copiedMsg == "URL" ? "Copied Link" : "Copy Link") {
                                        ui.copy(core.activeURL, label: "URL")
                                    }
                                    .buttonStyle(.glassProminent)
                                    .tint(accent)
                                    .controlSize(.small)

                                    Button(ui.copiedMsg == "Key" ? "Copied Key" : "Copy Key") {
                                        ui.copy(core.accessKey, label: "Key")
                                    }
                                    .buttonStyle(.glass)
                                    .controlSize(.small)

                                    Button("Open Remote") {
                                        if let u = URL(string: core.activeURL) { NSWorkspace.shared.open(u) }
                                    }
                                    .buttonStyle(.glass)
                                    .controlSize(.small)
                                }
                            }

                            Text("Bonjour (.local) survives DHCP changes. Tailscale works away from home.")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(4)
                    } label: {
                        Text("Connection").font(.subheadline).fontWeight(.semibold).foregroundStyle(.secondary)
                    }

                    PermissionsCard(core: core)
                }
                .frame(maxWidth: .infinity)
                }
                .scrollBounceBehavior(.basedOnSize)
            }

            Spacer(minLength: 0)
            Divider()
            HStack {
                Toggle("Launch at login", isOn: Binding(get: { ui.loginItem }, set: ui.toggleLogin))
                    .font(.system(size: 12))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                Spacer()
                Button("Privacy Settings…") { openPrivacyPane("Privacy_Automation") }
                    .buttonStyle(.glass)
                    .controlSize(.small)
            }
        }
    }

    private func stepRow(_ num: String, _ text: String) -> some View {
        HStack(spacing: 7) {
            Text(num)
                .font(.system(size: 9.5, weight: .bold))
                .foregroundStyle(accent)
                .frame(width: 16, height: 16)
                .background(Circle().fill(accent.opacity(0.14)))
            Text(text).font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }

    private var devicesView: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Paired Devices").font(.system(size: 15, weight: .semibold))
                Spacer()
                Button(ui.confirmRotateKey ? "Confirm Rotate?" : "Rotate Access Key") {
                    ui.armRotateKey { core.rotateAccessKey() }
                }
                .buttonStyle(.glassProminent)
                .tint(ui.confirmRotateKey ? .red : nil)
                .controlSize(.small)
            }

            if core.devices.isEmpty {
                GroupBox {
                    VStack(spacing: 10) {
                        Image(systemName: "iphone.radiowaves.left.and.right")
                            .font(.system(size: 28)).foregroundStyle(.tertiary)
                        Text("No devices paired yet").font(.system(size: 14, weight: .semibold))
                        Text("Scan the QR code in Setup using iPhone Safari.").font(.system(size: 12)).foregroundStyle(.secondary)
                        Button("Go to Setup") { ui.tab = 0 }
                            .buttonStyle(.glassProminent)
                            .tint(accent)
                            .controlSize(.small)
                    }
                    .frame(maxWidth: .infinity, minHeight: 230)
                }
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(core.devices) { dev in
                            GroupBox {
                                HStack(spacing: 12) {
                                    ZStack(alignment: .bottomTrailing) {
                                        Image(systemName: deviceSymbol(dev.platform))
                                            .font(.system(size: 15, weight: .medium))
                                            .frame(width: 34, height: 34)
                                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.quaternary))
                                        Circle()
                                            .fill(dev.online ? Color.green : Color.secondary.opacity(0.45))
                                            .frame(width: 8, height: 8)
                                            .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
                                            .offset(x: 2, y: 2)
                                    }

                                    VStack(alignment: .leading, spacing: 2) {
                                        if ui.editingID == dev.id {
                                            HStack(spacing: 6) {
                                                TextField("Device name", text: $ui.editingName)
                                                    .textFieldStyle(.roundedBorder)
                                                    .frame(width: 190)
                                                    .onSubmit { core.renameDevice(id: dev.id, name: ui.editingName); ui.editingID = nil }
                                                Button("Save") { core.renameDevice(id: dev.id, name: ui.editingName); ui.editingID = nil }
                                                    .buttonStyle(.glassProminent).tint(accent).controlSize(.small)
                                                Button("Cancel") { ui.editingID = nil }
                                                    .buttonStyle(.glass).controlSize(.small)
                                            }
                                        } else {
                                            HStack(spacing: 6) {
                                                Text(dev.name).font(.system(size: 13, weight: .semibold))
                                                if dev.pwa {
                                                    Text("PWA").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(accent)
                                                        .padding(.horizontal, 6).padding(.vertical, 1.5)
                                                        .background(Capsule().fill(accent.opacity(0.14)))
                                                }
                                                if dev.online {
                                                    Text("Live").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(.green)
                                                        .padding(.horizontal, 6).padding(.vertical, 1.5)
                                                        .background(Capsule().fill(Color.green.opacity(0.13)))
                                                }
                                            }
                                        }
                                        Text("\(dev.platform) · \(dev.browser) · \(dev.transport) (\(dev.ip))")
                                            .font(.system(size: 11)).foregroundStyle(.secondary)
                                    }

                                    Spacer()

                                    if ui.editingID != dev.id {
                                        GlassEffectContainer(spacing: 6) {
                                            HStack(spacing: 6) {
                                                Button { ui.editingID = dev.id; ui.editingName = dev.name; ui.confirmRemoveID = nil } label: {
                                                    Image(systemName: "pencil")
                                                }
                                                .buttonStyle(.glass).controlSize(.small).help("Rename device")
                                                .accessibilityLabel("Rename \(dev.name)")

                                                Button {
                                                    ui.armRemoveDevice(dev.id) { core.removeDevice(id: dev.id) }
                                                } label: {
                                                    if ui.confirmRemoveID == dev.id {
                                                        Text("Confirm?").font(.system(size: 11, weight: .semibold)).foregroundStyle(.red)
                                                    } else {
                                                        Image(systemName: "trash").foregroundStyle(.red)
                                                    }
                                                }
                                                .buttonStyle(.glass).controlSize(.small)
                                                .help(ui.confirmRemoveID == dev.id ? "Click again to revoke device" : "Remove device")
                                                .accessibilityLabel("Remove \(dev.name)")
                                            }
                                        }
                                    }
                                }
                                .padding(2)
                            }
                        }
                    }
                }
            }
        }
    }

    private var nowPlayingView: some View {
        GroupBox {
            HStack(spacing: 28) {
                ArtworkView(image: core.currentArtwork, size: 196, radius: 18)

                VStack(alignment: .leading, spacing: 10) {
                    if let t = core.snapshot.track {
                        Text(t.name).font(.system(size: 24, weight: .bold)).lineLimit(2)
                        Text("\(t.artist) · \(t.album)").font(.system(size: 15)).foregroundStyle(.secondary).lineLimit(1)

                        Button { Task { await core.applyEQ(enabled: !core.eq.enabled) } } label: {
                            Label(core.eq.enabled ? "\(core.eq.profileName)\(core.eqAutoEnabled ? " · Auto" : "")" : "Equalizer Off", systemImage: "waveform")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                        .buttonStyle(.glass)
                        .tint(core.eq.enabled ? accent : nil)
                        .controlSize(.small)

                        if t.duration > 0 {
                            let shownPos = ui.scrubPos ?? core.snapshot.position
                            VStack(spacing: 4) {
                                Slider(
                                    value: Binding(
                                        get: { max(0, min(t.duration, ui.scrubPos ?? core.snapshot.position)) },
                                        set: { ui.scrubPos = $0 }
                                    ),
                                    in: 0...max(1, t.duration),
                                    onEditingChanged: { editing in
                                        if !editing, let target = ui.scrubPos {
                                            ui.scrubPos = nil
                                            Task { await core.control("seek", value: target) }
                                        }
                                    }
                                )
                                .controlSize(.small)
                                .tint(accent)
                                .accessibilityLabel("Playback position")
                                HStack {
                                    Text(formatTime(shownPos))
                                    Spacer()
                                    Text("-\(formatTime(max(0, t.duration - shownPos)))")
                                }
                                .font(.system(size: 10.5, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(.tertiary)
                            }
                            .padding(.top, 4)
                        }
                    } else {
                        Text(core.musicRunning ? "Nothing playing" : "Music not running")
                            .font(.system(size: 20, weight: .semibold)).foregroundStyle(.secondary)
                        Text("Start playback from Music.app or your paired iPhone.")
                            .font(.system(size: 13)).foregroundStyle(.tertiary)
                    }

                    GlassEffectContainer(spacing: 16) {
                        HStack(spacing: 16) {
                            Button { Task { await core.control("previous", value: nil) } } label: {
                                Image(systemName: "backward.end.fill")
                                    .font(.system(size: 15, weight: .semibold))
                                    .frame(width: 40, height: 40)
                            }
                            .buttonStyle(.glass)
                            .buttonBorderShape(.circle)
                            .accessibilityLabel("Previous track")

                            Button { Task { await core.control("playpause", value: nil) } } label: {
                                Image(systemName: core.snapshot.state == .playing ? "pause.fill" : "play.fill")
                                    .font(.system(size: 18, weight: .semibold))
                                    .offset(x: core.snapshot.state == .playing ? 0 : 1.5)
                                    .frame(width: 50, height: 50)
                            }
                            .buttonStyle(.glassProminent)
                            .buttonBorderShape(.circle)
                            .tint(accent)
                            .accessibilityLabel(core.snapshot.state == .playing ? "Pause" : "Play")

                            Button { Task { await core.control("next", value: nil) } } label: {
                                Image(systemName: "forward.end.fill")
                                    .font(.system(size: 15, weight: .semibold))
                                    .frame(width: 40, height: 40)
                            }
                            .buttonStyle(.glass)
                            .buttonBorderShape(.circle)
                            .accessibilityLabel("Next track")
                        }
                    }
                    .padding(.top, 4)

                    if !core.activeStreamSummary.isEmpty {
                        HStack(spacing: 8) {
                            Image(systemName: "waveform")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(accent)
                            Text("Streaming \(core.activeStreamSummary) to device · Mac speakers muted")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(.quaternary.opacity(0.55), in: Capsule())
                    } else {
                        HStack(spacing: 8) {
                            Button { Task { await core.control("mute", value: core.snapshot.mute ? 0 : 1) } } label: {
                                Image(systemName: volumeSymbol(core.snapshot.volume, muted: core.snapshot.mute))
                                    .font(.system(size: 12)).foregroundStyle(.secondary).frame(width: 20)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(core.snapshot.mute ? "Unmute" : "Mute")
                            Slider(
                                value: Binding(
                                    get: { ui.dragVol ?? Double(core.snapshot.mute ? 0 : core.snapshot.volume) },
                                    set: { v in
                                        ui.dragVol = v
                                        ui.sendVolumeThrottled(v, core: core)
                                    }
                                ),
                                in: 0...100,
                                onEditingChanged: { editing in
                                    if !editing, let v = ui.dragVol {
                                        ui.dragVol = nil
                                        ui.sendVolumeThrottled(v, core: core, force: true)
                                    }
                                }
                            )
                            .controlSize(.small)
                            .tint(accent)
                            .accessibilityLabel("Volume")
                            Image(systemName: "speaker.wave.3.fill").font(.system(size: 11)).foregroundStyle(.tertiary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
