import Foundation

/// The places that show the product name but cannot use `ProductName`.
enum ProductNameTests {
    private static let root = URL(fileURLWithPath: Fixtures.directory).appendingPathComponent("../../../antigravity-watch").standardizedFileURL

    static func run() {
        plists()
        intents()
        widgets()
    }

    private static func plists() {
        TestRunner.group("Product name: Info.plist")
        for target in ["AntigravityRemote", "AntigravityShare", "AntigravityWatch", "AntigravityWatchWidgets", "AntigravityWidgets"] {
            let data = (try? Data(contentsOf: root.appendingPathComponent("\(target)/Info.plist"))) ?? Data()
            let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] ?? [:]
            TestRunner.equal("\(target) display name", plist["CFBundleDisplayName"] as? String, ProductName.display)
            for (key, value) in plist.sorted(by: { $0.key < $1.key }) where key.hasSuffix("UsageDescription") {
                TestRunner.check("\(target) \(key) names the app", (value as? String)?.hasPrefix("\(ProductName.display) ") == true)
            }
        }
    }

    /// App Store Connect refuses an app whose App Intents text says "iPhone" or "Mac" (error 90626).
    /// The text is read at build time, so it cannot use `ProductName` either, and leaves the name out.
    private static func intents() {
        TestRunner.group("Product name: App Intents")
        let metadata = [
            #"static var title: LocalizedStringResource = "([^"]*)""#,
            #"IntentDescription\("([^"]*)""#,
            #"requestValueDialog: IntentDialog\("([^"]*)""#,
            #"shortTitle: "([^"]*)""#
        ]
        var texts: [String] = []
        var phrases: [String] = []
        for file in swiftFiles() {
            let source = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            metadata.forEach { texts += captures($0, in: source) }
            for list in captures(#"phrases: \[([^\]]*)\]"#, in: source) { phrases += captures(#""([^"]*)""#, in: list) }
        }
        TestRunner.check("found the App Intents text", texts.count > 20 && phrases.count > 10, "\(texts.count) texts, \(phrases.count) phrases")
        let banned = ["iPhone", "Mac", ProductName.display]
        let offenders = (texts + phrases).filter { text in
            banned.contains { text.range(of: "\\b\($0)\\b", options: .regularExpression) != nil }
        }
        TestRunner.equal("no device name and no hardcoded product name", offenders, [])
        TestRunner.equal("every phrase names the app", phrases.filter { !$0.contains(#"\(.applicationName)"#) }, [])
    }

    /// WidgetKit crashes on a gallery text with an interpolated value, and then no widget of the app
    /// loads at all.
    private static func widgets() {
        TestRunner.group("Product name: widget gallery")
        var texts: [String] = []
        for file in swiftFiles() where file.path.contains("Widgets/") {
            let source = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            texts += captures(#"\.(?:configurationDisplayName|description)\((.*)\)"#, in: source)
        }
        TestRunner.check("found the gallery texts", texts.count >= 8, "\(texts.count) texts")
        TestRunner.equal("every text is a plain literal", texts.filter { !$0.hasPrefix("\"") || $0.contains("\\(") }, [])
    }

    private static func swiftFiles() -> [URL] {
        let all = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
        return all.filter { $0.pathExtension == "swift" && !$0.path.contains("/Tests/") && !$0.path.contains("/build/") }
    }

    private static func captures(_ pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range(at: 1), in: text).map { String(text[$0]) }
        }
    }
}
