import GameController
import SwiftUI
import UIKit

/// An action a screen offers to the hardware keyboard.
///
/// The closure cannot be compared, so equality is the id plus the enabled flag. That keeps the menu
/// from being rebuilt on every poll of an open chat. Anything the closure captures by value has to
/// be part of the id.
struct KeyboardAction: Equatable {
    let id: String
    var isEnabled = true
    let run: () -> Void

    static func == (lhs: KeyboardAction, rhs: KeyboardAction) -> Bool {
        lhs.id == rhs.id && lhs.isEnabled == rhs.isEnabled
    }
}

private struct NewChatActionKey: FocusedValueKey { typealias Value = KeyboardAction }
private struct SearchActionKey: FocusedValueKey { typealias Value = KeyboardAction }
private struct ChatSendActionKey: FocusedValueKey { typealias Value = KeyboardAction }
private struct IsChatWindowKey: FocusedValueKey { typealias Value = Bool }

extension FocusedValues {
    var newChatAction: KeyboardAction? {
        get { self[NewChatActionKey.self] }
        set { self[NewChatActionKey.self] = newValue }
    }

    var searchAction: KeyboardAction? {
        get { self[SearchActionKey.self] }
        set { self[SearchActionKey.self] = newValue }
    }

    /// Send in the open chat.
    var chatSendAction: KeyboardAction? {
        get { self[ChatSendActionKey.self] }
        set { self[ChatSendActionKey.self] = newValue }
    }

    /// True in a window that holds a single chat and never shows the new chat screen.
    var isChatWindow: Bool? {
        get { self[IsChatWindowKey.self] }
        set { self[IsChatWindowKey.self] = newValue }
    }
}

/// Create in the new chat screen. It covers the open chat, so it wins over `chatSendAction`.
///
/// Not a focused value, because those do not reach the menu from inside a sheet.
@MainActor
final class NewChatSendAction: ObservableObject {
    static let shared = NewChatSendAction()
    @Published fileprivate(set) var action: KeyboardAction?
}

private struct NewChatSendActionPublisher: ViewModifier {
    let isEnabled: Bool
    let run: () -> Void
    /// One screen can close while the next one opens, so each clears only its own action.
    @State private var id = UUID().uuidString

    func body(content: Content) -> some View {
        content
            .onAppear { publish(isEnabled) }
            .onChange(of: isEnabled) { _, isEnabled in publish(isEnabled) }
            .onDisappear {
                if NewChatSendAction.shared.action?.id == id { NewChatSendAction.shared.action = nil }
            }
    }

    private func publish(_ isEnabled: Bool) {
        NewChatSendAction.shared.action = KeyboardAction(id: id, isEnabled: isEnabled, run: run)
    }
}

/// Shortcuts for a hardware keyboard, iPad only. As menu commands they show up both in the overlay
/// that appears while Command is held and in the iPadOS menu bar.
struct TabletKeyboardCommands: Commands {
    @FocusedValue(\.newChatAction) private var newChat
    @FocusedValue(\.searchAction) private var search
    @FocusedValue(\.chatSendAction) private var chatSend
    @ObservedObject private var newChatSend = NewChatSendAction.shared

    @FocusedValue(\.isChatWindow) private var isChatWindow

    /// The new chat screen may be open in the other window, a chat window sends its own message.
    private var send: KeyboardAction? {
        isChatWindow == true ? chatSend : (newChatSend.action ?? chatSend)
    }

    var body: some Commands {
        // Replaces the system "New Window", which owns Command-N by default.
        CommandGroup(replacing: .newItem) {
            Button("New Chat") { newChat?.run() }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(newChat?.isEnabled != true)
        }
        CommandMenu("Chat") {
            Button("Send Message") { send?.run() }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(send?.isEnabled != true)
            Button("Search Chats") { search?.run() }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(search?.isEnabled != true)
        }
    }
}

@MainActor
enum TabletKeyboard {
    static let isTablet = UIDevice.current.userInterfaceIdiom == .pad

    /// True while a physical keyboard is attached to an iPad.
    static var isHardwareKeyboardAttached: Bool {
        isTablet && GCKeyboard.coalesced != nil
    }

