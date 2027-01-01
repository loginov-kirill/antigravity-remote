import ImageIO
import SwiftUI
import UIKit

// What the app and the share extension both draw with.

// MARK: - Antigravity Dark Theme Palette (matching native Antigravity mobile aesthetic)

enum AGYTheme {
    static let bg = Color(red: 0.055, green: 0.059, blue: 0.071)         // #0E0F12
    static let surface = Color(red: 0.094, green: 0.102, blue: 0.122)    // #181A1F
    static let surfaceElevated = Color(red: 0.122, green: 0.133, blue: 0.157) // #1F2228
    static let border = Color.white.opacity(0.08)
    static let divider = Color.white.opacity(0.06)
    static let textPrimary = Color(red: 0.90, green: 0.91, blue: 0.94)
    static let textSecondary = Color(red: 0.56, green: 0.58, blue: 0.63)
    static let textMuted = Color(red: 0.42, green: 0.44, blue: 0.49)
    static let accent = Color(red: 0.28, green: 0.68, blue: 1.0)
}

func makeDownsampledThumbnail(from data: Data, maxPixelSize: Int = 180) -> UIImage? {
    let options: [CFString: Any] = [
        kCGImageSourceShouldCache: false
    ]
    guard let src = CGImageSourceCreateWithData(data as CFData, options as CFDictionary) else {
        return nil
    }
    let thumbOptions: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCacheImmediately: true
    ]
    guard let cgImage = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOptions as CFDictionary) else {
        return nil
    }
    return UIImage(cgImage: cgImage)
}
