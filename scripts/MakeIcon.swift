// Generates the Photo Viewer app icon from CoreGraphics shapes.
// Run through scripts/make-icon.sh to rebuild Assets/AppIcon.icns.

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

guard CommandLine.arguments.count == 2 else {
    fputs("Usage: swift MakeIcon.swift <iconset directory>\n", stderr)
    exit(1)
}

let canvas: CGFloat = 1024
let colorSpace = CGColorSpaceCreateDeviceRGB()
let iconset = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)

func color(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: colorSpace, components: [
        CGFloat((hex >> 16) & 0xff) / 255,
        CGFloat((hex >> 8) & 0xff) / 255,
        CGFloat(hex & 0xff) / 255,
        alpha
    ])!
}

func gradient(_ stops: [(UInt32, CGFloat, CGFloat)]) -> CGGradient {
    CGGradient(colorsSpace: colorSpace,
               colors: stops.map { color($0.0, alpha: $0.1) } as CFArray,
               locations: stops.map(\.2))!
}

func roundedRect(_ rect: CGRect, radius: CGFloat) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

func polygon(_ points: [CGPoint]) -> CGPath {
    let path = CGMutablePath()
    path.addLines(between: points)
    path.closeSubpath()
    return path
}

// A superellipse gives the icon body its rounded macOS silhouette.
func squircle(center: CGPoint, radius: CGFloat) -> CGPath {
    let path = CGMutablePath()
    for step in 0...720 {
        let angle = CGFloat(step) / 720 * 2 * .pi
        let cosine = cos(angle)
        let sine = sin(angle)
        let x = center.x + radius * (cosine < 0 ? -1 : 1) * pow(abs(cosine), 0.4)
        let y = center.y + radius * (sine < 0 ? -1 : 1) * pow(abs(sine), 0.4)
        let point = CGPoint(x: x, y: y)
        step == 0 ? path.move(to: point) : path.addLine(to: point)
    }
    path.closeSubpath()
    return path
}

