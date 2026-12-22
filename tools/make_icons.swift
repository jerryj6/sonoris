import AppKit
import CoreGraphics
import Foundation

// Programmatic Liquid-Glass icon renderer for Sonoris (pure CoreGraphics Bezier geometry).
// Usage: swift tools/make_icons.swift <webOutDir> <iconsetDir> <assetsDir>
let (outDir, iconsetDir, assetsDir) = (CommandLine.arguments[1], CommandLine.arguments[2], CommandLine.arguments[3])
let fm = FileManager.default
let cs = CGColorSpace(name: CGColorSpace.sRGB)!
for d in [outDir, iconsetDir, assetsDir, "\(assetsDir)/AppIcon.icon/Assets"] { try? fm.createDirectory(atPath: d, withIntermediateDirectories: true) }

func col(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: a) }
func makeCtx(_ sz: Int) -> CGContext {
    let ctx = CGContext(data: nil, width: sz, height: sz, bitsPerComponent: 8, bytesPerRow: sz * 4, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.interpolationQuality = .high; ctx.setAllowsAntialiasing(true); ctx.setShouldAntialias(true)
    return ctx
}
func grad(_ colors: [CGColor], _ locs: [CGFloat]) -> CGGradient { CGGradient(colorsSpace: cs, colors: colors as CFArray, locations: locs)! }
func pngData(_ img: CGImage) -> Data? { NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:]) }
func writePNG(_ img: CGImage, _ path: String) { try? pngData(img)?.write(to: URL(fileURLWithPath: path)) }

func writeICO(p16: Data, p32: Data, to path: String) {
    var out = Data()
    func u16(_ v: UInt16) { var le = v.littleEndian; out.append(Data(bytes: &le, count: 2)) }
    func u32(_ v: UInt32) { var le = v.littleEndian; out.append(Data(bytes: &le, count: 4)) }
    u16(0); u16(1); u16(2)
    let o1 = UInt32(38), o2 = o1 + UInt32(p16.count)
    out.append(contentsOf: [16, 16, 0, 0]); u16(1); u16(32); u32(UInt32(p16.count)); u32(o1)
    out.append(contentsOf: [32, 32, 0, 0]); u16(1); u16(32); u32(UInt32(p32.count)); u32(o2)
    out.append(p16); out.append(p32); try? out.write(to: URL(fileURLWithPath: path))
}

func drawBackground(_ ctx: CGContext, _ s: CGFloat) {
    ctx.drawLinearGradient(grad([col(0.055,0.048,0.095), col(0.105,0.062,0.145), col(0.045,0.042,0.075)], [0,0.52,1]), start: CGPoint(x:0,y:s), end: CGPoint(x:s,y:0), options: [])
    ctx.drawRadialGradient(grad([col(0.99,0.23,0.34,0.52), col(0.92,0.16,0.42,0.22), col(0.92,0.16,0.42,0)], [0,0.48,1]), startCenter: CGPoint(x:s*0.48,y:s*0.54), startRadius: 0, endCenter: CGPoint(x:s*0.48,y:s*0.54), endRadius: s*0.52, options: [])
    ctx.drawRadialGradient(grad([col(0.34,0.30,0.95,0.32), col(0.34,0.30,0.95,0)], [0,1]), startCenter: CGPoint(x:s*0.78,y:s*0.22), startRadius: 0, endCenter: CGPoint(x:s*0.78,y:s*0.22), endRadius: s*0.46, options: [])
    ctx.saveGState()
    ctx.addPath(CGPath(ellipseIn: CGRect(x:-s*0.15, y:s*0.48, width:s*1.3, height:s*0.8), transform: nil)); ctx.clip()
    ctx.drawLinearGradient(grad([col(1,1,1,0.11), col(1,1,1,0)], [0,1]), start: CGPoint(x:s*0.5,y:s), end: CGPoint(x:s*0.5,y:s*0.48), options: [])
    ctx.restoreGState()
}

