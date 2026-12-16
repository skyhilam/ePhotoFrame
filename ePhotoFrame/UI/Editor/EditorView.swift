import SwiftUI

struct EditorView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(\.horizontalSizeClass) private var widthClass
    @Environment(\.dynamicTypeSize) private var typeSize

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
                            // Leave room above the pinned send bar for the full start button.
                            let reserve = Theme.Space.editorControls + (resumeTitle == nil ? 0 : Theme.Space.resumeRow)
                            let available = max(3 * Theme.Space.tap, geometry.size.height - reserve)
                            gallery(width: width, wide: false, maxHeight: inlineActions ? nil : available)
                            EnhancementCard(photo: photo, wide: false, enhance: enhance)
                            if inlineActions {
                                resumeButton
                                sendButton
                                roomButton(wide: true)
                            }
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
            Text(Self.importNote)
                .font(Theme.Typography.detail)
                .foregroundStyle(Theme.Text.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(width: width)
    }

    private var privacyNote: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Label("同步、傳送及輪播毋須開啟 AI 或設定 Key。", systemImage: "paperplane")
            Label("按「開始修姿」並確認後，才會上傳原相至 Gemini 或你確認的代理。每張最多一次請求，可能收費。", systemImage: "lock.shield")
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
