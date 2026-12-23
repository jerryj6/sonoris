import SwiftUI
import AppKit
import CoreImage.CIFilterBuiltins
import ServiceManagement

@MainActor
final class AppUIState: ObservableObject {
    @Published var tab = 0
    @Published var copiedMsg: String?
    @Published var showQR = false
    @Published var confirmRotateKey = false
    @Published var editingID: String?
    @Published var editingName = ""
    @Published var loginItem = (SMAppService.mainApp.status == .enabled)
    private var toastTask: Task<Void, Never>?
    private var rotateResetTask: Task<Void, Never>?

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
            rotateResetTask?.cancel()
            execute()
        } else {
            confirmRotateKey = true
            rotateResetTask?.cancel()
            rotateResetTask = Task {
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
        .defaultLaunchBehavior(.presented)
    }
}

// MARK: - Brand & Helpers

enum BrandArt {
    static let accent = Color(red: 0.91, green: 0.23, blue: 0.29)

    static let appIcon: NSImage = {
        if let url = Bundle.main.url(forResource: "icon-512", withExtension: "png", subdirectory: "Web"),
           let img = NSImage(contentsOf: url) {
            return img
        }
        if let img = NSApp?.applicationIconImage, img.isValid {
            return img
        }
        return NSImage(size: NSSize(width: 64, height: 64))
    }()

    private static let blurCtx = CIContext()
    private static var lastBlurKey: ObjectIdentifier?
    private static var lastBlurImg: NSImage?

    static func blurredAmbient(from img: NSImage?) -> NSImage? {
        guard let img else { return nil }
        let key = ObjectIdentifier(img)
        if key == lastBlurKey, let cached = lastBlurImg { return cached }
        guard let tiff = img.tiffRepresentation,
              let ci = CIImage(data: tiff) else { return nil }
        let ext = ci.extent
        let scale = min(1.0, 140.0 / max(1.0, max(ext.width, ext.height)))
        let small = ci.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let target = small.extent
        guard let out = small.clampedToExtent()
            .applyingGaussianBlur(sigma: 18)
            .cropped(to: target) as CIImage?,
              let cg = blurCtx.createCGImage(out, from: target) else { return nil }
        let res = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        lastBlurKey = key
        lastBlurImg = res
        return res
    }

    // Monochrome template S-wave matching the redesigned app icon geometry.
    static func menuBarIcon(connected: Bool) -> NSImage {
        let s: CGFloat = 18
        let img = NSImage(size: NSSize(width: s, height: s), flipped: false) { _ in
            let midX = s * 0.50
            let midY = s * 0.50
            let rx: CGFloat = 3.25
            let ry: CGFloat = 2.60
            let path = CGMutablePath()

            func appendElliptical(_ p: CGMutablePath, moveFirst: Bool, center: CGPoint, startAngle: CGFloat, endAngle: CGFloat) {
                let total = endAngle - startAngle
                let segs = 6
                let dTheta = total / CGFloat(segs)
                let k = (4.0 / 3.0) * tan(dTheta / 4.0)
                func pt(_ t: CGFloat) -> CGPoint { CGPoint(x: center.x + rx * cos(t), y: center.y + ry * sin(t)) }
                func dv(_ t: CGFloat) -> CGPoint { CGPoint(x: -rx * sin(t), y: ry * cos(t)) }
                if moveFirst { p.move(to: pt(startAngle)) }
                for i in 0..<segs {
                    let t0 = startAngle + CGFloat(i) * dTheta
                    let t1 = t0 + dTheta
                    let p0 = pt(t0), d0 = dv(t0)
                    let p1 = pt(t1), d1 = dv(t1)
                    p.addCurve(to: p1,
                               control1: CGPoint(x: p0.x + k * d0.x, y: p0.y + k * d0.y),
                               control2: CGPoint(x: p1.x - k * d1.x, y: p1.y - k * d1.y))
                }
            }

            appendElliptical(path, moveFirst: true, center: CGPoint(x: midX, y: midY + ry), startAngle: .pi * 0.18, endAngle: .pi * 1.50)
            appendElliptical(path, moveFirst: false, center: CGPoint(x: midX, y: midY - ry), startAngle: .pi * 0.50, endAngle: -.pi * 0.82)

            var xf = CGAffineTransform(translationX: midX, y: midY)
                .rotated(by: -5.0 * .pi / 180.0)
                .translatedBy(x: -midX, y: -midY)
            let tilted = path.copy(using: &xf) ?? path

            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            NSColor.black.set()
            ctx.addPath(tilted)
            ctx.setLineWidth(2.15)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.strokePath()

            if !connected {
                ctx.fillEllipse(in: CGRect(x: 13.6, y: 12.8, width: 3.1, height: 3.1))
            }
            return true
        }
        img.isTemplate = true
        return img
    }
}

