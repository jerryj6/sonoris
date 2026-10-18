import AppKit
import CoreGraphics
import Foundation

// Custom programmatic Liquid-Glass icon renderer for Sonoris.
// Pure CoreGraphics Bezier geometry + layered specular glass shading (no SF Symbols, no AI art).
// Usage: swift tools/make_icons.swift <webOutDir> <iconsetDir> <assetsDir>

let outDir = CommandLine.arguments[1]
let iconsetDir = CommandLine.arguments[2]
let assetsDir = CommandLine.arguments[3]

let fm = FileManager.default
try? fm.createDirectory(atPath: outDir, withIntermediateDirectories: true)
try? fm.createDirectory(atPath: iconsetDir, withIntermediateDirectories: true)
try? fm.createDirectory(atPath: assetsDir, withIntermediateDirectories: true)

func makeContext(_ size: Int) -> CGContext {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: size * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.interpolationQuality = .high
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    return ctx
}

func cgImage(_ ctx: CGContext) -> CGImage { ctx.makeImage()! }

func writePNG(_ image: CGImage, to path: String) {
    let rep = NSBitmapImageRep(cgImage: image)
    guard let data = rep.representation(using: .png, properties: [:]) else { return }
    try? data.write(to: URL(fileURLWithPath: path))
}

func writeICO(png32: Data, png16: Data, to path: String) {
    // Standard ICO container wrapping two PNG entries (16x16 and 32x32)
    var out = Data()
    func appendU16(_ v: UInt16) { var le = v.littleEndian; out.append(Data(bytes: &le, count: 2)) }
    func appendU32(_ v: UInt32) { var le = v.littleEndian; out.append(Data(bytes: &le, count: 4)) }
    appendU16(0) // reserved
    appendU16(1) // type 1 = ICO
    appendU16(2) // count
    let offset1 = UInt32(6 + 16 * 2)
    let offset2 = offset1 + UInt32(png16.count)
    // Entry 1: 16x16
    out.append(contentsOf: [16, 16, 0, 0])
    appendU16(1); appendU16(32)
    appendU32(UInt32(png16.count)); appendU32(offset1)
    // Entry 2: 32x32
    out.append(contentsOf: [32, 32, 0, 0])
    appendU16(1); appendU16(32)
    appendU32(UInt32(png32.count)); appendU32(offset2)
    out.append(png16)
    out.append(png32)
    try? out.write(to: URL(fileURLWithPath: path))
}

func drawBackground(in ctx: CGContext, size s: CGFloat) {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let rect = CGRect(x: 0, y: 0, width: s, height: s)

    // Deep studio obsidian-plum base gradient
    let baseColors = [
        CGColor(srgbRed: 0.055, green: 0.048, blue: 0.095, alpha: 1),
        CGColor(srgbRed: 0.105, green: 0.062, blue: 0.145, alpha: 1),
        CGColor(srgbRed: 0.045, green: 0.042, blue: 0.075, alpha: 1)
    ] as CFArray
    let baseGrad = CGGradient(colorsSpace: cs, colors: baseColors, locations: [0.0, 0.52, 1.0])!
    ctx.drawLinearGradient(baseGrad, start: CGPoint(x: 0, y: s), end: CGPoint(x: s, y: 0), options: [])

    // Warm crimson-coral core glow behind emblem
    let coralColors = [
        CGColor(srgbRed: 0.99, green: 0.23, blue: 0.34, alpha: 0.52),
        CGColor(srgbRed: 0.92, green: 0.16, blue: 0.42, alpha: 0.22),
        CGColor(srgbRed: 0.92, green: 0.16, blue: 0.42, alpha: 0.0)
    ] as CFArray
    let coralGrad = CGGradient(colorsSpace: cs, colors: coralColors, locations: [0.0, 0.48, 1.0])!
    ctx.drawRadialGradient(
        coralGrad,
        startCenter: CGPoint(x: s * 0.48, y: s * 0.54), startRadius: 0,
        endCenter: CGPoint(x: s * 0.48, y: s * 0.54), endRadius: s * 0.52,
        options: []
    )

    // Cool indigo-violet rim counter-bloom (bottom-right)
    let indigoColors = [
        CGColor(srgbRed: 0.34, green: 0.30, blue: 0.95, alpha: 0.32),
        CGColor(srgbRed: 0.34, green: 0.30, blue: 0.95, alpha: 0.0)
    ] as CFArray
    let indigoGrad = CGGradient(colorsSpace: cs, colors: indigoColors, locations: [0.0, 1.0])!
    ctx.drawRadialGradient(
        indigoGrad,
        startCenter: CGPoint(x: s * 0.78, y: s * 0.22), startRadius: 0,
        endCenter: CGPoint(x: s * 0.78, y: s * 0.22), endRadius: s * 0.46,
        options: []
    )

    // Subtle glass specular top dome sheen
    ctx.saveGState()
    let domePath = CGPath(ellipseIn: CGRect(x: -s * 0.15, y: s * 0.48, width: s * 1.3, height: s * 0.8), transform: nil)
    ctx.addPath(domePath); ctx.clip()
    let sheen = CGGradient(colorsSpace: cs, colors: [
        CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.11),
        CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.0)
    ] as CFArray, locations: [0.0, 1.0])!
    ctx.drawLinearGradient(sheen, start: CGPoint(x: s * 0.5, y: s), end: CGPoint(x: s * 0.5, y: s * 0.48), options: [])
    ctx.restoreGState()
    _ = rect
}

