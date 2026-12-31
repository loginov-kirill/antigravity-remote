/// The names people read, for the iPhone app, the Watch app, the widgets and the share sheet.
///
/// Targets, bundle identifiers, the URL scheme and the app group keep their old names. Three places
/// cannot use these constants: every `Info.plist` repeats the word as a literal, App Intents text has
/// to be a literal too, so it says "the app" and leaves the name out, and so does the name and
/// description of a widget, where WidgetKit stops the whole extension on any `\(...)`.
/// `ProductNameTests` checks all three.
public enum ProductName {
    public static let display = "Agentwhistle"
    /// The app that runs in the notch of the Mac. This is the name the Mac shows for it.
    public static let notchApp = "\(display) Notch"
}
