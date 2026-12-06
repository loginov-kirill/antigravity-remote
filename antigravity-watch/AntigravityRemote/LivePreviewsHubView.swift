import SwiftUI
import WebKit
import UIKit

// MARK: - Active Dev Preview Session

struct DevPreviewSession: Identifiable, Equatable {
    let id = UUID()
    let url: URL
    let port: Int
    let label: String
    let sourceChatId: String?
    let sourceProjectId: String?

    static func == (lhs: DevPreviewSession, rhs: DevPreviewSession) -> Bool {
        lhs.id == rhs.id && lhs.url == rhs.url && lhs.port == rhs.port
    }
}

// MARK: - Live Previews Hub Sheet (Detected Open Local Ports on Mac)

struct LivePreviewsHubSheet: View {
    @ObservedObject var client = iOSBridgeClient.shared
    @Environment(\.dismiss) private var dismiss

    var sourceChatId: String? = nil
    var sourceProjectId: String? = nil

    @State private var showSystemPorts = false
    @State private var customPortText = ""
    @State private var openingPort: Int? = nil
    @State private var copiedPort: Int? = nil
    @State private var errorBanner: String? = nil

    private let bg = Color(red: 0.055, green: 0.059, blue: 0.071)
    private let surface = Color(red: 0.094, green: 0.102, blue: 0.122)
    private let surfaceElevated = Color(red: 0.122, green: 0.133, blue: 0.157)
    private let border = Color.white.opacity(0.08)
    private let textPrimary = Color(red: 0.90, green: 0.91, blue: 0.94)
    private let textSecondary = Color(red: 0.56, green: 0.58, blue: 0.63)
    private let textMuted = Color(red: 0.42, green: 0.44, blue: 0.49)
    private let accent = Color(red: 0.28, green: 0.68, blue: 1.0)
    private let green = Color(red: 0.24, green: 0.84, blue: 0.54)

