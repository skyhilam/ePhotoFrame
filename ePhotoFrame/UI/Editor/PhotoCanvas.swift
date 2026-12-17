import ImageIO
import SwiftUI

struct PhotoCanvas: View {
    @Environment(LibraryStore.self) private var library
    @Environment(EditorEdits.self) private var edits
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var holding = false
    @State private var comparing = false
    @State private var split: CGFloat = 0.5
    @State private var showHint = false

    private let loaded: EditorPreview?
    private var preview: EditorPreview? {
        guard loaded?.photo == library.selectedPhoto,
              loaded?.masterEnabled == library.aiSettings.masterEnabled else { return nil }
        return loaded
    }

    init(preview: EditorPreview?, fullScreen: Bool, toggleFullScreen: @escaping () -> Void) {
        self.loaded = preview
        self.fullScreen = fullScreen
        self.toggleFullScreen = toggleFullScreen
    }

    let fullScreen: Bool
    let toggleFullScreen: () -> Void

    private var index: Int { (library.selectedIndex ?? 0) + 1 }
    private var total: Int { library.photos.count }
    private var hasPair: Bool { preview?.original != nil && preview?.processed != nil }
    private var comparisonHint: String {
        if let preview, preview.photo.processedFilename != nil {
            return "無法讀取修圖。\(preview.redo)"
        }
        if preview?.canRequestEdit == true {
            return "按「開始修姿」並確認上傳，再點選候選，拖動分隔線比較原相。"
        }
        return "請在「相片」開啟「自然修姿」，按「開始修姿」並確認上傳，即可比較候選。"
    }

    @State private var showingStatus = false

    private func badge(_ preview: EditorPreview) -> String {
        Self.badgeText(
            result: preview.result, matchesSettings: preview.matchesSettings,
            changeNotice: preview.changeNotice, holding: holding
        )
    }

