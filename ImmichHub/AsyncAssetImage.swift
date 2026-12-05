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
        GeometryReader { geo in
            ZStack {
                if let img = image {
                    Image(uiImage: img)
                        .resizable()
                        .aspectRatio(contentMode: contentMode)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                        .transition(.opacity.animation(.easeOut(duration: 0.2)))
                } else if failed {
                    Color(white: 0.11)
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundColor(.red.opacity(0.75))
                        .font(.title3)
                } else {
                    Color(white: 0.08)
                    ProgressView()
                        .tint(.white.opacity(0.45))
                        .scaleEffect(0.85)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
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
