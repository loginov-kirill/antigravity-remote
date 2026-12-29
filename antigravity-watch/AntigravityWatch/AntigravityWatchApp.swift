import SwiftUI

@main
struct AntigravityWatchApp: App {
    @Environment(\.scenePhase) private var scenePhase

    init() {
        _ = BridgeClient.shared
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .onAppear {
                    BridgeClient.shared.startPolling()
                }
                .onOpenURL { url in
                    BridgeClient.shared.handleWidgetURL(url)
                }
                .onChange(of: scenePhase) { _, newPhase in
                    switch newPhase {
                    case .active:
                        BridgeClient.shared.handleBecomeActive()
                    case .background:
                        BridgeClient.shared.handleEnterBackground()
                    case .inactive:
                        break
                    @unknown default:
                        break
                    }
                }
        }
        .backgroundTask(.appRefresh(BridgeClient.bgRefreshTaskId)) {
            await BridgeClient.shared.refreshStatus(lite: true)
            await BridgeClient.shared.scheduleNextBackgroundRefresh()
        }
    }
}
