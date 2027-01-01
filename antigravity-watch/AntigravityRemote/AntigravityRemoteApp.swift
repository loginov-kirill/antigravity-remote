import SwiftUI
import UIKit
import UserNotifications
import AppIntents

final class AntigravityRemoteSceneDelegate: NSObject, UIWindowSceneDelegate {
    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        iOSBridgeClient.shared.installNotificationCenterDelegate()
        if let response = connectionOptions.notificationResponse {
            iOSBridgeClient.shared.handleIncomingNotificationResponse(response)
        }
        for urlContext in connectionOptions.urlContexts {
            _ = iOSBridgeClient.shared.handlePairingURL(urlContext.url)
        }
    }

    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        for urlContext in URLContexts {
            _ = iOSBridgeClient.shared.handlePairingURL(urlContext.url)
        }
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        iOSBridgeClient.shared.notifySceneDidBecomeActive()
    }
}

final class AntigravityRemoteAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        willFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        iOSBridgeClient.shared.installNotificationCenterDelegate()
        return true
    }

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        iOSBridgeClient.shared.installNotificationCenterDelegate()
        if let url = launchOptions?[.url] as? URL {
            _ = iOSBridgeClient.shared.handlePairingURL(url)
        }
        return true
    }

    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        iOSBridgeClient.shared.installNotificationCenterDelegate()
        let config = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        config.delegateClass = AntigravityRemoteSceneDelegate.self
        return config
    }

    func application(
        _ app: UIApplication,
        open url: URL,
        options: [UIApplication.OpenURLOptionsKey: Any] = [:]
    ) -> Bool {
        iOSBridgeClient.shared.handlePairingURL(url)
    }
}

