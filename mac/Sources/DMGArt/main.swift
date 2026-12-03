// Renders the DMG window background (660×420 pt) with the install steps.
// Usage: DMGArt OUTPUT_DIR   → background.png (1×) and background@2x.png
// build.sh combines them with `tiffutil -cathidpicheck` into a HiDPI background.tiff.
// Keep the step texts in sync with InstallHelp.macSteps (Sources/Ferry/Onboarding.swift).
import AppKit
import CoreGraphics
import Foundation

let W: CGFloat = 660, H: CGFloat = 420
/// Icon centres (Finder coordinates, origin top-left) — build.sh positions the icons here.
let appCenter = CGPoint(x: 150, y: 148)
let appsCenter = CGPoint(x: 440, y: 148)
let txtCenter = CGPoint(x: 585, y: 92)
/// Finder icon size / label font size set by build.sh.
let iconSize: CGFloat = 112
let labelFontSize: CGFloat = 13
/// Label pills: Finder draws labels black (Light Mode) or white (Dark Mode) on top of the background,
/// so each label sits on an indigo pill whose luminance gives ≥ 4.5:1 against BOTH
/// (#6164F0: 4.58:1 vs white, 4.59:1 vs black — WCAG relative luminance 0.179).
let pillColor = CGColor(srgbRed: 0x61 / 255.0, green: 0x64 / 255.0, blue: 0xF0 / 255.0, alpha: 1)
let labels: [(center: CGPoint, text: String)] = [
    (appCenter, "Ferry.app"),          // sized for the extension too (shown if "Show all filename extensions" is on)
    (appsCenter, "Applications"),
    (txtCenter, "How to open.txt"),
]

/// Where Finder draws an icon's label: centred under the icon, label centre ≈ icon centre + size/2 + 14.
func labelPill(_ c: CGPoint, _ text: String) -> CGRect {
    let w = (text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: labelFontSize)]).width
    let pw = max(64, ceil(w) + 26)
    let ph: CGFloat = 22
    let cy = c.y + iconSize / 2 + 14
    return CGRect(x: c.x - pw / 2, y: cy - ph / 2, width: pw, height: ph)
}

let steps: [(String, String)] = [
    ("Drag Ferry to Applications", ""),
    ("Open Applications, right-click Ferry → Open → Open", ""),
    ("macOS 15 or later: if it is still blocked, open System Settings → Privacy & Security,",
     "scroll down and click “Open Anyway”"),
    ("Click Allow for “Local Network” and for incoming connections", ""),
]

