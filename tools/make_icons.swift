import AppKit
import CoreGraphics
import Foundation

// Programmatic Sonoris 5-bar Harmonic Acoustic Wave icon renderer (pure CoreGraphics).
// Usage: swift tools/make_icons.swift <webOutDir> <iconsetDir> <assetsDir>
let (outDir, iconsetDir, assetsDir) = (CommandLine.arguments[1], CommandLine.arguments[2], CommandLine.arguments[3])
let fm = FileManager.default
let cs = CGColorSpace(name: CGColorSpace.sRGB)!
for d in [outDir, iconsetDir, assetsDir, "\(assetsDir)/AppIcon.icon/Assets"] {
    try? fm.createDirectory(atPath: d, withIntermediateDirectories: true)
}

func col(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: r, green: g, blue: b, alpha: a)
}
func makeCtx(_ sz: Int) -> CGContext {
    let ctx = CGContext(data: nil, width: sz, height: sz, bitsPerComponent: 8, bytesPerRow: sz * 4,
                        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.interpolationQuality = .high
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    return ctx
}
func grad(_ colors: [CGColor], _ locs: [CGFloat]) -> CGGradient {
    CGGradient(colorsSpace: cs, colors: colors as CFArray, locations: locs)!
}
func pngData(_ img: CGImage) -> Data? {
    NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])
}
func writePNG(_ img: CGImage, _ path: String) {
    try? pngData(img)?.write(to: URL(fileURLWithPath: path))
}

func writeICO(p16: Data, p32: Data, to path: String) {
    var out = Data()
    func u16(_ v: UInt16) { var le = v.littleEndian; out.append(Data(bytes: &le, count: 2)) }
    func u32(_ v: UInt32) { var le = v.littleEndian; out.append(Data(bytes: &le, count: 4)) }
    u16(0); u16(1); u16(2)
    let o1 = UInt32(38), o2 = o1 + UInt32(p16.count)
    out.append(contentsOf: [16, 16, 0, 0]); u16(1); u16(32); u32(UInt32(p16.count)); u32(o1)
    out.append(contentsOf: [32, 32, 0, 0]); u16(1); u16(32); u32(UInt32(p32.count)); u32(o2)
    out.append(p16); out.append(p32)
    try? out.write(to: URL(fileURLWithPath: path))
}