func draw(in context: CGContext) {
    context.translateBy(x: 0, y: canvas)
    context.scaleBy(x: 1, y: -1)

    let body = squircle(center: CGPoint(x: 512, y: 500), radius: 412)
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: 18), blur: 34,
                      color: color(0x071724, alpha: 0.38))
    context.addPath(body)
    context.setFillColor(color(0x173449))
    context.fillPath()
    context.restoreGState()

    context.saveGState()
    context.addPath(body)
    context.clip()
    context.drawLinearGradient(
        gradient([(0x607B8B, 1, 0), (0x2C4F63, 1, 0.42), (0x102838, 1, 1)]),
        start: CGPoint(x: 0, y: 88), end: CGPoint(x: 0, y: 912), options: [])
    context.drawRadialGradient(
        gradient([(0xB8F2FF, 0.22, 0), (0xB8F2FF, 0, 1)]),
        startCenter: CGPoint(x: 390, y: 190), startRadius: 0,
        endCenter: CGPoint(x: 390, y: 190), endRadius: 620,
        options: [.drawsAfterEndLocation])
    context.addPath(body)
    context.setStrokeColor(color(0xFFFFFF, alpha: 0.28))
    context.setLineWidth(10)
    context.strokePath()
    context.restoreGState()

    let frame = CGRect(x: 170, y: 207, width: 684, height: 602)
    let framePath = roundedRect(frame, radius: 105)
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: 22), blur: 36,
                      color: color(0x04121F, alpha: 0.65))
    context.addPath(framePath)
    context.setFillColor(color(0x0C2330))
    context.fillPath()
    context.restoreGState()

    context.saveGState()
    context.addPath(framePath)
    context.clip()
    context.drawLinearGradient(
        gradient([(0xE1F7FB, 1, 0), (0x83B7C6, 1, 0.12),
                  (0x244A5C, 1, 0.65), (0x0A2333, 1, 1)]),
        start: CGPoint(x: 0, y: frame.minY),
        end: CGPoint(x: 0, y: frame.maxY), options: [])
    context.restoreGState()

    let photo = CGRect(x: 206, y: 244, width: 612, height: 520)
    let photoPath = roundedRect(photo, radius: 74)
    context.saveGState()
    context.addPath(photoPath)
    context.clip()

    // The landscape stays legible even in the 16-point icon.
    context.drawLinearGradient(
        gradient([(0x1B648B, 1, 0), (0x64B9D0, 1, 0.56), (0xD3EFD5, 1, 1)]),
        start: CGPoint(x: 0, y: 244), end: CGPoint(x: 0, y: 764), options: [])
    context.drawRadialGradient(
        gradient([(0xFFF4C1, 0.85, 0), (0xFFF4C1, 0, 1)]),
        startCenter: CGPoint(x: 650, y: 370), startRadius: 0,
        endCenter: CGPoint(x: 650, y: 370), endRadius: 230,
        options: [.drawsAfterEndLocation])
    context.setFillColor(color(0xFFF3C8))
    context.fillEllipse(in: CGRect(x: 615, y: 337, width: 94, height: 94))

    context.addPath(polygon([
        CGPoint(x: 206, y: 643), CGPoint(x: 383, y: 420),
        CGPoint(x: 528, y: 617), CGPoint(x: 652, y: 492),
        CGPoint(x: 818, y: 673), CGPoint(x: 818, y: 764),
        CGPoint(x: 206, y: 764)
    ]))
    context.setFillColor(color(0x508E9A))
    context.fillPath()
    context.addPath(polygon([
        CGPoint(x: 206, y: 719), CGPoint(x: 410, y: 545),
        CGPoint(x: 566, y: 689), CGPoint(x: 690, y: 591),
        CGPoint(x: 818, y: 721), CGPoint(x: 818, y: 764),
        CGPoint(x: 206, y: 764)
    ]))
    context.setFillColor(color(0x1F5865))
    context.fillPath()

    // Light on the inside of the glass and a darker edge around the image.
    context.drawLinearGradient(
        gradient([(0xFFFFFF, 0.32, 0), (0xFFFFFF, 0.07, 0.42),
                  (0xFFFFFF, 0, 0.58)]),
        start: CGPoint(x: 0, y: photo.minY),
        end: CGPoint(x: 0, y: photo.maxY), options: [])
    context.drawRadialGradient(
        gradient([(0x061D2C, 0, 0), (0x061D2C, 0, 0.6),
                  (0x061D2C, 0.4, 1)]),
        startCenter: CGPoint(x: 512, y: 491), startRadius: 0,
        endCenter: CGPoint(x: 512, y: 491), endRadius: 420,
        options: [.drawsAfterEndLocation])
    context.restoreGState()

    context.addPath(photoPath)
    context.setStrokeColor(color(0x092533, alpha: 0.8))
    context.setLineWidth(9)
    context.strokePath()
    context.addPath(framePath)
    context.setStrokeColor(color(0xFFFFFF, alpha: 0.28))
    context.setLineWidth(7)
    context.strokePath()
}

func render(size: Int) -> CGImage {
    let context = CGContext(data: nil, width: size, height: size,
                            bitsPerComponent: 8, bytesPerRow: 0,
                            space: colorSpace,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setAllowsAntialiasing(true)
    context.setShouldAntialias(true)
    context.interpolationQuality = .high
    context.scaleBy(x: CGFloat(size) / canvas, y: CGFloat(size) / canvas)
    draw(in: context)
    return context.makeImage()!
}

func write(_ image: CGImage, to url: URL) {
    let destination = CGImageDestinationCreateWithURL(
        url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, image, nil)
    precondition(CGImageDestinationFinalize(destination))
}

for size in [16, 32, 128, 256, 512] {
    write(render(size: size), to: iconset.appendingPathComponent("icon_\(size)x\(size).png"))
    write(render(size: size * 2),
          to: iconset.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
