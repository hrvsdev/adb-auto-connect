import AppKit
import ImageIO
import UniformTypeIdentifiers

let outputPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "background.png"

// 540 x 310 pt @2x Retina (1080 x 620 px at 144 DPI)
let widthPt: CGFloat = 540
let heightPt: CGFloat = 310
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

func topRect(x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat) -> NSRect {
    NSRect(x: x, y: heightPt - y - h, width: w, height: h)
}

// Clean, understated macOS matte light gradient
let bgGradient = NSGradient(
    starting: NSColor(calibratedRed: 0.968, green: 0.972, blue: 0.978, alpha: 1.0),
    ending: NSColor(calibratedRed: 0.922, green: 0.930, blue: 0.942, alpha: 1.0)
)
bgGradient?.draw(in: NSRect(x: 0, y: 0, width: widthPt, height: heightPt), angle: -90)

let centered = NSMutableParagraphStyle()
centered.alignment = .center

// Clean top instruction (no pill/box)
let instructionAttrs: [NSAttributedString.Key: Any] = [
    .font: NSFont.systemFont(ofSize: 13.5, weight: .medium),
    .foregroundColor: NSColor(calibratedRed: 0.24, green: 0.27, blue: 0.31, alpha: 1.0),
    .paragraphStyle: centered,
]
NSString(string: "Drag ADB Auto Connect to Applications to install").draw(
    in: topRect(x: 20, y: 26, w: widthPt - 40, h: 20),
    withAttributes: instructionAttrs
)

// Crisp minimalist arrow centered between the two icons (x = 160 and x = 380, y = 144 from top)
let midX: CGFloat = widthPt / 2.0
let arrowY: CGFloat = heightPt - 144
let halfLen: CGFloat = 17
let headSize: CGFloat = 10

ctx.saveGState()
ctx.setStrokeColor(NSColor(calibratedRed: 0.54, green: 0.58, blue: 0.64, alpha: 0.72).cgColor)
ctx.setLineWidth(2.8)
ctx.setLineCap(.round)
ctx.setLineJoin(.round)

ctx.move(to: CGPoint(x: midX - halfLen, y: arrowY))
ctx.addLine(to: CGPoint(x: midX + halfLen, y: arrowY))
ctx.move(to: CGPoint(x: midX + halfLen - headSize, y: arrowY + headSize))
ctx.addLine(to: CGPoint(x: midX + halfLen, y: arrowY))
ctx.addLine(to: CGPoint(x: midX + halfLen - headSize, y: arrowY - headSize))
ctx.strokePath()
ctx.restoreGState()

// Subtle bottom Gatekeeper hint (well above bottom edge even if Path Bar is shown)
let hintAttrs: [NSAttributedString.Key: Any] = [
    .font: NSFont.systemFont(ofSize: 11, weight: .regular),
    .foregroundColor: NSColor(calibratedRed: 0.45, green: 0.49, blue: 0.54, alpha: 1.0),
    .paragraphStyle: centered,
]
NSString(string: "First launch blocked? System Settings → Privacy & Security → Open Anyway").draw(
    in: topRect(x: 20, y: 264, w: widthPt - 40, h: 16),
    withAttributes: hintAttrs
)

NSGraphicsContext.restoreGraphicsState()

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
