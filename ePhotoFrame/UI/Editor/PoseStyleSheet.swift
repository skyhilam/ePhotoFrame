import SwiftUI

struct PoseStyleSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var draft: Set<PoseStyle>
    @State private var detent: PresentationDetent = .large

    let scope: String
    let wasEnabled: Bool
    let onApply: (Set<PoseStyle>) -> Void

    init(scope: String, options: EnhancementOptions, onApply: @escaping (Set<PoseStyle>) -> Void) {
        self.scope = scope
        wasEnabled = !options.activePoseStyles.isEmpty
        _draft = State(initialValue: options.poseStyles)
        self.onApply = onApply
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.md) {
                    header
                    VStack(spacing: 0) {
                        ForEach(PoseStyle.allCases) { style in
                            if style != PoseStyle.allCases.first { Divider() }
                            row(style)
                        }
                    }
                    .galleryPanel()

                    if draft.isEmpty {
                        Text("套用後將關閉自然修姿，並保留上次的組合。")
                    } else if !wasEnabled {
                        Text("套用後將開啟自然修姿。")
                    }
                    Text("套用只會儲存選項。按「開始修姿」並確認後，每張最多一次請求。")
                        .font(Theme.Typography.body)
                    Text(PoseStyle.combinationNote)
                        .font(Theme.Typography.detail)
                        .foregroundStyle(Theme.Text.secondary)
                }
                .font(Theme.Typography.label)
                .padding(.horizontal, Theme.Space.lg)
                .padding(.vertical, Theme.Space.gutter)
                .frame(maxWidth: 560)
                .frame(maxWidth: .infinity)
            }
            .background(GalleryBackground())
            .navigationTitle("修姿選項")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("套用") {
                        onApply(draft)
                        dismiss()
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .tint(Theme.Accent.gold)
        .preferredColorScheme(.dark)
        .presentationSizing(.form)
        .presentationDetents([.medium, .large], selection: $detent)
    }

    private var header: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.Space.xs))
            : AnyLayout(HStackLayout(spacing: Theme.Space.sm))
        return layout {
            Text("套用至\(scope)")
                .font(Theme.Typography.action)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: Theme.Space.sm) {
                Button {
                    draft = Set(PoseStyle.allCases)
                } label: {
                    Text("全選").frame(minWidth: Theme.Space.tap, minHeight: Theme.Space.tap)
                }
                .disabled(draft.count == PoseStyle.allCases.count)
                Button {
                    draft.removeAll()
                } label: {
                    Text("清除").frame(minWidth: Theme.Space.tap, minHeight: Theme.Space.tap)
                }
                .disabled(draft.isEmpty)
            }
        }
    }

    private func row(_ style: PoseStyle) -> some View {
        let selected = draft.contains(style)
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.Space.sm))
            : AnyLayout(HStackLayout(spacing: Theme.Space.md))
        return Button {
            if selected { draft.remove(style) } else { draft.insert(style) }
        } label: {
            layout {
                Image(systemName: style.systemImageName)
                    .font(.title3)
                    .frame(minWidth: Theme.Space.xl)
                    .foregroundStyle(selected ? Theme.Accent.gold : Theme.Text.secondary)
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    HStack(spacing: Theme.Space.sm) {
                        Text(style.title).font(Theme.Typography.action)
                        Spacer(minLength: 0)
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundStyle(selected ? Theme.Text.onGold : Theme.Text.secondary, Theme.Accent.gold)
                    }
                    Text(style.subtitle)
                        .font(.subheadline)
                        .foregroundStyle(Theme.Text.secondary)
                }
            }
            .multilineTextAlignment(.leading)
            .padding(Theme.Space.gutter)
            .frame(maxWidth: .infinity, minHeight: Theme.Space.tap, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(style.title)
        .accessibilityHint(style.subtitle)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