/// Smooth rounded equilateral play prism path centered around optical center.
func roundedPlayPrismPath(center: CGPoint, radius: CGFloat, cornerRadius: CGFloat) -> CGPath {
    // Vertices at 0°, 120°, 240° (pointing right)
    let angles: [CGFloat] = [0, 2 * .pi / 3, 4 * .pi / 3]
    let pts = angles.map { a in
        CGPoint(x: center.x + radius * cos(a), y: center.y + radius * sin(a))
    }
    let path = CGMutablePath()
    for i in 0..<3 {
        let pPrev = pts[(i + 2) % 3]
        let pCurr = pts[i]
        let pNext = pts[(i + 1) % 3]
        let v1 = CGVector(dx: pPrev.x - pCurr.x, dy: pPrev.y - pCurr.y)
        let v2 = CGVector(dx: pNext.x - pCurr.x, dy: pNext.y - pCurr.y)
        let l1 = hypot(v1.dx, v1.dy), l2 = hypot(v2.dx, v2.dy)
        let a = CGPoint(x: pCurr.x + v1.dx / l1 * cornerRadius, y: pCurr.y + v1.dy / l1 * cornerRadius)
        let b = CGPoint(x: pCurr.x + v2.dx / l2 * cornerRadius, y: pCurr.y + v2.dy / l2 * cornerRadius)
        if i == 0 { path.move(to: a) } else { path.addLine(to: a) }
        path.addQuadCurve(to: b, control: pCurr)
    }
    path.closeSubpath()
    return path
}

