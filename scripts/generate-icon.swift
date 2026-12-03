import AppKit

let outputDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.iconset"
try FileManager.default.createDirectory(atPath: outputDir, withIntermediateDirectories: true)

func renderIcon(pixelSize: Int) -> Data? {
    let size = CGFloat(pixelSize)
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelSize,
        pixelsHigh: pixelSize,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else { return nil }

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    guard let ctx = NSGraphicsContext.current?.cgContext else { return nil }

    let inset = size * 0.09
    let rect = NSRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
    let cornerRadius = rect.width * 0.225
    let path = NSBezierPath(roundedRect: rect, xRadius: cornerRadius, yRadius: cornerRadius)

    // Android green-to-emerald gradient
    let gradient = NSGradient(
        starting: NSColor(calibratedRed: 0.24, green: 0.86, blue: 0.52, alpha: 1.0),
        ending: NSColor(calibratedRed: 0.06, green: 0.62, blue: 0.44, alpha: 1.0)
    )
    gradient?.draw(in: path, angle: -90)

    // Subtle inner highlight border
    NSColor.white.withAlphaComponent(0.2).setStroke()
    path.lineWidth = max(1, size * 0.012)
    path.stroke()

    // Draw Android head in crisp white (same geometry as menu bar icon, scaled cleanly)
    let unit = rect.width / 22.0
    let cx = size / 2.0
    let bottomY = size * 0.31
    let cornerR = unit * 0.85
    let domeCenterY = bottomY + cornerR
    let domeR = unit * 7.2

    let domePath = CGMutablePath()
    domePath.move(to: CGPoint(x: cx - domeR + cornerR, y: bottomY))
    domePath.addLine(to: CGPoint(x: cx + domeR - cornerR, y: bottomY))
    domePath.addArc(
        center: CGPoint(x: cx + domeR - cornerR, y: domeCenterY),
        radius: cornerR,
        startAngle: -.pi / 2,
        endAngle: 0,
        clockwise: false
    )
    domePath.addArc(
        center: CGPoint(x: cx, y: domeCenterY),
        radius: domeR,
        startAngle: 0,
        endAngle: .pi,
        clockwise: false
    )
    domePath.addArc(
        center: CGPoint(x: cx - domeR + cornerR, y: domeCenterY),
        radius: cornerR,
        startAngle: .pi,
        endAngle: .pi * 1.5,
        clockwise: false
    )
    domePath.closeSubpath()

    ctx.setFillColor(NSColor.white.cgColor)
    ctx.setStrokeColor(NSColor.white.cgColor)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)

    ctx.addPath(domePath)
    ctx.fillPath()

    ctx.setLineWidth(unit * 1.45)
    let angles: [CGFloat] = [.pi / 3, 2 * .pi / 3]
    for angle in angles {
        let startR = domeR - unit * 1.0
        let endR = domeR + unit * 2.55
        ctx.move(to: CGPoint(x: cx + cos(angle) * startR, y: domeCenterY + sin(angle) * startR))
        ctx.addLine(to: CGPoint(x: cx + cos(angle) * endR, y: domeCenterY + sin(angle) * endR))
        ctx.strokePath()
    }

    // Eyes tinted with the background green
    let eyeColor = NSColor(calibratedRed: 0.11, green: 0.71, blue: 0.47, alpha: 1.0)
    ctx.setFillColor(eyeColor.cgColor)
    let eyeOffsetX = unit * 3.0
    let eyeY = domeCenterY + unit * 2.85
    let eyeR = unit * 0.85
    for sign in [-1.0, 1.0] as [CGFloat] {
        ctx.fillEllipse(in: CGRect(
            x: cx + sign * eyeOffsetX - eyeR,
            y: eyeY - eyeR,
            width: eyeR * 2,
            height: eyeR * 2
        ))
    }

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

let specs: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

for (filename, px) in specs {
    if let data = renderIcon(pixelSize: px) {
        let url = URL(fileURLWithPath: outputDir).appendingPathComponent(filename)
        try data.write(to: url)
    }
}
