import SwiftUI

@main
struct AntigravityWatchApp: App {
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Crash visibility: arm the uncaught exception and fatal signal handlers before anything
        // else runs, and pick up whatever the previous run left in the shared breadcrumb file.
        SharedCrashBreadcrumbRecorder.install()
        _ = BridgeClient.shared
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .onAppear {
                    BridgeClient.shared.startPolling()
                    SharedCrashBreadcrumbRecorder.setAppState(foreground: true)
                    reportCrashBreadcrumbIfNeeded()
                }
                .onOpenURL { url in
                    BridgeClient.shared.handleWidgetURL(url)
                }
                .onChange(of: scenePhase) { _, newPhase in
                    switch newPhase {
                    case .active:
                        BridgeClient.shared.handleBecomeActive()
                        SharedCrashBreadcrumbRecorder.setAppState(foreground: true)
                        reportCrashBreadcrumbIfNeeded()
                    case .background:
                        BridgeClient.shared.handleEnterBackground()
                        SharedCrashBreadcrumbRecorder.setAppState(foreground: false)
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

    /// Hands the previous run's crash breadcrumb to the Mac bridge once and then deletes it.
    /// Safe to call again: it is a no-op as soon as the bridge has accepted the record.
    private func reportCrashBreadcrumbIfNeeded() {
        guard SharedCrashBreadcrumbRecorder.pending != nil else { return }
        Task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            await SharedBridgeAPI.reportPendingCrashBreadcrumb()
        }
    }
}
