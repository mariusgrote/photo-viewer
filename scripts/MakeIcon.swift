import AppKit
import CoreGraphics
import Foundation

guard CommandLine.arguments.count == 2 else {
    fputs("Usage: swift MakeIcon.swift <iconset directory>\n", stderr)
    exit(1)
}

let iconset = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)

func color(_ red: Int, _ green: Int, _ blue: Int) -> CGColor {
    CGColor(srgbRed: CGFloat(red) / 255, green: CGFloat(green) / 255,
            blue: CGFloat(blue) / 255, alpha: 1)
}

func roundedRect(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat,
                 radius: CGFloat) -> CGPath {
    CGPath(roundedRect: CGRect(x: x, y: y, width: width, height: height),
           cornerWidth: radius, cornerHeight: radius, transform: nil)
}

func polygon(_ points: [CGPoint]) -> CGPath {
    let path = CGMutablePath()
    path.addLines(between: points)
    path.closeSubpath()
    return path
}

func drawIcon(in context: CGContext) {
    // Draw in the same 1024-point, top-left coordinate system as the original artwork.
    context.translateBy(x: 0, y: 1024)
    context.scaleBy(x: 1, y: -1)

    context.setFillColor(color(40, 76, 115))
    context.addPath(roundedRect(50, 50, 924, 924, radius: 216))
    context.fillPath()

    context.saveGState()
    context.translateBy(x: 451, y: 448)
    context.rotate(by: -.pi * 7 / 180)
    context.translateBy(x: -451, y: -448)
    context.setFillColor(color(198, 212, 226))
    context.addPath(roundedRect(151, 172, 600, 552, radius: 46))
    context.fillPath()
    context.restoreGState()

    context.setFillColor(color(247, 248, 250))
    context.addPath(roundedRect(212, 237, 600, 552, radius: 46))
    context.fillPath()

    context.saveGState()
    context.addPath(roundedRect(229, 254, 566, 518, radius: 29))
    context.clip()

    context.setFillColor(color(156, 203, 216))
    context.fill(CGRect(x: 233, y: 258, width: 558, height: 510))

    context.setFillColor(color(255, 223, 163))
    context.fillEllipse(in: CGRect(x: 590, y: 309, width: 140, height: 140))

    context.setFillColor(color(85, 125, 129))
    context.addPath(polygon([
        CGPoint(x: 233, y: 646), CGPoint(x: 388, y: 450),
        CGPoint(x: 527, y: 609), CGPoint(x: 631, y: 508),
        CGPoint(x: 791, y: 698), CGPoint(x: 791, y: 768),
        CGPoint(x: 233, y: 768)
    ]))
    context.fillPath()

    context.setFillColor(color(49, 93, 101))
    context.addPath(polygon([
        CGPoint(x: 233, y: 716), CGPoint(x: 441, y: 554),
        CGPoint(x: 585, y: 687), CGPoint(x: 688, y: 607),
        CGPoint(x: 791, y: 720), CGPoint(x: 791, y: 768),
        CGPoint(x: 233, y: 768)
    ]))
    context.fillPath()
    context.restoreGState()
}

func writeIcon(size: Int, name: String) throws {
    guard let context = CGContext(data: nil, width: size, height: size,
                                  bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        throw NSError(domain: "MakeIcon", code: 1)
    }
    context.setAllowsAntialiasing(true)
    context.setShouldAntialias(true)
    context.scaleBy(x: CGFloat(size) / 1024, y: CGFloat(size) / 1024)
    drawIcon(in: context)

    guard let image = context.makeImage(),
          let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
        throw NSError(domain: "MakeIcon", code: 2)
    }
    try png.write(to: iconset.appendingPathComponent(name))
}

for size in [16, 32, 128, 256, 512] {
    try writeIcon(size: size, name: "icon_\(size)x\(size).png")
    try writeIcon(size: size * 2, name: "icon_\(size)x\(size)@2x.png")
}