func drawGlyph(in ctx: CGContext, size s: CGFloat) {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let c = CGPoint(x: s * 0.5, y: s * 0.5)

    // 1) Outer frosted glass lens disc
    let discR = s * 0.34
    let discRect = CGRect(x: c.x - discR, y: c.y - discR, width: discR * 2, height: discR * 2)
    let discPath = CGPath(ellipseIn: discRect, transform: nil)

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.022), blur: s * 0.055,
                  color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.45))
    ctx.addPath(discPath)
    ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.11))
    ctx.fillPath()
    ctx.restoreGState()

    // Inner glass gradient on disc
    ctx.saveGState()
    ctx.addPath(discPath); ctx.clip()
    let discGrad = CGGradient(colorsSpace: cs, colors: [
        CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.24),
        CGColor(srgbRed: 1.0, green: 0.88, blue: 0.92, alpha: 0.09),
        CGColor(srgbRed: 0.72, green: 0.78, blue: 1.0, alpha: 0.13)
    ] as CFArray, locations: [0.0, 0.55, 1.0])!
    ctx.drawLinearGradient(discGrad, start: CGPoint(x: c.x - discR, y: c.y + discR),
                           end: CGPoint(x: c.x + discR, y: c.y - discR), options: [])
    ctx.restoreGState()

    // Specular rim stroke around disc (135° bright edge highlight)
    ctx.saveGState()
    ctx.addPath(discPath)
    ctx.setLineWidth(s * 0.008)
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    let rimGrad = CGGradient(colorsSpace: cs, colors: [
        CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.85),
        CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.16),
        CGColor(srgbRed: 1, green: 0.78, blue: 0.86, alpha: 0.58)
    ] as CFArray, locations: [0.0, 0.5, 1.0])!
    ctx.drawLinearGradient(rimGrad, start: CGPoint(x: c.x - discR, y: c.y + discR),
                           end: CGPoint(x: c.x + discR, y: c.y - discR), options: [])
    ctx.restoreGState()

    // 2) Two concentric harmonic arcs (open right-facing acoustic waves)
    let arcSpecs: [(r: CGFloat, start: CGFloat, end: CGFloat, width: CGFloat, alpha: CGFloat)] = [
        (s * 0.265, .pi * 0.30, .pi * 1.70, s * 0.026, 0.88),
        (s * 0.195, .pi * 0.38, .pi * 1.62, s * 0.020, 0.62)
    ]
    for spec in arcSpecs {
        ctx.saveGState()
        let p = CGMutablePath()
        p.addArc(center: c, radius: spec.r, startAngle: spec.start, endAngle: spec.end, clockwise: false)
        ctx.setLineCap(.round)
        ctx.setLineWidth(spec.width)
        ctx.addPath(p)
        ctx.replacePathWithStrokedPath()
        ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.008), blur: s * 0.018,
                      color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.28))
        ctx.clip()
        let arcGrad = CGGradient(colorsSpace: cs, colors: [
            CGColor(srgbRed: 1, green: 1, blue: 1, alpha: spec.alpha),
            CGColor(srgbRed: 1, green: 0.76, blue: 0.83, alpha: spec.alpha * 0.78)
        ] as CFArray, locations: [0.0, 1.0])!
        ctx.drawLinearGradient(arcGrad, start: CGPoint(x: c.x - spec.r, y: c.y + spec.r),
                               end: CGPoint(x: c.x + spec.r, y: c.y - spec.r), options: [])
        ctx.restoreGState()
    }

    // 3) Central liquid-glass play prism (optical center shifted slightly right)
    let prismCenter = CGPoint(x: c.x + s * 0.032, y: c.y)
    let prism = roundedPlayPrismPath(center: prismCenter, radius: s * 0.145, cornerRadius: s * 0.038)

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.014), blur: s * 0.032,
                  color: CGColor(srgbRed: 0.15, green: 0.02, blue: 0.06, alpha: 0.45))
    ctx.addPath(prism)
    ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.94))
    ctx.fillPath()
    ctx.restoreGState()

    // Subtle glass sheen across play prism
    ctx.saveGState()
    ctx.addPath(prism); ctx.clip()
    let prismGrad = CGGradient(colorsSpace: cs, colors: [
        CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0),
        CGColor(srgbRed: 1.0, green: 0.84, blue: 0.89, alpha: 0.95)
    ] as CFArray, locations: [0.0, 1.0])!
    ctx.drawLinearGradient(prismGrad, start: CGPoint(x: prismCenter.x - s * 0.1, y: prismCenter.y + s * 0.12),
                           end: CGPoint(x: prismCenter.x + s * 0.12, y: prismCenter.y - s * 0.12), options: [])
    ctx.restoreGState()
}

func renderMaster(size: Int, rounded: Bool, includeBackground: Bool = true, includeGlyph: Bool = true) -> CGImage {
    let ctx = makeContext(size)
    let s = CGFloat(size)
    let rect = CGRect(x: 0, y: 0, width: s, height: s)
    if rounded {
        let r = s * 0.2237
        let clip = CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
        ctx.addPath(clip); ctx.clip()
    }
    if includeBackground { drawBackground(in: ctx, size: s) }
    if includeGlyph { drawGlyph(in: ctx, size: s) }
    return cgImage(ctx)
}

