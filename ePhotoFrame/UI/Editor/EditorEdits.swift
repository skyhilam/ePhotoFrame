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

    func changePhotoPose(_ photo: Photo, styles: Set<PoseStyle>, in store: LibraryStore) {
        guard let current = store.photos.first(where: { $0.id == photo.id }) else { return }
        reconcile(store)
        record(applyPose(styles, to: current, in: store))
    }

    func changeBatchPose(styles: Set<PoseStyle>, override: Bool, in store: LibraryStore) {
        reconcile(store)
        record(applyPose(styles, override: override, in: store))
    }

    func changePhoto(_ photo: Photo, option: EnhancementOptionKind?, enabled: Bool, in store: LibraryStore) {
        if option == .pose {
            changePhotoPose(photo, styles: enabled ? photo.options.rememberedPoseStyles : [], in: store)
            return
        }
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
        var restored = photo.options.hasAnyEnabled ? photo.options : previousOptions[photo.id] ?? .default
        // The library keeps the last combination even while paused, including across undo or relaunch.
        restored.poseStyles = photo.options.rememberedPoseStyles
        // Enabling just one photo after a global pause must leave the rest off.
        if !store.aiSettings.masterEnabled {
            previousBatch = store.aiSettings.batchOptions
            steps += apply(.allOff, override: false, in: store)
            store.setMaster(true)
            steps += 1
        }
        let target = enabled ? restored : EnhancementOptions.allOff
        if let current = store.photos.first(where: { $0.id == photo.id }) {
            for kind in [EnhancementOptionKind.quality, .expand] where current.options[kind] != target[kind] {
                store.setOption(photo: photo.id, option: kind, value: target[kind])
                steps += 1
            }
            steps += applyPose(target.activePoseStyles, to: current, in: store)
        }
        record(steps)
    }

    func changeBatch(option: EnhancementOptionKind?, enabled: Bool, override: Bool, in store: LibraryStore) {
        if option == .pose {
            let styles = store.aiSettings.batchOptions.rememberedPoseStyles
            changeBatchPose(styles: enabled ? styles : [], override: override, in: store)
            return
        }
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
            var restored = previousBatch
            restored.poseStyles = store.aiSettings.batchOptions.rememberedPoseStyles
            record(apply(enabled ? restored : .allOff, override: override, in: store))
        }
    }

    private func apply(_ target: EnhancementOptions, override: Bool, in store: LibraryStore) -> Int {
        var steps = 0
        for kind in [EnhancementOptionKind.quality, .expand] {
            let value = target[kind]
            if store.aiSettings.batchOptions[kind] != value ||
                store.photos.contains(where: { (override || !$0.isCustomized) && $0.options[kind] != value }) {
                store.applyToAll(kind, value: value, overrideCustomized: override)
                steps += 1
            }
        }
        return steps + applyPose(target.activePoseStyles, override: override, in: store)
    }

    private func applyPose(_ styles: Set<PoseStyle>, to photo: Photo, in store: LibraryStore) -> Int {
        let enabled = !styles.isEmpty
        guard photo.options.pose != enabled || photo.options.activePoseStyles != styles else { return 0 }
        store.setPose(photo: photo.id, enabled: enabled, styles: styles)
        return 1
    }

    private func applyPose(_ styles: Set<PoseStyle>, override: Bool, in store: LibraryStore) -> Int {
        let enabled = !styles.isEmpty
        func differs(_ options: EnhancementOptions) -> Bool {
            options.pose != enabled || options.activePoseStyles != styles
        }
        // No-op writes do not create snapshots. Counting them would split the previous gesture.
        guard differs(store.aiSettings.batchOptions) ||
            store.photos.contains(where: { (override || !$0.isCustomized) && differs($0.options) })
        else { return 0 }
        store.applyPoseToAll(enabled: enabled, styles: styles, overrideCustomized: override)
        return 1
    }
}

private extension EnhancementOptions {
    var rememberedPoseStyles: Set<PoseStyle> {
        poseStyles.isEmpty ? [.posture] : poseStyles
    }
}
