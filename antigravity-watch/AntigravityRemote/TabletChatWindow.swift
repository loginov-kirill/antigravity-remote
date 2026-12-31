import SwiftUI
import UIKit

/// One chat in a window of its own, so two chats can stay next to each other on iPad.
struct TabletChatWindow: View {
    static let sceneId = "chat"

    let chatId: String
    @ObservedObject private var client = iOSBridgeClient.shared
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        GeometryReader { geo in
            NavigationStack {
                iOSChatDetailView(chat: client.chat(byId: chatId) ?? client.fallbackChatStub(for: chatId))
                    .id(chatId)
                    .toolbar {
                        // iPadOS can start the app in this window alone, and then this is the only
                        // way to the list.
                        ToolbarItem(placement: .topBarLeading) {
                            Button { MainWindow.show(openWindow) } label: {
                                Image(systemName: "list.bullet")
                                    .font(.system(size: 15))
                            }
                            .accessibilityLabel("All chats")
                        }
                    }
            }
            .environment(\.tabletWindowWidth, geo.size.width)
        }
        .background(AGYTheme.bg.ignoresSafeArea())
        .background(SideWindowMarker(kind: Self.sceneId))
        .focusedSceneValue(\.isChatWindow, true)
        .modifier(MainWindowLinks(ownChatId: chatId))
    }
}

/// A tapped notification or link belongs to the main window, which may not be on screen.
struct MainWindowLinks: ViewModifier {
    var ownChatId: String?
    @ObservedObject private var client = iOSBridgeClient.shared
    @Environment(\.openWindow) private var openWindow

    init(ownChatId: String? = nil) { self.ownChatId = ownChatId }

    func body(content: Content) -> some View {
        content.onChange(of: client.deepLinkNavigationRevision) { _, _ in
            guard let target = client.pendingDeepLinkChatId, !target.isEmpty, target != ownChatId,
                  !MainWindow.isOnScreen else { return }
            MainWindow.show(openWindow)
        }
    }
}

@MainActor
enum MainWindow {
    static let sceneId = "main"
    /// The stored name is older than the floating panel.
    fileprivate static let sideWindowKey = "isChatWindow"

    /// The main window, also when it is in the background or was closed by the system.
    private static var session: UISceneSession? {
        UIApplication.shared.openSessions.first(where: isMain)
    }

    static func show(_ openWindow: OpenWindowAction) {
        if let session {
            UIApplication.shared.activateSceneSession(for: UISceneSessionActivationRequest(session: session))
        } else {
            openWindow(id: sceneId)
        }
    }

    fileprivate static var isOnScreen: Bool {
        UIApplication.shared.connectedScenes.contains {
            isMain($0.session) && $0.activationState != .background && $0.activationState != .unattached
        }
    }

    private static func isMain(_ session: UISceneSession) -> Bool {
        session.role == .windowApplication && session.userInfo?[sideWindowKey] == nil
    }
}

/// Marks the session of a window that is not the main one. The system keeps the mark between launches.
struct SideWindowMarker: UIViewRepresentable {
    let kind: String

    private static let kindKey = "sideWindowKind"

    static func kind(of session: UISceneSession) -> String? { session.userInfo?[kindKey] as? String }

    func makeUIView(context: Context) -> MarkerView {
        let view = MarkerView()
        view.marks = [MainWindow.sideWindowKey: true, Self.kindKey: kind]
        return view
    }

    func updateUIView(_ uiView: MarkerView, context: Context) {}

    final class MarkerView: UIView {
        fileprivate var marks: [String: Any] = [:]

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let session = window?.windowScene?.session else { return }
            session.userInfo = (session.userInfo ?? [:]).merging(marks) { $1 }
        }
    }
}