// Deep studio obsidian-graphite lacquer backdrop with warm crimson-coral resonance bloom.
func drawBackground(_ ctx: CGContext, _ s: CGFloat) {
    ctx.drawLinearGradient(
        grad([col(0.071, 0.071, 0.094), col(0.110, 0.086, 0.125), col(0.039, 0.039, 0.059)], [0, 0.50, 1]),
        start: CGPoint(x: s * 0.18, y: s),
        end: CGPoint(x: s * 0.82, y: 0),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
    // Primary crimson-coral studio bloom centered behind the 5 acoustic capsules.
    ctx.drawRadialGradient(
        grad([col(1.00, 0.216, 0.373, 0.54), col(0.910, 0.145, 0.282, 0.22), col(0.910, 0.145, 0.282, 0)], [0, 0.46, 1]),
        startCenter: CGPoint(x: s * 0.50, y: s * 0.49), startRadius: 0,
        endCenter: CGPoint(x: s * 0.50, y: s * 0.49), endRadius: s * 0.49,
        options: []
    )
    // Subtle cool upper-edge studio fill light for tactile depth.
    ctx.drawRadialGradient(
        grad([col(1.00, 0.72, 0.80, 0.10), col(1.00, 0.72, 0.80, 0)], [0, 1]),
        startCenter: CGPoint(x: s * 0.50, y: s * 0.96), startRadius: 0,
        endCenter: CGPoint(x: s * 0.50, y: s * 0.96), endRadius: s * 0.56,
        options: []
    )
}

// Sculpted 5-bar symmetric harmonic acoustic wave (precision stadium capsules).
func drawGlyph(_ ctx: CGContext, _ s: CGFloat, forIconComposer: Bool = false) {
    let heights: [CGFloat] = [0.22, 0.48, 0.70, 0.48, 0.22]
    let barW = s * 0.088
    let gap = s * 0.056
    let step = barW + gap
    let startX = s * 0.50 - step * 2.0 - barW * 0.5

    for (i, hFrac) in heights.enumerated() {
        let h = s * hFrac
        let x = startX + CGFloat(i) * step
        let y = (s - h) * 0.50
        let rect = CGRect(x: x, y: y, width: barW, height: h)
        let cr = barW * 0.50
        let path = CGPath(roundedRect: rect, cornerWidth: cr, cornerHeight: cr, transform: nil)
        let isOuter = (i == 0 || i == 4)
        let isCenter = (i == 2)

        if !forIconComposer {
            ctx.saveGState()
            ctx.setShadow(
                offset: CGSize(width: 0, height: -s * 0.018),
                blur: s * (isCenter ? 0.052 : 0.038),
                color: col(0.05, 0.00, 0.02, isOuter ? 0.42 : 0.54)
            )
            ctx.addPath(path)
            ctx.setFillColor(col(1, 1, 1, isOuter ? 0.85 : 0.98))
            ctx.fillPath()
            ctx.restoreGState()
        }

        // Capsule fill: inner 3 satin pearl-glass, outer 2 frosted coral-glass.
        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()
        if isOuter {
            ctx.drawLinearGradient(
                grad([col(1.00, 0.85, 0.90, 0.94), col(1.00, 0.52, 0.64, 0.86)], [0, 1]),
                start: CGPoint(x: rect.midX, y: rect.maxY),
                end: CGPoint(x: rect.midX, y: rect.minY),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        } else if isCenter {
            ctx.drawLinearGradient(
                grad([col(1.00, 1.00, 1.00, 1.00), col(0.98, 0.93, 0.95, 0.97), col(0.96, 0.84, 0.89, 0.93)], [0, 0.58, 1]),
                start: CGPoint(x: rect.midX, y: rect.maxY),
                end: CGPoint(x: rect.midX, y: rect.minY),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        } else {
            ctx.drawLinearGradient(
                grad([col(1.00, 0.98, 0.99, 0.97), col(0.98, 0.86, 0.90, 0.92)], [0, 1]),
                start: CGPoint(x: rect.midX, y: rect.maxY),
                end: CGPoint(x: rect.midX, y: rect.minY),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }

        // Soft studio top highlight sheen inside each capsule.
        ctx.drawRadialGradient(
            grad([col(1, 1, 1, isOuter ? 0.34 : 0.48), col(1, 1, 1, 0)], [0, 1]),
            startCenter: CGPoint(x: rect.midX - barW * 0.14, y: rect.maxY - barW * 0.35), startRadius: 0,
            endCenter: CGPoint(x: rect.midX - barW * 0.14, y: rect.maxY - barW * 0.35), endRadius: max(barW * 1.4, h * 0.55),
            options: []
        )
        ctx.restoreGState()

        // Crisp liquid-glass rim highlight.
        ctx.saveGState()
        ctx.addPath(path)
        ctx.setLineWidth(max(0.8, s * 0.0045))
        ctx.replacePathWithStrokedPath()
        ctx.clip()
        ctx.drawLinearGradient(
            grad([col(1, 1, 1, isOuter ? 0.72 : 0.94), col(1, 1, 1, 0.14), col(1, 0.78, 0.85, isOuter ? 0.48 : 0.42)], [0, 0.52, 1]),
            start: CGPoint(x: rect.minX, y: rect.maxY),
            end: CGPoint(x: rect.maxX, y: rect.minY),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )
        ctx.restoreGState()
    }
}

func render(_ sz: Int, rounded: Bool, bg: Bool = true, glyph: Bool = true, forIconComposer: Bool = false) -> CGImage {
    let ctx = makeCtx(sz), s = CGFloat(sz)
    if rounded {
        ctx.addPath(CGPath(roundedRect: CGRect(x: 0, y: 0, width: s, height: s),
                           cornerWidth: s * 0.2237, cornerHeight: s * 0.2237, transform: nil))
        ctx.clip()
    }
    if bg { drawBackground(ctx, s) }
    if glyph { drawGlyph(ctx, s, forIconComposer: forIconComposer) }
    return ctx.makeImage()!
}

// Apple macOS Dock grid: 100/1024 inset with soft ground shadow and subtle top rim.
func renderMac(_ sz: Int) -> CGImage {
    let ctx = makeCtx(sz), s = CGFloat(sz)
    let ins = s * (100.0 / 1024.0)
    let box = CGRect(x: ins, y: ins, width: s - ins * 2, height: s - ins * 2)
    let cr = box.width * 0.2237
    let p = CGPath(roundedRect: box, cornerWidth: cr, cornerHeight: cr, transform: nil)

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.012), blur: s * 0.028, color: col(0, 0, 0, 0.36))
    ctx.addPath(p)
    ctx.setFillColor(col(0.05, 0.05, 0.07))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(p)
    ctx.clip()
    ctx.draw(render(sz, rounded: false), in: box)
    ctx.addPath(p)
    ctx.setLineWidth(max(1.0, s * 0.0028))
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    ctx.drawLinearGradient(
        grad([col(1, 1, 1, 0.26), col(1, 1, 1, 0.06), col(1, 1, 1, 0)], [0, 0.38, 1]),
        start: CGPoint(x: s * 0.5, y: box.maxY),
        end: CGPoint(x: s * 0.5, y: box.minY),
        options: []
    )
    ctx.restoreGState()
    return ctx.makeImage()!
}

let master = render(1024, rounded: true)
let bg1024 = render(1024, rounded: false, glyph: false)
let gl1024 = render(1024, rounded: false, bg: false, forIconComposer: true)

writePNG(master, "\(assetsDir)/AppIcon.png")
writePNG(bg1024, "\(assetsDir)/AppIcon-bg.png")
writePNG(gl1024, "\(assetsDir)/AppIcon-glyph.png")
writePNG(bg1024, "\(assetsDir)/AppIcon.icon/Assets/Background.png")
writePNG(gl1024, "\(assetsDir)/AppIcon.icon/Assets/SonorisEmblem.png")
try? """
{"fill":{"automatic-gradient":"srgb:0.08,0.07,0.10,1.0"},"groups":[{"layers":[{"image-name":"Background.png","name":"Studio Backdrop"},{"glass":true,"image-name":"SonorisEmblem.png","name":"Harmonic Wave"}],"shadow":{"kind":"neutral","opacity":0.44},"translucency":{"enabled":true,"value":0.64}}],"supported-platforms":{"circles":["watchOS"],"squares":"shared"}}
""".write(toFile: "\(assetsDir)/AppIcon.icon/icon.json", atomically: true, encoding: .utf8)

for (n, px) in [
    ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024),
] {
    writePNG(renderMac(px), "\(iconsetDir)/\(n)")
}
for (n, px, rnd) in [
    ("icon-192.png", 192, true),
    ("icon-512.png", 512, true),
    ("icon-maskable-512.png", 512, false),
    ("apple-touch-icon.png", 180, false),
    ("favicon.png", 64, true),
] {
    writePNG(render(px, rounded: rnd), "\(outDir)/\(n)")
}
if let d16 = pngData(render(16, rounded: true)), let d32 = pngData(render(32, rounded: true)) {
    writeICO(p16: d16, p32: d32, to: "\(outDir)/favicon.ico")
}
print("Generated Sonoris icons")