private func formatPIN(_ code: String) -> String {
    let digits = code.filter(\.isNumber)
    guard digits.count == 6 else { return code }
    let idx = digits.index(digits.startIndex, offsetBy: 3)
    return "\(digits[..<idx]) \(digits[idx...])"
}

private func formatTime(_ seconds: Double) -> String {
    let total = max(0, Int(seconds.rounded()))
    return String(format: "%d:%02d", total / 60, total % 60)
}

@MainActor
private func activeTransportLabel(_ core: RelayCore) -> String {
    if core.selectedKind != "auto", let ep = core.endpoints.first(where: { $0.kind == core.selectedKind }) {
        return shortNetworkName(ep.kind)
    }
    if core.activeURL.contains("100.") { return "Tailscale" }
    if core.activeURL.contains(".local") { return "Bonjour" }
    if core.activeURL.contains("127.0.0.1") { return "Local" }
    return "Wi-Fi"
}

private func shortNetworkName(_ kind: String) -> String {
    switch kind {
    case "wifi": return "Wi-Fi"
    case "bonjour": return "Bonjour"
    case "tailscale": return "Tailscale"
    case "localhost": return "This Mac"
    default: return "Wi-Fi"
    }
}

private func displayURL(_ raw: String) -> String {
    if let idx = raw.range(of: "?key=")?.lowerBound { return String(raw[..<idx]) }
    return raw
}

private func deviceSymbol(platform: String) -> String {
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

// MARK: - Reusable Native UI Primitives

struct AppIconView: View {
    let size: CGFloat
    var radius: CGFloat? = nil

    var body: some View {
        let r = radius ?? size * 0.23
        Image(nsImage: BrandArt.appIcon)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fill)
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: r, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: r, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
            )
            .shadow(color: .black.opacity(0.16), radius: size > 30 ? 4 : 2, y: 1)
    }
}

struct ArtworkView: View {
    let image: NSImage?
    let size: CGFloat
    let cornerRadius: CGFloat

    var body: some View {
        Group {
            if let img = image {
                Image(nsImage: img)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
            } else {
                ZStack {
                    Color.primary.opacity(0.08)
                    Image(systemName: "music.note")
                        .font(.system(size: max(14, size * 0.34), weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(size > 100 ? 0.22 : 0.14), radius: size > 100 ? 14 : 4, y: size > 100 ? 6 : 2)
    }
}

struct InsetCard<Content: View>: View {
    var radius: CGFloat = 13
    var padding: CGFloat = 12
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(padding)
            .background(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(Color.primary.opacity(0.048))
            )
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.085), lineWidth: 0.5)
            )
    }
}

final class HoverState: ObservableObject {
    @Published var on = false
}

struct HoverIconButton: View {
    let systemName: String
    var size: CGFloat = 26
    var iconSize: CGFloat = 12
    var active: Bool = false
    var tint: Color = .primary
    var filled: Bool = false
    var help: String = ""
    let action: () -> Void

    @StateObject private var hover = HoverState()

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: iconSize, weight: .semibold))
                .foregroundStyle(active ? BrandArt.accent : tint)
                .frame(width: size, height: size)
                .background(
                    Circle().fill(
                        active ? BrandArt.accent.opacity(hover.on ? 0.20 : 0.14)
                        : filled ? Color.primary.opacity(hover.on ? 0.16 : 0.10)
                        : Color.primary.opacity(hover.on ? 0.09 : 0)
                    )
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hover.on = $0 }
        .help(help)
    }
}

