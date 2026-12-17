import SwiftUI

struct CandidateReviewView: View {
    let session: EnhanceSession
    let photo: Photo
    let set: PoseCandidateSet
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var loadedID: UUID?
    @State private var confirmingOriginal = false

    var body: some View {
        VStack(spacing: Theme.Space.md) {
            Text("\(session.position) · \(set.intent.title)")
                .font(Theme.Typography.label.monospacedDigit())
                .foregroundStyle(Theme.Text.secondary)
            Text("比較及選用").font(Theme.Typography.status).accessibilityAddTraits(.isHeader)
            if let message = set.singleRemainingMessage {
                Label(message, systemImage: "info.circle").foregroundStyle(Theme.Status.warning)
            }
            choices
            if let id = session.selectedID {
                PoseComparison(
                    photo: photo,
                    candidateURL: session.candidateStore.fullResolutionURL(runID: set.runID, candidateID: id)
                ) { loadedID = id }
                .id(id)
            } else {
                Text("點選候選來比較，按「選用這張」才會儲存。")
                    .foregroundStyle(Theme.Text.secondary)
            }
            explanation
            Button("選用這張", systemImage: "checkmark.circle") { session.adoptSelected() }
                .buttonStyle(GoldButtonStyle())
                .disabled(loadedID == nil || loadedID != session.selectedID)
                .opacity(loadedID == nil || loadedID != session.selectedID ? 0.45 : 1)
                .keyboardShortcut(.return, modifiers: .command)
            Button { confirmingOriginal = true } label: {
                Label("保留原相", systemImage: "photo")
                    .frame(maxWidth: .infinity, minHeight: Theme.Space.tap)
            }
            .buttonStyle(.bordered)
            .confirmationDialog("放棄這張相片的所有候選？", isPresented: $confirmingOriginal, titleVisibility: .visible) {
                Button("保留原相", role: .destructive) { session.keepOriginal() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("已有版本會保留。其餘相片會繼續按已同意的安排處理。")
            }
            if session.uploads.count > 1 {
                Button("稍後再看 · 返回批次進度") { session.pauseReview() }
                    .frame(minHeight: Theme.Space.tap)
            }
        }
        .font(Theme.Typography.body)
        .onAppear {
            let summary = set.singleRemainingMessage ?? "有 \(set.remainingCount) 張候選，尚未選用。"
            AccessibilityNotification.Announcement("\(session.position)，\(summary)").post()
        }
    }

    private var choices: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: Theme.Space.sm))
            : AnyLayout(HStackLayout(alignment: .top, spacing: Theme.Space.sm))
        return layout {
            choice(nil)
            ForEach(set.candidates, id: \.id) { candidate in choice(candidate) }
        }
    }

    private func choice(_ candidate: PoseCandidate?) -> some View {
        let selected = candidate != nil && candidate?.id == session.selectedID
        let title = candidate.map { "候選 \($0.proposalIndex + 1)" } ?? "原相"
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.element)
        return Button {
            loadedID = nil
            session.select(candidate?.id)
        } label: {
            VStack(spacing: Theme.Space.xs) {
                PoseThumbnail(source: candidate.map { .candidate($0.thumbnail) } ?? .original(photo))
                    .frame(height: typeSize.isAccessibilitySize ? 160 : 124)
                    .clipShape(shape)
                HStack(spacing: Theme.Space.xs) {
                    if selected { Image(systemName: "checkmark.circle.fill") }
                    Text(title)
                }
                .font(Theme.Typography.label)
                if candidate?.isRecommended == true {
                    Label("推薦", systemImage: "star.fill")
                        .font(Theme.Typography.detail).foregroundStyle(Theme.Accent.gold)
                }
            }
            .foregroundStyle(selected ? Theme.Accent.gold : Theme.Text.primary)
            .padding(Theme.Space.xs)
            .background(selected ? Theme.Surface.selectedOption : Theme.Surface.card, in: shape)
            .overlay { shape.strokeBorder(selected ? Theme.Accent.gold : Theme.Surface.border, lineWidth: selected ? 2 : 1) }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title + (candidate?.isRecommended == true ? "，推薦" : ""))
        .accessibilityHint(candidate == nil ? "清除選取" : "選取並比較原相，尚未儲存")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .disabled(selected || (candidate == nil && session.selectedID == nil))
    }

    private var explanation: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            if let recommended = set.candidates.first(where: \.isRecommended) {
                Label("自動檢查 · 推薦候選 \(recommended.proposalIndex + 1)", systemImage: "star")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Accent.gold)
                Text(reason(recommended) + "推薦只供參考，請親自核對。")
            }
            if !set.rejectedCandidates.isEmpty {
                Divider()
                Text(set.rejectionSummary).foregroundStyle(Theme.Text.secondary)
            }
        }
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Theme.Space.gutter)
        .galleryPanel()
    }

    private func reason(_ candidate: PoseCandidate) -> String {
        let body = candidate.fidelityReport.metrics.body
        if let before = body.postureOriginalShoulderTiltDegrees,
           let after = body.postureCandidateShoulderTiltDegrees, abs(after) < abs(before) {
            return "肩線較原相平穩，樣貌和表情通過檢查。"
        }
        if body.arrangeHasObservableTarget, let achievement = body.arrangeAchievement, achievement > 0 {
            return "姿勢更接近預計的擺位，支撐位置通過檢查。"
        }
        return set.remainingCount > 1
            ? "綜合姿勢改善、樣貌及場景的檢查結果，這張排在首位。"
            : "姿勢有變化，樣貌、身形和場景通過檢查。"
    }
}

/// Keep the full frame visible in every slot. Only originals use the library
/// cache. The candidate thumbnail belongs to the current review alone.
struct PoseThumbnail: View {
    enum Source {
        case original(Photo)
        case candidate(CGImage?)
    }

    let source: Source
    @Environment(LibraryStore.self) private var library
    @State private var original: CGImage?
    @State private var failed = false

    var body: some View {
        Color.black.overlay {
            switch source {
            case .candidate(let image):
                fitted(image)
            case .original(let photo):
                if original != nil || failed {
                    fitted(original)
                } else {
                    ProgressView().tint(Theme.Accent.gold)
                        .task {
                            let image = await EditorPreview.thumbnail(
                                photo, showCurrentEdit: false, storage: library.storage
                            )
                            guard !Task.isCancelled else { return }
                            original = image
                            failed = image == nil
                        }
                }
            }
        }
    }

    @ViewBuilder private func fitted(_ image: CGImage?) -> some View {
        if let image {
            Image(decorative: image, scale: 1).resizable().scaledToFit()
        } else {
            Image(systemName: "exclamationmark.triangle")
                .accessibilityLabel("無法載入縮圖")
        }
    }
}
