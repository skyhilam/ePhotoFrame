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

    let preview: EditorPreview?
    let fullScreen: Bool
    let toggleFullScreen: () -> Void

    private var index: Int { (library.selectedIndex ?? 0) + 1 }
    private var total: Int { library.photos.count }
    private var hasPair: Bool { preview?.original != nil && preview?.processed != nil }
    private var canEnhance: Bool {
        library.aiSettings.masterEnabled && library.selectedPhoto?.options.hasAnyEnabled == true
    }

    private var badge: String {
        if holding { return "原相" }
        if comparing { return preview?.matchesSettings == true ? "原相 ／ 修圖後" : "原相 ／ 上次修圖" }
        return preview?.matchesSettings == true ? "AI 預覽" : "原相"
    }

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            ZStack {
                layers(size: size)
                    .frame(width: size.width, height: size.height)
                    .contentShape(Rectangle())
                    .simultaneousGesture(hold)
                    .simultaneousGesture(drag(width: size.width))
                    .focusable()
                    .onKeyPress(.leftArrow) { adjust(forward: false); return .handled }
                    .onKeyPress(.rightArrow) { adjust(forward: true); return .handled }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("第 \(index) 張相片，共 \(total) 張")
                    .accessibilityHint(comparing ? "向上或向下掃以移動分隔線" : "向上或向下掃以切換相片")
                    .accessibilityValue(comparing ? "原相佔 \(Int(split * 100))%" : "")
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
        .onChange(of: hasPair) { _, available in
            if !available { comparing = false }
        }
        .alert(canEnhance ? "未修圖，傳送時處理" : "將直接傳送原相", isPresented: $showHint) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text(
                canEnhance
                    ? "你同意經第三方代理（\(GeminiImageClient.proxyHost)）將相片與 API Key 轉交 Google 後才會修圖，完成後即可比較。"
                    : "開啟 AI 自動修圖後，可在傳送時選擇修圖或直接傳原相。"
            )
        }
    }

    private func adjust(forward: Bool) {
        if comparing {
            split = min(0.95, max(0.05, split + (forward ? 0.1 : -0.1)))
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
                        photoLayer(processed, size: size)
                        photoLayer(original, size: size)
                            .mask(alignment: .leading) { Rectangle().frame(width: size.width * split) }
                        divider(height: size.height)
                            .position(x: size.width * split, y: size.height / 2)
                    } else {
                        photoLayer(holding ? original : preview.display ?? original, size: size)
                    }
                    LinearGradient(
                        colors: [.black.opacity(0.18), .clear, .clear, .black.opacity(0.36)],
                        startPoint: .top, endPoint: .bottom
                    )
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

    private func divider(height: CGFloat) -> some View {
        Rectangle()
            .fill(.white)
            .frame(width: 2, height: height)
            .overlay {
                Image(systemName: "arrow.left.and.right")
                    .font(.callout.bold())
                    .frame(width: 40, height: 40)
                    .photoGlass()
            }
            .shadow(color: .black.opacity(0.5), radius: 2)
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
            .onChanged { value in
                if comparing && !holding && abs(value.translation.width) > abs(value.translation.height) {
                    split = min(0.95, max(0.05, value.location.x / max(width, 1)))
                }
            }
            .onEnded { value in
                let dx = value.translation.width
                guard !comparing, !holding, abs(dx) > max(32, width * 0.08),
                      abs(dx) > abs(value.translation.height) else { return }
                if dx < 0 { library.selectNext() } else { library.selectPrevious() }
            }
    }

    private func controls(wide: Bool) -> some View {
        VStack {
            HStack(spacing: Theme.Space.sm) {
                if let preview, preview.original != nil {
                    HStack(spacing: Theme.Space.xs) {
                        if (preview.matchesSettings || comparing) && !holding {
                            Image(systemName: "sparkles").foregroundStyle(Theme.Accent.gold)
                                .accessibilityHidden(true)
                        }
                        Text(badge)
                    }
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, Theme.Space.md)
                    .padding(.vertical, Theme.Space.sm)
                    .photoGlass()
                }
                Spacer()
                PhotoGlassButton(
                    title: fullScreen ? "關閉全螢幕" : "全螢幕檢視",
                    symbol: fullScreen ? "xmark" : "viewfinder",
                    action: toggleFullScreen
                )
                .keyboardShortcut(fullScreen ? .cancelAction : KeyboardShortcut("f", modifiers: [.control, .command]))
            }
            Spacer()
            HStack(spacing: 0) {
                Text(String(format: "%02d / %02d", index, total))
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
                    .frame(minHeight: wide ? 40 : 34)
                    .photoGlass()
                    .frame(minHeight: Theme.Space.tap)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(comparing ? "結束比較" : "比較原相")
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
