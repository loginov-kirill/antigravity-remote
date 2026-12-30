import AppKit
import Combine
import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

@MainActor
final class QRPairingWindowController {
    static let shared = QRPairingWindowController()

    private var window: NSWindow?

    private init() {}

    func show() {
        RemoteTunnelManager.shared.ensureHealthyTunnel(interactive: true)

        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let hosting = NSHostingController(rootView: QRPairingView())
        let win = NSWindow(contentViewController: hosting)
        win.title = "Connect iPhone / Internet"
        win.styleMask = [.titled, .closable, .fullSizeContentView]
        win.titlebarAppearsTransparent = true
        win.isReleasedWhenClosed = false
        win.backgroundColor = NSColor(red: 0.07, green: 0.08, blue: 0.10, alpha: 1.0)
        win.setContentSize(NSSize(width: 380, height: 640))
        win.center()
        win.level = .floating
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.window = win
    }
}

/// What the QR code encodes. The deep link needs the iOS app installed, the dashboard URL opens
/// in any mobile browser, so the two cannot share one code.
private enum QRPayloadMode: String, CaseIterable, Identifiable {
    case webDashboard
    case iosApp

    var id: String { rawValue }

    var label: String {
        switch self {
        case .webDashboard: return "Web dashboard"
        case .iosApp: return "iOS app"
        }
    }
}

private struct QRPairingView: View {
    @ObservedObject var tunnel = RemoteTunnelManager.shared
    @State private var copiedFeedback: String?
    /// `antigravity-remote://pair` only resolves on a phone that already has the iOS app, and
    /// there is no App Store build, so a camera scan on any other phone lands on "no app can open
    /// this address". A Mac the iOS app has already registered with is the one case where the
    /// deep link is the better opening bet.
    @State private var mode: QRPayloadMode = WatchBridgeServer.hasPairedIOSApp() ? .iosApp : .webDashboard
    /// The bridge publishes its listening state from its own queue and nothing observable, so the
    /// window polls it while it is open.
    @State private var bridgeRunning = WatchBridgeServer.shared.isRunning
    @State private var bridgePort = WatchBridgeServer.shared.port

    private var qrPayload: String? {
        switch mode {
        case .webDashboard:
            return tunnel.preferredDashboardURL
        case .iosApp:
            let uri = tunnel.pairingURI
            return uri.isEmpty ? nil : uri
        }
    }

    private var qrImage: NSImage? {
        guard let payload = qrPayload else { return nil }
        return Self.generateQRCode(from: payload, size: 220)
    }

