/// The name people read. Everything this app shows takes it from here.
///
/// The executable, the bundle identifier and the module keep the name Pod: permissions and saved
/// settings hang on them. `Info.template.plist` and the bundle name in the Makefile hold the same
/// word as a literal, and the unit tests fail when they differ.
enum ProductName {
    static let display = "Agentwhistle"
}