func render(scale: CGFloat) -> Data? {
    let px = Int(W * scale), py = Int(H * scale)
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: py, bitsPerSample: 8,
                                     samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
    rep.size = NSSize(width: W, height: H)
    NSGraphicsContext.saveGraphicsState()
    guard let g = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
    NSGraphicsContext.current = g
    let ctx = g.cgContext
    // Work in top-left coordinates like Finder.
    ctx.translateBy(x: 0, y: H)
    ctx.scaleBy(x: 1, y: -1)
    let flipped = NSGraphicsContext(cgContext: ctx, flipped: true)
    NSGraphicsContext.current = flipped
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!

    // Background: soft white → pale sky → pale lavender.
    let bg = CGGradient(colorsSpace: cs, colors: [
        CGColor(srgbRed: 0.985, green: 0.99, blue: 1.0, alpha: 1),
        CGColor(srgbRed: 0.93, green: 0.96, blue: 1.0, alpha: 1),
        CGColor(srgbRed: 0.94, green: 0.92, blue: 1.0, alpha: 1),
    ] as CFArray, locations: [0, 0.55, 1])!
    ctx.drawLinearGradient(bg, start: .zero, end: CGPoint(x: W, y: H), options: [])

    // Faint brand glow behind each icon slot.
    for c in [appCenter, appsCenter] {
        let glow = CGGradient(colorsSpace: cs, colors: [
            CGColor(srgbRed: 0.30, green: 0.55, blue: 1.0, alpha: 0.13),
            CGColor(srgbRed: 0.30, green: 0.55, blue: 1.0, alpha: 0),
        ] as CFArray, locations: [0, 1])!
        ctx.drawRadialGradient(glow, startCenter: c, startRadius: 0, endCenter: c, endRadius: 105, options: [])
    }

    // Label pills (mid-luminance indigo: readable with Finder's black OR white label text).
    for l in labels {
        let r = labelPill(l.center, l.text)
        ctx.addPath(CGPath(roundedRect: r, cornerWidth: r.height / 2, cornerHeight: r.height / 2, transform: nil))
        ctx.setFillColor(pillColor)
        ctx.fillPath()
    }

    // Arrow: dashed flight trail (like the icon) with a solid head, brand gradient.
    let a0 = CGPoint(x: appCenter.x + 88, y: appCenter.y + 4)
    let a1 = CGPoint(x: appsCenter.x - 92, y: appsCenter.y + 4)
    let trail = CGMutablePath()
    trail.move(to: a0)
    trail.addCurve(to: a1, control1: CGPoint(x: a0.x + 50, y: a0.y - 38), control2: CGPoint(x: a1.x - 50, y: a1.y - 38))
    ctx.saveGState()
    ctx.addPath(trail)
    ctx.setLineWidth(5)
    ctx.setLineCap(.round)
    ctx.setLineDash(phase: 0, lengths: [0.1, 12])
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    let brand = CGGradient(colorsSpace: cs, colors: [
        CGColor(srgbRed: 0.18, green: 0.80, blue: 1.00, alpha: 1),
        CGColor(srgbRed: 0.22, green: 0.47, blue: 1.00, alpha: 1),
        CGColor(srgbRed: 0.45, green: 0.27, blue: 0.98, alpha: 1),
    ] as CFArray, locations: [0, 0.55, 1])!
    ctx.drawLinearGradient(brand, start: a0, end: a1, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    ctx.restoreGState()
    // Arrow head.
    let head = CGMutablePath()
    head.move(to: CGPoint(x: a1.x + 10, y: a1.y))
    head.addLine(to: CGPoint(x: a1.x - 8, y: a1.y - 10))
    head.addLine(to: CGPoint(x: a1.x - 4, y: a1.y))
    head.addLine(to: CGPoint(x: a1.x - 8, y: a1.y + 10))
    head.closeSubpath()
    ctx.addPath(head)
    ctx.setFillColor(CGColor(srgbRed: 0.45, green: 0.27, blue: 0.98, alpha: 1))
    ctx.fillPath()

    // Title.
    let ink = NSColor(srgbRed: 0.10, green: 0.12, blue: 0.22, alpha: 1)
    let sub = NSColor(srgbRed: 0.33, green: 0.36, blue: 0.48, alpha: 1)
    let center = NSMutableParagraphStyle(); center.alignment = .center
    ("Install Ferry" as NSString).draw(in: CGRect(x: 0, y: 16, width: W, height: 28), withAttributes: [
        .font: NSFont.systemFont(ofSize: 20, weight: .semibold), .foregroundColor: ink, .paragraphStyle: center])

    // Steps panel.
    let panel = CGRect(x: 24, y: 252, width: W - 48, height: 150)
    let pp = CGPath(roundedRect: panel, cornerWidth: 14, cornerHeight: 14, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: 2), blur: 10, color: CGColor(srgbRed: 0.2, green: 0.25, blue: 0.6, alpha: 0.12))
    ctx.addPath(pp)
    ctx.setFillColor(CGColor(gray: 1, alpha: 0.85))
    ctx.fillPath()
    ctx.restoreGState()
    ctx.addPath(pp)
    ctx.setStrokeColor(CGColor(srgbRed: 0.35, green: 0.45, blue: 0.9, alpha: 0.18))
    ctx.setLineWidth(1)
    ctx.strokePath()

    var y = panel.minY + 14
    let textX = panel.minX + 46
    for (i, s) in steps.enumerated() {
        // Numbered badge in the brand gradient.
        let badge = CGRect(x: panel.minX + 16, y: y - 1, width: 20, height: 20)
        ctx.saveGState()
        ctx.addEllipse(in: badge)
        ctx.clip()
        ctx.drawLinearGradient(brand, start: CGPoint(x: badge.minX, y: badge.minY),
                               end: CGPoint(x: badge.maxX, y: badge.maxY), options: [])
        ctx.restoreGState()
        ("\(i + 1)" as NSString).draw(in: badge.offsetBy(dx: 0, dy: 2), withAttributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .bold), .foregroundColor: NSColor.white, .paragraphStyle: center])
        (s.0 as NSString).draw(at: CGPoint(x: textX, y: y), withAttributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium), .foregroundColor: ink])
        y += 18
        if !s.1.isEmpty {
            (s.1 as NSString).draw(at: CGPoint(x: textX, y: y), withAttributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .medium), .foregroundColor: ink])
            y += 18
        }
        y += 11
    }
    ("Ferry isn't from the App Store, so macOS asks once before opening it." as NSString).draw(
        in: CGRect(x: 0, y: H - 16, width: W, height: 14),
        withAttributes: [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: sub, .paragraphStyle: center])

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

let args = CommandLine.arguments
guard args.count >= 2 else {
    FileHandle.standardError.write("usage: DMGArt OUTPUT_DIR\n".data(using: .utf8)!)
    exit(2)
}
let out = URL(fileURLWithPath: args[1], isDirectory: true)
try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
for (name, scale) in [("background.png", CGFloat(1)), ("background@2x.png", CGFloat(2))] {
    guard let png = render(scale: scale) else { exit(1) }
    try png.write(to: out.appendingPathComponent(name))
}
print("\(Int(appCenter.x)) \(Int(appCenter.y)) \(Int(appsCenter.x)) \(Int(appsCenter.y)) \(Int(txtCenter.x)) \(Int(txtCenter.y))")
for l in labels {
    let r = labelPill(l.center, l.text)
    FileHandle.standardError.write("pill \(l.text): x=\(Int(r.minX))…\(Int(r.maxX)) y=\(Int(r.minY))…\(Int(r.maxY)) (label centre \(Int(r.midX)),\(Int(r.midY)))\n".data(using: .utf8)!)
}