    /// How many sheets, pickers or alerts lie on top of the main screen. Menu commands reach the
    /// screens underneath, so each action checks that nothing covers it.
    static var modalDepth: Int {
        var depth = 0
        var top = keyWindow?.rootViewController?.presentedViewController
        while let current = top {
            if !current.isBeingDismissed { depth += 1 }
            top = current.presentedViewController
        }
        return depth
    }

    /// GameController starts looking for keyboards on the first read and answers nil until it is
    /// done, so the app asks once at launch.
    static func startWatchingForKeyboard() {
        guard isTablet else { return }
        _ = GCKeyboard.coalesced
    }

    private static var handledReturnAt: Date?

    static func noteReturn(isHandled: Bool) {
        handledReturnAt = isHandled ? Date() : nil
    }

    /// True when the submit being handled is the echo of a key press that has already done its work:
    /// a line break or Command-Return.
    static func consumeHandledReturn() -> Bool {
        defer { handledReturnAt = nil }
        guard let handledReturnAt else { return false }
        return Date().timeIntervalSince(handledReturnAt) < 1
    }

    /// Puts a line break at the cursor of the focused text field. It goes through the binding,
    /// because SwiftUI takes any "\n" that enters the text view itself for Return and submits.
    static func insertLineBreak(into text: Binding<String>) -> Bool {
        // With two windows open each one may have a focused field, so the text has to match as well.
        let focused = foregroundWindows.compactMap { $0.firstResponderDescendant as? UITextView }
        guard let textView = focused.first(where: { $0.text == text.wrappedValue }) else { return false }
        let selection = textView.selectedRange
        text.wrappedValue = (textView.text as NSString).replacingCharacters(in: selection, with: "\n")
        // SwiftUI moves the cursor to the end when it applies the new text.
        DispatchQueue.main.async {
            let cursor = selection.location + 1
            guard cursor <= (textView.text as NSString).length else { return }
            textView.selectedRange = NSRange(location: cursor, length: 0)
        }
        return true
    }

    /// The window that has the keyboard. Two windows side by side are both in the foreground, only
    /// the one in use has the active appearance.
    private static var keyWindow: UIWindow? {
        let windows = foregroundWindows
        return windows.first { $0.traitCollection.activeAppearance == .active } ?? windows.first
    }

    private static var foregroundWindows: [UIWindow] {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let active = scenes.filter { $0.activationState == .foregroundActive }
        return (active.isEmpty ? scenes : active).compactMap(\.keyWindow)
    }
}

private extension UIView {
    var firstResponderDescendant: UIView? {
        if isFirstResponder { return self }
        for subview in subviews {
            if let found = subview.firstResponderDescendant { return found }
        }
        return nil
    }
}

extension View {
    /// Offers Command-Return to a new chat screen while it is on screen.
    func newChatSendAction(isEnabled: Bool, run: @escaping () -> Void) -> some View {
        modifier(NewChatSendActionPublisher(isEnabled: isEnabled, run: run))
    }

    /// Shift-Return starts a new line, and so does plain Return where it does not send. Only a
    /// hardware keyboard reports key presses here, so the on-screen Return key is not affected.
    ///
    /// The text system delivers its own Return a moment after the key press, even when the press was
    /// handled, so the field's `onSubmit` has to skip it with `consumeHandledReturn()`.
    @ViewBuilder
    func hardwareReturnInsertsLineBreak(into text: Binding<String>, plainReturnSends: Bool) -> some View {
        if TabletKeyboard.isTablet {
            onKeyPress(keys: [.return], phases: .down) { press in
                let modifiers = press.modifiers.intersection([.shift, .command, .control, .option])
                let startsNewLine = modifiers == .shift || (modifiers.isEmpty && !plainReturnSends)
                TabletKeyboard.noteReturn(isHandled: startsNewLine || modifiers == .command)
                if startsNewLine, TabletKeyboard.insertLineBreak(into: text) { return .handled }
                return .ignored
            }
        } else {
            self
        }
    }
}