struct PillButtonStyle: ButtonStyle {
    enum Kind { case accent, neutral, subtle, destructive }
    var kind: Kind = .neutral
    var horizontalPadding: CGFloat = 10
    var verticalPadding: CGFloat = 5
    var expand: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        PillButtonBody(configuration: configuration, kind: kind, hPad: horizontalPadding, vPad: verticalPadding, expand: expand)
    }

    private struct PillButtonBody: View {
        let configuration: Configuration
        let kind: Kind
        let hPad: CGFloat
        let vPad: CGFloat
        let expand: Bool
        @StateObject private var hover = HoverState()

        var body: some View {
            let fg: Color = {
                switch kind {
                case .accent, .destructive: return .white
                case .neutral: return .primary
                case .subtle: return .secondary
                }
            }()
            let bg: Color = {
                switch kind {
                case .accent: return BrandArt.accent.opacity(hover.on ? 0.92 : 1.0)
                case .destructive: return Color.red.opacity(hover.on ? 0.90 : 0.98)
                case .neutral: return Color.primary.opacity(hover.on ? 0.13 : 0.085)
                case .subtle: return Color.primary.opacity(hover.on ? 0.08 : 0.0)
                }
            }()
            configuration.label
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(fg)
                .frame(maxWidth: expand ? .infinity : nil)
                .padding(.horizontal, hPad)
                .padding(.vertical, vPad)
                .background(Capsule().fill(bg))
                .opacity(configuration.isPressed ? 0.78 : 1.0)
                .contentShape(Capsule())
                .onHover { hover.on = $0 }
        }
    }
}

struct StatusDot: View {
    let ok: Bool
    var size: CGFloat = 7
    var body: some View {
        Circle()
            .fill(ok ? Color.green : Color.orange)
            .frame(width: size, height: size)
    }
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
        if let ns = image {
            Image(nsImage: ns).interpolation(.none).resizable().scaledToFit()
        } else {
            Color.gray.opacity(0.15)
        }
    }
}

// MARK: - Popover & Companion Components

struct MenuContent: View {
    @ObservedObject var core: RelayCore
    @ObservedObject var ui: AppUIState
    var streamGranted: Bool = AudioStreamer.hasPermission()
    @Environment(\.openWindow) private var openWindow

    private var qrExpanded: Bool { ui.showQR || core.devices.isEmpty }

    private var missingPerms: [(title: String, detail: String, actionLabel: String, action: () -> Void)] {
        var items: [(String, String, String, () -> Void)] = []
        if !core.automationOK {
            items.append((
                "Music Automation",
                core.automationDenied
                    ? "Enable Sonoris under Privacy & Security → Automation."
                    : "Open Music.app to verify playback control.",
                core.automationDenied ? "Open Settings" : "Verify",
                {
                    if core.automationDenied { openPrivacyPane("Privacy_Automation") }
                    else {
                        let m = core.music
                        m.ensureRunning()
                        Task { core.automationOK = await Task.detached { m.probeAutomation() }.value }
                    }
                }
            ))
        }
        if !core.accessibilityOK {
            items.append((
                "Accessibility",
                "Needed to play or queue Apple Music catalog tracks.",
                "Grant",
                { _ = core.music.isAccessibilityTrusted(prompt: true) }
            ))
        }
        if !(streamGranted || core.isDemoMode) {
            items.append((
                "Audio Restreaming",
                "Needed to stream Mac audio to iPhone. Relaunch after enabling.",
                "Grant",
                { _ = AudioStreamer.requestPermission() }
            ))
        }
        return items
    }

    private var statusLine: String {
        let net = activeTransportLabel(core)
        if core.clientCount > 0 { return "\(core.clientCount) live · \(net)" }
        if !core.devices.isEmpty { return "Ready · \(core.devices.count) paired · \(net)" }
        return "Ready to pair · \(net)"
    }

