import AppKit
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
        win.setContentSize(NSSize(width: 380, height: 540))
        win.center()
        win.level = .floating
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.window = win
    }
}

private struct QRPairingView: View {
    @ObservedObject var tunnel = RemoteTunnelManager.shared
    @State private var copiedFeedback: String?

    private var qrImage: NSImage? {
        let uri = tunnel.pairingURI
        guard !uri.isEmpty else { return nil }
        return Self.generateQRCode(from: uri, size: 220)
    }

    var body: some View {
        VStack(spacing: 16) {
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
                Text("Works over the internet (4G/5G/Wi-Fi) and locally")
                    .font(.caption)
                    .foregroundStyle(.secondary)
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

            // QR Code Card
            VStack(spacing: 10) {
                if tunnel.isTunnelEnabled && (!tunnel.state.isRunning || tunnel.isCheckingHealth) {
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
                }

                Text("Optional QR for new devices — paired iPhone auto-attaches automatically")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 8)
            }

            // Action Buttons
            HStack(spacing: 8) {
                Button {
                    let link = tunnel.webDashboardURL ?? tunnel.pairingURI
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(link, forType: .string)
                    showCopied("Link copied")
                } label: {
                    Label("Web Link", systemImage: "link")
                        .font(.caption.weight(.medium))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(tunnel.webDashboardURL == nil && tunnel.pairingURI.isEmpty)

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(tunnel.pairingURI, forType: .string)
                    showCopied("iPhone pairing code copied")
                } label: {
                    Label("iOS Code", systemImage: "iphone")
                        .font(.caption.weight(.medium))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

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

            if let msg = copiedFeedback {
                Text(msg)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.green)
                    .transition(.opacity)
            } else {
                let lan = WatchBridgeServer.localIPAddress() ?? "127.0.0.1"
                Text("LAN: \(lan):\(WatchBridgeServer.shared.port)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(18)
        .frame(width: 380)
        .preferredColorScheme(.dark)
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
        default:
            return tunnel.state.statusLabel
        }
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