    var body: some View {
        NavigationStack {
            ZStack {
                bg.ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        // Header summary + System toggle
                        HStack(spacing: 10) {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(client.isConnected ? green : Color.red)
                                    .frame(width: 7, height: 7)
                                Text(client.isConnected ? client.hostName : "Offline")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(textPrimary)
                                Text("·")
                                    .foregroundStyle(textMuted)
                                Text("\(client.localPorts.count) port\(client.localPorts.count == 1 ? "" : "s")")
                                    .font(.caption)
                                    .foregroundStyle(textSecondary)
                            }

                            Spacer()

                            Toggle(isOn: $showSystemPorts) {
                                Text("System")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(textSecondary)
                            }
                            .toggleStyle(.switch)
                            .tint(accent)
                            .fixedSize()
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(surface)
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(border, lineWidth: 1))
                        .clipShape(RoundedRectangle(cornerRadius: 12))

                        if let err = errorBanner {
                            HStack(spacing: 8) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                Text(err)
                                    .font(.caption)
                                    .foregroundStyle(textPrimary)
                                Spacer()
                            }
                            .padding(11)
                            .background(Color.orange.opacity(0.14))
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.orange.opacity(0.4), lineWidth: 1))
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                        }

                        if client.isLoadingLocalPorts && client.localPorts.isEmpty {
                            HStack(spacing: 10) {
                                ProgressView().tint(accent)
                                Text("Scanning open ports on Mac...")
                                    .font(.subheadline)
                                    .foregroundStyle(textSecondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 32)
                        } else if client.localPorts.isEmpty {
                            VStack(spacing: 10) {
                                Image(systemName: "network.slash")
                                    .font(.system(size: 32))
                                    .foregroundStyle(textMuted)
                                Text("No Local Dev Servers Running")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(textPrimary)
                                Text("Start Vite, Next.js, Python, Node, or any localhost server on your Mac and pull to refresh.")
                                    .font(.caption)
                                    .foregroundStyle(textSecondary)
                                    .multilineTextAlignment(.center)
                                    .padding(.horizontal, 16)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 28)
                            .background(surface)
                            .overlay(RoundedRectangle(cornerRadius: 14).stroke(border, lineWidth: 1))
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                        } else {
                            VStack(spacing: 10) {
                                ForEach(client.localPorts) { item in
                                    portCard(item)
                                }
                            }
                        }

                        // Custom Port Manual Launcher
                        VStack(alignment: .leading, spacing: 8) {
                            Text("CUSTOM LOCALHOST PORT")
                                .font(.system(size: 10.5, weight: .bold))
                                .foregroundStyle(textMuted)
                                .tracking(0.6)

                            HStack(spacing: 8) {
                                HStack(spacing: 4) {
                                    Text("localhost:")
                                        .font(.system(size: 14, weight: .medium, design: .monospaced))
                                        .foregroundStyle(textSecondary)
                                    TextField("3000", text: $customPortText)
                                        .keyboardType(.numberPad)
                                        .font(.system(size: 14, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(textPrimary)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 10)
                                .background(surface)
                                .overlay(RoundedRectangle(cornerRadius: 11).stroke(border, lineWidth: 1))
                                .clipShape(RoundedRectangle(cornerRadius: 11))

                                Button {
                                    let trimmed = customPortText.trimmingCharacters(in: .whitespacesAndNewlines)
                                    guard let p = Int(trimmed), (1...65535).contains(p) else {
                                        errorBanner = "Enter a valid port number (1-65535)"
                                        return
                                    }
                                    customPortText = ""
                                    openPort(port: p, label: "localhost:\(p)")
                                } label: {
                                    if let opening = openingPort, opening == Int(customPortText) {
                                        ProgressView().controlSize(.small).tint(.black)
                                    } else {
                                        Text("Open")
                                            .font(.subheadline.weight(.bold))
                                    }
                                }
                                .foregroundStyle(.black)
                                .padding(.horizontal, 18)
                                .padding(.vertical, 11)
                                .background(accent)
                                .clipShape(RoundedRectangle(cornerRadius: 11))
                                .disabled(openingPort != nil)
                            }
                        }
                        .padding(.top, 4)
                    }
                    .padding(14)
                }
                .refreshable {
                    await client.fetchLocalPorts(includeSystem: showSystemPorts)
                }
            }
            .navigationTitle("Live Previews")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Close") { dismiss() }
                        .foregroundStyle(textSecondary)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await client.fetchLocalPorts(includeSystem: showSystemPorts) }
                    } label: {
                        if client.isLoadingLocalPorts {
                            ProgressView().controlSize(.small).tint(accent)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .foregroundStyle(accent)
                        }
                    }
                }
            }
            .onAppear {
                Task { await client.fetchLocalPorts(includeSystem: showSystemPorts) }
            }
            .onChange(of: showSystemPorts) { _, newVal in
                Task { await client.fetchLocalPorts(includeSystem: newVal) }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func portCard(_ item: LocalPortItem) -> some View {
        let isOpening = openingPort == item.port
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                Text(":\(item.port)")
                    .font(.system(size: 14, weight: .bold, design: .monospaced))
                    .foregroundStyle(item.hasActiveTunnel ? accent : green)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background((item.hasActiveTunnel ? accent : green).opacity(0.15))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke((item.hasActiveTunnel ? accent : green).opacity(0.35), lineWidth: 0.9)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 8))

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(item.displayName)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(textPrimary)
                            .lineLimit(1)

                        if item.hasActiveTunnel {
                            HStack(spacing: 3) {
                                Circle().fill(green).frame(width: 5, height: 5)
                                Text("HTTPS Live")
                                    .font(.system(size: 9.5, weight: .bold))
                                    .foregroundStyle(green)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(green.opacity(0.14))
                            .clipShape(Capsule())
                        }
                    }

                    HStack(spacing: 5) {
                        if let proj = item.projectName, !proj.isEmpty {
                            Image(systemName: "folder.fill")
                                .font(.system(size: 9.5))
                                .foregroundStyle(textMuted)
                            Text(proj)
                                .font(.system(size: 11.5))
                                .foregroundStyle(textSecondary)
                                .lineLimit(1)
                            Text("·")
                                .foregroundStyle(textMuted)
                        }
                        Text("\(item.bindAddress):\(item.port)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(textMuted)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)
            }

            HStack(spacing: 8) {
                Button {
                    let label = item.projectName.map { "\(item.displayName) · \($0)" } ?? item.displayName
                    openPort(port: item.port, label: label)
                } label: {
                    HStack(spacing: 6) {
                        if isOpening {
                            ProgressView()
                                .controlSize(.small)
                                .tint(.black)
                        } else {
                            Image(systemName: "play.fill")
                                .font(.system(size: 11, weight: .bold))
                        }
                        Text(isOpening ? "Opening Tunnel..." : "Open Preview")
                            .font(.system(size: 12.5, weight: .bold))
                    }
                    .foregroundStyle(.black)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8.5)
                    .background(accent)
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(openingPort != nil)

                if let tunnelURL = item.tunnelURL, !tunnelURL.isEmpty {
                    Button {
                        UIPasteboard.general.string = tunnelURL
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        copiedPort = item.port
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                            if copiedPort == item.port { copiedPort = nil }
                        }
                    } label: {
                        Image(systemName: copiedPort == item.port ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(copiedPort == item.port ? green : textPrimary)
                            .frame(width: 38, height: 34)
                            .background(surfaceElevated)
                            .overlay(RoundedRectangle(cornerRadius: 9).stroke(border, lineWidth: 1))
                            .clipShape(RoundedRectangle(cornerRadius: 9))
                    }
                    .buttonStyle(.plain)

                    Button {
                        Task {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            _ = await client.stopDevTunnel(port: item.port)
                            await client.fetchLocalPorts(includeSystem: showSystemPorts)
                        }
                    } label: {
                        Image(systemName: "stop.circle.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Color.red.opacity(0.85))
                            .frame(width: 38, height: 34)
                            .background(Color.red.opacity(0.14))
                            .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.red.opacity(0.35), lineWidth: 1))
                            .clipShape(RoundedRectangle(cornerRadius: 9))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(12)
        .background(surface)
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(item.hasActiveTunnel ? accent.opacity(0.35) : border, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func openPort(port: Int, label: String) {
        errorBanner = nil
        openingPort = port
        Task {
            let res = await client.openDevPreview(
                port: port,
                label: label,
                sourceChatId: sourceChatId,
                sourceProjectId: sourceProjectId
            )
            openingPort = nil
            if res.ok {
                dismiss()
            } else {
                errorBanner = res.error ?? "Failed to open localhost:\(port)"
            }
        }
    }
}

// MARK: - Interactive Live Preview Browser Sheet (with "Snap & Send to Agent")

@MainActor
private final class PreviewWebController: NSObject, ObservableObject, WKNavigationDelegate {
    let webView: WKWebView
    @Published var currentURL: URL
    @Published var pageTitle: String = ""
    @Published var isLoading: Bool = true
    @Published var canGoBack: Bool = false
    @Published var canGoForward: Bool = false
    @Published var estimatedProgress: Double = 0

    private var progressObs: NSKeyValueObservation?
    private var urlObs: NSKeyValueObservation?
    private var titleObs: NSKeyValueObservation?

    init(initialURL: URL) {
        self.currentURL = initialURL
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        self.webView = WKWebView(frame: .zero, configuration: config)
        super.init()

        webView.navigationDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.isOpaque = false
        webView.backgroundColor = UIColor(red: 0.055, green: 0.059, blue: 0.071, alpha: 1.0)
        webView.scrollView.backgroundColor = UIColor(red: 0.055, green: 0.059, blue: 0.071, alpha: 1.0)

        progressObs = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] wv, _ in
            Task { @MainActor [weak self] in
                self?.estimatedProgress = wv.estimatedProgress
            }
        }
        urlObs = webView.observe(\.url, options: [.new]) { [weak self] wv, _ in
            Task { @MainActor [weak self] in
                if let u = wv.url { self?.currentURL = u }
                self?.canGoBack = wv.canGoBack
                self?.canGoForward = wv.canGoForward
            }
        }
        titleObs = webView.observe(\.title, options: [.new]) { [weak self] wv, _ in
            Task { @MainActor [weak self] in
                self?.pageTitle = wv.title ?? ""
            }
        }

        webView.load(URLRequest(url: initialURL, cachePolicy: .reloadIgnoringLocalCacheData))
    }

    func reload() {
        webView.reload()
    }

    func goBack() {
        webView.goBack()
    }

    func goForward() {
        webView.goForward()
    }

    func captureSnapshot() async -> UIImage? {
        let cfg = WKSnapshotConfiguration()
        return await withCheckedContinuation { continuation in
            webView.takeSnapshot(with: cfg) { image, _ in
                continuation.resume(returning: image)
            }
        }
    }

    nonisolated func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        Task { @MainActor in
            self.isLoading = true
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in
            self.isLoading = false
            self.canGoBack = webView.canGoBack
            self.canGoForward = webView.canGoForward
            if let u = webView.url { self.currentURL = u }
            self.pageTitle = webView.title ?? ""
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in
            self.isLoading = false
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in
            self.isLoading = false
        }
    }
}

