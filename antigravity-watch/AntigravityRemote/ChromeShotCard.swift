import SwiftUI
import UIKit

/// The Chrome windows of the Mac, and the picture of the chosen one.
@MainActor
final class ChromeShotModel: ObservableObject {
    @Published private(set) var windows: [ChromeWindow] = []
    @Published private(set) var thumbnails: [Int: UIImage] = [:]
    @Published private(set) var selectedId: Int?

    /// Takes the front window. The others can be chosen after that.
    func capture(client: iOSBridgeClient) async -> Result<UIImage, ChromeShotProblem> {
        clear()
        switch await client.fetchChromeWindows() {
        case .failure(let problem):
            return .failure(problem)
        case .success(let found):
            windows = found
            thumbnails = found.reduce(into: [:]) { images, window in
                images[window.id] = Data(base64Encoded: window.thumbnail).flatMap(UIImage.init(data:))
            }
            return await load(found[0], client: client)
        }
    }

    func load(_ window: ChromeWindow, client: iOSBridgeClient) async -> Result<UIImage, ChromeShotProblem> {
        selectedId = window.id
        switch await client.fetchChromeImage(windowId: window.id) {
        case .failure(let problem):
            return .failure(problem)
        case .success(let data):
            guard let image = await ShotRenderer.load(data) else {
                return .failure(ChromeShotProblem(message: "Could not read the screenshot"))
            }
            return .success(image)
        }
    }

    func clear() {
        windows = []
        thumbnails = [:]
        selectedId = nil
    }
}

/// Thumbnails to switch to another Chrome window.
struct ChromeWindowStrip: View {
    @ObservedObject var model: ChromeShotModel
    let onSelect: (ChromeWindow) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 8) {
                ForEach(model.windows) { window in
                    Button {
                        onSelect(window)
                    } label: {
                        tile(window)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(window.isAgent ? "\(window.title), agent window" : window.title)
                    .accessibilityAddTraits(window.id == model.selectedId ? .isSelected : [])
                }
            }
        }
    }

    private func tile(_ window: ChromeWindow) -> some View {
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
                .frame(width: 92, height: 58)
                .background(AGYTheme.surface)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(isSelected ? AGYTheme.accent : AGYTheme.border, lineWidth: isSelected ? 2 : 1)
                )
            Text(window.isAgent ? "Agent: \(window.title)" : window.title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isSelected ? AGYTheme.textPrimary : AGYTheme.textSecondary)
                .lineLimit(1)
        }
        .frame(width: 92, alignment: .leading)
        .contentShape(Rectangle())
    }
}
