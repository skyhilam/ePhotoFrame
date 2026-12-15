import SwiftUI

struct EnhancementCard: View {
    @Environment(LibraryStore.self) private var library
    @Environment(EditorEdits.self) private var edits
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var allPhotos = false
    @State private var pending: BatchChange?

    let photo: Photo
    let wide: Bool

    private struct BatchChange {
        let option: EnhancementOptionKind?
        let enabled: Bool
        let count: Int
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
                let count = library.photos.filter(\.isCustomized).count
                if count > 0 {
                    pending = BatchChange(option: option, enabled: value, count: count)
                } else {
                    edits.changeBatch(option: option, enabled: value, override: false, in: library)
                }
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
        .alert(
            "另有 \(pending?.count ?? 0) 張已個別設定，是否一併覆寫？",
            isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
            presenting: pending
        ) { change in
            Button("只改未設定") { apply(change, override: false) }
            Button("全部覆寫", role: .destructive) { apply(change, override: true) }
            Button("取消", role: .cancel) {}
        }
    }

    private func apply(_ change: BatchChange, override: Bool) {
        edits.changeBatch(option: change.option, enabled: change.enabled, override: override, in: library)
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
                    Text(kind.subtitle)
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
        .accessibilityHint(kind.subtitle)
    }
}
