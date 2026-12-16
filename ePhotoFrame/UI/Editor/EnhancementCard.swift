import SwiftUI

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
                    Text("AI 自動修圖").font(Theme.Typography.title)
                } icon: {
                    Image(systemName: "sparkles").foregroundStyle(Theme.Accent.gold)
                }
            }
            .toggleStyle(GallerySwitch())
            .accessibilityHint(allPhotos ? "更改批量設定" : "只更改這張相片")

            GallerySegments {
                GallerySegment(title: "這張相片", selected: !allPhotos) { allPhotos = false }
                GallerySegment(title: "全部 \(library.photos.count) 張", selected: allPhotos) { allPhotos = true }
            }

            Group {
                if wide || typeSize.isAccessibilitySize {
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

            if !enabled {
                let exceptions = allPhotos && library.aiSettings.masterEnabled &&
                    library.photos.contains { $0.isCustomized && $0.options.hasAnyEnabled }
                Label(exceptions ? "未個別設定的相片將直接傳送原相" : "將直接傳送原相", systemImage: "photo")
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Text.secondary)
            }
            if allPhotos && library.photos.contains(where: \.isCustomized) {
                Text("批量設定預設略過已個別設定的相片。")
                    .font(Theme.Typography.detail)
                    .foregroundStyle(Theme.Text.secondary)
            }
        }
        .padding(.horizontal, wide ? 28 : Theme.Space.lg)
        .padding(.top, wide ? Theme.Space.lg : Theme.Space.sm)
        .padding(.bottom, wide ? Theme.Space.sm : Theme.Space.gutter)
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
                Image(systemName: kind.systemImageName)
                    .frame(width: 36, height: 36)
                    .background(Theme.Surface.card, in: RoundedRectangle(cornerRadius: Theme.Radius.element))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    Text(kind.title).font(Theme.Typography.action)
                    Text(subtitle(kind))
                        .font(Theme.Typography.detail)
                        .foregroundStyle(Theme.Text.secondary)
                }
            }
        }
        .toggleStyle(GallerySwitch())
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