    private func openMainWindow() {
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
        if let w = NSApp.keyWindow, w.className.contains("MenuBar") || w.level == .statusBar {
            w.close()
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Header
            HStack(spacing: 9) {
                AppIconView(size: 26, radius: 7)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Sonoris")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.primary)
                    HStack(spacing: 5) {
                        StatusDot(ok: core.musicRunning && !core.automationDenied, size: 6)
                        Text(statusLine)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                HStack(spacing: 2) {
                    HoverIconButton(systemName: "qrcode", size: 26, iconSize: 13, active: qrExpanded, help: "Show or hide pairing QR") {
                        withAnimation(.snappy(duration: 0.2)) { ui.showQR.toggle() }
                    }
                    HoverIconButton(systemName: "macwindow", size: 26, iconSize: 12.5, help: "Open Sonoris window") {
                        openMainWindow()
                    }
                }
            }
            .padding(.horizontal, 2)

            // Now Playing Card
            nowPlayingCard

            // Quick Pair Card
            quickPairCard

            // Conditional Missing Permissions Alert
            if !missingPerms.isEmpty {
                missingPermissionsCard
            }

            // Footer
            Divider().opacity(0.6)
            HStack(spacing: 8) {
                Toggle("Launch at login", isOn: Binding(get: { ui.loginItem }, set: ui.toggleLogin))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                Spacer()
                Button("Setup…") { openMainWindow() }
                    .buttonStyle(PillButtonStyle(kind: .subtle, horizontalPadding: 8, verticalPadding: 4))
                Button("Quit") { NSApplication.shared.terminate(nil) }
                    .buttonStyle(PillButtonStyle(kind: .neutral, horizontalPadding: 9, verticalPadding: 4))
                    .keyboardShortcut("q")
            }
        }
        .padding(12)
        .frame(width: 318)
    }

    private var nowPlayingCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 10) {
                ArtworkView(image: core.currentArtwork, size: 50, cornerRadius: 10)

                VStack(alignment: .leading, spacing: 2) {
                    if let t = core.snapshot.track {
                        Text(t.name)
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                        Text(t.artist)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Button {
                            Task { await core.applyEQ(enabled: !core.eq.enabled) }
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "waveform")
                                    .font(.system(size: 8.5, weight: .semibold))
                                Text(core.eq.enabled ? core.eq.profileName : "EQ Off")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(core.eq.enabled ? BrandArt.accent : .secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                Capsule().fill(core.eq.enabled ? BrandArt.accent.opacity(0.14) : Color.primary.opacity(0.07))
                            )
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 1)
                        .help("Toggle Equalizer")
                    } else {
                        Text(core.musicRunning ? "Nothing playing" : "Music not running")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text("Play from Music or your phone")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 2)

                HStack(spacing: 2) {
                    HoverIconButton(systemName: "backward.fill", size: 24, iconSize: 11, help: "Previous") {
                        Task { await core.control("previous", value: nil) }
                    }
                    HoverIconButton(
                        systemName: core.snapshot.state == .playing ? "pause.fill" : "play.fill",
                        size: 30, iconSize: 12.5, filled: true,
                        help: core.snapshot.state == .playing ? "Pause" : "Play"
                    ) {
                        Task { await core.control("playpause", value: nil) }
                    }
                    HoverIconButton(systemName: "forward.fill", size: 24, iconSize: 11, help: "Next") {
                        Task { await core.control("next", value: nil) }
                    }
                }
            }

