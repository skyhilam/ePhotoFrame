import PhotosUI
import SwiftUI
import UIKit

struct RootView: View {
    private enum Mode { case editor, frame }
    private enum Presentation: String, Identifiable {
        case photo, room
        var id: String { rawValue }
    }
    private struct PreviewRequest: Equatable {
        let photo: Photo?
        let enabled: Bool
    }

    @Environment(LibraryStore.self) private var library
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
        PreviewRequest(photo: library.selectedPhoto, enabled: library.aiSettings.masterEnabled)
    }

    private var currentPreview: EditorPreview? {
        preview?.photo == library.selectedPhoto ? preview : nil
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if mode == .editor {
                EditorView(
                    preview: currentPreview,
                    addPhotos: { showingPicker = true },
                    showPhoto: { presentation = .photo },
                    showRoom: { presentation = .room },
                    send: beginSend
                )
            } else {
                frameContent
            }
        }
        .background(GalleryBackground())
        .foregroundStyle(Theme.Text.primary)
        .tint(Theme.Accent.gold)
        .animation(Theme.Motion.fade, value: mode)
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
                        }
                }
            }
        }
        .environment(edits)
    }

    private var header: some View {
        let wide = widthClass == .regular
        return HStack(spacing: wide ? Theme.Space.md : Theme.Space.xs) {
            HStack(spacing: Theme.Space.sm) {
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.title2)
                    .foregroundStyle(Theme.Accent.gradient)
                if wide {
                    ViewThatFits {
                        Text("ePhotoFrame").font(Theme.Typography.title).fixedSize()
                        Color.clear.frame(width: 0, height: 0)
                    }
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("ePhotoFrame")
            .frame(maxWidth: wide ? .infinity : nil, alignment: .leading)
            GallerySegments(rounded: true) {
                GallerySegment(title: "iPhone 上傳", symbol: "iphone", compactTitle: "iPhone", selected: mode == .editor) {
                    mode = .editor
                }
                .keyboardShortcut("1", modifiers: .command)
                GallerySegment(title: "iPad 相框", symbol: "ipad", compactTitle: "iPad", selected: mode == .frame) {
                    mode = .frame
                }
                .keyboardShortcut("2", modifiers: .command)
            }
            .frame(maxWidth: wide ? 288 : .infinity)
            HStack(spacing: 0) {
                if mode == .editor {
                    Button(action: { edits.undo(library) }) {
                        toolbarIcon("arrow.uturn.backward")
                    }
                    .accessibilityLabel("復原")
                    .keyboardShortcut("z", modifiers: .command)
                    .disabled(!edits.canUndo(library))
                    Button(action: { edits.redo(library) }) {
                        toolbarIcon("arrow.uturn.forward")
                    }
                    .accessibilityLabel("重做")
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
            .keyboardShortcut("o", modifiers: .command)
            if library.selectedPhoto != nil {
                Button("上一張", systemImage: "chevron.left") { library.selectPrevious() }
                    .keyboardShortcut(.leftArrow, modifiers: .command)
                Button("下一張", systemImage: "chevron.right") { library.selectNext() }
                    .keyboardShortcut(.rightArrow, modifiers: .command)
                Button("實景預覽", systemImage: "ipad.landscape") { presentation = .room }
                    .disabled(currentPreview?.display == nil)
            }
            Button("編輯提示", systemImage: "questionmark.circle") {
                notice = "左右掃以切換相片，長按可查看原相。修圖後點按「比較原相」，再左右拖動分隔線。移除相片後可點按「復原」取回。"
            }
        } label: {
            toolbarIcon("ellipsis")
        }
        .accessibilityLabel("更多選項")
    }

    // Integration point for the frame player.
    private var frameContent: some View {
        VStack(spacing: Theme.Space.gutter) {
            if library.selectedPhoto == nil {
                ContentUnavailableView {
                    Label("相框暫時沒有相片", systemImage: "photo.on.rectangle.angled")
                } actions: {
                    Button("加入相片") {
                        mode = .editor
                        showingPicker = true
                    }
                    .buttonStyle(GoldButtonStyle())
                    .frame(maxWidth: 280)
                }
            } else {
                roomScene
            }
        }
        .frame(maxWidth: Theme.Space.maxWidth, maxHeight: .infinity)
        .padding(Theme.Space.gutter)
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

    // The send flow owns destination selection, Google consent and processing.
    private func beginSend() {
        notice = "傳送功能尚未接駁。相片仍保留在此裝置，未有上傳或傳送。"
    }
}
