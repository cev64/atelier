// Generates Atelier's app icon: an earthy green squircle with a cream serif "A" and a small sparkle.
// Usage: swift make_icon.swift <output.iconset>
import AppKit
import CoreText

let out = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Atelier.iconset")
try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

func color(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: a)
}

/// Superellipse ("squircle") path, close to the macOS icon shape.
func squircle(_ r: CGRect, n: CGFloat = 5) -> CGPath {
    let p = CGMutablePath()
    let a = r.width / 2, b = r.height / 2
    let steps = 720
    for i in 0...steps {
        let t = CGFloat(i) / CGFloat(steps) * 2 * .pi
        let c = cos(t), s = sin(t)
        let x = pow(abs(c), 2 / n) * a * (c < 0 ? -1 : 1)
        let y = pow(abs(s), 2 / n) * b * (s < 0 ? -1 : 1)
        let pt = CGPoint(x: r.midX + x, y: r.midY + y)
        i == 0 ? p.move(to: pt) : p.addLine(to: pt)
    }
    p.closeSubpath()
    return p
}

func sparkle(center c: CGPoint, radius r: CGFloat) -> CGPath {
    let k = r * 0.16
    let p = CGMutablePath()
    p.move(to: CGPoint(x: c.x, y: c.y + r))
    p.addQuadCurve(to: CGPoint(x: c.x + r, y: c.y), control: CGPoint(x: c.x + k, y: c.y + k))
    p.addQuadCurve(to: CGPoint(x: c.x, y: c.y - r), control: CGPoint(x: c.x + k, y: c.y - k))
    p.addQuadCurve(to: CGPoint(x: c.x - r, y: c.y), control: CGPoint(x: c.x - k, y: c.y - k))
    p.addQuadCurve(to: CGPoint(x: c.x, y: c.y + r), control: CGPoint(x: c.x - k, y: c.y + k))
    p.closeSubpath()
    return p
}

func render(px: Int) -> Data {
    let S = CGFloat(px)
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.scaleBy(x: S / 1024, y: S / 1024)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high

    // Apple icon grid: 824pt body centered in 1024 with room for the drop shadow.
    let body = CGRect(x: 100, y: 100, width: 824, height: 824).offsetBy(dx: 0, dy: 8)
    let shape = squircle(body)

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 28, color: color(0x000000, 0.28))
    ctx.addPath(shape)
    ctx.setFillColor(color(0x2F8F5B))
    ctx.fillPath()
    ctx.restoreGState()

    // Warm vertical gradient + soft top glow.
    ctx.saveGState()
    ctx.addPath(shape)
    ctx.clip()
    let grad = CGGradient(colorsSpace: cs, colors: [color(0x3FA26C), color(0x349461), color(0x2A7F51)] as CFArray,
                          locations: [0, 0.5, 1])!
    ctx.drawLinearGradient(grad, start: CGPoint(x: 512, y: body.maxY), end: CGPoint(x: 512, y: body.minY), options: [])
    let glow = CGGradient(colorsSpace: cs, colors: [color(0xFFFFFF, 0.20), color(0xFFFFFF, 0)] as CFArray,
                          locations: [0, 1])!
    ctx.drawRadialGradient(glow, startCenter: CGPoint(x: 400, y: body.maxY - 120), startRadius: 0,
                           endCenter: CGPoint(x: 400, y: body.maxY - 120), endRadius: 560, options: [])
    ctx.restoreGState()

    // Inner hairline for definition.
    ctx.saveGState()
    ctx.addPath(shape)
    ctx.setStrokeColor(color(0x123D26, 0.22))
    ctx.setLineWidth(3)
    ctx.strokePath()
    ctx.restoreGState()

    // Cream serif "A" (New York via the system serif design).
    let cream = color(0xF7EEDF)
    let base = NSFont.systemFont(ofSize: 560, weight: .semibold)
    let font = base.fontDescriptor.withDesign(.serif).flatMap { NSFont(descriptor: $0, size: 560) } ?? base
    let attr = NSAttributedString(string: "A", attributes: [
        .font: font,
        .foregroundColor: NSColor(cgColor: cream)!,
    ])
    let line = CTLineCreateWithAttributedString(attr)
    let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
    let origin = CGPoint(x: 512 - bounds.midX - 18, y: body.midY - bounds.midY - 26)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -6), blur: 14, color: color(0x0E3320, 0.30))
    ctx.textPosition = origin
    CTLineDraw(line, ctx)
    ctx.restoreGState()

    // Small sparkle, upper right of the letter.
    ctx.saveGState()
    ctx.setFillColor(cream)
    ctx.addPath(sparkle(center: CGPoint(x: 712, y: 700), radius: 70))
    ctx.fillPath()
    ctx.setFillColor(color(0xF7EEDF, 0.85))
    ctx.addPath(sparkle(center: CGPoint(x: 790, y: 590), radius: 30))
    ctx.fillPath()
    ctx.restoreGState()

    let img = ctx.makeImage()!
    let rep = NSBitmapImageRep(cgImage: img)
    return rep.representation(using: .png, properties: [:])!
}

let sizes: [(String, Int)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32), ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256), ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]
for (name, px) in sizes {
    try render(px: px).write(to: out.appendingPathComponent("\(name).png"))
}
print("wrote \(out.path)")
