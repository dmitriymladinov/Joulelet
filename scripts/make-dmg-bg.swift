import AppKit
import SwiftUI

let _ = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "1.6.2"
let appName = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "Joulelet"
let outDir = CommandLine.arguments.count > 3 ? CommandLine.arguments[3] : "build"

let width: CGFloat = 600
let height: CGFloat = 360

func render(scale: Int, path: String) {
    let pw = Int(width) * scale
    let ph = Int(height) * scale
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pw,
        pixelsHigh: ph,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    rep.size = NSSize(width: width, height: height)

    NSGraphicsContext.saveGraphicsState()
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = ctx
    let cg = ctx.cgContext
    cg.setAllowsAntialiasing(true)
    cg.setShouldAntialias(true)
    cg.setShouldSmoothFonts(true)

    // 1. Clean flat Apple light gray surface (no gradients, crisp black Finder labels)
    cg.setFillColor(NSColor(srgbRed: 0.961, green: 0.961, blue: 0.969, alpha: 1.0).cgColor)
    cg.fill(CGRect(x: 0, y: 0, width: width, height: height))

    // 2. Minimal flat icon slots (solid white with subtle hairline border)
    func drawSlot(centerX: CGFloat, finderTop: CGFloat, w: CGFloat, h: CGFloat, dashed: Bool) {
        let rect = CGRect(x: centerX - w / 2, y: height - finderTop - h, width: w, height: h)
        let path = RoundedRectangle(cornerRadius: 24, style: .continuous).path(in: rect).cgPath

        cg.setFillColor(NSColor.white.cgColor)
        cg.addPath(path)
        cg.fillPath()

        cg.saveGState()
        cg.addPath(path)
        if dashed {
            cg.setLineDash(phase: 0, lengths: [5, 5])
            cg.setStrokeColor(NSColor(srgbRed: 0.78, green: 0.79, blue: 0.82, alpha: 1.0).cgColor)
            cg.setLineWidth(1.2)
        } else {
            cg.setStrokeColor(NSColor(srgbRed: 0.89, green: 0.89, blue: 0.91, alpha: 1.0).cgColor)
            cg.setLineWidth(1.0)
        }
        cg.strokePath()
        cg.restoreGState()
    }

    drawSlot(centerX: 168, finderTop: 88, w: 172, h: 192, dashed: false)
    drawSlot(centerX: 432, finderTop: 88, w: 172, h: 192, dashed: true)

    // 3. Single thin minimalist arrow between icons (no circle, no gradient)
    let arrowY = height - 176
    let arrowPath = CGMutablePath()
    arrowPath.move(to: CGPoint(x: width / 2 - 16, y: arrowY))
    arrowPath.addLine(to: CGPoint(x: width / 2 + 16, y: arrowY))
    arrowPath.move(to: CGPoint(x: width / 2 + 9, y: arrowY + 7))
    arrowPath.addLine(to: CGPoint(x: width / 2 + 16, y: arrowY))
    arrowPath.addLine(to: CGPoint(x: width / 2 + 9, y: arrowY - 7))

    cg.saveGState()
    cg.setStrokeColor(NSColor(srgbRed: 0.56, green: 0.57, blue: 0.60, alpha: 1.0).cgColor)
    cg.setLineWidth(2.0)
    cg.setLineCap(.round)
    cg.setLineJoin(.round)
    cg.addPath(arrowPath)
    cg.strokePath()
    cg.restoreGState()

    // 4. Single minimal title at top (no subtitle, no version pill, no footer)
    let titleFont = NSFont.systemFont(ofSize: 19, weight: .semibold)
    let titleAttr = NSAttributedString(string: appName, attributes: [
        .font: titleFont,
        .foregroundColor: NSColor(srgbRed: 0.11, green: 0.11, blue: 0.12, alpha: 1.0),
        .kern: -0.3,
    ])
    let titleSize = titleAttr.size()
    titleAttr.draw(at: NSPoint(x: round((width - titleSize.width) / 2), y: height - 54))

    NSGraphicsContext.restoreGraphicsState()
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
}

try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
render(scale: 1, path: "\(outDir)/dmg-bg-1x.png")
render(scale: 2, path: "\(outDir)/dmg-bg-2x.png")
print("Rendered minimalist DMG background 1x & 2x in \(outDir)")
