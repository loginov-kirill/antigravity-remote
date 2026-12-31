import SwiftUI
import UIKit

/// The Chrome screenshot that waits in the project panel until it gets a chat.
@MainActor
final class ChromeShotModel: ObservableObject {
    struct Shot {
        let window: ChromeWindow
        let attachment: PendingAttachment
        let preview: UIImage
    }

    @Published private(set) var windows: [ChromeWindow] = []
    @Published private(set) var thumbnails: [Int: UIImage] = [:]
    @Published private(set) var selectedId: Int?
    @Published private(set) var shot: Shot?
    @Published private(set) var problem: String?
    @Published private(set) var isLoading = false

    private var task: Task<Void, Never>?

    func capture(client: iOSBridgeClient) {
        clear()
        isLoading = true
        task = Task {
            let result = await client.fetchChromeWindows()
            guard !Task.isCancelled else { return }
            switch result {
            case .failure(let failure):
                fail(failure.message)
            case .success(let found):
                windows = found
                thumbnails = found.reduce(into: [:]) { images, window in
                    images[window.id] = Data(base64Encoded: window.thumbnail).flatMap(UIImage.init(data:))
                }
                await load(found[0], client: client)
            }
        }
    }

    func select(_ window: ChromeWindow, client: iOSBridgeClient) {
        guard window.id != selectedId || shot == nil else { return }
        task?.cancel()
        task = Task { await load(window, client: client) }
    }

    func clear() {
        task?.cancel()
        task = nil
        windows = []
        thumbnails = [:]
        selectedId = nil
        shot = nil
        problem = nil
        isLoading = false
    }

    private func load(_ window: ChromeWindow, client: iOSBridgeClient) async {
        selectedId = window.id
        shot = nil
        problem = nil
        isLoading = true
        let result = await client.fetchChromeImage(windowId: window.id)
        guard !Task.isCancelled else { return }
        switch result {
        case .failure(let failure):
            fail(failure.message)
        case .success(let data):
            let prepared = await prepareMediaAttachment(data: data, contentType: .jpeg, index: 0, suggestedName: "chrome_\(Int(Date().timeIntervalSince1970))")
            guard !Task.isCancelled else { return }
            guard let attachment = prepared.attachment, let preview = UIImage(data: attachment.data) else {
                fail(prepared.error ?? "Could not read the screenshot")
                return
            }
            shot = Shot(window: window, attachment: attachment, preview: preview)
            isLoading = false
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
    }

    private func fail(_ message: String) {
        problem = message
        isLoading = false
    }
}

/// Top of the project panel: a button before the screenshot, the picture and the window choice after.
struct ChromeShotCard: View {
    @ObservedObject var model: ChromeShotModel
    let client: iOSBridgeClient

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.windows.isEmpty {
                captureButton
            } else {
                picture
                if model.windows.count > 1 { windowStrip }
            }
            if let problem = model.problem {
                Text(problem)
                    .font(.system(size: 12))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }
        }
    }

    private var captureButton: some View {
        Button {
            model.capture(client: client)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "camera.viewfinder")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(AGYTheme.accent)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Screenshot Chrome")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(AGYTheme.textPrimary)
                    Text("From your Mac, then pick a chat")
                        .font(.system(size: 12))
                        .foregroundStyle(AGYTheme.textSecondary)
                }
                Spacer(minLength: 4)
                if model.isLoading { ProgressView().controlSize(.small) }
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            .background(AGYTheme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.isLoading)
    }

    private var picture: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(AGYTheme.surface)
            if let shot = model.shot {
                Image(uiImage: shot.preview)
                    .resizable()
                    .scaledToFit()
                    .accessibilityLabel("Screenshot of \(shot.window.title)")
            } else if model.isLoading {
                ProgressView()
            } else {
                Image(systemName: "photo")
                    .foregroundStyle(AGYTheme.textMuted)
            }
        }
        .frame(height: 200)
        .frame(maxWidth: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(alignment: .topTrailing) { discardButton }
    }

    private var discardButton: some View {
        Button {
            model.clear()
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(.black.opacity(0.6), in: Circle())
                .padding(8)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Discard screenshot")
    }

    private var windowStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 8) {
                ForEach(model.windows) { window in
                    Button {
                        model.select(window, client: client)
                    } label: {
                        windowTile(window)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(window.isAgent ? "\(window.title), agent window" : window.title)
                    .accessibilityAddTraits(window.id == model.selectedId ? .isSelected : [])
                }
            }
        }
    }

    private func windowTile(_ window: ChromeWindow) -> some View {
        let isSelected = window.id == model.selectedId
        return VStack(alignment: .leading, spacing: 4) {
            Color.clear
                .overlay(alignment: .top) {
                    if let image = model.thumbnails[window.id] {
                        Image(uiImage: image).resizable().scaledToFill()
                    } else {
                        Image(systemName: "macwindow")
                            .foregroundStyle(AGYTheme.textMuted)
                            .frame(maxHeight: .infinity)
                    }
                }
                .frame(width: 104, height: 66)
                .background(AGYTheme.surface)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(isSelected ? AGYTheme.accent : AGYTheme.border, lineWidth: isSelected ? 2 : 1)
                )
            Text(window.title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isSelected ? AGYTheme.textPrimary : AGYTheme.textSecondary)
                .lineLimit(1)
            if window.isAgent {
                Text("Agent")
                    .font(.system(size: 10))
                    .foregroundStyle(AGYTheme.textMuted)
            }
        }
        .frame(width: 104, alignment: .leading)
        .contentShape(Rectangle())
    }
}
