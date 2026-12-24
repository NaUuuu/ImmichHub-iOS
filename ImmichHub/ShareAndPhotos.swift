import SwiftUI
import UIKit
import Photos

struct SharePayload: Identifiable {
    let id = UUID()
    let fileURLs: [URL]

    var fileURL: URL { fileURLs.first! }

    init(fileURL: URL) {
        self.fileURLs = [fileURL]
    }

    init(fileURLs: [URL]) {
        self.fileURLs = fileURLs
    }
}

struct ActivityView: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

enum Haptics {
    static func light() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }
    static func medium() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }
    static func success() {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }
    static func warning() {
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
    }
}

enum OriginalFileHelper {
    static func writeTempFile(data: Data, suggestedName: String, mime: String) throws -> URL {
        let safeBase = (suggestedName as NSString).lastPathComponent
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
        var filename = safeBase.isEmpty ? "photo.jpg" : safeBase
        if (filename as NSString).pathExtension.isEmpty {
            let ext = mime.lowercased().contains("png") ? "png" : (mime.lowercased().contains("webp") ? "webp" : "jpg")
            filename += ".\(ext)"
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ImmichHubShare", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = dir.appendingPathComponent(filename)
        try? FileManager.default.removeItem(at: target)
        try data.write(to: target, options: .atomic)
        return target
    }

    static func saveToPhotos(data: Data, filename: String, mime: String = "image/jpeg") async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw NSError(domain: "ImmichHub", code: 1, userInfo: [NSLocalizedDescriptionKey: "未授予相册写入权限"])
        }
        let tempURL = try writeTempFile(data: data, suggestedName: filename, mime: mime)
        try await PHPhotoLibrary.shared().performChanges {
            let req = PHAssetCreationRequest.forAsset()
            req.addResource(with: .photo, fileURL: tempURL, options: nil)
        }
    }
}
