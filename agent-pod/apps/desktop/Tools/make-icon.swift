import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Draws the app icon at build time, so no binary asset has to be committed:
// a rounded dark square with three coloured dots, the same mark as the web app icon.
//
// Usage: make-icon <output.iconset>
// The folder is then turned into an .icns file by iconutil.

func color(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
    CGColor(
        srgbRed: CGFloat((hex >> 16) & 0xff) / 255,
        green: CGFloat((hex >> 8) & 0xff) / 255,
        blue: CGFloat(hex & 0xff) / 255,
        alpha: alpha
    )
}

func renderIcon(pixels: Int) -> CGImage? {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    guard let context = CGContext(
        data: nil,
        width: pixels,
        height: pixels,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }

    // Everything below is laid out on a 1024 point canvas, like Apple's icon template.
    let scale = CGFloat(pixels) / 1024
    context.scaleBy(x: scale, y: scale)
    context.interpolationQuality = .high

    let plate = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = CGPath(roundedRect: plate, cornerWidth: 185, cornerHeight: 185, transform: nil)

    // Soft shadow under the plate.
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: color(0x000000, alpha: 0.35))
    context.addPath(shape)
    context.setFillColor(color(0x14161b))
    context.fillPath()
    context.restoreGState()

    // The plate: a slightly lighter top fading into the app background colour.
    context.saveGState()
    context.addPath(shape)
    context.clip()
    let gradient = CGGradient(
        colorsSpace: space,
        colors: [color(0x1c1f27), color(0x0d0e11)] as CFArray,
        locations: [0, 1]
    )!
    context.drawLinearGradient(
        gradient,
        start: CGPoint(x: plate.midX, y: plate.maxY),
        end: CGPoint(x: plate.midX, y: plate.minY),
        options: []
    )
    context.restoreGState()

    // A faint edge so the plate keeps its outline on dark backgrounds.
    context.addPath(CGPath(roundedRect: plate.insetBy(dx: 2, dy: 2), cornerWidth: 183, cornerHeight: 183, transform: nil))
    context.setStrokeColor(color(0xffffff, alpha: 0.07))
    context.setLineWidth(4)
    context.strokePath()

    // The dots use the proportions of the 64 unit web icon: two on top, one below.
    let unit = plate.width / 64
    let radius = 7.5 * unit
    let dots: [(UInt32, CGFloat, CGFloat)] = [
        (0x3b82f6, 21.5, 24),
        (0xf59e0b, 42.5, 24),
        (0x10b981, 32, 42.5),
    ]
    for (hex, x, y) in dots {
        let center = CGPoint(x: plate.minX + x * unit, y: plate.maxY - y * unit)
        context.setFillColor(color(hex))
        context.fillEllipse(in: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
    }
    return context.makeImage()
}

func writePNG(_ image: CGImage, to url: URL) -> Bool {
    guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        return false
    }
    CGImageDestinationAddImage(destination, image, nil)
    return CGImageDestinationFinalize(destination)
}

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write(Data("usage: make-icon <output.iconset>\n".utf8))
    exit(2)
}

let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try? FileManager.default.removeItem(at: folder)
do {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
} catch {
    FileHandle.standardError.write(Data("make-icon: cannot create the output folder\n".utf8))
    exit(1)
}

// The sizes iconutil expects: each point size at 1x and 2x.
for points in [16, 32, 128, 256, 512] {
    for factor in [1, 2] {
        let name = factor == 1 ? "icon_\(points)x\(points).png" : "icon_\(points)x\(points)@2x.png"
        guard let image = renderIcon(pixels: points * factor), writePNG(image, to: folder.appendingPathComponent(name)) else {
            FileHandle.standardError.write(Data("make-icon: could not draw \(name)\n".utf8))
            exit(1)
        }
    }
}