private struct PreviewWKWebViewContainer: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct LivePreviewBrowserSheet: View {
    let session: DevPreviewSession
    let onClose: () -> Void

    @ObservedObject var client = iOSBridgeClient.shared
    @StateObject private var controller: PreviewWebController

    @State private var capturedScreenshot: UIImage? = nil
    @State private var showSnapComposer = false
    @State private var isCapturing = false
    @State private var toastMessage: String? = nil

    private let bg = Color(red: 0.055, green: 0.059, blue: 0.071)
    private let surface = Color(red: 0.094, green: 0.102, blue: 0.122)
    private let surfaceElevated = Color(red: 0.132, green: 0.144, blue: 0.172)
    private let border = Color.white.opacity(0.09)
    private let accent = Color(red: 0.28, green: 0.68, blue: 1.0)
    private let green = Color(red: 0.24, green: 0.84, blue: 0.54)

    init(session: DevPreviewSession, onClose: @escaping () -> Void) {
        self.session = session
        self.onClose = onClose
        _controller = StateObject(wrappedValue: PreviewWebController(initialURL: session.url))
    }

    private var displayLocalPath: String {
        let path = controller.currentURL.path
        let query = controller.currentURL.query.map { "?\($0)" } ?? ""
        let suffix = (path.isEmpty || path == "/") && query.isEmpty ? "" : "\(path)\(query)"
        return "localhost:\(session.port)\(suffix)"
    }