            // Progress bar
            if let t = core.snapshot.track, t.duration > 0 {
                let frac = max(0, min(1, core.snapshot.position / t.duration))
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.11))
                        Capsule().fill(BrandArt.accent).frame(width: max(3, geo.size.width * frac))
                    }
                }
                .frame(height: 2.5)
            }

            // Compact live Mac volume row
            HStack(spacing: 6) {
                HoverIconButton(
                    systemName: volumeSymbol(core.snapshot.volume, muted: core.snapshot.mute),
                    size: 20, iconSize: 10.5, tint: .secondary, help: "Mute or unmute"
                ) {
                    Task { await core.control("mute", value: core.snapshot.mute ? 0 : 1) }
                }
                Slider(
                    value: Binding(
                        get: { Double(core.snapshot.mute ? 0 : core.snapshot.volume) },
                        set: { v in Task { await core.control("volume", value: v) } }
                    ),
                    in: 0...100
                )
                .controlSize(.mini)
                .tint(BrandArt.accent)
                Image(systemName: "speaker.wave.3.fill")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(11)
        .background {
            ZStack {
                Color.primary.opacity(0.048)
                if let amb = BrandArt.blurredAmbient(from: core.currentArtwork) {
                    GeometryReader { geo in
                        Image(nsImage: amb)
                            .resizable()
                            .scaledToFill()
                            .frame(width: geo.size.width, height: geo.size.height)
                            .opacity(0.28)
                    }
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.5)
        )
    }

    private var quickPairCard: some View {
        InsetCard(radius: 13, padding: 10) {
            VStack(alignment: .leading, spacing: qrExpanded ? 10 : 0) {
                HStack(spacing: 7) {
                    Text(activeTransportLabel(core))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2.5)
                        .background(Capsule().fill(Color.primary.opacity(0.08)))

                    Text(formatPIN(core.pairingCode))
                        .font(.system(size: 15.5, weight: .bold, design: .monospaced))
                        .tracking(0.4)
                        .foregroundStyle(.primary)

                    Spacer(minLength: 2)

                    HoverIconButton(systemName: "arrow.clockwise", size: 24, iconSize: 11, tint: .secondary, help: "Generate new PIN") {
                        core.rotatePairingCode()
                    }
                    HoverIconButton(
                        systemName: ui.copiedMsg == "URL" ? "checkmark" : "link",
                        size: 24, iconSize: 11,
                        tint: ui.copiedMsg == "URL" ? .green : .secondary,
                        help: "Copy pairing link"
                    ) {
                        ui.copy(core.activeURL, label: "URL")
                    }
                    HoverIconButton(
                        systemName: qrExpanded ? "chevron.up" : "chevron.down",
                        size: 24, iconSize: 10.5, tint: .secondary,
                        help: qrExpanded ? "Hide QR code" : "Show QR code"
                    ) {
                        withAnimation(.snappy(duration: 0.2)) { ui.showQR.toggle() }
                    }
                }

                if qrExpanded {
                    VStack(spacing: 8) {
                        QRImage(string: core.activeURL)
                            .frame(width: 132, height: 132)
                            .padding(8)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .shadow(color: .black.opacity(0.08), radius: 4, y: 1)

                        Text(displayURL(core.activeURL))
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

                        HStack(spacing: 6) {
                            Button(ui.copiedMsg == "URL" ? "Copied Link" : "Copy Link") {
                                ui.copy(core.activeURL, label: "URL")
                            }
                            .buttonStyle(PillButtonStyle(kind: .accent, expand: true))

                            Button(ui.copiedMsg == "Key" ? "Copied Key" : "Copy Key") {
                                ui.copy(core.accessKey, label: "Key")
                            }
                            .buttonStyle(PillButtonStyle(kind: .neutral))

                            HoverIconButton(systemName: "safari", size: 26, iconSize: 12.5, filled: true, help: "Open in browser") {
                                if let u = URL(string: core.activeURL) { NSWorkspace.shared.open(u) }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
            }
        }
    }

    private var missingPermissionsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(missingPerms.enumerated()), id: \.offset) { idx, item in
                if idx > 0 { Divider().opacity(0.45) }
                HStack(alignment: .center, spacing: 8) {
                    StatusDot(ok: false, size: 7)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title)
                            .font(.system(size: 12, weight: .semibold))
                        Text(item.detail)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 4)
                    Button(item.actionLabel, action: item.action)
                        .buttonStyle(PillButtonStyle(kind: .neutral, horizontalPadding: 9, verticalPadding: 4))
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.orange.opacity(0.10))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.28), lineWidth: 0.5)
        )
    }
}

struct PermissionsCard: View {
    @ObservedObject var core: RelayCore
    var streamGranted: Bool = AudioStreamer.hasPermission()

    var body: some View {
        InsetCard(radius: 13, padding: 12) {
            VStack(alignment: .leading, spacing: 9) {
                Text("Permissions")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.secondary)

                row(
                    title: "Music Automation",
                    ok: core.automationOK,
                    missingDetail: core.automationDenied ? "Enable Sonoris in Privacy & Security → Automation." : "Open Music.app to verify playback control.",
                    actionLabel: core.automationDenied ? "Open Settings" : "Verify"
                ) {
                    if core.automationDenied { openPrivacyPane("Privacy_Automation") }
                    else {
                        let m = core.music
                        m.ensureRunning()
                        Task { core.automationOK = await Task.detached { m.probeAutomation() }.value }
                    }
                }
                Divider().opacity(0.5)
                row(
                    title: "Accessibility",
                    ok: core.accessibilityOK,
                    missingDetail: "Needed to play or queue Apple Music catalog songs.",
                    actionLabel: "Grant"
                ) {
                    _ = core.music.isAccessibilityTrusted(prompt: true)
                }
                Divider().opacity(0.5)
                row(
                    title: "Audio Restreaming",
                    ok: streamGranted || core.isDemoMode,
                    missingDetail: "Stream 48 kHz audio to iPhone. Relaunch after granting.",
                    actionLabel: "Grant"
                ) {
                    _ = AudioStreamer.requestPermission()
                }
            }
        }
    }

    private func row(title: String, ok: Bool, missingDetail: String, actionLabel: String, action: @escaping () -> Void) -> some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 1.5) {
                Text(title).font(.system(size: 12.5, weight: .medium))
                if !ok {
                    Text(missingDetail)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 6)
            if ok {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.green)
                    Text("Granted")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.green)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.green.opacity(0.12)))
            } else {
                Button(actionLabel, action: action)
                    .buttonStyle(PillButtonStyle(kind: .neutral, horizontalPadding: 10, verticalPadding: 4))
            }
        }
    }
}