// 1) Master assets + Icon Composer .icon bundle
let master1024 = renderMaster(size: 1024, rounded: true)
let bg1024 = renderMaster(size: 1024, rounded: false, includeBackground: true, includeGlyph: false)
let glyph1024 = renderMaster(size: 1024, rounded: false, includeBackground: false, includeGlyph: true)

writePNG(master1024, to: "\(assetsDir)/AppIcon.png")
writePNG(bg1024, to: "\(assetsDir)/AppIcon-bg.png")
writePNG(glyph1024, to: "\(assetsDir)/AppIcon-glyph.png")

let iconBundle = "\(assetsDir)/AppIcon.icon"
try? fm.createDirectory(atPath: "\(iconBundle)/Assets", withIntermediateDirectories: true)
writePNG(bg1024, to: "\(iconBundle)/Assets/Background.png")
writePNG(glyph1024, to: "\(iconBundle)/Assets/SonorisEmblem.png")
let iconJSON = """
{
  "fill": { "automatic-gradient": "srgb:0.08,0.05,0.12,1.0" },
  "groups": [
    {
      "layers": [
        { "image-name": "Background.png", "name": "Studio Backdrop" },
        { "glass": true, "image-name": "SonorisEmblem.png", "name": "Harmonic Prism" }
      ],
      "shadow": { "kind": "neutral", "opacity": 0.45 },
      "translucency": { "enabled": true, "value": 0.65 }
    }
  ],
  "supported-platforms": { "circles": ["watchOS"], "squares": "shared" }
}
"""
try? iconJSON.write(toFile: "\(iconBundle)/icon.json", atomically: true, encoding: .utf8)

// 2) macOS .iconset (macOS applies squircle mask to AppIcon; keep full-bleed square or gentle squircle — standard iconset keeps subtle padded squircle for modern macOS)
func renderMacIcon(size: Int) -> CGImage {
    let ctx = makeContext(size)
    let s = CGFloat(size)
    let inset = s * 0.08
    let box = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let r = box.width * 0.2237
    let path = CGPath(roundedRect: box, cornerWidth: r, cornerHeight: r, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.015), blur: s * 0.032,
                  color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.35))
    ctx.addPath(path)
    ctx.setFillColor(CGColor(srgbRed: 0.05, green: 0.04, blue: 0.09, alpha: 1))
    ctx.fillPath()
    ctx.restoreGState()
    ctx.addPath(path); ctx.clip()
    ctx.draw(renderMaster(size: size, rounded: false), in: box)
    return cgImage(ctx)
}

let iconset: [(String, Int)] = [
    ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024),
]
for (name, px) in iconset {
    writePNG(renderMacIcon(size: px), to: "\(iconsetDir)/\(name)")
}

// 3) Web / PWA icons + favicon.ico
writePNG(renderMaster(size: 192, rounded: true), to: "\(outDir)/icon-192.png")
writePNG(renderMaster(size: 512, rounded: true), to: "\(outDir)/icon-512.png")
writePNG(renderMaster(size: 512, rounded: false), to: "\(outDir)/icon-maskable-512.png")
writePNG(renderMaster(size: 180, rounded: false), to: "\(outDir)/apple-touch-icon.png")
let fav32 = renderMaster(size: 32, rounded: true)
let fav16 = renderMaster(size: 16, rounded: true)
writePNG(renderMaster(size: 64, rounded: true), to: "\(outDir)/favicon.png")
if let d32 = NSBitmapImageRep(cgImage: fav32).representation(using: .png, properties: [:]),
   let d16 = NSBitmapImageRep(cgImage: fav16).representation(using: .png, properties: [:]) {
    writeICO(png32: d32, png16: d16, to: "\(outDir)/favicon.ico")
}

print("Generated Sonoris icons in \(outDir), \(iconsetDir), \(assetsDir)")
