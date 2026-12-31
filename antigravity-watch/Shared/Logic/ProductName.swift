/// The names people read, for the iPhone app, the Watch app, the widgets and the share sheet.
///
/// Targets, bundle identifiers, the URL scheme and the app group keep their old names. Two places
/// cannot use these constants: every `Info.plist` repeats the word as a literal, and App Intents
/// text has to be a literal too, so it says "the app" and leaves the name out. `ProductNameTests`
/// checks both.
public enum ProductName {
    public static let display = "Agentwhistle"
    /// The app that runs in the notch of the Mac. This is the name the Mac shows for it.
    public static let notchApp = "\(display) Notch"
}