func playPrism(_ c: CGPoint, _ r: CGFloat, _ cr: CGFloat) -> CGPath {
    let pts: [CGPoint] = [0, 2 * .pi / 3, 4 * .pi / 3].map { CGPoint(x: c.x + r * cos($0), y: c.y + r * sin($0)) }
    let p = CGMutablePath()
    for i in 0..<3 {
        let pp = pts[(i+2)%3], pc = pts[i], pn = pts[(i+1)%3]
        let l1 = hypot(pp.x-pc.x, pp.y-pc.y), l2 = hypot(pn.x-pc.x, pn.y-pc.y)
        let a = CGPoint(x: pc.x + (pp.x-pc.x)/l1*cr, y: pc.y + (pp.y-pc.y)/l1*cr)
        let b = CGPoint(x: pc.x + (pn.x-pc.x)/l2*cr, y: pc.y + (pn.y-pc.y)/l2*cr)
        if i == 0 { p.move(to: a) } else { p.addLine(to: a) }
        p.addQuadCurve(to: b, control: pc)
    }
    p.closeSubpath(); return p
}

func drawGlyph(_ ctx: CGContext, _ s: CGFloat) {
    let c = CGPoint(x: s*0.5, y: s*0.5), dr = s*0.34
    let dp = CGPath(ellipseIn: CGRect(x: c.x-dr, y: c.y-dr, width: dr*2, height: dr*2), transform: nil)
    ctx.saveGState(); ctx.setShadow(offset: CGSize(width:0,height:-s*0.022), blur: s*0.055, color: col(0,0,0,0.45))
    ctx.addPath(dp); ctx.setFillColor(col(1,1,1,0.11)); ctx.fillPath(); ctx.restoreGState()
    ctx.saveGState(); ctx.addPath(dp); ctx.clip()
    ctx.drawLinearGradient(grad([col(1,1,1,0.24), col(1,0.88,0.92,0.09), col(0.72,0.78,1,0.13)], [0,0.55,1]), start: CGPoint(x:c.x-dr,y:c.y+dr), end: CGPoint(x:c.x+dr,y:c.y-dr), options: [])
    ctx.restoreGState()
    ctx.saveGState(); ctx.addPath(dp); ctx.setLineWidth(s*0.008); ctx.replacePathWithStrokedPath(); ctx.clip()
    ctx.drawLinearGradient(grad([col(1,1,1,0.85), col(1,1,1,0.16), col(1,0.78,0.86,0.58)], [0,0.5,1]), start: CGPoint(x:c.x-dr,y:c.y+dr), end: CGPoint(x:c.x+dr,y:c.y-dr), options: [])
    ctx.restoreGState()
    for (r, st, en, lw, a): (CGFloat, CGFloat, CGFloat, CGFloat, CGFloat) in [(s*0.265, .pi*0.30, .pi*1.70, s*0.026, 0.88), (s*0.195, .pi*0.38, .pi*1.62, s*0.020, 0.62)] {
        ctx.saveGState(); let p = CGMutablePath(); p.addArc(center: c, radius: r, startAngle: st, endAngle: en, clockwise: false)
        ctx.setLineCap(.round); ctx.setLineWidth(lw); ctx.addPath(p); ctx.replacePathWithStrokedPath()
        ctx.setShadow(offset: CGSize(width:0,height:-s*0.008), blur: s*0.018, color: col(0,0,0,0.28)); ctx.clip()
        ctx.drawLinearGradient(grad([col(1,1,1,a), col(1,0.76,0.83,a*0.78)], [0,1]), start: CGPoint(x:c.x-r,y:c.y+r), end: CGPoint(x:c.x+r,y:c.y-r), options: [])
        ctx.restoreGState()
    }
    let pc = CGPoint(x: c.x + s*0.032, y: c.y), pr = playPrism(pc, s*0.145, s*0.038)
    ctx.saveGState(); ctx.setShadow(offset: CGSize(width:0,height:-s*0.014), blur: s*0.032, color: col(0.15,0.02,0.06,0.45))
    ctx.addPath(pr); ctx.setFillColor(col(1,1,1,0.94)); ctx.fillPath(); ctx.restoreGState()
    ctx.saveGState(); ctx.addPath(pr); ctx.clip()
    ctx.drawLinearGradient(grad([col(1,1,1), col(1,0.84,0.89,0.95)], [0,1]), start: CGPoint(x:pc.x-s*0.1,y:pc.y+s*0.12), end: CGPoint(x:pc.x+s*0.12,y:pc.y-s*0.12), options: [])
    ctx.restoreGState()
}

