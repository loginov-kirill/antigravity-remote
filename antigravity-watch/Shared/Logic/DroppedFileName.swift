import Foundation

/// Names a file that was dragged into a chat from another app.
///
/// The source app may offer a name with an extension (Files), without one (Photos), or none at all
/// (an image dragged out of a web page), and the data may have been converted on the way in.
public enum DroppedFileName {
    /// - Parameters:
    ///   - suggested: the name the source app offers, if any.
    ///   - fileExtension: the extension that matches the data that will be uploaded.
    ///   - fallback: the base name to use when the source app offers nothing usable.
    public static func make(suggested: String?, fileExtension: String, fallback: String) -> String {
        let cleaned = (suggested ?? "")
            .components(separatedBy: CharacterSet(charactersIn: "/\\:").union(.controlCharacters))
            .joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let base = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: "._ ")).isEmpty ? fallback : cleaned

        let ext = fileExtension.trimmingCharacters(in: CharacterSet(charactersIn: ". ")).lowercased()
        guard !ext.isEmpty else { return base }

        let current = (base as NSString).pathExtension.lowercased()
        if current == ext || (isJPEG(current) && isJPEG(ext)) { return base }
        // Only a known picture extension is replaced: in "Report v1.2" the ".2" belongs to the name.
        if convertibleImageExtensions.contains(current) {
            return (base as NSString).deletingPathExtension + "." + ext
        }
        return base + "." + ext
    }

    private static let convertibleImageExtensions: Set<String> = [
        "heic", "heif", "png", "jpg", "jpeg", "gif", "webp", "tif", "tiff", "bmp", "avif", "dng"
    ]

    private static func isJPEG(_ ext: String) -> Bool { ext == "jpg" || ext == "jpeg" }
}
