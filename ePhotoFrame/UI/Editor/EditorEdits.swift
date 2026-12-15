import SwiftUI

/// LibraryStore records one snapshot per option. A scoped master switch
/// changes up to three options but must undo and redo as a single gesture.
@MainActor @Observable
final class EditorEdits {
    private var undoSizes: [Int] = []
    private var redoSizes: [Int] = []
    private var truncatedSteps = 0
    private var previousOptions: [UUID: EnhancementOptions] = [:]
    private var previousBatch = EnhancementOptions.default

    func canUndo(_ store: LibraryStore) -> Bool {
        store.undoCount > truncatedSteps
    }

    func undo(_ store: LibraryStore) {
        reconcile(store)
        guard let size = undoSizes.popLast() else { return }
        for _ in 0..<size { store.undo() }
        redoSizes.append(size)
    }

    func redo(_ store: LibraryStore) {
        reconcile(store)
        guard let size = redoSizes.popLast() else { return }
        for _ in 0..<size { store.redo() }
        undoSizes.append(size)
    }

    // Imports, removals and incoming photos can also add Core snapshots.
    private func reconcile(_ store: LibraryStore) {
        if redoSizes.reduce(0, +) != store.redoCount {
            redoSizes = Array(repeating: 1, count: store.redoCount)
        }
        let missing = store.undoCount - truncatedSteps - undoSizes.reduce(0, +)
        if missing > 0 {
            undoSizes.append(contentsOf: repeatElement(1, count: missing))
        }
    }

    func record(_ steps: Int = 1) {
        guard steps > 0 else { return }
        undoSizes.append(steps)
        redoSizes.removeAll()
        // Core may evict part of a gesture at its history limit. Never offer
        // an undo that would leave the three switches only partly restored.
        var retained = undoSizes.reduce(0, +)
        let available = min(truncatedSteps + retained, LibraryStore.maxUndoHistory)
        while retained > LibraryStore.maxUndoHistory {
            retained -= undoSizes.removeFirst()
        }
        truncatedSteps = available - retained
    }

    func changePhoto(_ photo: Photo, option: EnhancementOptionKind?, enabled: Bool, in store: LibraryStore) {
        reconcile(store)
        if let option {
            store.setOption(photo: photo.id, option: option, value: enabled)
            record()
            return
        }

        var steps = 0
        if !enabled {
            previousOptions[photo.id] = photo.options
        }
        let restored = photo.options.hasAnyEnabled ? photo.options : previousOptions[photo.id] ?? .default
        // Enabling just one photo after a global pause must leave the rest off.
        if !store.aiSettings.masterEnabled {
            previousBatch = store.aiSettings.batchOptions
            steps += apply(.allOff, override: false, in: store)
            store.setMaster(true)
            steps += 1
        }
        let target = enabled ? restored : EnhancementOptions.allOff
        if let current = store.photos.first(where: { $0.id == photo.id }) {
            for kind in EnhancementOptionKind.allCases where current.options[kind] != target[kind] {
                store.setOption(photo: photo.id, option: kind, value: target[kind])
                steps += 1
            }
        }
        record(steps)
    }

    func changeBatch(option: EnhancementOptionKind?, enabled: Bool, override: Bool, in store: LibraryStore) {
        reconcile(store)
        if let option {
            store.applyToAll(option, value: enabled, overrideCustomized: override)
            record()
        } else if !store.aiSettings.masterEnabled || (!enabled && !store.photos.contains(where: \.isCustomized)) {
            // With no exceptions the Core master preserves the batch preferences on disk.
            store.setMaster(enabled)
            record()
        } else {
            if !enabled { previousBatch = store.aiSettings.batchOptions }
            record(apply(enabled ? previousBatch : .allOff, override: override, in: store))
        }
    }

    private func apply(_ target: EnhancementOptions, override: Bool, in store: LibraryStore) -> Int {
        var steps = 0
        for kind in EnhancementOptionKind.allCases {
            let value = target[kind]
            if store.aiSettings.batchOptions[kind] != value ||
                store.photos.contains(where: { (override || !$0.isCustomized) && $0.options[kind] != value }) {
                store.applyToAll(kind, value: value, overrideCustomized: override)
                steps += 1
            }
        }
        return steps
    }
}
