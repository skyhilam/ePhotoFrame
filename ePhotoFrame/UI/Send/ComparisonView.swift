import SwiftUI

/// Local version status shared with the editor canvas.
enum PhotoResult: Equatable {
    case enhanced, reusedCached, stale
    case usedOriginal([EnhancementSkipReason])
    case failed(String)

    var title: String {
        switch self {
        case .enhanced, .reusedCached: "符合目前設定"
        case .stale: "舊修圖，未套用"
        case .failed(let detail): detail
        case .usedOriginal(let reasons):
            reasons.isEmpty ? "原相" : reasons.map(\.explanation).joined(separator: "、")
        }
    }
}

extension EnhancementSkipReason {
    var explanation: String {
        switch self {
        case .masterDisabled: "自然修姿已關閉"
        case .allOptionsDisabled: "這張相片未開啟修姿"
        case .alreadyFourByThree: "這項舊設定不適用於修姿"
        case .noPersonDetected: "未偵測到人物"
        case .multiplePeople: "偵測到多人，目前只支援單人相片"
        case .faceUnclear: "無法確認頭面位置，請選頭面清晰的單人相片"
        case .noEditableBody: "看不清人物姿勢，請選身體和關節較清晰的相片"
        case .detectionUnavailable: "本機無法辨識這張相片，請稍後再試"
        }
    }
}

struct ComparisonView: View {
    let plan: SendPlan
    @Environment(LibraryStore.self) private var library
    @State private var preview: EditorPreview?

    // Photo equality includes the options, file names and processed fingerprint.
    private struct Request: Equatable {
        let photo: Photo
        let enabled: Bool
    }

    var body: some View {
        let photos = plan.reviewPhotos
        let index = plan.reviewIndex
        if photos.indices.contains(index) {
            let saved = photos[index]
            let current = library.photos.first { $0.id == saved.id && $0.originalFilename == saved.originalFilename }
            if let current {
                comparisonPage(Request(photo: current, enabled: library.aiSettings.masterEnabled),
                               index: index, total: photos.count)
            } else {
                Label("相片已移除，請關閉後重新傳送。", systemImage: "exclamationmark.triangle")
            }
        }
    }

    static func selectionTitle(for plan: SendPlan, photoID: UUID) -> String {
        "目前用：\(plan.resultTitle(for: photoID))"
    }

    static func staleWarning(selected: Bool) -> String {
        selected
            ? "舊修圖與目前設定不符，已明確選用「用舊修圖」傳送。"
            : "\(PhotoResult.stale.title)：舊修圖與目前設定不符，只有選「用舊修圖」才會傳送。"
    }

    static func staleMessage(selected: Bool, preview: EditorPreview) -> String {
        "\(staleWarning(selected: selected))\n\(preview.redo)"
    }

