/// The names people read. Everything this app shows takes them from here.
///
/// The bundle file, the executable, the bundle identifier, the log prefix and the support folder keep
/// the name AntigravityHUD: permissions, saved settings and the launchd job hang on them. `Info.plist`
/// repeats the words as literals, and `ProductNameTests` fails when they differ.
enum ProductName {
    /// The product, and the cockpit app and web page.
    static let display = "Agentwhistle"
    /// This app. It needs its own name wherever macOS lists it next to the cockpit app.
    static let notchApp = "\(display) Notch"
}
