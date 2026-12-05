import SwiftUI

struct AsyncAssetImage: View {
    let assetId: String
    let kind: String
    let contentMode: ContentMode
    var refreshToken: Int = 0

    @EnvironmentObject var settings: HubSettings
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let img = image {
                Image(uiImage: img)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
                    .transition(.opacity.animation(.easeOut(duration: 0.18)))
            } else if failed {
                ZStack {
                    Color(white: 0.12)
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundColor(.red.opacity(0.8))
                        .font(.title3)
                }
            } else {
                ZStack {
                    Color(white: 0.09)
                    ProgressView()
                        .tint(.white.opacity(0.5))
                }
            }
        }
        .task(id: "\(assetId)-\(kind)-\(refreshToken)-\(settings.normalizedBaseURL)") {
            await load()
        }
    }

    private func load() async {
        failed = false
        do {
            let loaded = try await HubAPI.shared.fetchImage(settings: settings, assetId: assetId, kind: kind)
            if !Task.isCancelled {
                await MainActor.run { self.image = loaded }
            }
        } catch {
            if !Task.isCancelled {
                await MainActor.run { self.failed = true }
            }
        }
    }
}
