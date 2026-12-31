import Foundation

/// `Info.plist` cannot use `ProductName`, so it repeats the words.
enum ProductNameTests {
    static func run() {
        TestRunner.group("Product name")
        let path = URL(fileURLWithPath: Fixtures.directory).appendingPathComponent("../../Info.plist").standardizedFileURL
        let data = (try? Data(contentsOf: path)) ?? Data()
        let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] ?? [:]
        for key in ["CFBundleDisplayName", "CFBundleName"] {
            TestRunner.equal("\(key) in Info.plist", plist[key] as? String, ProductName.notchApp)
        }
        let reasons = plist.filter { $0.key.hasSuffix("UsageDescription") }
        TestRunner.check("Info.plist explains its permissions", !reasons.isEmpty)
        for (key, value) in reasons.sorted(by: { $0.key < $1.key }) {
            TestRunner.check("\(key) names the app", (value as? String)?.hasPrefix("\(ProductName.notchApp) ") == true)
        }
    }
}
