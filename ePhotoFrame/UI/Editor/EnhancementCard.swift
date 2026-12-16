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
                title = "開始修姿"
            } else if count == library.photos.count {
                title = "開始修姿 · 全部 \(count) 張"
            } else {
                title = "開始修姿 · 其中 \(count) 張"
            }
        } else {
            title = "開始修姿 · 這張相片"
            if enabled, let photo = library.selectedPhoto, photo.options.hasAnyEnabled {
                scope = .single(photo.id)
            } else {
                scope = nil
            }
        }

        if !enabled {
            disabledReason = "自然修姿已關閉，請先開啟上方的開關。"
        } else if scope == nil {
            disabledReason = allPhotos
                ? "請為至少一張相片開啟自然修姿。"
                : "請先為這張相片開啟自然修姿。"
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
        case toggle(Bool)
        case pose(Set<PoseStyle>)
    }

    private var options: EnhancementOptions {
        allPhotos ? library.aiSettings.batchOptions : photo.options
    }

    private var enabled: Bool {
        library.aiSettings.masterEnabled && options.hasAnyEnabled
    }

    private var poseEnabled: Binding<Bool> {
        Binding {
            enabled
        } set: { value in
            if allPhotos {
                requestBatchChange(.toggle(value))
            } else {
                edits.changePhoto(photo, option: nil, enabled: value, in: library)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: wide ? Theme.Space.md : Theme.Space.sm) {
            ForEach(EnhancementOptionKind.visibleCases) { kind in
                Toggle(isOn: poseEnabled) {
                    Label {
                        Text(kind.title).font(Theme.Typography.title)
                    } icon: {
                        Image(systemName: kind.systemImageName).foregroundStyle(Theme.Accent.gold)
                    }
                }
                .toggleStyle(GallerySwitch())
                .accessibilityLabel(kind.title)
                .accessibilityHint(allPhotos
                    ? "更改批次修姿設定，不會自動上傳"
                    : "只更改這張相片的修姿設定，不會自動上傳")
            }

            GallerySegments {
                GallerySegment(title: "這張相片", selected: !allPhotos) { allPhotos = false }
                    .accessibilityHint("只調整這張相片的設定")
                GallerySegment(title: "全部 \(library.photos.count) 張", selected: allPhotos) { allPhotos = true }
                    .accessibilityHint("按每張相片的設定批次修姿")
            }

            let startFirst = Self.leadsWithStart(wide: wide, typeSize: typeSize)
            if startFirst { startButton }
            poseOptions
                .disabled(!library.aiSettings.masterEnabled)
            if allPhotos && library.photos.contains(where: \.isCustomized) {
                Text("可保留個別設定。只會處理已開啟修姿的相片。")
                    .font(Theme.Typography.detail)
                    .foregroundStyle(Theme.Text.secondary)
            }
            if !startFirst { startButton }

            Label("只修肩膊以下，保留原相頭面。預檢略過不收費。", systemImage: "checkmark.shield")
                .font(Theme.Typography.detail)
                .foregroundStyle(Theme.Text.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, wide ? Theme.Space.lg : Theme.Space.gutter)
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
                ? "先在本機檢查已開啟修姿的相片，確認後才上傳"
                : "先在本機檢查這張相片，確認後才上傳"))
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
        let summary = enabled ? selection : "已關閉"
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
        .accessibilityValue(enabled ? "已選\(selection)" : summary)
        .accessibilityHint("可多選，套用後仍需按開始修姿")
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
        case let .toggle(enabled):
            edits.changeBatch(option: nil, enabled: enabled, override: override, in: library)
        case let .pose(styles):
            edits.changeBatchPose(styles: styles, override: override, in: library)
        }
    }
}
