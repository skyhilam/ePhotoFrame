import SwiftUI

struct EditorView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(\.horizontalSizeClass) private var widthClass
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var stripHeight: CGFloat = 60
    @State private var controlsHeight: CGFloat = 224
    @State private var sendBarHeight: CGFloat = 84

    static let importNote = "匯入只存本機，不會自動修姿或傳送。"

    let preview: EditorPreview?
    let enhancing: Bool
    let addPhotos: () -> Void
    let showPhoto: () -> Void
    let showRoom: () -> Void
    let enhance: (EnhanceSession.Scope) -> Void
    let send: () -> Void
    let resumeTitle: String?
    let resume: () -> Void

    var body: some View {
        GeometryReader { geometry in
            let wide = (widthClass == .regular || geometry.size.height < 440)
                && geometry.size.width >= 720 && !typeSize.isAccessibilitySize
            let inlineActions = typeSize > .large || geometry.size.height < 440
            let margin = wide ? Theme.Space.xl : Theme.Space.gutter
            let width = max(0, min(Theme.Space.maxWidth, geometry.size.width - 2 * margin))
            if let photo = library.selectedPhoto {
                ScrollView {
                    if wide {
                        let sidebar = min(384, max(312, width * 0.325))
                        HStack(alignment: .top, spacing: Theme.Space.xl) {
                            gallery(width: width - sidebar - Theme.Space.xl, wide: true)
                            VStack(spacing: Theme.Space.gutter) {
                                EnhancementCard(photo: photo, wide: true, enhance: enhance)
                                resumeButton
                                sendButton
                                roomButton(wide: true)
                                privacyNote
                            }
                            .frame(width: sidebar)
                        }
                        .padding(.top, Theme.Space.xl)
                    } else {
                        VStack(spacing: Theme.Space.md) {
                            // Measure wrapping, batch totals and resume actions. Leave a gap
                            // between Start and the send bar even when the selected mode changes.
                            let reserve = stripHeight + controlsHeight + sendBarHeight
                                + 2 * Theme.Space.sm + 2 * Theme.Space.md
                            let available = max(3 * Theme.Space.tap, geometry.size.height - reserve)
                            gallery(width: width, wide: false, maxHeight: inlineActions ? nil : available)
                            CompactPoseControls(photo: photo, enhance: enhance)
                                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { controlsHeight = $0 }
                            if inlineActions {
                                resumeButton
                                sendButton
                                roomButton(wide: true)
                            }
                            Text(Self.importNote)
                                .font(Theme.Typography.body)
                                .foregroundStyle(Theme.Text.secondary)
                            privacyNote
                        }
                        .padding(.top, Theme.Space.sm)
                    }
                }
                .contentMargins(.bottom, Theme.Space.gutter, for: .scrollContent)
                .contentMargins(.horizontal, margin, for: .scrollContent)
                .frame(maxWidth: width + 2 * margin)
                .frame(maxWidth: .infinity)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if !wide && !inlineActions {
                        VStack(spacing: Theme.Space.sm) {
                            resumeButton
                            HStack(spacing: Theme.Space.md) {
                                roomButton(wide: false)
                                    .frame(width: width < 340 ? 100 : 148)
                                sendButton
                            }
                        }
                        .padding(.horizontal, margin)
                        .padding(.vertical, Theme.Space.md)
                        .background(.bar)
                        .overlay(alignment: .top) { Divider() }
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { sendBarHeight = $0 }
                    }
                }
            } else {
                ScrollView {
                    invitation
                        .frame(maxWidth: 640)
                        .padding(margin)
                        .frame(maxWidth: .infinity, minHeight: geometry.size.height)
                }
            }
        }
    }

    private var invitation: some View {
        VStack(spacing: Theme.Space.lg) {
            resumeButton
            Button(action: addPhotos) {
                VStack(spacing: Theme.Space.lg) {
                    RoomPreview(image: nil, empty: true)
                        .aspectRatio(2.0, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card))
                    Text("加入相片").font(.title2.bold())
                    Text(Self.importNote)
                        .padding(.horizontal, Theme.Space.gutter)
                        .font(.subheadline)
                        .foregroundStyle(Theme.Text.secondary)
                    Label("選擇相片", systemImage: "plus")
                        .font(Theme.Typography.action)
                        .foregroundStyle(Theme.Text.onGold)
                        .padding(.horizontal, Theme.Space.xl)
                        .frame(minHeight: 52)
                        .background(Theme.Accent.gradient, in: Capsule())
                        .padding(.bottom, Theme.Space.xl)
                }
                .multilineTextAlignment(.center)
                .galleryPanel()
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("選擇相片")
            .accessibilityHint("可一次選取多張相片。\(Self.importNote)")
            privacyNote
        }
    }

    private func gallery(width: CGFloat, wide: Bool, maxHeight: CGFloat? = nil) -> some View {
        VStack(spacing: wide ? Theme.Space.gutter : Theme.Space.sm) {
            PhotoCanvas(preview: preview, fullScreen: false, toggleFullScreen: showPhoto)
                .id(library.selectedPhotoID)
                .frame(height: min(width * 0.75, maxHeight ?? .infinity))
                .shadow(color: Theme.Elevation.shadow, radius: Theme.Elevation.radius, y: 5)
            ThumbnailStrip(width: width, wide: wide, addPhotos: addPhotos, enhancing: enhancing)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                    if !wide { stripHeight = $0 }
                }
            if wide {
                Text(Self.importNote)
                    .font(Theme.Typography.detail)
                    .foregroundStyle(Theme.Text.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(width: width)
    }

    private var privacyNote: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Label("同步、傳送及輪播毋須開啟 AI 或設定 Key。", systemImage: "paperplane")
            Label("「開始修姿」會先在本機免費檢查。你確認後，才會把原相、所需的姿勢引導圖及修圖結果直接或經自訂代理送到 Google Gemini。", systemImage: "lock.shield")
            Label(RouteCopy.fees, systemImage: "number.circle")
        }
        .font(Theme.Typography.detail)
        .foregroundStyle(Theme.Text.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var resumeButton: some View {
        if let resumeTitle {
            Button(resumeTitle, systemImage: "arrow.clockwise.circle", action: resume)
                .buttonStyle(GoldButtonStyle())
                .accessibilityHint("查看上次的傳送進度")
                .keyboardShortcut(.return, modifiers: .command)
        }
    }

    @ViewBuilder private var sendButton: some View {
        let button = Button(action: send) {
            Label("傳送 \(library.photos.count) 張相片", systemImage: "paperplane")
                .frame(maxWidth: .infinity, minHeight: Theme.Space.tap)
                .contentShape(Rectangle())
        }
        .accessibilityHint("選擇要送到相框的相片版本和目的地")
        if resumeTitle == nil {
            button.buttonStyle(GoldButtonStyle())
                .keyboardShortcut(.return, modifiers: .command)
        } else {
            button.font(Theme.Typography.label)
        }
    }

    private func roomButton(wide: Bool) -> some View {
        Button(action: showRoom) {
            let title = Text("客廳的 iPad").font(Theme.Typography.label)
            let detail = HStack(spacing: Theme.Space.xs) {
                Text("實景預覽")
                Image(systemName: "arrow.up.right")
            }
            .font(Theme.Typography.detail)
            .foregroundStyle(Theme.Text.secondary)
            let room = RoomPreview(image: preview?.display, empty: preview != nil && preview?.display == nil)
                .aspectRatio(2.21, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: wide ? Theme.Radius.button : 10))
            Group {
                if wide {
                    VStack(spacing: Theme.Space.md) {
                        let layout = typeSize.isAccessibilitySize
                            ? AnyLayout(VStackLayout(spacing: Theme.Space.xs))
                            : AnyLayout(HStackLayout())
                        layout {
                            title
                            if !typeSize.isAccessibilitySize { Spacer() }
                            detail
                        }
                        room
                    }
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: Theme.Space.sm) {
                            room.frame(width: 60)
                            VStack(alignment: .leading, spacing: 2) {
                                title
                                detail
                            }
                            .fixedSize()
                        }
                        VStack(spacing: Theme.Space.xs) {
                            room.frame(width: 80)
                            detail
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, minHeight: Theme.Space.tap, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("客廳的 iPad，實景預覽")
        .accessibilityHint("全螢幕預覽這張相片在相框中的效果")
        .disabled(preview?.display == nil)
    }
}

/// On a phone the mode, its cost and Start share the space above the send bar.
/// The same selection as the iPad sidebar accounts for individual overrides.
private struct CompactPoseControls: View {
    @Environment(LibraryStore.self) private var library
    @Environment(EditorEdits.self) private var edits
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var allPhotos = false
    @State private var pending: Change?

    let photo: Photo
    let enhance: (EnhanceSession.Scope) -> Void

    private enum Change {
        case toggle(Bool)
        case mode(PoseIntent)
    }

    var body: some View {
        let options = allPhotos ? library.aiSettings.batchOptions : photo.options
        let enabled = library.aiSettings.masterEnabled && options.hasAnyEnabled
        let intent = options.poseIntent
        let selection = EditorEnhancementSelection(library: library, allPhotos: allPhotos)
        let customized = library.photos.filter(\.isCustomized).count
        let header = typeSize > .large
            ? AnyLayout(VStackLayout(spacing: Theme.Space.sm))
            : AnyLayout(HStackLayout(spacing: Theme.Space.md))
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            header {
                Toggle("自然修姿", isOn: Binding(get: { enabled }, set: { request(.toggle($0)) }))
                    .font(Theme.Typography.action)
                    .toggleStyle(GallerySwitch())
                    .fixedSize(horizontal: typeSize <= .large, vertical: true)
                    .accessibilityHint(allPhotos ? "更改批次設定，不會上傳" : "只更改這張相片，不會上傳")
                GallerySegments {
                    GallerySegment(title: "這張相片", selected: !allPhotos) { allPhotos = false }
                    GallerySegment(title: "全部 \(library.photos.count) 張", selected: allPhotos) { allPhotos = true }
                        .accessibilityHint("按每張相片的設定批次修姿")
                }
            }
            if enabled {
                modes(intent)
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    Text("\(intent.editorSummary) · \(intent.editorEstimate)")
                    Text("\(intent.editorLimit)，可能收費")
                        .foregroundStyle(Theme.Text.secondary)
                }
                .font(Theme.Typography.body.monospacedDigit())
            } else {
                Text("已保留 · \(intent.title)").foregroundStyle(Theme.Text.secondary)
            }
            if allPhotos && selection.scope != nil {
                Text("整批最多 \(selection.maximumRequests) 次請求" + (customized > 0 ? "，已計入個別設定" : ""))
                    .font(Theme.Typography.label.monospacedDigit())
            }
            if let reason = selection.disabledReason {
                Text(reason).font(Theme.Typography.body).foregroundStyle(Theme.Text.secondary)
            } else {
                Label("先在本機免費檢查，確認後才上傳", systemImage: "lock.shield")
                    .font(Theme.Typography.body)
                    .foregroundStyle(Theme.Text.secondary)
            }
            Button {
                let current = EditorEnhancementSelection(library: library, allPhotos: allPhotos)
                if let scope = current.scope { enhance(scope) }
            } label: {
                Label(selection.title, systemImage: "wand.and.sparkles")
                    .font(Theme.Typography.action)
                    .padding(.vertical, Theme.Space.sm)
                    .frame(maxWidth: .infinity, minHeight: Theme.Space.tap)
                    .foregroundStyle(selection.scope == nil ? Theme.Text.secondary : Theme.Accent.gold)
                    .background(Theme.Surface.inset, in: RoundedRectangle(cornerRadius: Theme.Radius.element))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(selection.scope == nil)
            .accessibilityHint(selection.disabledReason ?? "先在本機免費檢查，確認後才上傳")
        }
        .padding(Theme.Space.md)
        .galleryPanel()
        .alert("另有 \(customized) 張已個別設定，是否一併覆寫？",
               isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
               presenting: pending) { change in
            Button("只改未設定") { applyBatch(change, override: false) }
            Button("全部覆寫", role: .destructive) { applyBatch(change, override: true) }
            Button("取消", role: .cancel) {}
        }
    }

    private func modes(_ selection: PoseIntent) -> some View {
        let layout = typeSize > .xLarge
            ? AnyLayout(VStackLayout(spacing: Theme.Space.xs))
            : AnyLayout(HStackLayout(spacing: Theme.Space.xs))
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.element)
        return layout {
            ForEach(PoseIntent.allCases) { intent in
                let selected = selection == intent
                Button {
                    request(.mode(intent))
                } label: {
                    HStack(spacing: Theme.Space.xs) {
                        if selected { Image(systemName: "checkmark") }
                        Text(intent.title).fixedSize(horizontal: false, vertical: true)
                    }
                    .font(Theme.Typography.label)
                    .frame(maxWidth: .infinity, minHeight: Theme.Space.tap)
                    .foregroundStyle(selected ? Theme.Text.onGold : Theme.Text.primary)
                    .background(selected ? Theme.Accent.gold : Theme.Surface.inset, in: shape)
                    .contentShape(shape)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(intent.title)，\(intent.subtitle)")
                .accessibilityValue("\(intent.editorEstimate)，\(intent.editorLimit)，可能收費")
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityHint("只更改設定，不會上傳")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("修姿方式，單選")
    }

    private func request(_ change: Change) {
        if allPhotos {
            if library.photos.contains(where: \.isCustomized) { pending = change }
            else { applyBatch(change, override: false) }
        } else {
            switch change {
            case .toggle(let on): edits.changePhoto(photo, option: nil, enabled: on, in: library)
            case .mode(let intent): edits.changePhotoPose(photo, intent: intent, in: library)
            }
        }
    }

    private func applyBatch(_ change: Change, override: Bool) {
        switch change {
        case .toggle(let on): edits.changeBatch(option: nil, enabled: on, override: override, in: library)
        case .mode(let intent): edits.changeBatchPose(intent: intent, override: override, in: library)
        }
    }
}

private struct ThumbnailStrip: View {
    @Environment(LibraryStore.self) private var library
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let width: CGFloat
    let wide: Bool
    let addPhotos: () -> Void
    let enhancing: Bool

    private var source: EditorThumbnail.Source {
        if enhancing { return .suspended }
        return library.aiSettings.masterEnabled ? .currentEdit : .original
    }

    var body: some View {
        let gap: CGFloat = wide ? Theme.Space.gutter : 10
        let itemWidth = max(Theme.Space.tap, (width - gap * 5) / 6)
        let height = max(Theme.Space.tap, wide ? itemWidth * 0.72 : itemWidth)
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.element)
        ScrollViewReader { scroll in
            ScrollView(.horizontal) {
                LazyHStack(spacing: gap) {
                    ForEach(Array(library.photos.enumerated()), id: \.element.id) { index, photo in
                        let selected = library.selectedPhotoID == photo.id
                        Button {
                            library.select(id: photo.id)
                        } label: {
                            EditorThumbnail(photo: photo, source: source)
                                .frame(width: itemWidth, height: height)
                                .clipShape(shape)
                                .opacity(selected ? 1 : 0.78)
                                .overlay {
                                    if selected {
                                        shape.inset(by: -3).stroke(Theme.Accent.gradient, lineWidth: 2)
                                    }
                                }
                        }
                        .buttonStyle(.plain)
                        .id(photo.id)
                        .accessibilityLabel("第 \(index + 1) 張相片")
                        .accessibilityHint("在畫布查看這張相片")
                        .accessibilityValue(photo.isCustomized ? "已個別設定" : "")
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                    Button(action: addPhotos) {
                        Image(systemName: "plus")
                            .font(.title2)
                            .foregroundStyle(Theme.Text.secondary)
                            .frame(width: itemWidth, height: height)
                            .background(Theme.Surface.card, in: shape)
                            .overlay {
                                shape.strokeBorder(.white.opacity(0.35), style: StrokeStyle(dash: [4, 3]))
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("加入相片")
                    .accessibilityHint(EditorView.importNote)
                }
                .padding(.vertical, Theme.Space.xs)
            }
            .scrollIndicators(.hidden)
            .contentMargins(.horizontal, Theme.Space.xs, for: .scrollContent)
            .padding(.horizontal, -Theme.Space.xs)
            .onChange(of: library.selectedPhotoID, initial: true) { previous, id in
                guard let id else { return }
                withAnimation(reduceMotion || previous == id ? nil : Theme.Motion.selection) {
                    scroll.scrollTo(id, anchor: .center)
                }
            }
        }
    }
}
