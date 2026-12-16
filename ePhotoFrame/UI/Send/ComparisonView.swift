import SwiftUI

struct ComparisonView: View {
    let plan: SendPlan
    @Environment(LibraryStore.self) private var library
    @State private var preview: EditorPreview?
    @State private var split: CGFloat = 0.5

    var body: some View {
        let photos = plan.reviewPhotos
        let index = plan.reviewIndex
        if photos.indices.contains(index) {
            comparisonPage(photos[index], index: index, total: photos.count)
        }
    }

    private func comparisonPage(_ photo: Photo, index: Int, total: Int) -> some View {
        let last = index == total - 1
        return VStack(spacing: Theme.Space.gutter) {
            Text("比較修圖 · \(index + 1) / \(total)")
                .font(Theme.Typography.title.monospacedDigit())
                .accessibilityAddTraits(.isHeader)
            if plan.usingExistingEdits {
                Text("這些修圖可能來自早前的設定。")
                    .font(.subheadline)
                    .foregroundStyle(Theme.Text.secondary)
            }
            if let preview, preview.photo.id == photo.id {
                if let original = preview.original, let processed = preview.processed {
                    comparison(original, processed)
                    Text("左右拖動分隔線，比較左邊原相和右邊修圖。")
                        .font(.subheadline)
                        .foregroundStyle(Theme.Text.secondary)
                    GallerySegments {
                        GallerySegment(title: "用原相", selected: plan.originals.contains(photo.id)) {
                            plan.originals.insert(photo.id)
                        }
                        GallerySegment(title: "用修圖", selected: !plan.originals.contains(photo.id)) {
                            plan.originals.remove(photo.id)
                        }
                    }
                } else {
                    Label("未能顯示比較預覽。請確認本機檔案，或選擇原相繼續。", systemImage: "exclamationmark.triangle")
                }
                let available = preview.original != nil && preview.processed != nil
                Button {
                    guard plan.reviewIndex == index else { return }
                    if !available { plan.originals.insert(photo.id) }
                    if last { plan.chooseDestination() } else { plan.reviewIndex = index + 1 }
                } label: {
                    let next = last ? "確認並選擇目的地" : "下一張"
                    Label(available ? next : "這張改用原相並繼續", systemImage: last ? "checkmark" : "arrow.right")
                }
                .buttonStyle(GoldButtonStyle())
                .keyboardShortcut(.rightArrow, modifiers: .command)
            } else {
                ProgressView("正在載入預覽…")
                    .frame(minHeight: 160)
            }
            if index > 0 {
                Button("上一張", systemImage: "arrow.left") { plan.reviewIndex = index - 1 }
                    .frame(minHeight: Theme.Space.tap)
                    .keyboardShortcut(.leftArrow, modifiers: .command)
            }
        }
        .task(id: photo.id) {
            split = 0.5
            let result = await EditorPreview.load(photo, masterEnabled: false, storage: library.storage)
            guard !Task.isCancelled else { return }
            preview = result
        }
    }

    private func comparison(_ original: CGImage, _ processed: CGImage) -> some View {
        GeometryReader { proxy in
            let size = proxy.size
            ZStack {
                layer(processed, size: size)
                layer(original, size: size)
                    .mask(alignment: .leading) { Rectangle().frame(width: size.width * split) }
                Rectangle()
                    .fill(.white)
                    .frame(width: 2)
                    .overlay {
                        Image(systemName: "arrow.left.and.right")
                            .frame(width: 40, height: 40)
                            .photoGlass()
                    }
                    .position(x: size.width * split, y: size.height / 2)
            }
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card))
            .contentShape(Rectangle())
            .simultaneousGesture(DragGesture(minimumDistance: 5).onChanged { drag in
                if abs(drag.translation.width) > abs(drag.translation.height) {
                    split = min(1, max(0, drag.location.x / max(1, size.width)))
                }
            })
            .focusable()
            .onKeyPress(.leftArrow) { adjust(-0.1); return .handled }
            .onKeyPress(.rightArrow) { adjust(0.1); return .handled }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("原相與修圖分隔線")
            .accessibilityValue("原相佔 \(Int((split * 100).rounded()))%")
            .accessibilityAdjustableAction { adjust($0 == .increment ? 0.1 : -0.1) }
        }
        .aspectRatio(4 / 3, contentMode: .fit)
    }

    private func adjust(_ delta: CGFloat) { split = min(1, max(0, split + delta)) }

    private func layer(_ image: CGImage, size: CGSize) -> some View {
        Image(decorative: image, scale: 1)
            .resizable()
            .scaledToFit()
            .frame(width: size.width, height: size.height)
            .background(.black)
    }
}
