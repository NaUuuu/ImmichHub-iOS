import SwiftUI

struct AsyncAssetImage: View {
    let assetId: String
    let kind: String
    let contentMode: ContentMode
    var refreshToken: Int = 0

    @EnvironmentObject var settings: HubSettings
    @State private var image: UIImage?
    @State private var failed = false
    @State private var corruptReason: String?
    @State private var retryNonce = 0
    @State private var loadedKey = ""

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if let img = image {
                    Image(uiImage: img)
                        .resizable()
                        .aspectRatio(contentMode: contentMode)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                        .transition(.opacity.animation(.easeOut(duration: 0.18)))
                } else if corruptReason != nil {
                    LinearGradient(
                        colors: [Color.orange.opacity(0.22), Color.red.opacity(0.24)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    VStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(Color(red: 1.0, green: 0.78, blue: 0.25))
                            .font(.system(size: 20, weight: .semibold))
                        Text("坏图")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(Color(red: 1.0, green: 0.85, blue: 0.45))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if failed {
                    Color(white: 0.11)
                    VStack(spacing: 4) {
                        Image(systemName: "arrow.clockwise")
                            .foregroundColor(.white.opacity(0.65))
                            .font(.system(size: 16, weight: .semibold))
                        Text("重试")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundColor(.white.opacity(0.5))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        Haptics.light()
                        retryNonce += 1
                    }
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
        .task(id: "\(assetId)-\(kind)-\(refreshToken)-\(retryNonce)-\(settings.activeRoute)-\(settings.normalizedBaseURL)") {
            await load()
        }
    }

    private func load() async {
        let curKey = "\(assetId)-\(kind)-\(refreshToken)"
        // If already loaded for this asset & token, keep it displayed without re-fetching on route updates!
        if image != nil && loadedKey == curKey {
            return
        }
        // Fast path: already in memory cache -> display synchronously with zero flash
        if let cached = HubAPI.shared.cachedImage(settings: settings, assetId: assetId, kind: kind) {
            await MainActor.run {
                self.failed = false
                self.image = cached
                self.loadedKey = curKey
            }
            return
        }

        await MainActor.run {
            self.failed = false
            self.corruptReason = nil
        }
        do {
            let loaded = try await HubAPI.shared.fetchImage(settings: settings, assetId: assetId, kind: kind, highPriority: false)
            if !Task.isCancelled {
                await MainActor.run {
                    self.image = loaded
                    self.loadedKey = curKey
                }
            }
        } catch {
            if Task.isCancelled { return }
            if case HubAPIError.corruptImage(let reason) = error {
                await MainActor.run {
                    self.corruptReason = reason
                    self.failed = false
                }
                return
            }
            // On LAN only: if thumb failed, try preview before giving up.
            // On WAN: never inflate grid traffic by falling back to full preview (server already downscales fallbacks).
            if kind == "thumb", !settings.isExternalDataSaver {
                do {
                    let fallback = try await HubAPI.shared.fetchImage(settings: settings, assetId: assetId, kind: "preview", highPriority: false)
                    if !Task.isCancelled {
                        await MainActor.run {
                            self.image = fallback
                            self.loadedKey = curKey
                        }
                    }
                    return
                } catch {
                    if case HubAPIError.corruptImage(let reason) = error {
                        await MainActor.run {
                            self.corruptReason = reason
                            self.failed = false
                        }
                        return
                    }
                }
            }
            if !Task.isCancelled {
                await MainActor.run { self.failed = true }
            }
        }
    }
}
