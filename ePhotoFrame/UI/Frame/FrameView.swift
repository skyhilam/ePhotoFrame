import SwiftUI
import UIKit

/// Root owns the shared receiver and supplies its usual mode picker and menu.
/// FrameView(sync: sync, onEdit: { mode = .editor }) { header }
struct FrameView<Header: View>: View {
    let sync: SyncCoordinator
    let onEdit: () -> Void
    @ViewBuilder let header: () -> Header

    @Environment(SlideshowController.self) private var player
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControl
    @Environment(\.dynamicTypeSize) private var typeSize

    @State private var fullScreen = true
    @State private var room = false
    @State private var controlsVisible = true
    @State private var interaction = 0
    @State private var received = 0
    @State private var previousIdleSetting: Bool?

    private var library: LibraryStore { sync.libraryStore }
    private var photos: [Photo] { library.photos }
    private var current: Photo? {
        photos.indices.contains(player.currentIndex) ? photos[player.currentIndex] : nil
    }
    private var keepControls: Bool { voiceOver || switchControl }
    private var playing: Bool { scenePhase == .active && !player.isPaused && !photos.isEmpty }
    private var immersive: Bool { fullScreen && !photos.isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            if !immersive { header() }
            if photos.isEmpty {
                FrameEmptyView(sync: sync, onEdit: onEdit)
            } else {
                stage
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            if immersive { Color.black.ignoresSafeArea() } else { GalleryBackground() }
        }
        .statusBarHidden(immersive)
        .persistentSystemOverlays(immersive ? .hidden : .automatic)
        .overlay(alignment: .top) { receipt }
        .onAppear {
            updateCount(startingAt: library.selectedIndex)
            showControls()
        }
        .onChange(of: photos.count) { before, _ in
            updateCount()
            if before == 0 { showControls() }
        }
        .onChange(of: scenePhase) { _, _ in updateCount() }
        .onChange(of: playing, initial: true) { _, active in setKeepAwake(active) }
        .onDisappear {
            player.stop()
            setKeepAwake(false)
        }
        .onChange(of: sync.lastImportedPhotoCount) { before, after in
            received += max(0, after - before)
        }
        .task(id: received) {
            guard received > 0 else { return }
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            received = 0
        }
        .onChange(of: keepControls) { _, _ in showControls() }
        .task(id: interaction) {
            guard controlsVisible, !keepControls else { return }
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            controlsVisible = false
        }
    }

    private var stage: some View {
        FrameCanvas(
            photo: current, masterEnabled: library.aiSettings.masterEnabled,
            storage: library.storage, room: room, fullScreen: fullScreen
        )
        .contentShape(Rectangle())
        .onTapGesture {
            if controlsVisible && !keepControls { controlsVisible = false } else { showControls() }
        }
        .gesture(DragGesture(minimumDistance: 24).onEnded { gesture in
            let delta = gesture.translation
            guard abs(delta.width) > max(32, abs(delta.height)) else { return }
            step(forward: delta.width < 0)
        })
        .accessibilityElement(children: .combine)
        .accessibilityLabel("第 \(player.currentIndex + 1) 張相片，共 \(photos.count) 張")
        .accessibilityAdjustableAction { direction in step(forward: direction == .increment) }
        .overlay {
            GeometryReader { geometry in
                let layout = FrameRoomLayout(size: geometry.size)
                let onShelf = room && !fullScreen && layout.height >= 480
                    && layout.width >= 800 && typeSize <= .xLarge
                FrameControls(
                    index: player.currentIndex, count: photos.count, paused: player.isPaused,
                    fullScreen: fullScreen, room: room, perform: perform
                )
                .padding(.horizontal, Theme.Space.sm)
                .padding(.bottom, Theme.Space.gutter + (onShelf ? layout.bottom : 0))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            }
            .opacity(controlsVisible || keepControls ? 1 : 0)
            .allowsHitTesting(controlsVisible || keepControls)
            .accessibilityHidden(!controlsVisible && !keepControls)
            .animation(Theme.Motion.fade, value: controlsVisible)
        }
    }

    @ViewBuilder private var receipt: some View {
        if received > 0 {
            Label("已收到 \(received) 張", systemImage: "checkmark.circle.fill")
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Text.primary, Theme.Accent.gold)
                .padding(.horizontal, Theme.Space.gutter)
                .padding(.vertical, Theme.Space.md)
                .photoGlass()
                .padding(.top, Theme.Space.sm)
                .allowsHitTesting(false)
        }
    }

    private func updateCount(startingAt index: Int? = nil) {
        // Appending received photos preserves both the current slide and the next deadline.
        player.updatePhotoCount(photos.count)
        if let index, index != player.currentIndex { player.select(index: index) }
        if scenePhase != .active { player.stop() }
    }

    private func setKeepAwake(_ active: Bool) {
        if active {
            previousIdleSetting = UIApplication.shared.isIdleTimerDisabled
            UIApplication.shared.isIdleTimerDisabled = true
        } else if let previousIdleSetting {
            UIApplication.shared.isIdleTimerDisabled = previousIdleSetting
            self.previousIdleSetting = nil
        }
    }

    private func showControls() {
        controlsVisible = true
        interaction += 1
    }

    private func step(forward: Bool) {
        if forward { player.next() } else { player.previous() }
        if controlsVisible { showControls() }
    }

    private func perform(_ action: FrameControls.Action) {
        showControls()
        switch action {
        case .previous: player.previous()
        case .togglePlayback: player.togglePause()
        case .next: player.next()
        case .toggleFullScreen: fullScreen.toggle()
        case .toggleRoom:
            room.toggle()
            fullScreen = !room
        case .edit:
            // Do not rewrite the library manifest on each automatic advance.
            if let current { library.select(id: current.id) }
            onEdit()
        }
    }
}
