import PhotosUI
import SwiftUI
import UIKit

struct RootView: View {
    private enum Mode { case editor, frame }
    private enum Presentation: String, Identifiable {
        case photo, room
        var id: String { rawValue }
    }
    private enum Sheet: Identifiable {
        case settings, enhance(EnhanceSession), send(SendPlan)
        enum ID { case settings, enhance, send }
        var id: ID {
            switch self {
            case .settings: .settings
            case .enhance: .enhance
            case .send: .send
            }
        }
    }

    private struct PreviewRequest: Equatable {
        let photo: Photo?
        let enabled: Bool
        let enhancing: Bool
    }

    @Environment(LibraryStore.self) private var library
    @Environment(EnhancementCoordinator.self) private var enhancer
    @Environment(SlideshowController.self) private var player
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("nearbyVisible") private var visible = UIDevice.current.userInterfaceIdiom == .pad
    @State private var session: FrameSync?
    @State private var sheet: Sheet?
    @State private var resumeTitle: String?
    private let keys = KeychainAPIKeyStore()
    private let routes = KeychainGeminiEndpointStore()
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.horizontalSizeClass) private var widthClass
    @State private var mode: Mode = UIDevice.current.userInterfaceIdiom == .pad ? .frame : .editor
    @State private var edits = EditorEdits()
    @State private var presentation: Presentation?
    @State private var preview: EditorPreview?
    @State private var showingPicker = false
    @State private var items: [PhotosPickerItem] = []
    @State private var importing = false
    @State private var notice: String?

    private var request: PreviewRequest {
        // A repaired missing file may have the same name and fingerprint.
        PreviewRequest(photo: library.selectedPhoto, enabled: library.aiSettings.masterEnabled,
                       enhancing: sheet?.id == .enhance)
    }

    private var currentPreview: EditorPreview? {
        guard preview?.photo == library.selectedPhoto,
              preview?.masterEnabled == library.aiSettings.masterEnabled else { return nil }
        return preview
    }

    var body: some View {
        Group {
            if let session {
                gallery(session)
            } else {
                ProgressView().onAppear {
                    session = FrameSync(library: library, player: player) { [edits] in edits.record() }
                }
            }
        }
        .background(GalleryBackground())
        .foregroundStyle(Theme.Text.primary)
        .tint(Theme.Accent.gold)
        .environment(edits)
    }

    private func gallery(_ session: FrameSync) -> some View {
        VStack(spacing: 0) {
            if mode == .editor {
                header
                EditorView(
                    preview: currentPreview,
                    enhancing: request.enhancing,
                    addPhotos: { showingPicker = true },
                    showPhoto: { presentation = .photo },
                    showRoom: { presentation = .room },
                    enhance: { scope in
                        sheet = .enhance(EnhanceSession(
                            library: library, enhancer: enhancer, keys: keys, routes: routes, scope: scope
                        ))
                    },
                    send: { openSend(session) },
                    resumeTitle: resumeTitle,
                    resume: { openSend(session, resume: true) }
                )
            } else {
                FrameView(sync: session.sync, onEdit: { mode = .editor }) { header }
            }
        }
        .animation(Theme.Motion.fade, value: mode)
        .disabled(importing)
        .accessibilityHidden(importing)
        .overlay {
            if importing {
                ZStack {
                    Color.black.opacity(0.36).ignoresSafeArea()
                    ProgressView("正在加入相片…")
                        .padding(Theme.Space.xl)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Theme.Radius.card))
                }
            }
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            if sheet == nil { refreshPending(session) }
            await session.sync.startReceiving(for: .iCloudDrive)
        }
        .onChange(of: visible, initial: true) { _, enabled in session.setVisibility(enabled) }
        .onChange(of: mode, initial: true) { _, mode in
            session.sync.attachSlideshowController(mode == .frame ? player : nil)
        }
        .receivePanel(session, enabled: sheet == nil && presentation == nil && !showingPicker)
        .onChange(of: sheet?.id) { previous, current in
            if previous == .send && current == nil { refreshPending(session) }
        }
        .sheet(item: $sheet) { item in
            Group {
                switch item {
                case .settings:
                    SettingsView(session: session, keys: keys, routes: routes, visible: $visible)
                case .enhance(let enhancement):
                    EnhanceView(session: enhancement)
                case .send(let plan):
                    SendView(session: session, plan: plan)
                }
            }
            .receivePanel(session)
            .tint(Theme.Accent.gold)
            .preferredColorScheme(.dark)
        }
        .photosPicker(
            isPresented: $showingPicker, selection: $items, maxSelectionCount: nil,
            selectionBehavior: .ordered, matching: .images, preferredItemEncoding: .current
        )
        .onChange(of: items) { _, selection in
            guard !selection.isEmpty else { return }
            items = []
            importing = true
            Task { await importPhotos(selection) }
        }
        .task(id: request) { [request] in
            guard !request.enhancing else { return }
            guard let photo = request.photo else {
                preview = nil
                presentation = nil
                return
            }
            let loaded = await EditorPreview.load(photo, masterEnabled: request.enabled, storage: library.storage)
            guard !Task.isCancelled else { return }
            preview = loaded
        }
        .onChange(of: library.storageError, initial: true) { _, error in
            if let error {
                notice = error + "\n請檢查裝置的可用空間，並確認相片庫內容。"
                library.clearStorageError()
            }
        }
        .alert("ePhotoFrame", isPresented: Binding(
            get: { notice != nil }, set: { if !$0 { notice = nil } }
        )) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text(notice ?? "")
        }
        .fullScreenCover(item: $presentation) { item in
            ZStack {
                Color.black.ignoresSafeArea()
                if item == .photo {
                    PhotoCanvas(preview: currentPreview, fullScreen: true) { presentation = nil }
                        .id(library.selectedPhotoID)
                } else {
                    roomScene
                        .overlay(alignment: .topTrailing) {
                            PhotoGlassButton(title: "關閉實景預覽", symbol: "xmark") { presentation = nil }
                                .padding(Theme.Space.md)
                                .keyboardShortcut(.cancelAction)
                                .accessibilityHint("返回相片頁")
                        }
                }
            }
            .receivePanel(session)
        }
    }

    private func refreshPending(_ session: FrameSync) {
        // Only opening the sheet should quarantine an unreadable record.
        if case .unreadable = session.pendingSendStore.inspectCleanupProtection() {
            resumeTitle = "無法讀取續傳紀錄"
        } else if case .pending(let record) = SendPlan.loadPending(from: session.pendingSendStore) {
            resumeTitle = record.isAllConfirmed ? "未能清除續傳紀錄" : "繼續傳送 \(record.remainingCount) 張"
        } else {
            resumeTitle = nil
        }
    }

    private func openSend(_ session: FrameSync, resume: Bool = false) {
        sheet = .send(SendPlan(
            library: library, pending: SendPlan.loadPending(from: session.pendingSendStore), resumeImmediately: resume
        ))
    }

    private var header: some View {
        let wide = widthClass == .regular && !typeSize.isAccessibilitySize
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: Theme.Space.xs))
            : AnyLayout(HStackLayout(spacing: wide ? Theme.Space.md : Theme.Space.xs))
        return layout {
            if wide {
                HStack(spacing: Theme.Space.sm) {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.title2)
                        .foregroundStyle(Theme.Accent.gradient)
                    ViewThatFits {
                        Text("ePhotoFrame").font(Theme.Typography.title).fixedSize()
                        Color.clear.frame(width: 0, height: 0)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("ePhotoFrame")
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            GallerySegments(rounded: true) {
                GallerySegment(title: "相片", symbol: "photo.on.rectangle", compactTitle: "相片", selected: mode == .editor) {
                    mode = .editor
                }
                .accessibilityHint("加入相片、傳送到相框或選擇自然修姿")
                .keyboardShortcut("1", modifiers: .command)
                GallerySegment(title: "相框", symbol: "ipad", compactTitle: "相框", selected: mode == .frame) {
                    mode = .frame
                }
                .accessibilityHint("查看相框播放畫面")
                .keyboardShortcut("2", modifiers: .command)
            }
            .frame(maxWidth: wide ? 288 : .infinity)
            HStack(spacing: 0) {
                if mode == .editor {
                    Button(action: { edits.undo(library) }) {
                        toolbarIcon("arrow.uturn.backward")
                    }
                    .accessibilityLabel("復原")
                    .accessibilityHint("復原上一次相庫操作")
                    .keyboardShortcut("z", modifiers: .command)
                    .disabled(!edits.canUndo(library))
                    Button(action: { edits.redo(library) }) {
                        toolbarIcon("arrow.uturn.forward")
                    }
                    .accessibilityLabel("重做")
                    .accessibilityHint("重做剛才復原的操作")
                    .keyboardShortcut("z", modifiers: [.command, .shift])
                    .disabled(!library.canRedo)
                }
                moreMenu
            }
            .buttonStyle(.plain)
            .frame(maxWidth: wide ? .infinity : nil, alignment: .trailing)
        }
        .padding(.leading, wide ? 52 : Theme.Space.gutter)
        .padding(.trailing, wide ? 52 : Theme.Space.md)
        .padding(.vertical, wide ? Theme.Space.lg : Theme.Space.sm)
    }

    private func toolbarIcon(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.body.weight(.medium))
            .frame(width: Theme.Space.tap, height: Theme.Space.tap)
            .contentShape(Rectangle())
    }

    private var moreMenu: some View {
        Menu {
            Button("加入相片", systemImage: "photo.badge.plus") {
                mode = .editor
                showingPicker = true
            }
            .accessibilityHint(EditorView.importNote)
            .keyboardShortcut("o", modifiers: .command)
            if library.selectedPhoto != nil {
                Button("上一張", systemImage: "chevron.left") { library.selectPrevious() }
                    .keyboardShortcut(.leftArrow, modifiers: .command)
                Button("下一張", systemImage: "chevron.right") { library.selectNext() }
                    .keyboardShortcut(.rightArrow, modifiers: .command)
                Button("實景預覽", systemImage: "ipad.landscape") { presentation = .room }
                    .disabled(currentPreview?.display == nil)
            }
            Divider()
            Button("設定", systemImage: "gearshape") { sheet = .settings }
                .keyboardShortcut(",", modifiers: .command)
            Button("編輯提示", systemImage: "questionmark.circle") {
                notice = """
                左右掃切換相片，長按查看原相。移除後可按「復原」取回。

                按「傳送」把相片送到相框。同步、傳送及輪播都毋須開啟 AI 或設定 Key。

                選擇這張或全部相片，開啟「自然修姿」，再選矯正體態、優化擺姿或智能美姿。按「開始修姿」先在本機免費檢查，確認上傳內容、收件方及請求上限後才會上傳。

                \(RouteCopy.fees)

                點選候選後，拖動分隔線比較原相。按「選用這張」才會另存修圖，也可保留原相。
                """
            }
        } label: {
            toolbarIcon("ellipsis")
        }
        .accessibilityLabel("更多選項")
        .accessibilityHint("加入相片、查看設定或編輯提示")
    }

    private var roomScene: some View {
        VStack(spacing: Theme.Space.lg) {
            if let currentPreview, currentPreview.display == nil {
                ContentUnavailableView("無法讀取相片", systemImage: "photo", description: Text("請重新加入原相。"))
            } else {
                RoomPreview(image: currentPreview?.display)
                    .aspectRatio(widthClass == .regular ? 2.21 : 1.22, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card))
                Text("客廳的 iPad · 實景預覽")
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Text.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func importPhotos(_ selection: [PhotosPickerItem]) async {
        defer { importing = false }
        do {
            let added = try await library.add(pickerItems: selection)
            edits.record()
            library.select(id: added.first?.id)
            if added.count < selection.count {
                notice = "已加入 \(added.count) 張相片。請確認其餘相片已下載至裝置，再重新選取。"
            }
        } catch {
            notice = "未能加入相片。請確認相片已下載至裝置、格式受支援及有足夠儲存空間，再重新選取。"
        }
    }
}
