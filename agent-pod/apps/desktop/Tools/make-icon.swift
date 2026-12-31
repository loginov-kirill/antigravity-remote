import AppKit

// Renders an SVG app icon at build time, so the drawing has one source and the Mac bundle needs no
// committed binary. The SVG is a 64 unit rounded plate, the same file the web app serves.
//
// Usage: make-icon <icon.svg> <output.iconset>
//          The Mac icon: the plate inset like Apple's template, with a soft shadow. The folder is
//          then turned into an .icns file by iconutil.
//        make-icon --flat <icon.svg> <pixels> <output.png>
//          Square corners and no transparency, for iPhone, Watch and the web app, which round it.
//        make-icon --rounded <icon.svg> <pixels> <output.png>
//          The plate with its own corners on a transparent ground, for web pages.

func fail(_ message: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data("make-icon: \(message)\n".utf8))
    exit(code)
}

func readSVG(_ path: String) -> String {
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { fail("cannot read \(path)") }
    return text
}

func image(_ svg: String) -> NSImage {
    guard let image = NSImage(data: Data(svg.utf8)), image.isValid else { fail("cannot draw the SVG") }
    return image
}

func render(pixels: Int, opaque: Bool = false, _ draw: (CGContext) -> Void) -> Data {
    let alpha: CGImageAlphaInfo = opaque ? .noneSkipLast : .premultipliedLast
    guard let context = CGContext(
        data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: alpha.rawValue
    ) else { fail("cannot create a \(pixels) pixel canvas") }
    context.interpolationQuality = .high
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    draw(context)
    NSGraphicsContext.current?.flushGraphics()
    guard let result = context.makeImage(),
          let png = NSBitmapImageRep(cgImage: result).representation(using: .png, properties: [:]) else { fail("cannot write a PNG") }
    return png
}

func macIcon(_ icon: NSImage, pixels: Int) -> Data {
    render(pixels: pixels) { context in
        // Laid out on a 1024 point canvas, like Apple's icon template.
        let scale = CGFloat(pixels) / 1024
        context.setShadow(
            offset: CGSize(width: 0, height: -12 * scale), blur: 28 * scale,
            color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.35)
        )
        // One layer, so the shadow falls from the plate and not from every shape on it.
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        icon.draw(in: NSRect(x: 100 * scale, y: 100 * scale, width: 824 * scale, height: 824 * scale))
        context.endTransparencyLayer()
    }
}

func write(_ data: Data, to path: String) {
    do { try data.write(to: URL(fileURLWithPath: path)) } catch { fail("cannot write \(path)") }
}

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.count == 4, ["--flat", "--rounded"].contains(arguments[0]), let pixels = Int(arguments[2]), pixels > 0 {
    let flat = arguments[0] == "--flat"
    var svg = readSVG(arguments[1])
    if flat {
        let square = svg.replacingOccurrences(of: "rx=\"14.4\"", with: "rx=\"0\"")
        guard square != svg else { fail("the plate has no rx=\"14.4\" to square off") }
        svg = square
    }
    let icon = image(svg)
    write(render(pixels: pixels, opaque: flat) { _ in
        icon.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
    }, to: arguments[3])
} else if arguments.count == 2 {
    let icon = image(readSVG(arguments[0]))
    let folder = URL(fileURLWithPath: arguments[1], isDirectory: true)
    try? FileManager.default.removeItem(at: folder)
    do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) } catch { fail("cannot create the output folder") }
    // The sizes iconutil expects: each point size at 1x and 2x.
    for points in [16, 32, 128, 256, 512] {
        for factor in [1, 2] {
            let name = factor == 1 ? "icon_\(points)x\(points).png" : "icon_\(points)x\(points)@2x.png"
            write(macIcon(icon, pixels: points * factor), to: folder.appendingPathComponent(name).path)
        }
    }
} else {
    fail("usage: make-icon <icon.svg> <output.iconset> | --flat|--rounded <icon.svg> <pixels> <output.png>", code: 2)
}
