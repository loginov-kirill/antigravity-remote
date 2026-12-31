/// The name people read. Everything this app shows takes it from here.
///
/// The bundle file, the executable, the bundle identifier and the module keep the name Pod: the
/// installed app, its permissions and its settings hang on them. `Info.template.plist` holds the
/// same word as a literal, and the unit tests fail when the two differ.
enum ProductName {
    static let display = "Showcaller"
}