    var body: some View {
        ZStack {
            bg.ignoresSafeArea()

            VStack(spacing: 0) {
                // Top Chrome Bar
                HStack(spacing: 8) {
                    Button {
                        onClose()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white.opacity(0.85))
                            .frame(width: 32, height: 32)
                            .background(surfaceElevated)
                            .clipShape(Circle())
                    }

                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 4) {
                            Image(systemName: "lock.fill")
                                .font(.system(size: 9))
                                .foregroundStyle(green)
                            Text(displayLocalPath)
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Text(controller.pageTitle.isEmpty ? session.label : controller.pageTitle)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.white.opacity(0.5))
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Button {
                        controller.reload()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.82))
                            .frame(width: 32, height: 32)
                            .background(surfaceElevated)
                            .clipShape(Circle())
                    }

                    Menu {
                        Button {
                            UIPasteboard.general.string = controller.currentURL.absoluteString
                            showToast("Copied HTTPS preview link")
                        } label: {
                            Label("Copy Public HTTPS Link", systemImage: "doc.on.doc")
                        }

                        Button {
                            UIApplication.shared.open(controller.currentURL)
                        } label: {
                            Label("Open in Safari", systemImage: "safari")
                        }

                        Divider()

                        Button(role: .destructive) {
                            Task {
                                _ = await client.stopDevTunnel(port: session.port)
                                onClose()
                            }
                        } label: {
                            Label("Stop Tunnel (:\(session.port))", systemImage: "stop.circle")
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white.opacity(0.82))
                            .frame(width: 32, height: 32)
                            .background(surfaceElevated)
                            .clipShape(Circle())
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(surface)

                if controller.isLoading && controller.estimatedProgress < 1.0 {
                    GeometryReader { geo in
                        Rectangle()
                            .fill(accent)
                            .frame(width: max(12, geo.size.width * CGFloat(controller.estimatedProgress)), height: 2)
                            .animation(.easeOut(duration: 0.15), value: controller.estimatedProgress)
                    }
                    .frame(height: 2)
                } else {
                    Rectangle().fill(border).frame(height: 1)
                }

                // Live Preview WebView
                PreviewWKWebViewContainer(webView: controller.webView)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                // Bottom Action Bar with Navigation + Prominent "Snap & Send to Agent"
                HStack(spacing: 10) {
                    Button {
                        controller.goBack()
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(controller.canGoBack ? .white : .white.opacity(0.28))
                            .frame(width: 36, height: 36)
                            .background(surfaceElevated)
                            .clipShape(Circle())
                    }
                    .disabled(!controller.canGoBack)

                    Button {
                        controller.goForward()
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(controller.canGoForward ? .white : .white.opacity(0.28))
                            .frame(width: 36, height: 36)
                            .background(surfaceElevated)
                            .clipShape(Circle())
                    }
                    .disabled(!controller.canGoForward)

                    Spacer()

                    Button {
                        captureAndOpenSnapComposer()
                    } label: {
                        HStack(spacing: 6) {
                            if isCapturing {
                                ProgressView().controlSize(.small).tint(.black)
                            } else {
                                Image(systemName: "camera.viewfinder")
                                    .font(.system(size: 13.5, weight: .bold))
                            }
                            Text("Snap & Send to Agent")
                                .font(.system(size: 13, weight: .bold))
                        }
                        .foregroundStyle(.black)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9.5)
                        .background(accent)
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(isCapturing)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(surface)
                .overlay(alignment: .top) {
                    Rectangle().fill(border).frame(height: 1)
                }
            }

            if let toast = toastMessage {
                VStack {
                    HStack(spacing: 7) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(green)
                        Text(toast)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(surfaceElevated)
                    .overlay(Capsule().stroke(green.opacity(0.45), lineWidth: 1))
                    .clipShape(Capsule())
                    .shadow(color: .black.opacity(0.45), radius: 8, y: 4)
                    .padding(.top, 56)
                    Spacer()
                }
                .transition(.opacity)
                .allowsHitTesting(false)
            }
        }
        .sheet(isPresented: $showSnapComposer) {
            if let img = capturedScreenshot {
                SnapSendToAgentSheet(
                    screenshot: img,
                    localPathLabel: displayLocalPath,
                    publicURLString: controller.currentURL.absoluteString,
                    preferredChatId: session.sourceChatId ?? client.currentlyViewedChatId,
                    preferredProjectId: session.sourceProjectId
                ) { sentLabel in
                    showToast("Sent screenshot to \(sentLabel)")
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func captureAndOpenSnapComposer() {
        isCapturing = true
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        Task {
            let shot = await controller.captureSnapshot()
            isCapturing = false
            if let shot {
                capturedScreenshot = shot
                showSnapComposer = true
            } else {
                showToast("Could not capture preview screenshot")
            }
        }
    }

    private func showToast(_ text: String) {
        withAnimation(.easeOut(duration: 0.16)) {
            toastMessage = text
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) {
            if toastMessage == text {
                withAnimation(.easeOut(duration: 0.2)) {
                    toastMessage = nil
                }
            }
        }
    }
}

// MARK: - Snap & Send Screenshot Composer Sheet

private struct SnapSendToAgentSheet: View {
    let screenshot: UIImage
    let localPathLabel: String
    let publicURLString: String
    let preferredChatId: String?
    let preferredProjectId: String?
    let onSent: (String) -> Void

    @ObservedObject var client = iOSBridgeClient.shared
    @Environment(\.dismiss) private var dismiss

    enum TargetMode: String, CaseIterable, Identifiable {
        case existingChat = "Existing Chat"
        case newChat = "New Chat"
        var id: String { rawValue }
    }

    @State private var targetMode: TargetMode = .existingChat
    @State private var selectedChatId: String = ""
    @State private var selectedProjectId: String = "outside-of-project"
    @State private var noteText: String = ""
    @State private var isSending = false
    @State private var errorText: String? = nil

    private let bg = Color(red: 0.055, green: 0.059, blue: 0.071)
    private let surface = Color(red: 0.094, green: 0.102, blue: 0.122)
    private let surfaceElevated = Color(red: 0.132, green: 0.144, blue: 0.172)
    private let border = Color.white.opacity(0.09)
    private let accent = Color(red: 0.28, green: 0.68, blue: 1.0)

    private let quickChips = [
        "Fix this mobile layout issue",
        "Check spacing & alignment here",
        "Polish this UI component",
        "Why is this rendering like this?"
    ]

    private var availableChats: [WatchChatItem] {
        var result: [WatchChatItem] = []
        var seen = Set<String>()
        for c in client.activeChats + client.recentChats {
            if seen.insert(c.id).inserted {
                result.append(c)
            }
        }
        return result
    }

    var body: some View {
        NavigationStack {
            ZStack {
                bg.ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        // Captured Preview Thumbnail + URL Context
                        HStack(alignment: .top, spacing: 12) {
                            Image(uiImage: screenshot)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                                .frame(width: 78, height: 112)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 10).stroke(border, lineWidth: 1))

                            VStack(alignment: .leading, spacing: 6) {
                                Label("Preview Snapshot", systemImage: "camera.viewfinder")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(accent)
                                Text(localPathLabel)
                                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.white)
                                    .lineLimit(2)
                                Text("Mobile viewport screenshot will be attached along with the current route.")
                                    .font(.caption2)
                                    .foregroundStyle(.white.opacity(0.55))
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(12)
                        .background(surface)
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(border, lineWidth: 1))
                        .clipShape(RoundedRectangle(cornerRadius: 12))

                        // Destination Mode
                        Picker("Destination", selection: $targetMode) {
                            ForEach(TargetMode.allCases) { mode in
                                Text(mode.rawValue).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)

                        if targetMode == .existingChat {
                            if availableChats.isEmpty {
                                Text("No active or recent chats found — switch to New Chat.")
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.5))
                            } else {
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 8) {
                                        ForEach(availableChats.prefix(10)) { chat in
                                            let isSelected = selectedChatId == chat.id
                                            Button {
                                                selectedChatId = chat.id
                                            } label: {
                                                VStack(alignment: .leading, spacing: 2) {
                                                    Text(chat.projectName)
                                                        .font(.system(size: 10, weight: .bold))
                                                        .foregroundStyle(isSelected ? .black.opacity(0.75) : accent)
                                                        .lineLimit(1)
                                                    Text(chat.title)
                                                        .font(.system(size: 12, weight: .semibold))
                                                        .foregroundStyle(isSelected ? .black : .white)
                                                        .lineLimit(1)
                                                }
                                                .frame(maxWidth: 180, alignment: .leading)
                                                .padding(.horizontal, 11)
                                                .padding(.vertical, 8)
                                                .background(isSelected ? accent : surface)
                                                .overlay(RoundedRectangle(cornerRadius: 10).stroke(isSelected ? accent : border, lineWidth: 1))
                                                .clipShape(RoundedRectangle(cornerRadius: 10))
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                }
                            }
                        } else {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 7) {
                                    projectChip(id: "outside-of-project", name: "Global", icon: "globe")
                                    ForEach(client.projects.filter { $0.name != "Global" }) { proj in
                                        let pid = proj.projectId.isEmpty ? proj.name : proj.projectId
                                        projectChip(id: pid, name: proj.name, icon: "folder.fill")
                                    }
                                }
                            }
                        }

                        // Caption input + quick chips
                        VStack(alignment: .leading, spacing: 8) {
                            Text("WHAT SHOULD THE AGENT FIX?")
                                .font(.system(size: 10.5, weight: .bold))
                                .foregroundStyle(.white.opacity(0.45))
                                .tracking(0.6)

                            TextField("Describe the bug or UI change...", text: $noteText, axis: .vertical)
                                .lineLimit(2...5)
                                .font(.subheadline)
                                .foregroundStyle(.white)
                                .padding(11)
                                .background(surface)
                                .overlay(RoundedRectangle(cornerRadius: 12).stroke(border, lineWidth: 1))
                                .clipShape(RoundedRectangle(cornerRadius: 12))

                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    ForEach(quickChips, id: \.self) { chip in
                                        Button {
                                            noteText = chip
                                        } label: {
                                            Text(chip)
                                                .font(.caption.weight(.medium))
                                                .foregroundStyle(.white.opacity(0.85))
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 6)
                                                .background(surfaceElevated)
                                                .overlay(Capsule().stroke(border, lineWidth: 0.8))
                                                .clipShape(Capsule())
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                        }

                        if let err = errorText {
                            Text(err)
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                    .padding(14)
                }
            }
            .navigationTitle("Snap & Send")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                        .foregroundStyle(.white.opacity(0.7))
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await sendScreenshot() }
                    } label: {
                        if isSending {
                            ProgressView().controlSize(.small).tint(accent)
                        } else {
                            Text("Send")
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(accent)
                        }
                    }
                    .disabled(isSending)
                }
            }
            .onAppear {
                if let pref = preferredChatId, availableChats.contains(where: { $0.id == pref }) {
                    selectedChatId = pref
                    targetMode = .existingChat
                } else if let first = availableChats.first {
                    selectedChatId = first.id
                    targetMode = .existingChat
                } else {
                    targetMode = .newChat
                }
                if let prefProj = preferredProjectId, !prefProj.isEmpty {
                    selectedProjectId = prefProj
                }
            }
        }
        .presentationDetents([.medium, .large])
        .preferredColorScheme(.dark)
    }

    private func projectChip(id: String, name: String, icon: String) -> some View {
        let isSelected = selectedProjectId == id
        return Button {
            selectedProjectId = id
        } label: {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                Text(name)
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(isSelected ? .black : .white.opacity(0.88))
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
            .background(isSelected ? accent : surface)
            .overlay(Capsule().stroke(isSelected ? accent : border, lineWidth: 1))
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func sendScreenshot() async {
        guard let jpegData = screenshot.jpegData(compressionQuality: 0.86), !jpegData.isEmpty else {
            errorText = "Failed to encode screenshot"
            return
        }

        isSending = true
        errorText = nil

        let trimmedNote = noteText.trimmingCharacters(in: .whitespacesAndNewlines)
        let caption: String
        if trimmedNote.isEmpty {
            caption = "Mobile preview screenshot from \(localPathLabel)"
        } else {
            caption = "\(trimmedNote)\n\n(Preview: \(localPathLabel))"
        }
        let filename = "preview_localhost_\(Int(Date().timeIntervalSince1970)).jpg"

        if targetMode == .existingChat,
           let chat = availableChats.first(where: { $0.id == selectedChatId }) {
            let res = await client.uploadFile(
                chatId: chat.id,
                projectId: chat.projectId,
                fileData: jpegData,
                filename: filename,
                caption: caption,
                autoSend: true
            )
            isSending = false
            if res.ok {
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                onSent(chat.title)
                dismiss()
            } else {
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                errorText = res.error ?? "Failed to upload screenshot"
            }
        } else {
            let targetProj = selectedProjectId.isEmpty ? "outside-of-project" : selectedProjectId
            let projName = client.projects.first(where: { $0.projectId == targetProj || $0.name == targetProj })?.name ?? "Global"
            let res = await client.uploadFileToNewChat(
                projectId: targetProj,
                fileData: jpegData,
                filename: filename,
                caption: caption,
                autoSend: true,
                resetNewChat: true
            )
            isSending = false
            if res.ok {
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                onSent(projName)
                dismiss()
            } else {
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                errorText = res.error ?? "Failed to create chat with screenshot"
            }
        }
    }
}
