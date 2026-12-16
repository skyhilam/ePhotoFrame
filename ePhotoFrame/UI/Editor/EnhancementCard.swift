import SwiftUI

/// Counts configured photos only. Image checks and cache hits belong to the
/// session so browsing and editing never start a preflight.
struct EditorEnhancementSelection {
    let scope: EnhanceSession.Scope?
    let title: String
    let disabledReason: String?

    @MainActor
    init(library: LibraryStore, allPhotos: Bool) {
        let enabled = library.aiSettings.masterEnabled
        if allPhotos {
            let count = enabled ? library.photos.count(where: { $0.options.hasAnyEnabled }) : 0
            scope = count > 0 ? .all : nil
            if count == 0 {
                title = "開始修圖"
            } else if count == library.photos.count {
                title = "開始修圖 · 全部 \(count) 張"
            } else {
                title = "開始修圖 · 其中 \(count) 張"
            }
        } else {
            title = "開始修圖 · 這張相片"
            if enabled, let photo = library.selectedPhoto, photo.options.hasAnyEnabled {
                scope = .single(photo.id)
            } else {
                scope = nil
            }
        }

        if !enabled {
            disabledReason = "AI 修圖已關閉。請先開啟上方的開關。"
        } else if scope == nil {
            disabledReason = allPhotos
                ? "全部相片都未選效果。請為至少一張相片選擇效果。"
                : "這張相片未選效果。請開啟 AI 修圖並選擇效果。"
        } else {
            disabledReason = nil
        }
    }
}

struct EnhancementCard: View {
    @Environment(LibraryStore.self) private var library
    @Environment(EditorEdits.self) private var edits
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var allPhotos = false
    @State private var pending: BatchChange?
    @State private var showingPoseStyles = false
    @State private var submittedStyles: Set<PoseStyle>?

    let photo: Photo
    let wide: Bool
    let enhance: (EnhanceSession.Scope) -> Void

    private enum BatchChange {
        case toggle(EnhancementOptionKind?, Bool)
        case pose(Set<PoseStyle>)
    }

    private var options: EnhancementOptions {
        allPhotos ? library.aiSettings.batchOptions : photo.options
    }

    private var enabled: Bool {
        library.aiSettings.masterEnabled && options.hasAnyEnabled
    }

    private func binding(_ option: EnhancementOptionKind? = nil) -> Binding<Bool> {
        Binding {
            option.map { options[$0] } ?? enabled
        } set: { value in
            if allPhotos {
                requestBatchChange(.toggle(option, value))
            } else {
                edits.changePhoto(photo, option: option, enabled: value, in: library)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            Toggle(isOn: binding()) {
                Label {
                    Text("AI 修圖").font(Theme.Typography.title)
                } icon: {
                    Image(systemName: "sparkles").foregroundStyle(Theme.Accent.gold)
                }
            }
            .toggleStyle(GallerySwitch())
            .accessibilityLabel("AI 修圖")
            .accessibilityHint(allPhotos ? "更改批量設定" : "只更改這張相片")

            GallerySegments {
                GallerySegment(title: "這張相片", selected: !allPhotos) { allPhotos = false }
                    .accessibilityHint("只調整這張相片的設定")
                GallerySegment(title: "全部 \(library.photos.count) 張", selected: allPhotos) { allPhotos = true }
                    .accessibilityHint("按每張相片的設定批量修圖")
            }

            if Self.leadsWithStart(wide: wide, typeSize: typeSize) {
                startButton
                effectControls(tiles: true)
            } else {
                effectControls(tiles: false)
                startButton
            }
        }
        .padding(.horizontal, wide ? 28 : Theme.Space.lg)
        .padding(.top, wide ? Theme.Space.lg : Theme.Space.sm)
        .padding(.bottom, Theme.Space.gutter)
        .galleryPanel()
        .sheet(isPresented: $showingPoseStyles, onDismiss: applySubmittedStyles) {
            PoseStyleSheet(
                scope: allPhotos ? "全部 \(library.photos.count) 張" : "這張相片",
                options: options
            ) { submittedStyles = $0 }
        }
        .alert(
            "另有 \(library.photos.filter(\.isCustomized).count) 張已個別設定，是否一併覆寫？",
            isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
            presenting: pending
        ) { change in
            Button("只改未設定") { apply(change, override: false) }
            Button("全部覆寫", role: .destructive) { apply(change, override: true) }
            Button("取消", role: .cancel) {}
        }
    }

    static func leadsWithStart(wide: Bool, typeSize: DynamicTypeSize) -> Bool {
        !wide && typeSize <= .large
    }

    @ViewBuilder
    private func effectControls(tiles: Bool) -> some View {
        Group {
            if !tiles {
                VStack(spacing: 0) {
                    ForEach(EnhancementOptionKind.allCases) { kind in
                        if kind != .quality { Divider() }
                        optionRow(kind)
                    }
                }
            } else {
                HStack(spacing: Theme.Space.sm) {
                    ForEach(EnhancementOptionKind.allCases) { kind in
                        optionTile(kind)
                    }
                }
                .padding(.top, Theme.Space.xs)
            }
        }
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.55)
        .saturation(enabled ? 1 : 0)

        poseOptions
            .disabled(!library.aiSettings.masterEnabled)

        if allPhotos && library.photos.contains(where: \.isCustomized) {
            Text(enabled
                ? "更改批量設定時可保留個別設定。修圖時會按每張相片的設定處理。"
                : "批量設定已關閉，個別設定會保留。")
                .font(Theme.Typography.detail)
                .foregroundStyle(Theme.Text.secondary)
        }
    }