    private func comparisonPage(_ request: Request, index: Int, total: Int) -> some View {
        let last = index == total - 1
        let id = request.photo.id
        return VStack(spacing: Theme.Space.gutter) {
            Text("比較修圖 · \(index + 1) / \(total)")
                .font(Theme.Typography.title.monospacedDigit())
                .accessibilityAddTraits(.isHeader)
            if let preview, preview.photo == request.photo, preview.masterEnabled == request.enabled {
                let available = preview.original != nil && preview.processed != nil
                let selected = plan.usesEdit(id)
                let result = plan.results[id] ?? preview.result
                VStack(spacing: Theme.Space.xs) {
                    Label(Self.selectionTitle(for: plan, photoID: id), systemImage: selected ? "checkmark.circle.fill" : "photo")
                        .font(Theme.Typography.action)
                        .foregroundStyle(selected ? Theme.Accent.gold : Theme.Text.primary)
                    if result == .enhanced || result == .reusedCached {
                        Text(selected ? "修圖\(result.title)。" : "已有\(result.title)的修圖，目前已改選原相。")
                            .font(Theme.Typography.body)
                            .foregroundStyle(Theme.Text.secondary)
                    } else if result == .stale {
                        Label(Self.staleWarning(selected: selected), systemImage: "clock.badge.exclamationmark")
                            .font(Theme.Typography.body)
                            .foregroundStyle(Theme.Status.warning)
                        Text(preview.redo)
                            .font(Theme.Typography.body)
                            .foregroundStyle(Theme.Text.secondary)
                    }
                    if let notice = preview.changeNotice {
                        Text(notice).font(Theme.Typography.body)
                    }
                }
                .padding(Theme.Space.md)
                .frame(maxWidth: .infinity)
                .galleryPanel()
                .accessibilityElement(children: .combine)
                if let original = preview.original, let processed = preview.processed {
                    ComparisonSlider(original: original, processed: processed)
                        .id(request.photo)
                    GallerySegments {
                        GallerySegment(title: "用原相", selected: !selected) {
                            plan.selectEdit(false, for: id)
                        }
                        GallerySegment(title: result == .stale ? "用舊修圖" : "用修圖", selected: selected) {
                            plan.selectEdit(true, for: id)
                        }
                    }
                } else if preview.original == nil {
                    Text("無法讀取原相，請返回並重新加入相片。")
                } else {
                    Text("無法讀取修圖，可改用原相繼續。")
                }
                Button {
                    guard plan.reviewIndex == index else { return }
                    if !available { plan.selectEdit(false, for: id) }
                    if last { plan.chooseDestination() } else { plan.reviewIndex = index + 1 }
                } label: {
                    let next = last ? "確認並選擇目的地" : "下一張"
                    Label(available ? next : "這張改用原相並繼續", systemImage: last ? "checkmark" : "arrow.right")
                }
                .buttonStyle(GoldButtonStyle())
                .disabled(preview.original == nil)
                .opacity(preview.original == nil ? 0.55 : 1)
                .keyboardShortcut(.rightArrow, modifiers: .command)
            } else {
                ProgressView("正在核對相片版本…")
                    .frame(minHeight: 160)
            }
            if index > 0 {
                Button("上一張", systemImage: "arrow.left") { plan.reviewIndex = index - 1 }
                    .frame(minHeight: Theme.Space.tap)
                    .keyboardShortcut(.leftArrow, modifiers: .command)
            }
            Button("返回選擇版本") { plan.returnToVersions() }
                .frame(minHeight: Theme.Space.tap)
        }
        .task(id: request) {
            let loaded = await EditorPreview.load(request.photo, masterEnabled: request.enabled, storage: library.storage)
            guard !Task.isCancelled else { return }
            plan.acceptPreview(loaded)
            preview = loaded
        }
    }
}

/// Read-only comparison of the exact local result, with no version selection.
extension ComparisonView {
    struct Local: View {
        let photo: Photo
        @Environment(LibraryStore.self) private var library
        @State private var preview: EditorPreview?

        static let staleWarning = "\(PhotoResult.stale.title)：修圖與目前設定不符。"

        static func staleMessage(for preview: EditorPreview) -> String {
            "\(staleWarning)\n\(preview.redo)"
        }

        var body: some View {
            let enabled = library.aiSettings.masterEnabled
            VStack(spacing: Theme.Space.gutter) {
                if !library.photos.contains(photo) {
                    Label("相片或設定已更改，請返回相片頁查看最新版本。", systemImage: "exclamationmark.triangle")
                } else if let preview, preview.masterEnabled == enabled {
                    if let original = preview.original, let processed = preview.processed {
                        ComparisonSlider(original: original, processed: processed)
                        if let notice = preview.changeNotice { Text(notice) }
                        if !preview.matchesSettings {
                            VStack(spacing: Theme.Space.xs) {
                                Label(Self.staleWarning, systemImage: "exclamationmark.triangle")
                                    .foregroundStyle(Theme.Status.warning)
                                Text(preview.redo)
                                    .font(Theme.Typography.body)
                                    .foregroundStyle(Theme.Text.secondary)
                            }
                            .accessibilityElement(children: .combine)
                        }
                    } else {
                        Label("未能讀取相片，請返回相片頁檢查檔案。", systemImage: "exclamationmark.triangle")
                    }
                } else {
                    ProgressView("正在載入比較…")
                }
            }
            .task(id: enabled) {
                let loaded = await EditorPreview.load(photo, masterEnabled: enabled, storage: library.storage)
                guard !Task.isCancelled else { return }
                preview = loaded
            }
        }
    }
}

private struct ComparisonSlider: View {
    let original: CGImage
    let processed: CGImage
    @State private var split: CGFloat = 0.5

    var body: some View {
        PhotoSplit(original: original, processed: processed, split: $split)
            .aspectRatio(max(0.75, CGFloat(original.width) / CGFloat(original.height)), contentMode: .fit)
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
    }

    private func adjust(_ delta: CGFloat) { split = min(1, max(0, split + delta)) }
}
