import SwiftUI

struct SendView: View {
    let session: FrameSync
    @State var plan: SendPlan
    @State private var delivery = Delivery()
    @State private var editingKey = false
    @Environment(\.dismiss) private var dismiss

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
                .id(plan.step)
            }
            .scrollBounceBehavior(.basedOnSize)
            .defaultScrollAnchor(.center, for: .alignment)
            .background(GalleryBackground())
            .navigationTitle("傳送 \(delivery.total > 0 ? delivery.total : plan.photos.count) 張相片")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if plan.step != .sending {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(plan.step == .result ? "關閉" : "取消", action: close)
                            .keyboardShortcut(.cancelAction)
                    }
                }
            }
        }
        .interactiveDismissDisabled(plan.step == .sending || plan.step == .processing)
        .onChange(of: plan.step) { _, _ in editingKey = false }
        .task(id: plan.step) { [step = plan.step] in
            guard !Task.isCancelled else { return }
            switch step {
            case .checking: await plan.check()
            case .processing: await plan.process()
            case .destination:
                session.sync.startNearbyBrowsing()
                await session.sync.refreshAvailability()
            case .sending:
                await delivery.send(plan: plan, session: session)
                plan.showResult()
            default: break
            }
        }
        .onDisappear { session.sync.stopNearbyBrowsing() }
    }

    private func close() {
        plan.cancel()
        dismiss()
    }

    @ViewBuilder private var content: some View {
        switch plan.step {
        case .checking:
            progress("正在本機檢查相片", done: plan.checked, total: plan.photos.count)
            Text("未有上傳相片。").foregroundStyle(Theme.Text.secondary)
            originalsButton
        case .missingKey:
            heading("修圖需要 API Key", symbol: "key")
            Text(plan.issue)
            if let route = plan.route {
                Label(RouteCopy(route: route).missingKey, systemImage: "network")
                    .font(.subheadline)
                    .foregroundStyle(Theme.Text.secondary)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Theme.Space.gutter)
                    .galleryPanel()
                    .privacySensitive()
            }
            keyButton
            originalsButton
        case .consent:
            if let route = plan.route {
                consent(route: route)
            } else {
                Text(AIError.routeUnavailable.localizedDescription)
                originalsButton
            }
        case .processing:
            currentThumbnail
            progress("Google Gemini 正在修圖", done: plan.processed, total: plan.uploads.count)
            if let route = plan.route {
                Text(RouteCopy(route: route).processing)
                    .foregroundStyle(Theme.Text.secondary)
                    .privacySensitive()
            }
            Button("取消修圖", action: close)
                .frame(minHeight: Theme.Space.tap)
        case .issue:
            if plan.checked == plan.photos.count { currentThumbnail }
            heading(plan.checked < plan.photos.count ? "無法檢查相片" : "第 \(plan.processed + 1) 張修圖失敗",
                    symbol: "exclamationmark.triangle")
            Text(plan.issue)
            if !plan.needsKey && (plan.issueSuggestion != nil || plan.issueCategory == .locationUnsupported) {
                VStack(alignment: .leading, spacing: Theme.Space.sm) {
                    if let suggestion = plan.issueSuggestion {
                        Label(suggestion, systemImage: "lightbulb")
                            .font(.subheadline)
                            .foregroundStyle(Theme.Text.secondary)
                    }
                    if plan.issueCategory == .locationUnsupported {
                        Link(destination: GeminiErrorCategory.availableRegionsURL) {
                            Label("查看 Google 支援地區", systemImage: "arrow.up.right.square")
                        }
                        .font(Theme.Typography.label)
                        .frame(minHeight: Theme.Space.tap)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .multilineTextAlignment(.leading)
                .padding(Theme.Space.gutter)
                .galleryPanel()
            }
            if plan.needsKey { keyButton }
            if plan.checked == plan.photos.count, plan.issueAllowsRetry, let route = plan.route {
                Text(RouteCopy(route: route).retry)
                    .font(.subheadline)
                    .foregroundStyle(Theme.Text.secondary)
                    .privacySensitive()
            }
            if plan.issueAllowsRetry {
                if plan.issueRecommendsRetry && !plan.needsKey {
                    Button("重試", systemImage: "arrow.clockwise") { plan.resume(skipCurrent: false) }
                        .buttonStyle(GoldButtonStyle())
                } else {
                    Button("重試", systemImage: "arrow.clockwise") { plan.resume(skipCurrent: false) }
                        .frame(minHeight: Theme.Space.tap)
                }
            }
            if plan.needsKey || (plan.issueAllowsRetry && plan.issueRecommendsRetry) {
                Button("這張改用原相") { plan.resume(skipCurrent: true) }
                    .frame(minHeight: Theme.Space.tap)
            } else {
                Button("這張改用原相") { plan.resume(skipCurrent: true) }
                    .buttonStyle(GoldButtonStyle())
            }
            originalsButton
        case .review:
            ComparisonView(plan: plan)
        case .destination:
            DestinationView(session: session, plan: plan, delivery: delivery)
        case .sending:
            sending
        case .result:
            result
        }
    }

    private func heading(_ title: String, symbol: String) -> some View {
        VStack(spacing: Theme.Space.md) {
            Image(systemName: symbol)
                .font(.largeTitle)
                .foregroundStyle(Theme.Accent.gradient)
                .accessibilityHidden(true)
            Text(title)
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
        }
    }

    private var keyButton: some View {
        Group {
            if editingKey {
                KeyEditor(store: plan.keys) {
                    editingKey = false
                    plan.keySaved()
                }
                .multilineTextAlignment(.leading)
            } else {
                Button(plan.step == .missingKey ? "輸入 Key" : "更換 Key", systemImage: "key") { editingKey = true }
                    .buttonStyle(GoldButtonStyle())
            }
        }
    }

    private var originalsButton: some View {
        Button("不修圖，直接傳原相") { plan.useOriginals() }
            .frame(minHeight: Theme.Space.tap)
    }

    @ViewBuilder private var currentThumbnail: some View {
        if plan.uploads.indices.contains(plan.processed) {
            let photo = plan.uploads[plan.processed]
            EditorThumbnail(photo: photo)
                .id(photo.id)
                .aspectRatio(4 / 3, contentMode: .fit)
                .frame(maxWidth: 240)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card))
                .accessibilityLabel("待修圖的原相")
        }
    }

    private func consent(route: GeminiRoute) -> some View {
        let remaining = plan.uploads.dropFirst(plan.processed)
        let copy = RouteCopy(route: route)
        return Group {
            if !plan.issue.isEmpty {
                Label(plan.issue, systemImage: "exclamationmark.triangle")
                    .font(Theme.Typography.action)
                    .foregroundStyle(Theme.Accent.gold)
                    .onAppear { AccessibilityNotification.Announcement(plan.issue).post() }
            }
            Text("使用 Google Gemini 修圖？")
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
            ScrollView(.horizontal) {
                LazyHStack(spacing: Theme.Space.sm) {
                    ForEach(remaining) { photo in
                        EditorThumbnail(photo: photo)
                            .frame(width: 104, height: 78)
                            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.element))
                    }
                }
            }
            .frame(height: 78)
            .scrollBounceBehavior(.basedOnSize)
            .defaultScrollAnchor(.center, for: .alignment)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("將上傳的 \(remaining.count) 張原相")
            Text("修圖完成後，你可以逐張比較，再選擇傳送版本。")
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                Label("可能會使用你的 API 額度或產生費用。", systemImage: "creditcard")
                    .font(Theme.Typography.action)
                Divider()
                Label(copy.consent(count: remaining.count), systemImage: "network")
                    .privacySensitive()
                if !plan.edits.isEmpty {
                    Label("另有 \(plan.edits.count) 張會沿用本機版本，無需再次上傳或收費。", systemImage: "arrow.triangle.2.circlepath")
                }
                Label("修圖失敗時不會自動重送。", systemImage: "arrow.clockwise")
                Label("請求設為 store: false，要求 Google 不儲存這次互動。原相會保留在裝置。", systemImage: "lock.shield")
            }
            .font(.subheadline)
            .multilineTextAlignment(.leading)
            .padding(Theme.Space.gutter)
            .galleryPanel()
            Button("同意並修圖", systemImage: "sparkles") {
                guard plan.route == route else { return }
                plan.consent()
            }
            .buttonStyle(GoldButtonStyle())
            .accessibilityHint(copy.consent(count: remaining.count))
            originalsButton
        }
    }

    private func progress(_ title: String, done: Int, total: Int) -> some View {
        VStack(spacing: Theme.Space.gutter) {
            Text(title).font(Theme.Typography.title)
            ProgressView(value: Double(done), total: Double(max(1, total))) {
                Text("第 \(min(done + 1, total)) / \(total) 張").monospacedDigit()
            }
        }
    }

    private var sending: some View {
        Group {
            heading("正在傳送至「\(delivery.target)」", symbol: "paperplane")
            if case .transferring(let progress) = session.sync.state(for: delivery.kind) {
                ProgressView(value: progress.fractionCompleted) {
                    Text("這批檔案 · \(progress.completedItems) / \(progress.totalItems) 張")
                }
            } else {
                ProgressView()
            }
            Text(delivery.kind == .nearby ? "請在對方裝置接受邀請，並等候逐張確認。" : "正在準備檔案及等候 iCloud 確認上載。")
                .foregroundStyle(Theme.Text.secondary)
        }
    }

    private var result: some View {
        Group {
            if let error = delivery.error {
                heading("尚有 \(delivery.remaining.count) 張未確認", symbol: "exclamationmark.triangle")
                Text(error)
                if delivery.confirmed > 0 {
                    Text(delivery.kind == .nearby ? "對方已確認 \(delivery.confirmed) 張。" : "已上載 \(delivery.confirmed) 張到 iCloud。")
                }
                if delivery.queued > 0 { Text("另有 \(delivery.queued) 張等候 iCloud 確認。") }
                Button("重試 \(delivery.remaining.count) 張", systemImage: "arrow.clockwise") {
                    if delivery.kind == .nearby { plan.chooseDestination() } else { plan.startSending() }
                }
                .buttonStyle(GoldButtonStyle())
                if delivery.kind == .iCloudDrive {
                    Button("重新選擇目的地") { plan.chooseDestination() }
                        .frame(minHeight: Theme.Space.tap)
                }
            } else {
                if delivery.queued > 0 {
                    heading("iCloud 上載情況", symbol: "icloud.and.arrow.up")
                    Text("提交時有 \(delivery.queued) 張未確認上載。請保持網絡連線，讓 iCloud 繼續處理。")
                    // Delayed Core events identify the channel, not the transfer.
                    // Report the latest receipt separately from this submission.
                    if case .uploadedToICloud(let count, let time) = session.sync.iCloudState {
                        Label("iCloud 最新回報 · \(time, style: .time) 已上載 \(count) 張，iPad 連線後自動更新。", systemImage: "checkmark.icloud")
                    }
                    if let error = session.sync.lastReceiveError {
                        Label("最近的同步錯誤 · \(error)", systemImage: "exclamationmark.triangle")
                    }
                } else if !delivery.fullyConfirmed {
                    heading("尚未確認傳送", symbol: "exclamationmark.triangle")
                } else if delivery.kind == .nearby {
                    heading("已送達", symbol: "checkmark.circle")
                    Text("「\(delivery.target)」已確認收到 \(delivery.confirmed) 張相片。")
                } else {
                    heading("已上載到 iCloud", symbol: "checkmark.icloud")
                    Text("共 \(delivery.confirmed) 張相片，iPad 連線後自動更新。")
                }
                Button("完成") { dismiss() }.buttonStyle(GoldButtonStyle())
            }
        }
    }
}
