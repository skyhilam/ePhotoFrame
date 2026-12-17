import SwiftUI

/// Counts configured photos only. Image checks and cache hits belong to the
/// session so browsing and editing never start a preflight.
struct EditorEnhancementSelection {
    let scope: EnhanceSession.Scope?
    let title: String
    let disabledReason: String?
    let maximumRequests: Int

    @MainActor
    init(library: LibraryStore, allPhotos: Bool) {
        let enabled = library.aiSettings.masterEnabled
        if allPhotos {
            var count = 0
            var requests = 0
            if enabled {
                for photo in library.photos {
                    guard let intent = photo.options.activePoseIntent else { continue }
                    count += 1
                    requests += intent.maxRequestsPerPhoto
                }
            }
            maximumRequests = requests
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
            if enabled, let photo = library.selectedPhoto, let intent = photo.options.activePoseIntent {
                maximumRequests = intent.maxRequestsPerPhoto
                scope = .single(photo.id)
            } else {
                maximumRequests = 0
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

    let photo: Photo
    let wide: Bool
    let enhance: (EnhanceSession.Scope) -> Void

    private enum BatchChange {
        case toggle(Bool)
        case pose(PoseIntent)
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
            GallerySegments {
                GallerySegment(title: "這張相片", selected: !allPhotos) { allPhotos = false }
                    .accessibilityHint("只調整這張相片的設定")
                GallerySegment(title: "全部 \(library.photos.count) 張", selected: allPhotos) { allPhotos = true }
                    .accessibilityHint("按每張相片的設定批次修姿")
            }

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

            let startFirst = Self.leadsWithStart(wide: wide, typeSize: typeSize)
            if startFirst { startButton }
            if enabled {
                PoseIntentPicker(selection: options.poseIntent) { intent in
                    if allPhotos {
                        requestBatchChange(.pose(intent))
                    } else {
                        edits.changePhotoPose(photo, intent: intent, in: library)
                    }
                }
            } else {
                Text("已保留 · \(options.poseIntent.title)")
                    .font(Theme.Typography.body)
                    .foregroundStyle(Theme.Text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !startFirst { startButton }
        }
        .padding(.horizontal, wide ? Theme.Space.lg : Theme.Space.gutter)
        .padding(.top, wide ? Theme.Space.lg : Theme.Space.sm)
        .padding(.bottom, Theme.Space.gutter)
        .galleryPanel()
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
                    .fixedSize(horizontal: false, vertical: true)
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
            if selection.scope != nil {
                let limit = allPhotos
                    ? "整批最多 \(selection.maximumRequests) 次請求"
                    : "最多 \(selection.maximumRequests) 次請求"
                Label("\(limit)，可能收費。先在本機檢查，確認後才上傳。", systemImage: "lock.shield")
                    .font(Theme.Typography.detail)
                    .foregroundStyle(Theme.Text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if allPhotos && library.photos.contains(where: \.isCustomized) {
                    Text("已計入個別設定，只處理已開啟修姿的相片。")
                        .font(Theme.Typography.detail)
                        .foregroundStyle(Theme.Text.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if let reason = selection.disabledReason {
                Text(reason)
                    .font(Theme.Typography.detail)
                    .foregroundStyle(Theme.Text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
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
        case let .pose(intent):
            edits.changeBatchPose(intent: intent, override: override, in: library)
        }
    }
}

extension PoseIntent {
    var editorSummary: String {
        switch self {
        case .posture: "微調原有姿勢"
        case .arrange: "按場景調整手腳"
        case .redesign: "重設姿勢及構圖"
        }
    }

    var editorEstimate: String {
        "預計 \(candidateCount) 張候選"
    }

    var editorLimit: String {
        "每張最多 \(maxRequestsPerPhoto) 次請求"
    }
}

struct PoseIntentRowLayout: Equatable {
    let intent: PoseIntent
    let outer: CGRect
    let content: CGRect
}

struct PoseIntentRowLayoutsKey: PreferenceKey {
    static let defaultValue: [PoseIntentRowLayout] = []
    static func reduce(value: inout [PoseIntentRowLayout], nextValue: () -> [PoseIntentRowLayout]) {
        value.append(contentsOf: nextValue())
    }
}

private struct PoseIntentPicker: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let selection: PoseIntent
    let select: (PoseIntent) -> Void

    var body: some View {
        VStack(spacing: Theme.Space.sm) {
            ForEach(PoseIntent.allCases) { intent in
                option(intent)
            }
        }
        .animation(reduceMotion ? nil : Theme.Motion.fade, value: selection)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("修姿方式，單選")
    }

    private func option(_ intent: PoseIntent) -> some View {
        let selected = intent == selection
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.element)
        let mark = Image(systemName: selected ? "checkmark.circle.fill" : "circle")
            .font(Theme.Typography.action)
            .foregroundStyle(selected ? Theme.Accent.gold : Theme.Text.secondary)
        let title = Text(intent.title)
            .font(Theme.Typography.label)
            .foregroundStyle(selected ? Theme.Accent.gold : Theme.Text.primary)
            .fixedSize(horizontal: false, vertical: true)

        return Button {
            select(intent)
        } label: {
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                HStack(spacing: Theme.Space.sm) {
                    title
                    Spacer(minLength: 0)
                    mark
                }
                Text(intent.editorSummary)
                    .font(Theme.Typography.body)
                    .fixedSize(horizontal: false, vertical: true)
                Text("\(intent.editorEstimate) · \(intent.editorLimit)")
                    .font(Theme.Typography.estimate)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .multilineTextAlignment(.leading)
            .padding(.horizontal, Theme.Space.md)
            .foregroundStyle(Theme.Text.secondary)
            .padding(.vertical, Theme.Space.md)
            .background {
                GeometryReader { contentProxy in
                    Color.clear.preference(
                        key: PoseIntentRowLayoutsKey.self,
                        value: [PoseIntentRowLayout(
                            intent: intent,
                            outer: .zero,
                            content: contentProxy.frame(in: .global)
                        )]
                    )
                }
            }
            .frame(maxWidth: .infinity, minHeight: Theme.Space.tap)
            .fixedSize(horizontal: false, vertical: true)
            .background(selected ? Theme.Surface.selectedOption : Theme.Surface.inset, in: shape)
            .overlay { shape.strokeBorder(selected ? Theme.Accent.gold : Theme.Surface.border) }
            .background {
                GeometryReader { outerProxy in
                    Color.clear.preference(
                        key: PoseIntentRowLayoutsKey.self,
                        value: [PoseIntentRowLayout(
                            intent: intent,
                            outer: outerProxy.frame(in: .global),
                            content: .zero
                        )]
                    )
                }
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(intent.title)，\(intent.subtitle)")
        .accessibilityValue("\(intent.editorEstimate)，\(intent.editorLimit)，可能收費")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint("選擇後只儲存設定，不會上傳")
    }
}