func render(_ sz: Int, rounded: Bool, bg: Bool = true, glyph: Bool = true) -> CGImage {
    let ctx = makeCtx(sz), s = CGFloat(sz)
    if rounded { ctx.addPath(CGPath(roundedRect: CGRect(x:0,y:0,width:s,height:s), cornerWidth: s*0.2237, cornerHeight: s*0.2237, transform: nil)); ctx.clip() }
    if bg { drawBackground(ctx, s) }
    if glyph { drawGlyph(ctx, s) }
    return ctx.makeImage()!
}

func renderMac(_ sz: Int) -> CGImage {
    let ctx = makeCtx(sz), s = CGFloat(sz), ins = s*0.08, box = CGRect(x:ins,y:ins,width:s-ins*2,height:s-ins*2)
    let p = CGPath(roundedRect: box, cornerWidth: box.width*0.2237, cornerHeight: box.width*0.2237, transform: nil)
    ctx.saveGState(); ctx.setShadow(offset: CGSize(width:0,height:-s*0.015), blur: s*0.032, color: col(0,0,0,0.35))
    ctx.addPath(p); ctx.setFillColor(col(0.05,0.04,0.09)); ctx.fillPath(); ctx.restoreGState()
    ctx.addPath(p); ctx.clip(); ctx.draw(render(sz, rounded: false), in: box); return ctx.makeImage()!
}

let (master, bg1024, gl1024) = (render(1024, rounded: true), render(1024, rounded: false, glyph: false), render(1024, rounded: false, bg: false))
writePNG(master, "\(assetsDir)/AppIcon.png")
writePNG(bg1024, "\(assetsDir)/AppIcon-bg.png")
writePNG(gl1024, "\(assetsDir)/AppIcon-glyph.png")
writePNG(bg1024, "\(assetsDir)/AppIcon.icon/Assets/Background.png")
writePNG(gl1024, "\(assetsDir)/AppIcon.icon/Assets/SonorisEmblem.png")
try? """
{"fill":{"automatic-gradient":"srgb:0.08,0.05,0.12,1.0"},"groups":[{"layers":[{"image-name":"Background.png","name":"Studio Backdrop"},{"glass":true,"image-name":"SonorisEmblem.png","name":"Harmonic Prism"}],"shadow":{"kind":"neutral","opacity":0.45},"translucency":{"enabled":true,"value":0.65}}],"supported-platforms":{"circles":["watchOS"],"squares":"shared"}}
""".write(toFile: "\(assetsDir)/AppIcon.icon/icon.json", atomically: true, encoding: .utf8)

for (n, px) in [("icon_16x16.png",16),("icon_16x16@2x.png",32),("icon_32x32.png",32),("icon_32x32@2x.png",64),("icon_128x128.png",128),("icon_128x128@2x.png",256),("icon_256x256.png",256),("icon_256x256@2x.png",512),("icon_512x512.png",512),("icon_512x512@2x.png",1024)] {
    writePNG(renderMac(px), "\(iconsetDir)/\(n)")
}
for (n, px, rnd) in [("icon-192.png",192,true),("icon-512.png",512,true),("icon-maskable-512.png",512,false),("apple-touch-icon.png",180,false),("favicon.png",64,true)] {
    writePNG(render(px, rounded: rnd), "\(outDir)/\(n)")
}
if let d16 = pngData(render(16, rounded: true)), let d32 = pngData(render(32, rounded: true)) { writeICO(p16: d16, p32: d32, to: "\(outDir)/favicon.ico") }
print("Generated Sonoris icons")