struct MainWindow: View {
    @ObservedObject var core: RelayCore
    @ObservedObject var ui: AppUIState
    var streamGranted: Bool = AudioStreamer.hasPermission()

    var body: some View {
        VStack(spacing: 0) {
            // Unified header bar
            HStack(spacing: 12) {
                AppIconView(size: 36, radius: 9)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Sonoris")
                        .font(.system(size: 18, weight: .bold))
                    Text("\(core.libraryCount) songs · \(core.devices.count) paired · \(core.clientCount) live")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Picker("", selection: $ui.tab) {
                    Text("Setup").tag(0)
                    Text("Devices (\(core.devices.count))").tag(1)
                    Text("Now Playing").tag(2)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 280)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Divider().opacity(0.6)

            Group {
                if ui.tab == 0 { setupView }
                else if ui.tab == 1 { devicesView }
                else { nowPlayingView }
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(width: 680, height: 492)
    }

    private var setupView: some View {
        VStack(spacing: 14) {
            HStack(alignment: .top, spacing: 16) {
                // Left QR Pairing Column
                InsetCard(radius: 14, padding: 16) {
                    VStack(spacing: 12) {
                        QRImage(string: core.activeURL)
                            .frame(width: 156, height: 156)
                            .padding(10)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .shadow(color: .black.opacity(0.08), radius: 5, y: 2)

                        HStack(spacing: 6) {
                            Text(formatPIN(core.pairingCode))
                                .font(.system(size: 20, weight: .bold, design: .monospaced))
                                .tracking(0.6)
                            HoverIconButton(systemName: "arrow.clockwise", size: 24, iconSize: 11.5, tint: .secondary, help: "Generate new PIN") {
                                core.rotatePairingCode()
                            }
                        }

                        VStack(alignment: .leading, spacing: 5) {
                            stepRow("1", "Scan with iPhone Safari")
                            stepRow("2", "Share → Add to Home Screen")
                            stepRow("3", "Enter the PIN once")
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 2)
                    }
                }
                .frame(width: 224)

                // Right Connection + Permissions Column
                VStack(spacing: 12) {
                    InsetCard(radius: 13, padding: 12) {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text("Connection")
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Picker("", selection: $core.selectedKind) {
                                    Text("Auto (Best)").tag("auto")
                                    ForEach(core.endpoints) { ep in
                                        Text("\(ep.label) (\(ep.detail))").tag(ep.kind)
                                    }
                                }
                                .labelsHidden()
                                .controlSize(.small)
                                .frame(width: 228)
                            }

                            Text(displayURL(core.activeURL))
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(.primary)
                                .textSelection(.enabled)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                            HStack(spacing: 8) {
                                Button(ui.copiedMsg == "URL" ? "Copied Link" : "Copy Link") {
                                    ui.copy(core.activeURL, label: "URL")
                                }
                                .buttonStyle(PillButtonStyle(kind: .accent, horizontalPadding: 13, verticalPadding: 6))

                                Button(ui.copiedMsg == "Key" ? "Copied Key" : "Copy Key") {
                                    ui.copy(core.accessKey, label: "Key")
                                }
                                .buttonStyle(PillButtonStyle(kind: .neutral, horizontalPadding: 12, verticalPadding: 6))

                                Button("Open Remote") {
                                    if let u = URL(string: core.activeURL) { NSWorkspace.shared.open(u) }
                                }
                                .buttonStyle(PillButtonStyle(kind: .neutral, horizontalPadding: 12, verticalPadding: 6))
                            }

                            Text("Bonjour (.local) survives DHCP changes. Tailscale works away from home.")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.tertiary)
                        }
                    }

                    PermissionsCard(core: core, streamGranted: streamGranted)
                }
                .frame(maxWidth: .infinity)
            }

            Spacer(minLength: 0)

            Divider().opacity(0.5)
            HStack {
                Toggle("Launch at login", isOn: Binding(get: { ui.loginItem }, set: ui.toggleLogin))
                    .font(.system(size: 12))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                Spacer()
                Button("Privacy Settings…") { openPrivacyPane("Privacy_Automation") }
                    .buttonStyle(PillButtonStyle(kind: .neutral, horizontalPadding: 11, verticalPadding: 5))
            }
        }
    }