    private var startButton: some View {
        let selection = EditorEnhancementSelection(library: library, allPhotos: allPhotos)
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.button)
        return VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Button {
                let current = EditorEnhancementSelection(library: library, allPhotos: allPhotos)
                if let scope = current.scope { enhance(scope) }
            } label: {
                Label(selection.title, systemImage: "wand.and.sparkles")
                    .font(Theme.Typography.action)
                    .multilineTextAlignment(.center)
                    .padding(.vertical, Theme.Space.md)
                    .frame(maxWidth: .infinity, minHeight: Theme.Space.tap)
                    .foregroundStyle(selection.scope == nil ? Theme.Text.secondary : Theme.Accent.gold)
                    .background(Theme.Surface.inset, in: shape)
                    .overlay {
                        shape.strokeBorder(selection.scope == nil ? Theme.Surface.border : Theme.Accent.gold)
                    }
                    .contentShape(shape)
            }
            .buttonStyle(.plain)
            .disabled(selection.scope == nil)
            .accessibilityLabel(selection.title)
            .accessibilityHint(selection.disabledReason ?? (allPhotos
                ? "只會修圖已選效果的相片，不會傳送"
                : "只會修圖這張相片，不會傳送"))
            if let reason = selection.disabledReason {
                Text(reason)
                    .font(Theme.Typography.detail)
                    .foregroundStyle(Theme.Text.secondary)
            }
        }
    }

    private var poseOptions: some View {
        let styles = options.poseStyles
        let names = PoseStyle.allCases.filter { styles.contains($0) }.map(\.title)
        let selection = names.count == PoseStyle.allCases.count ? "全部 \(names.count) 項" : names.joined(separator: "、")
        let active = enabled && !options.activePoseStyles.isEmpty
        let summary = active ? selection : (selection.isEmpty ? "已關閉" : "已關閉 · 保留\(selection)")
        let title = Text("修姿選項").font(Theme.Typography.label)
        let detail = Text(summary).font(Theme.Typography.detail).foregroundStyle(Theme.Text.secondary)
        return Button {
            showingPoseStyles = true
        } label: {
            HStack(spacing: Theme.Space.sm) {
                Image(systemName: "slider.horizontal.3")
                    .foregroundStyle(Theme.Accent.gold)
                ViewThatFits(in: .horizontal) {
                    if !typeSize.isAccessibilitySize {
                        HStack(spacing: Theme.Space.sm) {
                            title.fixedSize()
                            Spacer(minLength: 0)
                            detail.fixedSize()
                        }
                    }
                    VStack(alignment: .leading, spacing: Theme.Space.xs) {
                        title
                        detail
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                Image(systemName: "chevron.forward")
                    .font(Theme.Typography.detail.bold())
                    .foregroundStyle(Theme.Text.secondary)
            }
            .multilineTextAlignment(.leading)
            .padding(.horizontal, Theme.Space.md)
            .padding(.vertical, Theme.Space.sm)
            .frame(minHeight: Theme.Space.tap)
            .background(Theme.Surface.inset, in: RoundedRectangle(cornerRadius: Theme.Radius.element))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("修姿選項")
        .accessibilityValue(active ? "已選：\(selection)" : summary)
        .accessibilityHint("可多選修姿效果")
    }

    // Present the batch alert only after the sheet finishes dismissing.
    private func applySubmittedStyles() {
        guard let styles = submittedStyles else { return }
        submittedStyles = nil
        if allPhotos {
            requestBatchChange(.pose(styles))
        } else {
            edits.changePhotoPose(photo, styles: styles, in: library)
        }
    }

    private func requestBatchChange(_ change: BatchChange) {
        if library.photos.contains(where: \.isCustomized) {
            pending = change
        } else {
            apply(change, override: false)
        }
    }

    private func apply(_ change: BatchChange, override: Bool) {
        switch change {
        case let .toggle(option, enabled):
            edits.changeBatch(option: option, enabled: enabled, override: override, in: library)
        case let .pose(styles):
            edits.changeBatchPose(styles: styles, override: override, in: library)
        }
    }

    private func subtitle(_ kind: EnhancementOptionKind) -> String {
        kind == .pose ? "按所選效果調整體姿及身形" : kind.subtitle
    }

    private func optionRow(_ kind: EnhancementOptionKind) -> some View {
        Toggle(isOn: binding(kind)) {
            HStack(spacing: Theme.Space.md) {
                if !typeSize.isAccessibilitySize {
                    Image(systemName: kind.systemImageName)
                        .frame(width: 36, height: 36)
                        .background(Theme.Surface.card, in: RoundedRectangle(cornerRadius: Theme.Radius.element))
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    Text(kind.title).font(Theme.Typography.action)
                    Text(subtitle(kind))
                        .font(Theme.Typography.detail)
                        .foregroundStyle(Theme.Text.secondary)
                }
            }
        }
        .toggleStyle(GallerySwitch())
        .accessibilityLabel(kind.title)
        .accessibilityHint(subtitle(kind))
        .padding(.vertical, Theme.Space.gutter)
    }

    private func optionTile(_ kind: EnhancementOptionKind) -> some View {
        let active = options[kind]
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.button)
        return Button {
            binding(kind).wrappedValue.toggle()
        } label: {
            VStack(spacing: Theme.Space.md) {
                Image(systemName: kind.systemImageName)
                    .font(.title3)
                    .foregroundStyle(active ? Theme.Accent.gold : Theme.Text.secondary)
                Text(kind.title)
                    .font(.footnote.weight(.semibold))
                    .multilineTextAlignment(.center)
            }
            .padding(.vertical, Theme.Space.md)
            .frame(maxWidth: .infinity, minHeight: 84)
            .background(active ? Theme.Accent.gold.opacity(0.1) : Theme.Surface.inset, in: shape)
            .overlay { shape.strokeBorder(active ? Theme.Accent.gold.opacity(0.32) : Theme.Surface.border) }
            .overlay(alignment: .topTrailing) {
                if active {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.footnote.bold())
                        .foregroundStyle(Theme.Text.onGold, Theme.Accent.gold)
                        .padding(6)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(kind.title)
        .accessibilityValue(active ? "已開啟" : "已關閉")
        .accessibilityHint(subtitle(kind))
    }
}