    nonisolated static func badgeText(
        result: PhotoResult, matchesSettings: Bool, changeNotice: String?, holding: Bool
    ) -> String {
        if holding { return "正查看原相" }
        if case .usedOriginal(let reasons) = result, reasons.isEmpty { return "原相 · 未修姿" }
        let version = matchesSettings ? "用修圖" : "用原相"
        let status = result == .stale ? result.title : changeNotice ?? result.title
        return "\(version) · \(status)"
    }

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            ZStack {
                layers(size: size)
                    .frame(width: size.width, height: size.height)
                    .contentShape(Rectangle())
                    .simultaneousGesture(hold, isEnabled: !comparing)
                    .simultaneousGesture(drag(width: size.width))
                    .focusable()
                    .onKeyPress(.leftArrow) { adjust(forward: false); return .handled }
                    .onKeyPress(.rightArrow) { adjust(forward: true); return .handled }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("第 \(index) 張相片，共 \(total) 張")
                    .accessibilityHint(comparing ? "左邊原相，右邊修圖。向上或向下掃以移動分隔線" : "向上或向下掃以切換相片")
                    .accessibilityValue(comparing ? "分隔線位置 \(Int(split * 100))%" : "")
                    .accessibilityAdjustableAction { direction in
                        adjust(forward: direction == .increment)
                    }
                controls(wide: size.width >= 500)
            }
        }
        .background(.black)
        .clipShape(RoundedRectangle(cornerRadius: fullScreen ? 0 : Theme.Radius.card))
        .animation(Theme.Motion.fade, value: preview?.photo.id)
        .animation(reduceMotion ? Theme.Motion.fade : Theme.Motion.selection, value: comparing)
        .onChange(of: preview?.photo) { _, _ in split = 0.5 }
        .onChange(of: hasPair) { _, available in
            if !available { comparing = false }
        }
        .alert("暫時無法比較", isPresented: $showHint) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text(comparisonHint)
        }
    }

    private func adjust(forward: Bool) {
        if comparing {
            split = min(1, max(0, split + (forward ? 0.1 : -0.1)))
        } else if forward {
            library.selectNext()
        } else {
            library.selectPrevious()
        }
    }

    @ViewBuilder
    private func layers(size: CGSize) -> some View {
        if let preview {
            if let original = preview.original {
                ZStack {
                    if comparing, let processed = preview.processed, !holding {
                        PhotoSplit(original: original, processed: processed, split: $split)
                    } else {
                        photoLayer(holding ? original : preview.display ?? original, size: size)
                    }
                    LinearGradient(
                        colors: [.black.opacity(0.18), .clear, .clear, .black.opacity(0.36)],
                        startPoint: .top, endPoint: .bottom
                    )
                    .allowsHitTesting(false)
                }
            } else {
                Label("無法讀取原相，請重新加入。", systemImage: "exclamationmark.triangle")
                    .font(Theme.Typography.label)
            }
        } else {
            ProgressView("載入相片中…").tint(Theme.Accent.gold)
        }
    }

    private func photoLayer(_ image: CGImage, size: CGSize) -> some View {
        Image(decorative: image, scale: 1)
            .resizable()
            .scaledToFit()
            .frame(width: size.width, height: size.height)
            .background(.black)
    }

    private var hold: some Gesture {
        LongPressGesture(minimumDuration: 0.3)
            .sequenced(before: DragGesture(minimumDistance: 0))
            .updating($holding) { phase, state, _ in
                if case .second(true, _) = phase { state = true }
            }
    }

    private func drag(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 12)
            .onEnded { value in
                let dx = value.translation.width
                guard !comparing, !holding, abs(dx) > max(32, width * 0.08),
                      abs(dx) > abs(value.translation.height) else { return }
                if dx < 0 { library.selectNext() } else { library.selectPrevious() }
            }
    }

    private func statusDetail(_ preview: EditorPreview) -> String {
        var lines = [preview.matchesSettings ? "目前用修圖。" : "目前用原相。"]
        if let notice = preview.changeNotice { lines.append(notice) }
        if comparing { lines.append("左邊是原相，右邊是修圖。") }
        if preview.result == .stale {
            lines.append("修圖與目前設定不符。\(preview.redo)")
        } else if preview.processed == nil {
            lines.append(comparisonHint)
        }
        return lines.joined(separator: "\n")
    }

    private func controls(wide: Bool) -> some View {
        VStack {
            HStack(spacing: Theme.Space.sm) {
                if let preview, preview.original != nil {
                    let text = badge(preview)
                    Button {
                        showingStatus = true
                    } label: {
                        let version = !holding && preview.matchesSettings ? "修圖" : "原相"
                        Label(typeSize.isAccessibilitySize ? version : text, systemImage: preview.result.symbol)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(preview.result.tint)
                            .lineLimit(2)
                            .padding(.horizontal, Theme.Space.md)
                            .padding(.vertical, Theme.Space.sm)
                            .background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: Theme.Radius.element))
                            .frame(minHeight: Theme.Space.tap)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(text)
                    .accessibilityHint("查看修圖詳情")
                    .alert(preview.result.title, isPresented: $showingStatus) {
                        Button("知道了", role: .cancel) {}
                    } message: {
                        Text(statusDetail(preview))
                    }
                }
                Spacer()
                PhotoGlassButton(
                    title: fullScreen ? "關閉全螢幕" : "全螢幕檢視",
                    symbol: fullScreen ? "xmark" : "viewfinder",
                    action: toggleFullScreen
                )
                .accessibilityHint(fullScreen ? "返回相片頁" : "放大查看相片及比較修圖")
                .keyboardShortcut(fullScreen ? .cancelAction : KeyboardShortcut("f", modifiers: [.control, .command]))
            }
            Spacer()
            HStack(spacing: 0) {
                Text(comparing ? "左原相 · 右修圖" : String(format: "%02d / %02d", index, total))
                    .font(Theme.Typography.label.monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .shadow(color: .black, radius: 3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityHidden(true)
                Button {
                    if hasPair {
                        split = 0.5
                        comparing.toggle()
                    } else {
                        showHint = true
                    }
                } label: {
                    HStack(spacing: Theme.Space.xs) {
                        Image(systemName: "rectangle.split.2x1")
                        if !typeSize.isAccessibilitySize {
                            Text(comparing ? "結束比較" : "比較原相")
                        }
                    }
                    .font(.footnote.weight(.medium))
                    .padding(.horizontal, Theme.Space.md)
                    .frame(minWidth: Theme.Space.tap, minHeight: wide ? 40 : 34)
                    .photoGlass()
                    .frame(minHeight: Theme.Space.tap)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(comparing ? "結束比較" : "比較原相")
                .accessibilityHint(comparing ? "返回相片預覽" : hasPair ? "左邊是原相，右邊是修圖" : "查看如何修姿及比較")
                .disabled(preview?.original == nil)
                .keyboardShortcut("b", modifiers: .command)
                Group {
                    if fullScreen {
                        Color.clear.frame(width: 44, height: 44)
                    } else {
                        PhotoGlassButton(title: "移除這張相片", symbol: "trash") {
                            library.removeSelected()
                            edits.record()
                        }
                        .keyboardShortcut(.delete, modifiers: .command)
                        .accessibilityHint("移除後可以復原")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .padding(wide ? Theme.Space.gutter : Theme.Space.sm)
    }
}

/// Expansion can change the aspect ratio. Keep both images intact and limit
/// the draggable seam to the region where both fitted images have pixels.
struct PhotoSplit: View {
    let original: CGImage
    let processed: CGImage
    @Binding var split: CGFloat

    nonisolated static func bounds(original: CGSize, processed: CGSize, in size: CGSize) -> CGRect {
        guard size.width > 0, size.height > 0, original.width > 0, original.height > 0,
              processed.width > 0, processed.height > 0 else { return .zero }
        func fit(_ image: CGSize) -> CGRect {
            let scale = min(size.width / image.width, size.height / image.height)
            let width = image.width * scale
            let height = image.height * scale
            return CGRect(x: (size.width - width) / 2, y: (size.height - height) / 2, width: width, height: height)
        }
        return fit(original).intersection(fit(processed))
    }

    nonisolated static func fraction(at x: CGFloat, in rect: CGRect) -> CGFloat {
        guard rect.width > 0 else { return 0.5 }
        return min(1, max(0, (x - rect.minX) / rect.width))
    }

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let rect = Self.bounds(original: CGSize(width: original.width, height: original.height),
                                   processed: CGSize(width: processed.width, height: processed.height), in: size)
            let offset = rect.width * split
            let maskWidth = split <= 0 ? 0 : split >= 1 ? size.width : rect.minX + offset
            let handle = min(36, rect.width, rect.height)
            ZStack {
                layer(processed, size: size)
                layer(original, size: size)
                    .mask(alignment: .leading) { Rectangle().frame(width: maskWidth) }
                ZStack {
                    Rectangle()
                        .fill(.white)
                        .frame(width: 2, height: rect.height)
                        .shadow(color: .black, radius: 2)
                        .position(x: offset, y: rect.height / 2)
                    Image(systemName: "arrow.left.and.right")
                        .font(.callout.bold())
                        .frame(width: handle, height: handle)
                        .photoGlass()
                        .position(x: min(rect.width - handle / 2, max(handle / 2, offset)), y: rect.height / 2)
                }
                .frame(width: rect.width, height: rect.height)
                .clipped()
                .position(x: rect.midX, y: rect.midY)
            }
            .contentShape(Rectangle())
            .simultaneousGesture(DragGesture(minimumDistance: 5).onChanged { value in
                guard rect.contains(value.startLocation),
                      abs(value.translation.width) > abs(value.translation.height) else { return }
                split = Self.fraction(at: value.location.x, in: rect)
            })
        }
    }

    private func layer(_ image: CGImage, size: CGSize) -> some View {
        Image(decorative: image, scale: 1)
            .resizable()
            .scaledToFit()
            .frame(width: size.width, height: size.height)
            .background(.black)
    }
}

/// Read only the displayed pair, directly from disk. A temporary candidate must
/// never enter the library thumbnail cache or be identified as a saved edit.
struct PoseComparison: View {
    let photo: Photo
    let candidateURL: URL?
    var onReady: () -> Void = {}
    @Environment(LibraryStore.self) private var library
    @State private var pair: (original: CGImage, edit: CGImage)?
    @State private var failed = false
    @State private var split: CGFloat = 0.5

    var body: some View {
        if !library.photos.contains(photo) {
            Label("相片或設定已更改，請返回相片頁查看最新版本。", systemImage: "exclamationmark.triangle")
        } else if let pair {
            let ratio = CGFloat(pair.original.width) / CGFloat(pair.original.height)
            PhotoSplit(original: pair.original, processed: pair.edit, split: $split)
                .aspectRatio(max(0.75, ratio), contentMode: .fit)
                .frame(maxHeight: 560)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card))
                .focusable()
                .onKeyPress(.leftArrow) { adjust(-0.1); return .handled }
                .onKeyPress(.rightArrow) { adjust(0.1); return .handled }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("左邊原相，右邊修圖")
                .accessibilityValue("分隔線位置 \(Int((split * 100).rounded()))%")
                .accessibilityAdjustableAction { adjust($0 == .increment ? 0.1 : -0.1) }
            Text("左邊原相 · 右邊修圖，拖動分隔線比較")
                .font(Theme.Typography.body)
                .foregroundStyle(Theme.Text.secondary)
        } else if failed {
            Label("無法載入比較，請返回相片頁重新檢查。", systemImage: "exclamationmark.triangle")
        } else {
            ProgressView("正在載入比較…")
                .frame(minHeight: 180)
                .task {
                    let storage = library.storage
                    let original = storage.originalURL(for: photo.originalFilename)
                    let edited = candidateURL ?? photo.processedFilename.map { storage.processedURL(for: $0) }
                    let images = await Task.detached(priority: .userInitiated) { () -> (CGImage, CGImage)? in
                        guard let edited, let left = Self.preview(original), let right = Self.preview(edited) else { return nil }
                        return (left, right)
                    }.value
                    guard !Task.isCancelled else { return }
                    pair = images
                    failed = images == nil
                    if images != nil { onReady() }
                }
        }
    }

    private func adjust(_ delta: CGFloat) {
        split = min(1, max(0, split + delta))
    }

    nonisolated private static func preview(_ url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 2048
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