@main
struct AntigravityRemoteApp: App {
    @UIApplicationDelegateAdaptor(AntigravityRemoteAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @State private var didConsumeInitialLaunchDeepLink = false

    init() {
        // Crash visibility: arm the uncaught exception and fatal signal handlers before anything
        // else runs, and pick up whatever the previous run left in the shared breadcrumb file.
        SharedCrashBreadcrumbRecorder.install()
        iOSBridgeClient.shared.installNotificationCenterDelegate()
        iOSBridgeClient.shared.registerBackgroundTasks()
        TabletKeyboard.startWatchingForKeyboard()
        if #available(iOS 17.0, *) {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.4) {
                AntigravityShortcutsProvider.updateAppShortcutParameters()
            }
        }
    }

    var body: some Scene {
        WindowGroup(id: MainWindow.sceneId) {
            RootContainerView()
                .preferredColorScheme(.dark)
                .onAppear {
                    iOSBridgeClient.shared.handleBecomeActive()
                    SharedCrashBreadcrumbRecorder.setAppState(foreground: true)
                    reportCrashBreadcrumbIfNeeded()
                    if !didConsumeInitialLaunchDeepLink {
                        didConsumeInitialLaunchDeepLink = true
                        if iOSBridgeClient.shared.pendingDeepLinkChatId == nil,
                           let rawLink = UserDefaults.standard.string(forKey: "initialDeepLink"),
                           !rawLink.isEmpty,
                           let url = URL(string: rawLink) {
                            UserDefaults.standard.removeObject(forKey: "initialDeepLink")
                            _ = iOSBridgeClient.shared.handlePairingURL(url)
                        }
                    }
                }
                .onOpenURL { url in
                    _ = iOSBridgeClient.shared.handlePairingURL(url)
                }
                .onChange(of: scenePhase) { _, newPhase in
                    switch newPhase {
                    case .active:
                        iOSBridgeClient.shared.handleBecomeActive()
                        iOSBridgeClient.shared.notifySceneDidBecomeActive()
                        // Also without the link: iOS may refuse to open the app from the share sheet.
                        DoubleTapShot.presentSharedPicture()
                        SharedCrashBreadcrumbRecorder.setAppState(foreground: true)
                        reportCrashBreadcrumbIfNeeded()
                    case .background:
                        iOSBridgeClient.shared.handleEnterBackground()
                        SharedCrashBreadcrumbRecorder.setAppState(foreground: false)
                    case .inactive:
                        iOSBridgeClient.shared.flushPendingDiskWrites()
                    @unknown default:
                        break
                    }
                }
        }
        .commands {
            if TabletKeyboard.isTablet {
                TabletKeyboardCommands()
                TabletLayoutCommands()
            }
        }

        WindowGroup(id: TabletChatWindow.sceneId, for: String.self) { $chatId in
            if let chatId {
                TabletChatWindow(chatId: chatId)
                    .preferredColorScheme(.dark)
                    // iPadOS can bring back this window alone, without the main one.
                    .onAppear { iOSBridgeClient.shared.handleBecomeActive() }
                    .onChange(of: scenePhase) { _, newPhase in
                        switch newPhase {
                        case .active: iOSBridgeClient.shared.handleBecomeActive()
                        case .background: iOSBridgeClient.shared.handleEnterBackground()
                        default: break
                        }
                    }
            }
        }
        // Links belong to the main window, a chat window only ever shows its own chat.
        .handlesExternalEvents(matching: [])

        WindowGroup(id: QuickPanelWindow.sceneId) {
            QuickPanelWindow()
                .preferredColorScheme(.dark)
                .onAppear { iOSBridgeClient.shared.handleBecomeActive() }
                .onChange(of: scenePhase) { _, newPhase in
                    switch newPhase {
                    case .active: iOSBridgeClient.shared.handleBecomeActive()
                    case .background: iOSBridgeClient.shared.handleEnterBackground()
                    default: break
                    }
                }
        }
        .defaultSize(width: 400, height: 820)
        .handlesExternalEvents(matching: [])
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

private struct RootContainerView: View {
    @State private var isInstantNewChatPresented = iOSBridgeClient.shared.showInstantNewChat
    @State private var devPreviewSession: DevPreviewSession? = iOSBridgeClient.shared.activeDevPreviewSession
    @State private var devPreviewStatus: String? = iOSBridgeClient.shared.devPreviewStatus
    @State private var devPreviewError: String? = iOSBridgeClient.shared.devPreviewError
    /// First launch only. Once a Mac has ever been stored this starts false and stays false, so the
    /// paired path never pays for any of it.
    @State private var showsPairing = iOSBridgeClient.shared.isUnpaired

    var body: some View {
        Group {
            if showsPairing {
                iOSPairingView(onSkip: {
                    showsPairing = false
                })
            } else {
                pairedRootStack
            }
        }
        // A Mac that actually answers is the only signal worth leaving the pairing screen on. Stored
        // credentials alone are not: a wrong address would drop the user back onto a dead list.
        .onReceive(iOSBridgeClient.shared.$isConnected.removeDuplicates()) { connected in
            if connected && showsPairing {
                showsPairing = false
            }
        }
        .onReceive(iOSBridgeClient.shared.$isUnpairedPublished.removeDuplicates()) { unpaired in
            if unpaired && !showsPairing {
                showsPairing = true
            }
        }
    }

    private var pairedRootStack: some View {
        ZStack {
            iOSContentView()
                .allowsHitTesting(!isInstantNewChatPresented)

            if isInstantNewChatPresented {
                iOSNewChatSheet(
                    initialProjectId: iOSBridgeClient.shared.pendingNewChatProjectId,
                    initialPrompt: iOSBridgeClient.shared.pendingSharedPrompt ?? "",
                    isInstantLaunch: true,
                    onDismissOverride: {
                        iOSBridgeClient.shared.pendingSharedPrompt = nil
                        iOSBridgeClient.shared.pendingNewChatProjectId = "outside-of-project"
                        withAnimation(.easeOut(duration: 0.16)) {
                            iOSBridgeClient.shared.showInstantNewChat = false
                        }
                    }
                )
                .transition(.identity)
                .zIndex(100)
            }

            if let status = devPreviewStatus {
                VStack {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                            .tint(Color(red: 0.28, green: 0.68, blue: 1.0))
                        Text(status)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(Color(red: 0.122, green: 0.133, blue: 0.157))
                    .overlay(Capsule().stroke(Color(red: 0.28, green: 0.68, blue: 1.0).opacity(0.45), lineWidth: 1))
                    .clipShape(Capsule())
                    .shadow(color: .black.opacity(0.45), radius: 10, y: 4)
                    .padding(.top, 10)
                    Spacer()
                }
                .allowsHitTesting(false)
                .zIndex(200)
            } else if let err = devPreviewError {
                VStack {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                        Text(err)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(Color(red: 0.122, green: 0.133, blue: 0.157))
                    .overlay(Capsule().stroke(Color.orange.opacity(0.5), lineWidth: 1))
                    .clipShape(Capsule())
                    .shadow(color: .black.opacity(0.45), radius: 10, y: 4)
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    Spacer()
                }
                .allowsHitTesting(false)
                .zIndex(200)
            }
        }
        .fullScreenCover(
            item: Binding(
                get: { devPreviewSession },
                set: { newVal in
                    devPreviewSession = newVal
                    if newVal == nil {
                        iOSBridgeClient.shared.activeDevPreviewSession = nil
                        iOSBridgeClient.shared.activeDevPreviewURL = nil
                    }
                }
            )
        ) { session in
            LivePreviewBrowserSheet(session: session) {
                devPreviewSession = nil
                iOSBridgeClient.shared.activeDevPreviewSession = nil
                iOSBridgeClient.shared.activeDevPreviewURL = nil
            }
        }
        .onReceive(iOSBridgeClient.shared.$showInstantNewChat.removeDuplicates()) { show in
            if isInstantNewChatPresented != show {
                isInstantNewChatPresented = show
            }
        }
        .onReceive(iOSBridgeClient.shared.$activeDevPreviewSession.removeDuplicates()) { session in
            if devPreviewSession != session {
                devPreviewSession = session
            }
        }
        .onReceive(iOSBridgeClient.shared.$devPreviewStatus.removeDuplicates()) { status in
            if devPreviewStatus != status {
                devPreviewStatus = status
            }
        }
        .onReceive(iOSBridgeClient.shared.$devPreviewError.removeDuplicates()) { err in
            if devPreviewError != err {
                devPreviewError = err
            }
        }
    }
}