    var body: some View {
        VStack(spacing: 14) {
            // Header
            VStack(spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: "qrcode.viewfinder")
                        .font(.title3)
                        .foregroundStyle(Color(red: 0.28, green: 0.68, blue: 1.0))
                    Text("Connect iPhone")
                        .font(.headline)
                        .foregroundStyle(.white)
                }
                Text("Open the dashboard in any phone browser, or pair the iOS app")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(.top, 8)

            // Internet Tunnel Toggle & Status
            VStack(spacing: 8) {
                HStack {
                    Toggle(isOn: $tunnel.isTunnelEnabled) {
                        HStack(spacing: 6) {
                            Image(systemName: "globe")
                                .foregroundStyle(tunnel.state.isRunning ? .green : .secondary)
                            Text("Internet Tunnel (HTTPS)")
                                .font(.subheadline.weight(.medium))
                        }
                    }
                    .toggleStyle(.switch)
                }

                HStack(spacing: 8) {
                    statusDot
                    Text(statusLine)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    if tunnel.isTunnelEnabled {
                        Button {
                            tunnel.restart()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.caption)
                        }
                        .buttonStyle(.borderless)
                        .help("Restart tunnel")
                    }
                }
            }
            .padding(12)
            .background(Color.white.opacity(0.05))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.white.opacity(0.08), lineWidth: 1)
            )

            // Local bridge: the thing the phone, the Watch and the widgets actually talk to
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(bridgeRunning ? Color.green : Color.red)
                        .frame(width: 8, height: 8)
                    Text(bridgeRunning ? "Local bridge is listening" : "Local bridge is not listening")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white)
                    Spacer()
                }

                if bridgeRunning {
                    Text("\(lanAddress):\(bridgePort)  Bonjour: \(WatchBridgeServer.bonjourServiceName)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                        .lineLimit(2)
                    if bridgePort != WatchBridgeServer.defaultPort {
                        Text("Port \(WatchBridgeServer.defaultPort) was busy, so the bridge took \(bridgePort).")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    if !tunnel.isTunnelEnabled {
                        Text("The internet tunnel is off, so the dashboard works on this Wi-Fi only.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text("No phone or Watch can reach this Mac right now. Quit whatever else holds port \(WatchBridgeServer.defaultPort) and restart the HUD.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(Color.white.opacity(0.05))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.white.opacity(0.08), lineWidth: 1)
            )

            Picker("", selection: $mode) {
                ForEach(QRPayloadMode.allCases) { payloadMode in
                    Text(payloadMode.label).tag(payloadMode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            // QR Code Card
            VStack(spacing: 10) {
                if !bridgeRunning {
                    qrPlaceholder("Nothing to scan until the bridge is listening.")
                } else if mode == .iosApp && tunnel.isTunnelEnabled && (!tunnel.state.isRunning || tunnel.isCheckingHealth) {
                    VStack(spacing: 12) {
                        ProgressView()
                            .controlSize(.regular)
                        Text(tunnel.isCheckingHealth ? "Checking tunnel..." : tunnel.state.statusLabel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(width: 220, height: 220)
                } else if let img = qrImage {
                    Image(nsImage: img)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 220, height: 220)
                        .padding(12)
                        .background(Color.white)
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                } else {
                    qrPlaceholder("No address to encode yet. Join a Wi-Fi network or turn on the internet tunnel.")
                }

                Text(qrCaption)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 8)

                Text("The link carries your access key, so treat it like a password.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 8)
            }

            // Action Buttons
            HStack(spacing: 8) {
                Button {
                    guard let payload = qrPayload else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(payload, forType: .string)
                    showCopied(mode == .webDashboard ? "Dashboard link copied" : "iPhone pairing code copied")
                } label: {
                    Label(
                        mode == .webDashboard ? "Copy Dashboard Link" : "Copy iOS Code",
                        systemImage: mode == .webDashboard ? "link" : "iphone"
                    )
                    .font(.caption.weight(.medium))
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(qrPayload == nil)

                Button {
                    tunnel.regenerateToken()
                    showCopied("Token rotated")
                } label: {
                    Label("New Key", systemImage: "key.fill")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .help("Reset access key (disconnects previously paired devices)")
            }

            Text(copiedFeedback ?? " ")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(copiedFeedback == nil ? Color.clear : Color.green)
        }
        .padding(18)
        .frame(width: 380)
        .preferredColorScheme(.dark)
        .onAppear { refreshBridgeState() }
        .onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { _ in
            refreshBridgeState()
        }
    }

    private var lanAddress: String {
        WatchBridgeServer.localIPAddress() ?? "127.0.0.1"
    }

    private var qrCaption: String {
        switch mode {
        case .webDashboard:
            if tunnel.state.isRunning {
                return "Scan with your phone camera to open the dashboard in your browser. Works on cellular too."
            }
            return "Scan with your phone camera to open the dashboard in your browser, on this Wi-Fi."
        case .iosApp:
            return "Scan from inside the AntigravityRemote app. A phone camera cannot open this link."
        }
    }

    @ViewBuilder
    private func qrPlaceholder(_ text: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "wifi.slash")
                .font(.title2)
                .foregroundStyle(.tertiary)
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 16)
        }
        .frame(width: 220, height: 220)
    }

    @ViewBuilder
    private var statusDot: some View {
        if tunnel.isCheckingHealth {
            Circle().fill(Color.orange).frame(width: 8, height: 8)
        } else {
            switch tunnel.state {
            case .running:
                Circle().fill(Color.green).frame(width: 8, height: 8)
            case .starting, .installing, .verifying:
                Circle().fill(Color.orange).frame(width: 8, height: 8)
            case .error:
                Circle().fill(Color.red).frame(width: 8, height: 8)
            case .stopped:
                Circle().fill(Color.gray).frame(width: 8, height: 8)
            }
        }
    }

    private var statusLine: String {
        if tunnel.isCheckingHealth {
            return "Checking tunnel..."
        }
        switch tunnel.state {
        case .running(let url):
            return url
        case .stopped:
            return "Off, Wi-Fi only"
        default:
            return tunnel.state.statusLabel
        }
    }

    private func refreshBridgeState() {
        bridgeRunning = WatchBridgeServer.shared.isRunning
        bridgePort = WatchBridgeServer.shared.port
    }

    private func showCopied(_ text: String) {
        copiedFeedback = text
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if copiedFeedback == text {
                copiedFeedback = nil
            }
        }
    }

    private static func generateQRCode(from string: String, size: CGFloat) -> NSImage? {
        let context = CIContext()
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"

        guard let outputImage = filter.outputImage else { return nil }
        let scaleX = size / outputImage.extent.width
        let scaleY = size / outputImage.extent.height
        let transformed = outputImage.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))

        guard let cgImage = context.createCGImage(transformed, from: transformed.extent) else {
            return nil
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: size, height: size))
    }
}
