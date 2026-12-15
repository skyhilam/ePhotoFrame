import SwiftUI

/// Only local files are read here. The send flow owns consent and enhancement.
struct EditorPreview {
    let photo: Photo
    let original: CGImage?
    let processed: CGImage?
    let matchesSettings: Bool

    var display: CGImage? {
        matchesSettings ? processed : original
    }

    static func load(_ photo: Photo, masterEnabled: Bool, storage: any PhotoStoring) async -> EditorPreview {
        let original = storage.thumbnail(for: photo.originalFilename, isProcessed: false, maxPixelSize: 2048)
        let processed = photo.processedFilename.flatMap {
            storage.thumbnail(for: $0, isProcessed: true, maxPixelSize: 2048)
        }
        var matches = false
        // A previous edit remains available for comparison, but may no longer
        // represent this photo's effective options (including Vision skips).
        if processed != nil, masterEnabled, photo.options.hasAnyEnabled,
           let data = try? storage.loadOriginalData(filename: photo.originalFilename) {
            let plan = await EnhancementPlanner().makePlan(
                for: photo.options, masterEnabled: true, imageData: data, filename: photo.originalFilename
            )
            if plan.shouldCallAPI && !Task.isCancelled {
                let fingerprint = await EnhancementCoordinator.makeFingerprint(
                    originalData: data, effectiveOptions: plan.effectiveOptions
                )
                matches = photo.hasMatchingProcessedVersion(for: fingerprint)
            }
        }
        return EditorPreview(photo: photo, original: original, processed: processed, matchesSettings: matches)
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
            .task(id: photo.id) {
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
