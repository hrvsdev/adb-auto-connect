import AppKit

enum AndroidMenuIconStyle {
    case connected
    case idle
    case warning
}

enum AndroidIcon {
    static func menuBarImage(style: AndroidMenuIconStyle) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            drawAndroidHead(in: ctx, style: style)
            return true
        }
        image.isTemplate = true
        return image
    }

    private static func drawAndroidHead(in ctx: CGContext, style: AndroidMenuIconStyle) {
        let cx: CGFloat = 9.0
        let bottomY: CGFloat = 3.7
        let cornerR: CGFloat = 0.85
        let domeCenterY: CGFloat = bottomY + cornerR
        let domeR: CGFloat = 7.45

        // Build dome path (flat bottom with subtly rounded corners + semicircular head)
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

        // Antenna angles: ±30° from vertical (60° and 120°)
        let angles: [CGFloat] = [.pi / 3, 2 * .pi / 3]
        let eyeOffsetX: CGFloat = 3.1
        let eyeY: CGFloat = domeCenterY + 2.85
        let eyeRadius: CGFloat = 0.95

        ctx.setFillColor(NSColor.black.cgColor)
        ctx.setStrokeColor(NSColor.black.cgColor)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        switch style {
        case .connected:
            // Bold solid silhouette + antennae
            ctx.addPath(domePath)
            ctx.fillPath()

            ctx.setLineWidth(1.65)
            for angle in angles {
                let startR = domeR - 1.2
                let endR = domeR + 2.75
                ctx.move(to: CGPoint(x: cx + cos(angle) * startR, y: domeCenterY + sin(angle) * startR))
                ctx.addLine(to: CGPoint(x: cx + cos(angle) * endR, y: domeCenterY + sin(angle) * endR))
                ctx.strokePath()
            }

            // Punch crisp transparent eyes through the solid head
            ctx.saveGState()
            ctx.setBlendMode(.clear)
            for sign in [-1.0, 1.0] as [CGFloat] {
                let eyeRect = CGRect(
                    x: cx + sign * eyeOffsetX - eyeRadius,
                    y: eyeY - eyeRadius,
                    width: eyeRadius * 2,
                    height: eyeRadius * 2
                )
                ctx.fillEllipse(in: eyeRect)
            }
            ctx.restoreGState()

        case .idle, .warning:
            // Clean outline silhouette + antennae + solid eyes
            let strokeW: CGFloat = 1.4
            ctx.setLineWidth(strokeW)
            ctx.addPath(domePath)
            ctx.strokePath()

            for angle in angles {
                let startR = domeR + 0.1
                let endR = domeR + 2.65
                ctx.move(to: CGPoint(x: cx + cos(angle) * startR, y: domeCenterY + sin(angle) * startR))
                ctx.addLine(to: CGPoint(x: cx + cos(angle) * endR, y: domeCenterY + sin(angle) * endR))
                ctx.strokePath()
            }

            let dotR: CGFloat = 0.85
            for sign in [-1.0, 1.0] as [CGFloat] {
                let eyeRect = CGRect(
                    x: cx + sign * eyeOffsetX - dotR,
                    y: eyeY - dotR,
                    width: dotR * 2,
                    height: dotR * 2
                )
                ctx.fillEllipse(in: eyeRect)
            }

            if style == .warning {
                // Clean status dot offset outside the lower-right corner (center 15.5, 3.0)
                ctx.saveGState()
                ctx.setBlendMode(.clear)
                ctx.fillEllipse(in: CGRect(x: 13.0, y: 0.5, width: 5.0, height: 5.0))
                ctx.restoreGState()
                ctx.fillEllipse(in: CGRect(x: 13.75, y: 1.25, width: 3.5, height: 3.5))
            }
        }
    }
}
