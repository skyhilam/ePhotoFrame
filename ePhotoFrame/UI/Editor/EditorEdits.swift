import SwiftUI

/// LibraryStore records one snapshot per option. A scoped master switch
/// changes masterEnabled and pose, and must undo and redo as a single gesture.
@MainActor @Observable
final class EditorEdits {
    private var undoSizes: [Int] = []
    private var redoSizes: [Int] = []
    private var truncatedSteps = 0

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
        // an undo that would leave the settings only partly restored.
        var retained = undoSizes.reduce(0, +)
        let available = min(truncatedSteps + retained, LibraryStore.maxUndoHistory)
        while retained > LibraryStore.maxUndoHistory {
            retained -= undoSizes.removeFirst()
        }
        truncatedSteps = available - retained
    }

    func changePhotoPose(_ photo: Photo, intent: PoseIntent, in store: LibraryStore) {
        setPhoto(photo.id, enabled: true, intent: intent, in: store)
    }

    func changePhoto(_ photo: Photo, option: EnhancementOptionKind?, enabled: Bool, in store: LibraryStore) {
        guard option == nil || option == .pose else { return }
        setPhoto(photo.id, enabled: enabled, intent: nil, in: store)
    }

    private func setPhoto(_ id: UUID, enabled: Bool, intent: PoseIntent?, in store: LibraryStore) {
        guard let index = store.photos.firstIndex(where: { $0.id == id }) else { return }
        reconcile(store)
        var steps = 0
        let resume = enabled && !store.aiSettings.masterEnabled
        if resume {
            // Pause even customized photos before lifting the global pause. Changing
            // just the switch preserves each photo's own intent, including after relaunch.
            steps += setBatchEnabled(false, override: true, in: store)
        }

        let current = store.photos[index].options
        let selection = intent ?? current.poseIntent
        if current.pose != enabled || current.poseIntent != selection {
            store.setPoseIntent(photo: id, enabled: enabled, intent: selection)
            steps += 1
        }
        if resume {
            store.setMaster(true)
            steps += 1
        }
        record(steps)
    }

    func changeBatchPose(intent: PoseIntent, override: Bool, in store: LibraryStore) {
        func differs(_ options: EnhancementOptions) -> Bool {
            options.activePoseIntent != intent
        }
        guard differs(store.aiSettings.batchOptions) ||
            store.photos.contains(where: { (override || !$0.isCustomized) && differs($0.options) })
        else { return }
        reconcile(store)
        store.applyPoseIntentToAll(enabled: true, intent: intent, overrideCustomized: override)
        record()
    }

    func changeBatch(option: EnhancementOptionKind?, enabled: Bool, override: Bool, in store: LibraryStore) {
        guard option == nil || option == .pose else { return }
        reconcile(store)
        if option == nil && (!store.aiSettings.masterEnabled || (!enabled && !store.photos.contains(where: \.isCustomized))) {
            // Resuming a paused library must not enable legacy photos with pose off.
            guard store.aiSettings.masterEnabled != enabled else { return }
            store.setMaster(enabled)
            record()
        } else {
            record(setBatchEnabled(enabled, override: override, in: store))
        }
    }

    private func setBatchEnabled(_ enabled: Bool, override: Bool, in store: LibraryStore) -> Int {
        // Count real mutations even when Core's undo stack is already at capacity.
        guard store.aiSettings.batchOptions.pose != enabled ||
            store.photos.contains(where: { (override || !$0.isCustomized) && $0.options.pose != enabled })
        else { return 0 }
        store.applyToAll(.pose, value: enabled, overrideCustomized: override)
        return 1
    }
}
