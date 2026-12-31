import SwiftUI

/// Moves to the chat above or below the open one, in the order the list shows them.
///
/// Always equal to itself: the closure reads the live list when it runs, and a menu that saw a new
/// value on every status poll would be rebuilt all the time.
struct ChatStepAction: Equatable {
    let run: (Int) -> Void

    static func == (lhs: ChatStepAction, rhs: ChatStepAction) -> Bool { true }
}

/// Shows or hides the files of the open chat. Compared by what the menu says about it.
struct ChatFilesAction: Equatable {
    let isShown: Bool
    let toggle: () -> Void

    static func == (lhs: ChatFilesAction, rhs: ChatFilesAction) -> Bool { lhs.isShown == rhs.isShown }
}

private struct ChatFilesActionKey: FocusedValueKey { typealias Value = ChatFilesAction }
private struct ChatStepActionKey: FocusedValueKey { typealias Value = ChatStepAction }

extension FocusedValues {
    var chatStepAction: ChatStepAction? {
        get { self[ChatStepActionKey.self] }
        set { self[ChatStepActionKey.self] = newValue }
    }

    var chatFilesAction: ChatFilesAction? {
        get { self[ChatFilesActionKey.self] }
        set { self[ChatFilesActionKey.self] = newValue }
    }
}

/// Keyboard shortcuts for the iPad layout.
struct TabletLayoutCommands: Commands {
    @AppStorage("isTabletSidebarHiddenV1") private var isSidebarHidden = false
    @AppStorage(ChatTextScale.storageKey) private var textScale = 1.0
    @FocusedValue(\.chatStepAction) private var stepChat
    @FocusedValue(\.chatFilesAction) private var files

    var body: some Commands {
        CommandGroup(replacing: .sidebar) {
            Button(isSidebarHidden ? "Show Chat List" : "Hide Chat List") {
                withAnimation(tabletPaneAnimation) { isSidebarHidden.toggle() }
            }
            .keyboardShortcut("s", modifiers: [.command, .control])
            Button(files?.isShown == true ? "Hide Files and Changes" : "Show Files and Changes") { files?.toggle() }
                .keyboardShortcut("i", modifiers: [.command, .option])
                .disabled(files == nil)
            Divider()
            Button("Next Chat") { stepChat?.run(1) }
                .keyboardShortcut(.downArrow, modifiers: [.command, .option])
                .disabled(stepChat == nil)
            Button("Previous Chat") { stepChat?.run(-1) }
                .keyboardShortcut(.upArrow, modifiers: [.command, .option])
                .disabled(stepChat == nil)
            Divider()
            Button("Bigger Text") { changeText(by: ChatTextScale.step * 2) }
                .keyboardShortcut("+", modifiers: .command)
            Button("Smaller Text") { changeText(by: -ChatTextScale.step * 2) }
                .keyboardShortcut("-", modifiers: .command)
            Button("Normal Text Size") { textScale = 1 }
                .keyboardShortcut("0", modifiers: .command)
        }
    }

    private func changeText(by amount: CGFloat) {
        textScale = Double(ChatTextScale.clamp(CGFloat(textScale) + amount))
    }
}
