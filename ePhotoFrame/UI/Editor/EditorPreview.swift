import CoreImage
import SwiftUI

/// Only local files are read here. The send flow owns consent and enhancement.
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
        if !masterEnabled { return "要重修，請返回開啟 AI 修圖，再傳送並同意修圖。" }
        if !skippedReasons.isEmpty && !canRequestEdit {
            return "要重修，請返回選擇適用的修圖項目，再傳送並同意修圖。"
        }
        return "要按目前設定重修，請返回後重新傳送並同意修圖。"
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
        let processed = photo.processedFilename.flatMap {
            storage.thumbnail(for: $0, isProcessed: true, maxPixelSize: 2048)
        }
        var matches = false
        var canRequestEdit = masterEnabled && photo.options.hasAnyEnabled
        var identical = false
        var reasons: [EnhancementSkipReason] = []
        if !masterEnabled {
            reasons = [.masterDisabled]
        } else if !photo.options.hasAnyEnabled {
            reasons = [.allOptionsDisabled]
        }
        if processed != nil, let name = photo.processedFilename,
           let data = try? storage.loadOriginalData(filename: photo.originalFilename) {
            if reasons.isEmpty {
                let plan = await EnhancementPlanner().makePlan(
                    for: photo.options, masterEnabled: masterEnabled, imageData: data, filename: photo.originalFilename
                )
                reasons = plan.skippedReasons
                canRequestEdit = plan.shouldCallAPI
                if plan.shouldCallAPI && !Task.isCancelled {
                    let fingerprint = await EnhancementCoordinator.makeFingerprint(
                        originalData: data, effectiveOptions: plan.effectiveOptions
                    )
                    matches = photo.hasMatchingProcessedVersion(for: fingerprint)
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
            .task(id: photo) {
                image = nil
                failed = false
                let result = await Self.load(photo.originalFilename, from: library.storage)
                guard !Task.isCancelled else { return }
                image = result
                failed = result == nil
            }
    }

    nonisolated private static func load(_ name: String, from storage: any PhotoStoring) async -> CGImage? {
        storage.thumbnail(for: name, isProcessed: false, maxPixelSize: 320)
    }
}