    private func stepRow(_ num: String, _ text: String) -> some View {
        HStack(spacing: 7) {
            Text(num)
                .font(.system(size: 9.5, weight: .bold))
                .foregroundStyle(BrandArt.accent)
                .frame(width: 16, height: 16)
                .background(Circle().fill(BrandArt.accent.opacity(0.14)))
            Text(text)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var devicesView: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Paired Devices")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Button(ui.confirmRotateKey ? "Confirm Rotate?" : "Rotate Access Key") {
                    ui.armRotateKey { core.rotateAccessKey() }
                }
                .buttonStyle(PillButtonStyle(kind: ui.confirmRotateKey ? .destructive : .neutral, horizontalPadding: 12, verticalPadding: 5))
            }

            if core.devices.isEmpty {
                InsetCard(radius: 14, padding: 24) {
                    VStack(spacing: 10) {
                        Image(systemName: "iphone.radiowaves.left.and.right")
                            .font(.system(size: 30))
                            .foregroundStyle(.tertiary)
                        Text("No devices paired yet")
                            .font(.system(size: 14, weight: .semibold))
                        Text("Scan the QR code in Setup using iPhone Safari to connect.")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        Button("Go to Setup") { ui.tab = 0 }
                            .buttonStyle(PillButtonStyle(kind: .accent, horizontalPadding: 14, verticalPadding: 6))
                            .padding(.top, 4)
                    }
                    .frame(maxWidth: .infinity, minHeight: 230)
                }
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(core.devices) { dev in
                            InsetCard(radius: 12, padding: 11) {
                                HStack(spacing: 12) {
                                    ZStack(alignment: .bottomTrailing) {
                                        Image(systemName: deviceSymbol(platform: dev.platform))
                                            .font(.system(size: 15, weight: .medium))
                                            .foregroundStyle(.primary)
                                            .frame(width: 34, height: 34)
                                            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.07)))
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
                                                    .onSubmit {
                                                        core.renameDevice(id: dev.id, name: ui.editingName)
                                                        ui.editingID = nil
                                                    }
                                                Button("Save") {
                                                    core.renameDevice(id: dev.id, name: ui.editingName)
                                                    ui.editingID = nil
                                                }
                                                .buttonStyle(PillButtonStyle(kind: .accent, horizontalPadding: 10, verticalPadding: 4))
                                                Button("Cancel") { ui.editingID = nil }
                                                    .buttonStyle(PillButtonStyle(kind: .neutral, horizontalPadding: 9, verticalPadding: 4))
                                            }
                                        } else {
                                            HStack(spacing: 6) {
                                                Text(dev.name).font(.system(size: 13, weight: .semibold))
                                                if dev.pwa {
                                                    Text("PWA")
                                                        .font(.system(size: 9.5, weight: .semibold))
                                                        .foregroundStyle(BrandArt.accent)
                                                        .padding(.horizontal, 6)
                                                        .padding(.vertical, 1.5)
                                                        .background(Capsule().fill(BrandArt.accent.opacity(0.14)))
                                                }
                                                if dev.online {
                                                    Text("Live")
                                                        .font(.system(size: 9.5, weight: .semibold))
                                                        .foregroundStyle(.green)
                                                        .padding(.horizontal, 6)
                                                        .padding(.vertical, 1.5)
                                                        .background(Capsule().fill(Color.green.opacity(0.13)))
                                                }
                                            }
                                        }
                                        Text("\(dev.platform) · \(dev.browser) · \(dev.transport) (\(dev.ip))")
                                            .font(.system(size: 11))
                                            .foregroundStyle(.secondary)
                                    }

                                    Spacer()

                                    if ui.editingID != dev.id {
                                        HoverIconButton(systemName: "pencil", size: 28, iconSize: 12, tint: .secondary, help: "Rename device") {
                                            ui.editingID = dev.id
                                            ui.editingName = dev.name
                                        }
                                        HoverIconButton(systemName: "trash", size: 28, iconSize: 12, tint: .red.opacity(0.85), help: "Remove device") {
                                            core.removeDevice(id: dev.id)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private var nowPlayingView: some View {
        HStack(spacing: 28) {
            ArtworkView(image: core.currentArtwork, size: 196, cornerRadius: 18)

            VStack(alignment: .leading, spacing: 10) {
                if let t = core.snapshot.track {
                    Text(t.name)
                        .font(.system(size: 24, weight: .bold))
                        .lineLimit(2)
                    Text("\(t.artist) · \(t.album)")
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    Button {
                        Task { await core.applyEQ(enabled: !core.eq.enabled) }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "waveform")
                                .font(.system(size: 10.5, weight: .semibold))
                            Text(core.eq.enabled ? "\(core.eq.profileName)\(core.eqAutoEnabled ? " · Auto" : "")" : "Equalizer Off")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                        .foregroundStyle(core.eq.enabled ? BrandArt.accent : .secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(core.eq.enabled ? BrandArt.accent.opacity(0.14) : Color.primary.opacity(0.08)))
                    }
                    .buttonStyle(.plain)

                    // Progress bar + times
                    if t.duration > 0 {
                        let frac = max(0, min(1, core.snapshot.position / t.duration))
                        VStack(spacing: 4) {
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(Color.primary.opacity(0.12))
                                    Capsule().fill(BrandArt.accent).frame(width: max(4, geo.size.width * frac))
                                }
                            }
                            .frame(height: 4)
                            HStack {
                                Text(formatTime(core.snapshot.position))
                                Spacer()
                                Text("-\(formatTime(max(0, t.duration - core.snapshot.position)))")
                            }
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.tertiary)
                        }
                        .padding(.top, 4)
                    }
                } else {
                    Text(core.musicRunning ? "Nothing playing" : "Music not running")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text("Start playback from Music.app or your paired iPhone.")
                        .font(.system(size: 13))
                        .foregroundStyle(.tertiary)
                }

                HStack(spacing: 12) {
                    HoverIconButton(systemName: "backward.fill", size: 36, iconSize: 15, filled: true, help: "Previous") {
                        Task { await core.control("previous", value: nil) }
                    }
                    HoverIconButton(
                        systemName: core.snapshot.state == .playing ? "pause.fill" : "play.fill",
                        size: 46, iconSize: 18, tint: BrandArt.accent, filled: true,
                        help: core.snapshot.state == .playing ? "Pause" : "Play"
                    ) {
                        Task { await core.control("playpause", value: nil) }
                    }
                    HoverIconButton(systemName: "forward.fill", size: 36, iconSize: 15, filled: true, help: "Next") {
                        Task { await core.control("next", value: nil) }
                    }
                }
                .padding(.top, 4)

                HStack(spacing: 8) {
                    HoverIconButton(
                        systemName: volumeSymbol(core.snapshot.volume, muted: core.snapshot.mute),
                        size: 24, iconSize: 12, tint: .secondary, help: "Mute or unmute"
                    ) {
                        Task { await core.control("mute", value: core.snapshot.mute ? 0 : 1) }
                    }
                    Slider(
                        value: Binding(
                            get: { Double(core.snapshot.mute ? 0 : core.snapshot.volume) },
                            set: { v in Task { await core.control("volume", value: v) } }
                        ),
                        in: 0...100
                    )
                    .controlSize(.small)
                    .tint(BrandArt.accent)
                    Image(systemName: "speaker.wave.3.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
                .padding(.top, 2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            ZStack {
                Color.primary.opacity(0.04)
                if let amb = BrandArt.blurredAmbient(from: core.currentArtwork) {
                    GeometryReader { geo in
                        Image(nsImage: amb)
                            .resizable()
                            .scaledToFill()
                            .frame(width: geo.size.width, height: geo.size.height)
                            .opacity(0.28)
                    }
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.5)
        )
    }
}
