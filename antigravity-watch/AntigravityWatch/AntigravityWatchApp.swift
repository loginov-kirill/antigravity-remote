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
                        BridgeClient.shared.startPolling()
                    case .background:
                        BridgeClient.shared.stopPolling()
                        BridgeClient.shared.scheduleNextBackgroundRefresh()
                    case .inactive:
                        BridgeClient.shared.stopPolling()
                    @unknown default:
                        break
                    }
                }
        }
        .backgroundTask(.appRefresh(BridgeClient.bgRefreshTaskId)) {
            await BridgeClient.shared.refreshStatus()
            await BridgeClient.shared.scheduleNextBackgroundRefresh()
        }
    }
}
