import AppKit
import CoreGraphics
import Foundation

// Programmatic Sonoris Harmonic S-Wave icon renderer (pure CoreGraphics Bezier geometry).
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

// Studio Crimson-Ruby full-bleed backdrop (clean modern gradient, no legacy glossy dome).
func drawBackground(_ ctx: CGContext, _ s: CGFloat) {
    ctx.drawLinearGradient(
        grad([col(1.00, 0.302, 0.392), col(0.863, 0.094, 0.243), col(0.549, 0.043, 0.157)], [0, 0.50, 1]),
        start: CGPoint(x: s * 0.12, y: s),
        end: CGPoint(x: s * 0.88, y: 0),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
    // Soft warm top-center studio key light.
    ctx.drawRadialGradient(
        grad([col(1.00, 0.52, 0.59, 0.38), col(1.00, 0.42, 0.50, 0.12), col(1.00, 0.42, 0.50, 0)], [0, 0.45, 1]),
        startCenter: CGPoint(x: s * 0.44, y: s * 0.86), startRadius: 0,
        endCenter: CGPoint(x: s * 0.44, y: s * 0.86), endRadius: s * 0.68,
        options: []
    )
    // Subtle luminous center bloom behind the S-wave.
    ctx.drawRadialGradient(
        grad([col(1.00, 0.34, 0.45, 0.24), col(1.00, 0.22, 0.34, 0)], [0, 1]),
        startCenter: CGPoint(x: s * 0.50, y: s * 0.50), startRadius: 0,
        endCenter: CGPoint(x: s * 0.50, y: s * 0.50), endRadius: s * 0.40,
        options: []
    )
    // Soft bottom vignette for tactile depth.
    ctx.drawRadialGradient(
        grad([col(0.24, 0.01, 0.06, 0.34), col(0.24, 0.01, 0.06, 0)], [0, 1]),
        startCenter: CGPoint(x: s * 0.56, y: s * 0.04), startRadius: 0,
        endCenter: CGPoint(x: s * 0.56, y: s * 0.04), endRadius: s * 0.62,
        options: []
    )
}

func strokeToShape(_ path: CGPath, width: CGFloat) -> CGPath {
    path.copy(strokingWithWidth: width, lineCap: .round, lineJoin: .round, miterLimit: 10)
}

// Original Sonoris Harmonic S-Wave mark: ONE continuous C1-tangent liquid-glass S-ribbon.
func drawGlyph(_ ctx: CGContext, _ s: CGFloat, forIconComposer: Bool = false) {
    let rx = s * 0.178
    let ry = s * 0.142
    let lw = s * 0.118
    let midX = s * 0.50
    let midY = s * 0.50

    // Single seamless cubic Bezier path with exact horizontal C1 tangency at (midX, midY).
    let seamless = CGMutablePath()
    func appendElliptical(_ p: CGMutablePath, moveFirst: Bool, center: CGPoint, rx: CGFloat, ry: CGFloat, startAngle: CGFloat, endAngle: CGFloat) {
        let total = endAngle - startAngle
        let segs = max(6, Int(ceil(abs(total) / (.pi / 6))))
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
    appendElliptical(seamless, moveFirst: true, center: CGPoint(x: midX, y: midY + ry), rx: rx, ry: ry, startAngle: .pi * 0.18, endAngle: .pi * 1.50)
    appendElliptical(seamless, moveFirst: false, center: CGPoint(x: midX, y: midY - ry), rx: rx, ry: ry, startAngle: .pi * 0.50, endAngle: -.pi * 0.82)

    // Subtle -5 deg forward tilt for dynamic acoustic flow.
    var xform = CGAffineTransform(translationX: midX, y: midY)
        .rotated(by: -5.0 * .pi / 180.0)
        .translatedBy(x: -midX, y: -midY)
    let tilted = seamless.copy(using: &xform) ?? seamless
    let shape = strokeToShape(tilted, width: lw)

    // Soft sculptural floating glass shadow (omitted for Icon Composer glass asset export).
    if !forIconComposer {
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.022), blur: s * 0.064, color: col(0.24, 0.01, 0.06, 0.40))
        ctx.addPath(shape)
        ctx.setFillColor(col(1, 1, 1, 0.98))
        ctx.fillPath()
        ctx.restoreGState()
    }

    // Silky pearl-glass body with smooth ruby subsurface warmth (no hard internal banding).
    ctx.saveGState()
    ctx.addPath(shape)
    ctx.clip()
    ctx.drawLinearGradient(
        grad([col(1.00, 1.00, 1.00, 0.99), col(1.00, 0.96, 0.97, 0.96), col(1.00, 0.86, 0.90, 0.92)], [0, 0.55, 1]),
        start: CGPoint(x: midX - rx * 0.8, y: midY + ry * 2.2),
        end: CGPoint(x: midX + rx * 0.9, y: midY - ry * 2.3),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
    // Soft radial top-left studio sheen inside the glass volume.
    ctx.drawRadialGradient(
        grad([col(1, 1, 1, 0.55), col(1, 1, 1, 0)], [0, 1]),
        startCenter: CGPoint(x: midX - s * 0.14, y: midY + s * 0.24), startRadius: 0,
        endCenter: CGPoint(x: midX - s * 0.14, y: midY + s * 0.24), endRadius: s * 0.42,
        options: []
    )
    ctx.restoreGState()

    // Crisp glass edge rim highlight along outer perimeter.
    ctx.saveGState()
    ctx.addPath(shape)
    ctx.setLineWidth(max(0.9, s * 0.0055))
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    ctx.drawLinearGradient(
        grad([col(1, 1, 1, 0.95), col(1, 1, 1, 0.26), col(1, 0.82, 0.87, 0.56)], [0, 0.50, 1]),
        start: CGPoint(x: midX - rx * 1.1, y: midY + ry * 2.3),
        end: CGPoint(x: midX + rx * 1.1, y: midY - ry * 2.3),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
    ctx.restoreGState()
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

// Apple macOS Dock grid: 100/1024 inset (~0.09766) with soft ground shadow and subtle top glass rim.
func renderMac(_ sz: Int) -> CGImage {
    let ctx = makeCtx(sz), s = CGFloat(sz)
    let ins = s * (100.0 / 1024.0)
    let box = CGRect(x: ins, y: ins, width: s - ins * 2, height: s - ins * 2)
    let cr = box.width * 0.2237
    let p = CGPath(roundedRect: box, cornerWidth: cr, cornerHeight: cr, transform: nil)

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.012), blur: s * 0.028, color: col(0, 0, 0, 0.34))
    ctx.addPath(p)
    ctx.setFillColor(col(0.55, 0.04, 0.16))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(p)
    ctx.clip()
    ctx.draw(render(sz, rounded: false), in: box)
    // Razor-subtle top-edge inner glass rim.
    ctx.addPath(p)
    ctx.setLineWidth(max(1.0, s * 0.0028))
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    ctx.drawLinearGradient(
        grad([col(1, 1, 1, 0.30), col(1, 1, 1, 0.06), col(1, 1, 1, 0)], [0, 0.35, 1]),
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
{"fill":{"automatic-gradient":"srgb:0.86,0.10,0.24,1.0"},"groups":[{"layers":[{"image-name":"Background.png","name":"Studio Backdrop"},{"glass":true,"image-name":"SonorisEmblem.png","name":"Harmonic S-Wave"}],"shadow":{"kind":"neutral","opacity":0.42},"translucency":{"enabled":true,"value":0.62}}],"supported-platforms":{"circles":["watchOS"],"squares":"shared"}}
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
