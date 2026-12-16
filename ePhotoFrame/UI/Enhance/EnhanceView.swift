import SwiftUI

struct EnhanceView: View {
    let session: EnhanceSession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var comparison: Photo?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: Theme.Space.lg) {
                    content
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: 520)
                .padding(Theme.Space.lg)
                .frame(maxWidth: .infinity)
            }
            .id(session.phase)
            .scrollBounceBehavior(.basedOnSize)
            .defaultScrollAnchor(.center, for: .alignment)
            .background(GalleryBackground())
            .navigationTitle("AI 修圖")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if session.phase != .processing && session.phase != .issue {
                    ToolbarItem(placement: .cancellationAction) {
                        Button {
                            session.stop()
                            dismiss()
                        } label: {
                            Text(session.phase == .completed ? "關閉" : "取消")
                                .frame(minHeight: Theme.Space.tap)
                        }
                        .keyboardShortcut(.cancelAction)
                    }
                }
            }
            .navigationDestination(item: $comparison) { photo in
                ScrollView {
                    ComparisonView.Local(photo: photo)
                        .frame(maxWidth: 640)
                        .padding(Theme.Space.lg)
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
        .interactiveDismissDisabled(session.phase == .processing)
        .task(id: session.phase) { await session.run() }
    }

    @ViewBuilder private var content: some View {
        switch session.phase {
        case .checking:
            heading("正在檢查相片", symbol: "photo.stack")
            progress("本機檢查", value: "已檢查 \(session.checked)／\(session.photos.count) 張",
                     done: Double(session.checked), total: session.photos.count)
            Text("只在本機核對修圖設定和已有版本，不會上傳相片。")
                .foregroundStyle(Theme.Text.secondary)
        case .missingKey:
            heading("設定修圖用的 Key", symbol: "key")
            Text("有 \(session.uploads.count) 張相片需要使用 Gemini。儲存後仍須確認上傳。")
            KeyEditor(store: session.keys, onSave: session.keySaved)
                .multilineTextAlignment(.leading)
        case .consent:
            if let route = session.route { consent(route) }
        case .processing:
            if let upload = session.current { processing(upload) }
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
    }

    private func consent(_ route: GeminiRoute) -> some View {
        let count = session.uploads.count
        let resuming = session.uploads.filter { $0.plan.isResumingFromCheckpoint }.count
        let copy = RouteCopy(route: route)
        return Group {
            if let notice = session.notice {
                Label(notice, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Theme.Status.warning)
                    .onAppear { AccessibilityNotification.Announcement(notice).post() }
            }
            heading("使用 Gemini 修圖？", symbol: "sparkles")
            Text("上傳 \(count) 張 · 預計 \(session.requestCount) 次請求")
                .font(Theme.Typography.title.monospacedDigit())
            ScrollView(.horizontal) {
                LazyHStack(spacing: Theme.Space.sm) {
                    ForEach(session.uploads) { upload in
                        thumbnail(upload.photo, width: 104)
                    }
                }
            }
            .frame(height: 78)
            .scrollBounceBehavior(.basedOnSize)
            .defaultScrollAnchor(.center, for: .alignment)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("將會上傳的 \(count) 張相片")
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                Label("每次請求均可能收費", systemImage: "creditcard")
                    .font(Theme.Typography.action)
                Text("每張最多三次，每步上傳一次。第一步上傳原相，之後會上傳上一步的修圖。失敗後不會自動重試。")
                if resuming > 0 {
                    Text("其中 \(resuming) 張會由上次中斷的步驟繼續，毋須再上傳原相。")
                }
                Divider()
                Label(copy.modeName, systemImage: "network").font(Theme.Typography.action)
                Text(route.isCustom
                     ? "相片和 API Key 會經你確認的自訂代理轉交 Google。代理可讀取 Key、原相和各步修圖。"
                     : "相片和 API Key 會直接上傳至 Google Gemini。")
                HostCheck(route: route)
                Divider()
                Label("原相會保留，修圖另存於本機，不會傳送到相框。", systemImage: "lock.shield")
            }
            .font(Theme.Typography.body)
            .multilineTextAlignment(.leading)
            .padding(Theme.Space.gutter)
            .galleryPanel()
            Button("開始修圖 \(count) 張", systemImage: "sparkles") {
                session.consent(to: route)
            }
            .buttonStyle(GoldButtonStyle())
            .keyboardShortcut(.defaultAction)
            .accessibilityHint("同意經\(copy.modeName)上傳相片和 API Key，可能收費。")
        }
    }

    private func thumbnail(_ photo: Photo, width: CGFloat) -> some View {
        EditorThumbnail(photo: photo)
            .id(photo.id)
            .frame(width: width, height: width * 0.75)
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.element))
            .accessibilityHidden(true)
    }

    private func progress(_ title: String, value: String, done: Double, total: Int) -> some View {
        VStack(spacing: Theme.Space.md) {
            Text(value).font(Theme.Typography.action.monospacedDigit())
            ProgressView(value: done, total: Double(max(1, total)))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(value)
    }

    private func processing(_ upload: EnhanceSession.Upload) -> some View {
        let step = session.progress
        let position = "第 \(session.processed + 1)／\(session.uploads.count) 張"
        let detail = step.map { "第 \($0.stepIndex)／\($0.totalSteps) 步 · \($0.step.title)" } ?? "正在準備"
        let fraction = step.map { Double($0.stepIndex - 1) / Double($0.totalSteps) } ?? 0
        return Group {
            Text("正在修圖").font(Theme.Typography.status).accessibilityAddTraits(.isHeader)
            thumbnail(upload.photo, width: 200)
            progress("修圖進度", value: "\(position) · \(detail)",
                     done: Double(session.processed) + fraction, total: session.uploads.count)
            Text("停止後會保留已完成的修圖。已送出的請求仍可能收費。")
                .font(Theme.Typography.body)
                .foregroundStyle(Theme.Text.secondary)
            Button {
                session.stop()
            } label: {
                Label("停止", systemImage: "stop.circle")
                    .frame(maxWidth: .infinity, minHeight: Theme.Space.tap)
            }
            .buttonStyle(.bordered)
            .keyboardShortcut(.cancelAction)
        }
    }

    @ViewBuilder private func problem(_ issue: EnhanceSession.Issue) -> some View {
        heading(issue.duringCheck ? "未能完成檢查" : "修圖暫停",
                symbol: "exclamationmark.triangle", tint: Theme.Status.warning)
        thumbnail(issue.photo, width: 160)
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            Text(issue.position).font(Theme.Typography.action.monospacedDigit())
            Text(issue.reason)
            Text(issue.suggestion).foregroundStyle(Theme.Text.secondary)
            if case .rejected(_, .locationUnsupported) = issue.error {
                Link(destination: GeminiErrorCategory.availableRegionsURL) {
                    Label("查看 Google 支援地區", systemImage: "arrow.up.right.square")
                        .frame(minHeight: Theme.Space.tap)
                }
            }
            if !issue.duringCheck, let route = session.route {
                Divider()
                Label(RouteCopy(route: route).modeName, systemImage: "network")
                if issue.allowsRetry { Text(RouteCopy(route: route).retry) }
                HostCheck(route: route)
            }
        }
        .font(Theme.Typography.body)
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Theme.Space.gutter)
        .galleryPanel()
        .onAppear { AccessibilityNotification.Announcement("\(issue.position)，\(issue.reason)").post() }
        if issue.needsKey {
            KeyEditor(store: session.keys, onSave: session.keySaved)
                .multilineTextAlignment(.leading)
        }
        if issue.allowsRetry {
            Button("重試", systemImage: "arrow.clockwise") { session.resume(skipping: false) }
                .buttonStyle(GoldButtonStyle())
                .keyboardShortcut("r", modifiers: .command)
        }
        Button { session.resume(skipping: true) } label: {
            Label("略過這張", systemImage: "forward.end")
                .frame(maxWidth: .infinity, minHeight: Theme.Space.tap)
        }
        .buttonStyle(.bordered)
        .keyboardShortcut(.rightArrow, modifiers: .command)
        Button { session.stop() } label: {
            Text("停止並保留已完成的修圖").frame(minHeight: Theme.Space.tap)
        }
        .keyboardShortcut(.cancelAction)
    }

    private var results: some View {
        let edited = session.results.values.filter { $0.edit != nil }.count
        let title = session.stopped ? "已停止修圖" : edited > 0 ? "修圖結果" : "今次沒有修圖"
        return Group {
            heading(title, symbol: session.stopped ? "stop.circle" : edited > 0 ? "checkmark.circle" : "photo.stack",
                    tint: edited > 0 && !session.stopped ? Theme.Status.success : Theme.Accent.gold)
            if session.photos.isEmpty {
                Text("找不到相片，請返回相片頁重新選擇。")
            } else if edited > 0 {
                Text("本機有 \(edited) 張修圖可供比較，原相已保留。")
            }
            LazyVStack(spacing: Theme.Space.md) {
                ForEach(Array(session.photos.enumerated()), id: \.element.id) { index, photo in
                    if let result = session.results[photo.id] {
                        resultCard(photo, number: index + 1, result: result)
                    }
                }
            }
            Button("完成，返回相片", systemImage: "checkmark") { dismiss() }
                .buttonStyle(GoldButtonStyle())
                .keyboardShortcut(.defaultAction)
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
                case .enhanced(_, let skipped):
                    Label("已另存新修圖", systemImage: "checkmark.circle.fill").foregroundStyle(Theme.Status.success)
                    if !skipped.isEmpty { skipReasons(skipped) }
                case .cached:
                    Label("已有符合設定的修圖", systemImage: "clock.arrow.circlepath").foregroundStyle(Theme.Accent.gold)
                case .skipped(let reasons):
                    Label("已略過", systemImage: "forward.end")
                    skipReasons(reasons)
                case .failed(let message):
                    Label("未能完成", systemImage: "exclamationmark.triangle").foregroundStyle(Theme.Status.danger)
                    Text(message).font(Theme.Typography.body)
                case .stopped:
                    Label("已停止，未完成修圖", systemImage: "stop.circle")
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

    private func skipReasons(_ reasons: [EnhancementSkipReason]) -> some View {
        let details = reasons.map { reason in
            switch reason {
            case .alreadyFourByThree: "略過智能擴圖（\(reason.explanation)）"
            case .noPersonDetected: "略過自然修姿（\(reason.explanation)）"
            default: reason.explanation
            }
        }
        return Text(details.joined(separator: "\n"))
            .font(Theme.Typography.body)
            .foregroundStyle(Theme.Text.secondary)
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
