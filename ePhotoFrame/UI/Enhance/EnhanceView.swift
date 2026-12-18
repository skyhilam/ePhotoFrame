import SwiftUI

struct EnhanceView: View {
    let session: EnhanceSession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.scenePhase) private var scenePhase
    @Environment(LibraryStore.self) private var library
    @Environment(EditorEdits.self) private var edits
    @State private var comparison: Photo?
    @State private var confirmingDiscard = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: Theme.Space.lg) {
                    if let notice = session.notice {
                        Label(notice, systemImage: "info.circle").foregroundStyle(Theme.Status.warning)
                    }
                    content
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: session.phase == .review ? 680 : 540)
                .padding(Theme.Space.gutter)
                .frame(maxWidth: .infinity)
            }
            .id(session.phase)
            .scrollBounceBehavior(.basedOnSize)
            .defaultScrollAnchor(.center, for: .alignment)
            .background(GalleryBackground())
            .navigationTitle("自然修姿")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if session.phase == .review || session.phase == .paused {
                        Button("全部放棄") { confirmingDiscard = true }
                            .keyboardShortcut(.cancelAction)
                            .confirmationDialog("放棄所有未選用的候選並停止修姿？",
                                                isPresented: $confirmingDiscard, titleVisibility: .visible) {
                                Button("全部放棄", role: .destructive) { session.discardAll() }
                                Button("取消", role: .cancel) {}
                            } message: {
                                Text("已選用的版本會保留，已送出的請求仍可能收費。")
                            }
                    } else if session.phase != .processing && session.phase != .saving {
                        Button(session.phase == .completed ? "關閉" : "取消") {
                            session.discardAll()
                            dismiss()
                        }
                        .keyboardShortcut(.cancelAction)
                    }
                }
            }
            .navigationDestination(item: $comparison) { photo in
                ScrollView {
                    VStack(spacing: Theme.Space.md) {
                        PoseComparison(photo: photo, candidateURL: nil)
                    }
                    .frame(maxWidth: 680)
                    .padding(Theme.Space.gutter)
                    .frame(maxWidth: .infinity)
                }
                .defaultScrollAnchor(.center, for: .alignment)
                .background(GalleryBackground())
                .navigationTitle("比較原相")
                .navigationBarTitleDisplayMode(.inline)
            }
        }
        .foregroundStyle(Theme.Text.primary)
        .tint(Theme.Accent.gold)
        .interactiveDismissDisabled(session.phase == .processing || session.review != nil)
        .task(id: session.phase) { await session.run() }
        .onChange(of: library.photos) { session.checkReview() }
        .onChange(of: library.aiSettings.masterEnabled) { session.checkReview() }
        .onChange(of: scenePhase) { if scenePhase == .active { session.checkReview() } }
        .onDisappear { session.discardAll() }
    }

    @ViewBuilder private var content: some View {
        switch session.phase {
        case .checking:
            heading("正在本機檢查", symbol: "photo.stack")
            progress("已檢查 \(session.checked)／\(session.photos.count) 張",
                     done: Double(session.checked), total: session.photos.count)
            Text("核對已有版本，檢查人物、面部及姿勢是否清晰。不會上傳或收費。")
                .foregroundStyle(Theme.Text.secondary)
        case .missingKey:
            heading("設定修姿用的 Key", symbol: "key")
            Text("有 \(session.uploads.count) 張相片需要使用 Gemini。儲存後仍須確認上傳。傳送及輪播毋須設定 Key。")
            KeyEditor(store: session.keys, onSave: session.keySaved)
                .multilineTextAlignment(.leading)
            resultList
        case .consent:
            if let route = session.route { consent(route) }
        case .processing:
            if let upload = session.current { processing(upload) }
        case .review:
            if let set = session.review, let photo = session.current?.photo {
                CandidateReviewView(session: session, photo: photo, set: set).id(set.runID)
            }
        case .paused:
            heading("批次未完成", symbol: "pause.circle")
            Text("\(session.position) 尚待選用。返回比較並決定後才會繼續上傳。關閉會清除未選用的候選。")
            if let photo = session.current?.photo { thumbnail(photo, width: 160) }
            Button("返回比較", systemImage: "rectangle.split.2x1", action: session.returnToReview)
                .buttonStyle(GoldButtonStyle())
            resultList
        case .saving:
            heading("正在儲存選用的相片", symbol: "square.and.arrow.down")
            ProgressView().tint(Theme.Accent.gold)
        case .issue:
            if let issue = session.issue { problem(issue) }
        case .completed:
            results
        }
    }

    private func heading(_ title: String, symbol: String, tint: Color = Theme.Accent.gold) -> some View {
        VStack(spacing: Theme.Space.sm) {
            Image(systemName: symbol).font(.largeTitle).foregroundStyle(tint).accessibilityHidden(true)
            Text(title).font(Theme.Typography.status).accessibilityAddTraits(.isHeader)
        }
        .onAppear { AccessibilityNotification.Announcement(title).post() }
    }

    @ViewBuilder private func consent(_ route: GeminiRoute) -> some View {
        let copy = RouteCopy(route: route)
        let count = session.requestCount
        let guided = session.uploads.contains { $0.plan.uploads.contains(where: \.includesGuideSkeleton) }
        heading("確認上傳 \(session.uploads.count) 張相片？", symbol: "hand.raised")
        VStack(spacing: Theme.Space.xs) {
            Text("合共最多 \(count) 次請求")
                .font(Theme.Typography.title.monospacedDigit()).foregroundStyle(Theme.Accent.gold)
            Text("可能收費，失敗不會自動重試。")
        }
        ForEach(PoseIntent.allCases) { intent in
            let group = session.uploads.filter { $0.plan.intent == intent }
            if let plan = group.first?.plan { modeCard(intent, group: group, plan: plan) }
        }
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            Label("上傳內容", systemImage: "square.and.arrow.up").font(Theme.Typography.action)
            Label("原相送去分析", systemImage: "1.circle")
            Label(guided ? "原相送去修圖，「優化擺姿」會加上姿勢引導圖" : "原相送去修圖", systemImage: "2.circle")
            Label("原相連修圖結果送去檢查", systemImage: "3.circle")
            Divider()
            Label("收件方 · \(copy.modeName)", systemImage: "network").font(Theme.Typography.action)
            Text(copy.uploadDetails)
            HostCheck(route: route)
        }
        .font(Theme.Typography.body)
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Theme.Space.gutter)
        .galleryPanel()
        if !session.results.isEmpty {
            Text("以下相片不會在今次上傳，另計 0 次請求。").font(Theme.Typography.label)
            resultList
        }
        Text("候選只暫存於本機，選用後才會另存。原相會保留。")
            .font(Theme.Typography.body).foregroundStyle(Theme.Text.secondary)
        Button("同意上傳並最多 \(count) 次請求") { session.consent(to: route) }
            .buttonStyle(GoldButtonStyle())
            .accessibilityHint("同意經\(copy.modeName)上傳列出的資料和 API Key，可能收費。")
    }

    private func modeCard(_ intent: PoseIntent, group: [EnhanceSession.Upload], plan: PosePreflight) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Label("\(intent.title) · \(group.count) 張", systemImage: intent.systemImageName)
                .font(Theme.Typography.action).accessibilityAddTraits(.isHeader)
            Text(intent.subtitle).foregroundStyle(Theme.Text.secondary)
            Text("每張預計 \(plan.candidateCount) 張候選 · 最多 \(plan.maxRequests) 次請求")
                .font(Theme.Typography.label.monospacedDigit())
            ScrollView(.horizontal) {
                LazyHStack(spacing: Theme.Space.sm) {
                    ForEach(group) { upload in thumbnail(upload.photo, width: 88) }
                }
            }
            .frame(height: 66)
            .scrollBounceBehavior(.basedOnSize)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("以\(intent.title)處理的 \(group.count) 張原相")
        }
        .font(Theme.Typography.body)
        .multilineTextAlignment(.leading)
        .padding(Theme.Space.gutter)
        .galleryPanel()
    }

    private func thumbnail(_ photo: Photo, width: CGFloat) -> some View {
        PoseThumbnail(source: .original(photo))
            .id(photo.id)
            .frame(width: width, height: width * 0.75)
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.element))
            .accessibilityHidden(true)
    }

    private func progress(_ value: String, done: Double, total: Int) -> some View {
        VStack(spacing: Theme.Space.md) {
            Text(value).font(Theme.Typography.action.monospacedDigit())
            ProgressView(value: done, total: Double(max(1, total))).tint(Theme.Accent.gold)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(value)
    }

    @ViewBuilder private func processing(_ upload: EnhanceSession.Upload) -> some View {
        let stages = ["分析原相", "生成候選 \(upload.plan.candidateCount) 張", "檢查結果"]
        let index = switch session.stage {
        case .editing: 1
        case .evaluating, .judging: 2
        default: 0
        }
        let status = "\(session.position) · \(upload.photo.options.poseIntent.title)"
        heading(stages[index], symbol: "figure.stand")
        thumbnail(upload.photo, width: 200)
        progress(status, done: Double(session.processed * 3 + index), total: session.uploads.count * 3)
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            ForEach(stages.indices, id: \.self) { step in
                Label(stages[step], systemImage: step < index ? "checkmark.circle" : step == index ? "arrow.right.circle.fill" : "circle")
                    .foregroundStyle(step == index ? Theme.Accent.gold : Theme.Text.secondary)
                    .accessibilityValue(step < index ? "已完成" : step == index ? "處理中" : "等候中")
            }
        }
        .font(Theme.Typography.action)
        .onChange(of: session.stopping ? "正在停止修姿" : "\(status)，\(stages[index])", initial: true) { _, value in
            AccessibilityNotification.Announcement(value).post()
        }
        Text("停止後保留已選用的版本。已送出的請求仍可能收費。")
            .font(Theme.Typography.body).foregroundStyle(Theme.Text.secondary)
        Button(action: session.stop) {
            Label(session.stopping ? "正在停止…" : "停止", systemImage: "stop.circle")
                .frame(maxWidth: .infinity, minHeight: Theme.Space.tap)
        }
        .buttonStyle(.bordered)
        .disabled(session.stopping)
        .keyboardShortcut(.cancelAction)
    }

    @ViewBuilder private func problem(_ issue: EnhanceSession.Issue) -> some View {
        heading(issue.duringCheck ? "未能完成檢查" : "修姿暫停",
                symbol: "exclamationmark.triangle", tint: Theme.Status.warning)
        thumbnail(issue.photo, width: 160)
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            Text(issue.position).font(Theme.Typography.action.monospacedDigit())
            if let stage = issue.stageLabel {
                Text(stage).font(Theme.Typography.action)
            }
            Text(issue.reason)
            if let code = issue.code {
                Text(code).monospacedDigit().foregroundStyle(Theme.Text.secondary)
            }
            Text(issue.suggestion).foregroundStyle(Theme.Text.secondary)
            if case .rejected(_, .locationUnsupported) = issue.error {
                Link(destination: GeminiErrorCategory.availableRegionsURL) {
                    Label("查看 Google 支援地區", systemImage: "arrow.up.right.square")
                        .frame(minHeight: Theme.Space.tap)
                }
            }
            if !issue.duringCheck {
                Text("已送出的請求仍可能收費。")
                if let route = session.route {
                    Divider()
                    Label(RouteCopy(route: route).modeName, systemImage: "network")
                    if issue.allowsRetry { Text(RouteCopy(route: route).retry) }
                    HostCheck(route: route)
                }
            }
        }
        .font(Theme.Typography.body)
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Theme.Space.gutter)
        .galleryPanel()
        .onAppear { AccessibilityNotification.Announcement("\(issue.position)，\(issue.stagedReason)").post() }
        if issue.needsKey {
            KeyEditor(store: session.keys, onSave: session.keySaved)
                .multilineTextAlignment(.leading)
        }
        if issue.allowsRetry {
            Button("重新檢查", systemImage: "arrow.clockwise") { session.resume(skipping: false) }
                .buttonStyle(GoldButtonStyle())
                .keyboardShortcut("r", modifiers: .command)
                .accessibilityHint("先在本機檢查，上傳前會再請你確認")
        }
        Button { session.resume(skipping: true) } label: {
            Label("略過這張", systemImage: "forward.end")
                .frame(maxWidth: .infinity, minHeight: Theme.Space.tap)
        }
        .buttonStyle(.bordered)
        .keyboardShortcut(.rightArrow, modifiers: .command)
        Button("停止並保留已選用的版本", action: session.discardAll).frame(minHeight: Theme.Space.tap)
    }

    @ViewBuilder private var results: some View {
        let edited = session.results.values.filter { $0.edit != nil }.count
        let title = edited > 0 ? "有 \(edited) 張修姿結果可比較" : "未有選用新修圖"
        heading(title, symbol: edited > 0 ? "checkmark.circle" : "photo.stack",
                tint: edited > 0 ? Theme.Status.success : Theme.Accent.gold)
        if session.photos.isEmpty {
            Text("找不到相片，請返回相片頁重新選擇。")
        } else {
            Text("原相已保留。未選用的候選不會傳送到相框。")
        }
        resultList
        Button("完成，返回相片", systemImage: "checkmark") { dismiss() }
            .buttonStyle(GoldButtonStyle())
            .keyboardShortcut(.defaultAction)
    }

    private var resultList: some View {
        LazyVStack(spacing: Theme.Space.md) {
            ForEach(Array(session.photos.enumerated()), id: \.element.id) { index, photo in
                if let result = session.results[photo.id] {
                    resultCard(photo, number: index + 1, result: result)
                }
            }
        }
    }

    private func resultCard(_ photo: Photo, number: Int, result: EnhanceSession.Result) -> some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.Space.md))
            : AnyLayout(HStackLayout(alignment: .top, spacing: Theme.Space.md))
        return layout {
            thumbnail(photo, width: 80)
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Text("第 \(number) 張").font(Theme.Typography.label).foregroundStyle(Theme.Text.secondary)
                switch result {
                case .enhanced:
                    Label("已選用並另存", systemImage: "checkmark.circle.fill").foregroundStyle(Theme.Status.success)
                case .cached:
                    Label("沿用已有版本 · 0 次請求", systemImage: "clock.arrow.circlepath").foregroundStyle(Theme.Accent.gold)
                case .skipped(let reasons, let suggestion):
                    Label("本機略過 · 0 次請求", systemImage: "forward.end")
                    Text(reasons.map(\.localizedReason).joined(separator: "\n"))
                        .font(Theme.Typography.body).foregroundStyle(Theme.Text.secondary)
                    if suggestion == .posture && session.phase != .paused {
                        Button("改用矯正體態") { session.downgrade(photo, edits: edits) }
                            .frame(minHeight: Theme.Space.tap)
                            .accessibilityHint("只更改第 \(number) 張並重新檢查，上傳前須再確認")
                    }
                case .original(let reason):
                    Label("保留原相", systemImage: "photo")
                    Text(reason).font(Theme.Typography.body)
                case .failed(let message):
                    Label("未能完成", systemImage: "exclamationmark.triangle").foregroundStyle(Theme.Status.danger)
                    Text(message).font(Theme.Typography.body)
                case .stopped:
                    Label("已放棄，未有儲存", systemImage: "stop.circle")
                }
                if let edit = result.edit {
                    Button { comparison = edit } label: {
                        Label("比較原相", systemImage: "rectangle.split.2x1")
                            .frame(minHeight: Theme.Space.tap)
                    }
                    .accessibilityLabel("第 \(number) 張，比較原相")
                }
            }
        }
        .font(Theme.Typography.action)
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Theme.Space.gutter)
        .galleryPanel()
    }
}

private struct HostCheck: View {
    let route: GeminiRoute
    @State private var showing = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Button { showing.toggle() } label: {
            Label(showing ? "隱藏主機" : "顯示主機以核對", systemImage: showing ? "eye.slash" : "eye")
                .font(Theme.Typography.label)
                .frame(minHeight: Theme.Space.tap)
        }
        .keyboardShortcut("h", modifiers: [.command, .shift])
        .onChange(of: route) { showing = false }
        .onChange(of: scenePhase) { if scenePhase != .active { showing = false } }
        if showing {
            Text(verbatim: route.displayHost)
                .fixedSize(horizontal: false, vertical: true)
                .privacySensitive()
        }
    }
}
