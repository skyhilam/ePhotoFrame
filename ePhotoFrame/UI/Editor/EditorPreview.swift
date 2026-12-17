import CoreImage
import SwiftUI

/// Local previews never open a session, read a key, run person detection, or contact a service.
struct EditorPreview {
    let photo: Photo
    let original: CGImage?
    let processed: CGImage?
    let masterEnabled: Bool
    let matchesSettings: Bool
    let identical: Bool
    let skippedReasons: [EnhancementSkipReason]
    let canRequestEdit: Bool

    static let unchanged = "AI 回圖與原相相同，沒有可見變化"
    var redo: String {
        if !canRequestEdit {
            return "請在「相片」為這張相片開啟「自然修姿」，再按「開始修姿」。"
        }
        return "要用目前設定重修，請在「相片」按「開始修姿」。"
    }
    var changeNotice: String? { identical ? Self.unchanged : nil }

    var result: PhotoResult {
        if processed != nil { return matchesSettings ? .reusedCached : .stale }
        if photo.processedFilename != nil { return .failed("無法讀取修圖") }
        return .usedOriginal(skippedReasons)
    }

    var display: CGImage? {
        matchesSettings ? processed : original
    }

    static func load(_ photo: Photo, masterEnabled: Bool, storage: any PhotoStoring) async -> EditorPreview {
        let original = storage.thumbnail(for: photo.originalFilename, isProcessed: false, maxPixelSize: 2048)
        let processed = photo.processedFilename.flatMap { name -> CGImage? in
            guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  storage.processedFileExists(filename: name) else { return nil }
            return storage.thumbnail(for: name, isProcessed: true, maxPixelSize: 2048)
        }
        var matches = false
        let canRequestEdit = masterEnabled && photo.options.hasAnyEnabled
        var identical = false
        var reasons: [EnhancementSkipReason] = []
        if !masterEnabled {
            reasons = [.masterDisabled]
        } else if !photo.options.hasAnyEnabled {
            reasons = [.allOptionsDisabled]
        }
        if processed != nil, let name = photo.processedFilename,
           let data = try? storage.loadOriginalData(filename: photo.originalFilename) {
            if !Task.isCancelled,
               let defaultName = photo.defaultProcessedFilename(masterEnabled: masterEnabled),
               defaultName == name {
                switch photo.processedOrigin {
                case .received:
                    matches = true
                case .protectedPose(let signature):
                    guard let intent = photo.options.activePoseIntent else { break }
                    let digest = EnhancementCoordinator.sha256Hex(for: data)
                    let current = signature == ProtectedPoseSignature.make(intent: intent)
                    if current {
                        let fingerprint = EnhancementCoordinator.makePoseFingerprint(originalDigest: digest, intent: intent)
                        matches = photo.hasMatchingProcessedVersion(for: fingerprint)
                    }
                    // Older protected edits used a style fingerprint. Transitional
                    // posture records can already carry the default intent signature.
                    // Never accept a style fingerprint for arrange or redesign.
                    if !matches, intent == .posture, !current || photo.options.activePoseStyles == [.posture] {
                        let legacy = EnhancementCoordinator.makeFingerprint(
                            originalDigest: digest, steps: photo.options.orderedSteps
                        )
                        matches = photo.hasMatchingProcessedVersion(for: legacy)
                    }
                case .legacyLocal, .none:
                    matches = false
                }
            }
            if !Task.isCancelled, let output = try? storage.loadProcessedData(filename: name) {
                identical = sameImage(data, output)
            }
        }
        return EditorPreview(photo: photo, original: original, processed: processed, masterEnabled: masterEnabled,
                             matchesSettings: matches, identical: identical, skippedReasons: reasons,
                             canRequestEdit: canRequestEdit)
    }

    // Use the same eligibility check as the canvas without decoding a large
    // preview, hashing the original image, or running Vision for every thumbnail.
    static func thumbnail(_ photo: Photo, showCurrentEdit: Bool, storage: any PhotoStoring) async -> CGImage? {
        if let name = photo.defaultProcessedFilename(masterEnabled: showCurrentEdit),
           !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           storage.processedFileExists(filename: name),
           let edit = storage.thumbnail(for: name, isProcessed: true, maxPixelSize: 320) {
            return edit
        }
        return storage.thumbnail(for: photo.originalFilename, isProcessed: false, maxPixelSize: 320)
    }

    // Compare oriented pixels at full resolution. Two identical thumbnails
    // alone cannot establish equality. Limit scratch buffers to one strip.
    static func sameImage(_ lhs: Data, _ rhs: Data) -> Bool {
        if lhs == rhs { return true }
        let options: [CIImageOption: Any] = [.applyOrientationProperty: true]
        guard let a = CIImage(data: lhs, options: options), let b = CIImage(data: rhs, options: options),
              a.extent.size == b.extent.size, !a.extent.isEmpty,
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return false }
        let context = CIContext(options: [.cacheIntermediates: false])
        let row = Int(a.extent.width) * 4
        let height = Int(a.extent.height)
        let rows = min(128, height)
        var first = Data(count: rows * row)
        var second = Data(count: rows * row)
        for y in stride(from: 0, to: height, by: rows) {
            if Task.isCancelled { return false }
            let count = min(rows, height - y)
            func render(_ image: CIImage, into buffer: inout Data) {
                let rect = CGRect(x: image.extent.minX, y: image.extent.minY + CGFloat(y),
                                  width: image.extent.width, height: CGFloat(count))
                buffer.withUnsafeMutableBytes { bytes in
                    context.render(image, toBitmap: bytes.baseAddress!, rowBytes: row,
                                   bounds: rect, format: .RGBA8, colorSpace: space)
                }
            }
            render(a, into: &first)
            render(b, into: &second)
            if first != second { return false }
        }
        return true
    }
}

extension PhotoResult {
    var symbol: String {
        switch self {
        case .enhanced: "checkmark.circle.fill"
        case .reusedCached: "clock.arrow.circlepath"
        case .stale: "clock.badge.exclamationmark"
        case .usedOriginal: "photo"
        case .failed: "exclamationmark.triangle.fill"
        }
    }

    var tint: Color {
        switch self {
        case .enhanced: Theme.Status.success
        case .reusedCached: Theme.Accent.gold
        case .stale: Theme.Status.warning
        case .usedOriginal: Theme.Text.primary
        case .failed: Theme.Status.danger
        }
    }
}

struct EditorThumbnail: View {
    @Environment(LibraryStore.self) private var library
    @State private var image: CGImage?
    @State private var failed = false
    let photo: Photo
    enum Source { case original, currentEdit, suspended }
    var source: Source = .original

    private struct Request: Equatable {
        let photo: Photo
        let source: Source
    }

    var body: some View {
        Rectangle()
            .fill(Theme.Surface.card)
            .overlay {
                if let image {
                    Image(decorative: image, scale: 1).resizable().scaledToFill()
                } else if failed {
                    Image(systemName: "exclamationmark.triangle")
                } else {
                    ProgressView()
                }
            }
            .clipped()
            .task(id: Request(photo: photo, source: source)) {
                guard source != .suspended else { return }
                image = nil
                failed = false
                let result = await EditorPreview.thumbnail(
                    photo, showCurrentEdit: source == .currentEdit, storage: library.storage
                )
                guard !Task.isCancelled else { return }
                image = result
                failed = result == nil
            }
    }
}
