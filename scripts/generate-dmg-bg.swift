import AppKit
import ImageIO
import UniformTypeIdentifiers

let outputPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "background.png"

// 600 x 380 pt @2x Retina (1200 x 760 px at 144 DPI)
let widthPt: CGFloat = 600
let heightPt: CGFloat = 380
let scale: CGFloat = 2
let widthPx = Int(widthPt * scale)
let heightPx = Int(heightPt * scale)

guard let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: widthPx,
    pixelsHigh: heightPx,
    bitsPerSample: 8,
    samplesPerPixel: 4,
    hasAlpha: true,
    isPlanar: false,
    colorSpaceName: .deviceRGB,
    bytesPerRow: 0,
    bitsPerPixel: 0
) else {
    fputs("Failed to create bitmap rep\n", stderr)
    exit(1)
}
rep.size = NSSize(width: widthPt, height: heightPt)

NSGraphicsContext.saveGraphicsState()
let graphicsContext = NSGraphicsContext(bitmapImageRep: rep)!
NSGraphicsContext.current = graphicsContext
let ctx = graphicsContext.cgContext

// Helper to convert top-left rect coordinates into AppKit's native bottom-left coordinates.
func topRect(x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat) -> NSRect {
    NSRect(x: x, y: heightPt - y - h, width: w, height: h)
}

// 1. Clean light neutral gradient (keeps Finder's mandatory black icon labels crisp in Light & Dark mode)
let bgGradient = NSGradient(
    starting: NSColor(calibratedRed: 0.975, green: 0.980, blue: 0.985, alpha: 1.0),
    ending: NSColor(calibratedRed: 0.922, green: 0.933, blue: 0.946, alpha: 1.0)
)
bgGradient?.draw(in: NSRect(x: 0, y: 0, width: widthPt, height: heightPt), angle: -90)

// 2. Subtle emerald-tinted ambient glow behind the icon row
if let glow = NSGradient(
    colorsAndLocations:
        (NSColor(calibratedRed: 0.16, green: 0.78, blue: 0.48, alpha: 0.085), 0.0),
        (NSColor(calibratedRed: 0.16, green: 0.78, blue: 0.48, alpha: 0.0), 1.0)
) {
    let center = NSPoint(x: widthPt / 2, y: heightPt - 188)
    glow.draw(
        fromCenter: center,
        radius: 0,
        toCenter: center,
        radius: 260,
        options: []
    )
}

// 3. Header title & instruction
let centered = NSMutableParagraphStyle()
centered.alignment = .center

let titleAttrs: [NSAttributedString.Key: Any] = [
    .font: NSFont.systemFont(ofSize: 19, weight: .semibold),
    .foregroundColor: NSColor(calibratedRed: 0.11, green: 0.12, blue: 0.14, alpha: 1.0),
    .paragraphStyle: centered,
]
NSString(string: "ADB Auto Connect").draw(
    in: topRect(x: 0, y: 30, w: widthPt, h: 28),
    withAttributes: titleAttrs
)

let subtitleAttrs: [NSAttributedString.Key: Any] = [
    .font: NSFont.systemFont(ofSize: 12.5, weight: .regular),
    .foregroundColor: NSColor(calibratedRed: 0.39, green: 0.43, blue: 0.48, alpha: 1.0),
    .paragraphStyle: centered,
]
NSString(string: "Drag ADB Auto Connect into Applications to install").draw(
    in: topRect(x: 0, y: 60, w: widthPt, h: 20),
    withAttributes: subtitleAttrs
)

// 4. Clean directional arrow centered between the two icons (x = 175 and x = 425, y = 188 from top)
let arrowY: CGFloat = heightPt - 188
let arrowLeft: CGFloat = 276
let arrowRight: CGFloat = 324
let headSize: CGFloat = 11

ctx.saveGState()
ctx.setStrokeColor(NSColor(calibratedRed: 0.14, green: 0.67, blue: 0.44, alpha: 0.80).cgColor)
ctx.setLineWidth(2.6)
ctx.setLineCap(.round)
ctx.setLineJoin(.round)

ctx.move(to: CGPoint(x: arrowLeft, y: arrowY))
ctx.addLine(to: CGPoint(x: arrowRight, y: arrowY))
ctx.move(to: CGPoint(x: arrowRight - headSize, y: arrowY + headSize))
ctx.addLine(to: CGPoint(x: arrowRight, y: arrowY))
ctx.addLine(to: CGPoint(x: arrowRight - headSize, y: arrowY - headSize))
ctx.strokePath()
ctx.restoreGState()

// 5. Subtle divider & bottom hint
let dividerY: CGFloat = heightPt - 324
ctx.saveGState()
ctx.setStrokeColor(NSColor(calibratedRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.07).cgColor)
ctx.setLineWidth(1.0)
ctx.move(to: CGPoint(x: 48, y: dividerY))
ctx.addLine(to: CGPoint(x: widthPt - 48, y: dividerY))
ctx.strokePath()
ctx.restoreGState()

let footerAttrs: [NSAttributedString.Key: Any] = [
    .font: NSFont.systemFont(ofSize: 11, weight: .regular),
    .foregroundColor: NSColor(calibratedRed: 0.44, green: 0.48, blue: 0.53, alpha: 1.0),
    .paragraphStyle: centered,
]
NSString(string: "If macOS blocks first launch: System Settings → Privacy & Security → Open Anyway").draw(
    in: topRect(x: 24, y: 338, w: widthPt - 48, h: 18),
    withAttributes: footerAttrs
)

NSGraphicsContext.restoreGraphicsState()

// Write PNG with explicit 144 DPI metadata so Finder renders it at 600x380pt on Retina displays.
guard let cgImage = rep.cgImage,
      let dest = CGImageDestinationCreateWithURL(
        URL(fileURLWithPath: outputPath) as CFURL,
        UTType.png.identifier as CFString,
        1,
        nil
      ) else {
    fputs("Failed to create PNG destination\n", stderr)
    exit(1)
}

let props: [CFString: Any] = [
    kCGImagePropertyDPIWidth: 144.0,
    kCGImagePropertyDPIHeight: 144.0,
]
CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
if !CGImageDestinationFinalize(dest) {
    fputs("Failed to finalize PNG\n", stderr)
    exit(1)
}
