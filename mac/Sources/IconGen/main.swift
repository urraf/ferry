// Renders the Ferry app icon into an .iconset folder (then `iconutil -c icns`).
// Usage: IconGen OUTPUT.iconset
import AppKit
import CoreGraphics
import Foundation

func drawIcon(size px: Int) -> Data? {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    guard let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    let s = CGFloat(px) / 1024
    ctx.scaleBy(x: s, y: s)
    ctx.interpolationQuality = .high
    ctx.setShouldAntialias(true)

    // macOS icon grid: 824×824 body centred in 1024 with a continuous-corner radius.
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let squircle = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)

    // Drop shadow under the body.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: CGColor(gray: 0, alpha: 0.30))
    ctx.addPath(squircle)
    ctx.setFillColor(CGColor(srgbRed: 0.2, green: 0.3, blue: 0.9, alpha: 1))
    ctx.fillPath()
    ctx.restoreGState()

    // Gradient fill: sky blue (top-left) → indigo → violet (bottom-right).
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.clip()
    let grad = CGGradient(colorsSpace: cs, colors: [
        CGColor(srgbRed: 0.18, green: 0.80, blue: 1.00, alpha: 1),
        CGColor(srgbRed: 0.22, green: 0.47, blue: 1.00, alpha: 1),
        CGColor(srgbRed: 0.45, green: 0.27, blue: 0.98, alpha: 1),
    ] as CFArray, locations: [0, 0.55, 1])!
    ctx.drawLinearGradient(grad, start: CGPoint(x: 160, y: 924), end: CGPoint(x: 864, y: 100), options: [])

    // Soft top highlight.
    let hi = CGGradient(colorsSpace: cs, colors: [
        CGColor(gray: 1, alpha: 0.22), CGColor(gray: 1, alpha: 0),
    ] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(hi, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 560), options: [])

    // Dashed flight trail (a gentle arc into the plane).
    ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.55))
    ctx.setLineWidth(26)
    ctx.setLineCap(.round)
    ctx.setLineDash(phase: 0, lengths: [1, 58])
    ctx.move(to: CGPoint(x: 205, y: 300))
    ctx.addCurve(to: CGPoint(x: 455, y: 450), control1: CGPoint(x: 260, y: 470), control2: CGPoint(x: 360, y: 380))
    ctx.strokePath()
    ctx.setLineDash(phase: 0, lengths: [])

    // Paper plane, pointing up-right.
    let tip = CGPoint(x: 790, y: 770)
    let leftWing = CGPoint(x: 268, y: 560)
    let tail = CGPoint(x: 562, y: 258)
    let crease = CGPoint(x: 492, y: 482)   // where the fold meets the body
    let notch = CGPoint(x: 462, y: 360)    // underside fold

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 30, color: CGColor(srgbRed: 0.05, green: 0.08, blue: 0.35, alpha: 0.35))
    // Upper wing
    let upper = CGMutablePath()
    upper.move(to: tip); upper.addLine(to: leftWing); upper.addLine(to: crease); upper.closeSubpath()
    ctx.addPath(upper)
    ctx.setFillColor(CGColor(gray: 1, alpha: 1))
    ctx.fillPath()
    // Lower wing
    let lower = CGMutablePath()
    lower.move(to: tip); lower.addLine(to: crease); lower.addLine(to: tail); lower.closeSubpath()
    ctx.addPath(lower)
    ctx.setFillColor(CGColor(srgbRed: 0.90, green: 0.93, blue: 1.0, alpha: 1))
    ctx.fillPath()
    ctx.restoreGState()
    // Underside fold (shaded)
    let fold = CGMutablePath()
    fold.move(to: tip); fold.addLine(to: crease); fold.addLine(to: notch); fold.closeSubpath()
    ctx.addPath(fold)
    ctx.setFillColor(CGColor(srgbRed: 0.70, green: 0.76, blue: 0.98, alpha: 1))
    ctx.fillPath()

    ctx.restoreGState()

    guard let img = ctx.makeImage() else { return nil }
    let rep = NSBitmapImageRep(cgImage: img)
    return rep.representation(using: .png, properties: [:])
}

let args = CommandLine.arguments
guard args.count >= 2 else {
    FileHandle.standardError.write("usage: IconGen OUTPUT.iconset\n".data(using: .utf8)!)
    exit(2)
}
let out = URL(fileURLWithPath: args[1], isDirectory: true)
try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
let specs: [(String, Int)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32), ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256), ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]
for (name, px) in specs {
    guard let png = drawIcon(size: px) else { exit(1) }
    try png.write(to: out.appendingPathComponent("\(name).png"))
}
print("wrote \(specs.count) icons to \(out.path)")
