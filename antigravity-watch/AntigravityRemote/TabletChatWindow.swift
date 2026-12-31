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
                            Button(action: showMainWindow) {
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
        .background(ChatWindowMarker())
        .focusedSceneValue(\.isChatWindow, true)
        // A tapped notification or link belongs to the main window, which may not be on screen.
        .onChange(of: client.deepLinkNavigationRevision) { _, _ in
            guard let target = client.pendingDeepLinkChatId, !target.isEmpty, target != chatId,
                  !MainWindow.isOnScreen else { return }
            showMainWindow()
        }
    }

    private func showMainWindow() {
        if let session = MainWindow.session {
            UIApplication.shared.activateSceneSession(for: UISceneSessionActivationRequest(session: session))
        } else {
            openWindow(id: MainWindow.sceneId)
        }
    }
}

@MainActor
enum MainWindow {
    static let sceneId = "main"
    fileprivate static let chatWindowKey = "isChatWindow"

    /// The main window, also when it is in the background or was closed by the system.
    fileprivate static var session: UISceneSession? {
        UIApplication.shared.openSessions.first(where: isMain)
    }

    fileprivate static var isOnScreen: Bool {
        UIApplication.shared.connectedScenes.contains {
            isMain($0.session) && $0.activationState != .background && $0.activationState != .unattached
        }
    }

    private static func isMain(_ session: UISceneSession) -> Bool {
        session.role == .windowApplication && session.userInfo?[chatWindowKey] == nil
    }
}

/// Marks the window's session as a chat window. The system keeps the mark between launches.
private struct ChatWindowMarker: UIViewRepresentable {
    func makeUIView(context: Context) -> MarkerView { MarkerView() }
    func updateUIView(_ uiView: MarkerView, context: Context) {}

    final class MarkerView: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let session = window?.windowScene?.session else { return }
            session.userInfo = (session.userInfo ?? [:]).merging([MainWindow.chatWindowKey: true]) { $1 }
        }
    }
}
