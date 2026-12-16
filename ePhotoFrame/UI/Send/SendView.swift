import SwiftUI

struct SendView: View {
    let session: FrameSync
    let plan: SendPlan
    private var delivery: Delivery { plan.delivery }
    @State private var checkedFiles = false
    @State private var changingFiles = false
    @State private var confirmingAbandon = false
    @State private var confirmingRemoval = false
    @State private var editingKey = false
    @State private var showingHost = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: Theme.Space.lg) {
                    if plan.offersExistingEdits && plan.step == .destination { existingEditsButton }
                    content
                    if plan.offersExistingEdits && plan.step != .destination { existingEditsButton }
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
            .navigationTitle(delivery.pendingRecord != nil || plan.step == .unreadable
                             ? "附近傳送" : "傳送 \(delivery.total > 0 ? delivery.total : plan.photos.count) 張相片")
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
        .disabled(changingFiles)
        .interactiveDismissDisabled(plan.step == .sending || plan.step == .processing || changingFiles)
        .onChange(of: plan.step) { _, newStep in
            showingHost = false
            editingKey = false
            if newStep != .destination { checkedFiles = false }
            if newStep == .review || newStep == .pending { session.sync.stopNearbyBrowsing() }
        }
        .onChange(of: plan.route) { _, _ in showingHost = false }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { showingHost = false }
        }
        .task(id: plan.step) { [step = plan.step] in
            guard !Task.isCancelled else { return }
            switch step {
            case .checking: await plan.check()
            case .processing: await plan.process()
            case .destination:
                if delivery.pendingRecord != nil {
                    await delivery.validatePendingItems(session: session)
                    guard !Task.isCancelled, plan.step == .destination else { return }
                    guard delivery.error == nil, !delivery.validRemaining.isEmpty else {
                        plan.showResult()
                        return
                    }
                    checkedFiles = true
                }
                session.sync.startNearbyBrowsing()
                await session.sync.refreshAvailability()
            case .sending:
                await delivery.send(plan: plan, session: session)
                plan.showResult()
            default: break
            }
        }
        .onDisappear {
            showingHost = false
            session.sync.stopNearbyBrowsing()
        }
    }

    private func close() {
        plan.cancel()
        dismiss()
    }

    @ViewBuilder private var content: some View {
        switch plan.step {
        case .pending:
            if let record = delivery.pendingRecord { pendingCard(record) }
        case .unreadable:
            VStack(spacing: Theme.Space.md) {
                heading("無法續傳", symbol: "exclamationmark.triangle")
                Text("續傳紀錄已損壞或無法讀取，無法得知對方已收到哪些相片。原相和修圖仍會保留。")
                if !plan.photos.isEmpty {
                    Button("重新選擇傳送版本") { plan.restartAfterReadError() }
                        .buttonStyle(GoldButtonStyle())
                } else {
                    Text("請返回編輯器加入相片。")
                }
            }
            .padding(Theme.Space.gutter)
            .galleryPanel()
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
            progress("正在修圖", done: plan.processed, total: plan.uploads.count)
            if let route = plan.route {
                let copy = RouteCopy(route: route)
                Label(copy.modeName, systemImage: "network").font(Theme.Typography.action)
                Text(copy.processing)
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
                destinationCheck(route)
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
            if delivery.pendingRecord != nil && !checkedFiles {
                ProgressView("正在核對本機檔案…")
            } else if plan.outdatedReviewIndex != nil {
                Label("相片或設定已更改，請重新確認傳送版本。", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Theme.Status.warning)
                Button("返回比較預覽") { plan.review() }
                    .buttonStyle(GoldButtonStyle())
            } else {
                if delivery.total == 0 { resultSummary }
                DestinationView(session: session, plan: plan, delivery: delivery)
            }
        case .sending:
            sending
        case .result:
            if let record = delivery.pendingRecord {
                pendingCard(record)
            } else {
                result
            }
        }
    }

    private var resultSummary: some View {
        let groups = Dictionary(grouping: plan.photos) { photo in
            let version = plan.usesEdit(photo.id) ? "用修圖" : "用原相"
            return "\(version) · \(plan.resultTitle(for: photo.id))"
        }
        return VStack(alignment: .leading, spacing: Theme.Space.sm) {
            ForEach(groups.keys.sorted(), id: \.self) { title in
                if let photos = groups[title], let first = photos.first, let result = plan.results[first.id] {
                    Label("\(photos.count) 張\(title)", systemImage: result.symbol)
                        .foregroundStyle(result.tint)
                        .font(Theme.Typography.label)
                }
            }
        }
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Theme.Space.gutter)
        .galleryPanel()
    }

    @ViewBuilder
    private func destinationCheck(_ route: GeminiRoute) -> some View {
        Button { showingHost.toggle() } label: {
            Label(showingHost ? "收起目的地" : "核對目的地", systemImage: showingHost ? "eye.slash" : "eye")
                .font(Theme.Typography.label)
                .frame(minHeight: Theme.Space.tap)
        }
        if showingHost {
            Text(route.displayHost)
                .font(Theme.Typography.body)
                .privacySensitive()
        }
    }

    private var existingEditsButton: some View {
        Button {
            plan.useExistingEdits()
        } label: {
            VStack(spacing: Theme.Space.xs) {
                Label("使用已有修圖（\(plan.existingEdits.count) 張）", systemImage: "photo.on.rectangle")
                    .font(Theme.Typography.action)
                Text("不用 Key，不會重修。舊修圖預設不套用，可逐張選用。")
                    .font(.subheadline)
                    .foregroundStyle(Theme.Text.secondary)
            }
            .padding(Theme.Space.md)
            .frame(maxWidth: .infinity, minHeight: Theme.Space.tap)
            .galleryPanel()
            .contentShape(Rectangle())
        }
    }

    private func pendingCard(_ record: PendingSendRecord) -> some View {
        let count = record.remainingCount
        let edited = record.unconfirmedItems.filter { $0.variant == .processed }.count
        return VStack(spacing: Theme.Space.gutter) {
            VStack(spacing: Theme.Space.sm) {
                Label(count == 0 ? "相片已送達" : "未完成的附近傳送",
                      systemImage: count == 0 ? "checkmark.circle" : "pause.circle")
                    .font(Theme.Typography.title)
                    .accessibilityAddTraits(.isHeader)
                Text("對方已確認 \(record.confirmedCount) 張 · 尚餘 \(count) 張")
                    .font(Theme.Typography.action.monospacedDigit())
                if count > 0 {
                    Text("原相 \(count - edited) 張 · 修圖 \(edited) 張")
                        .font(Theme.Typography.label.monospacedDigit())
                        .foregroundStyle(Theme.Text.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            if record.isAllConfirmed {
                Text("未能清除續傳紀錄。請檢查裝置的可用空間，關閉後再試。毋須重傳相片。")
            } else if let error = delivery.error, !delivery.invalidReasons.values.contains(error) {
                Label(error, systemImage: "exclamationmark.triangle").font(.subheadline)
            }
            if plan.step == .result && !record.invalidItems.isEmpty {
                invalidFiles(record)
            }
            if count > 0 {
                let ready = plan.step == .pending ? count : record.validUnconfirmedItems.count
                if ready > 0 {
                    Text("請重新選擇附近裝置。對方接受後，才會傳送未確認的相片。")
                        .font(.subheadline)
                        .foregroundStyle(Theme.Text.secondary)
                    Button("繼續傳送 \(ready) 張", systemImage: "paperplane") { plan.continueNearby() }
                        .buttonStyle(GoldButtonStyle())
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("重新核對檔案", systemImage: "arrow.clockwise") { plan.continueNearby() }
                        .buttonStyle(GoldButtonStyle())
                }
                Button(role: .destructive) {
                    confirmingAbandon = true
                } label: {
                    Text("放棄未完成的傳送").frame(minHeight: Theme.Space.tap)
                }
                .alert("放棄未完成的傳送？", isPresented: $confirmingAbandon) {
                    Button("放棄傳送", role: .destructive) {
                        delivery.abandon(session: session)
                        if delivery.error == nil { dismiss() }
                    }
                    Button("取消", role: .cancel) {}
                } message: {
                    Text("只會清除這批相片的續傳紀錄，原相和修圖都會保留。")
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(Theme.Space.gutter)
        .galleryPanel()
    }

    private func invalidFiles(_ record: PendingSendRecord) -> some View {
        let invalid = record.invalidItems
        let editable = invalid.filter { $0.variant == .processed }
        return VStack(spacing: Theme.Space.sm) {
            Divider()
            Label("檔案遺失或已變更", systemImage: "exclamationmark.triangle")
                .font(Theme.Typography.action)
            ForEach(Array(record.items.enumerated()), id: \.element.id) { index, item in
                if !item.confirmed && item.isInvalid {
                    let reason = item.invalidReason == "找不到檔案" ? "遺失" : "已變更或無法讀取"
                    Text("第 \(index + 1) 張 · \(item.variant == .processed ? "修圖" : "原相")\(reason)")
                        .font(Theme.Typography.label)
                }
            }
            if changingFiles {
                ProgressView("正在核對原相…")
            } else if !editable.isEmpty {
                Button {
                    changingFiles = true
                    Task {
                        defer { changingFiles = false }
                        await delivery.useOriginals(for: editable.map(\.id), session: session)
                    }
                } label: {
                    Text("這 \(editable.count) 張改用原相").frame(minHeight: Theme.Space.tap)
                }
            }
            Button(role: .destructive) {
                confirmingRemoval = true
            } label: {
                Text("從續傳移除（\(invalid.count) 張）").frame(minHeight: Theme.Space.tap)
            }
            .alert("從續傳移除這 \(invalid.count) 張？", isPresented: $confirmingRemoval) {
                Button("從續傳移除", role: .destructive) {
                    delivery.drop(photoIDs: invalid.map(\.id), session: session)
                    if delivery.pendingRecord == nil && delivery.error == nil { dismiss() }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("只會移除上述項目的續傳紀錄，相庫內的原相和修圖都會保留。")
            }
            Divider()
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
                Label(copy.modeName, systemImage: "network")
                    .font(Theme.Typography.action)
                Text(copy.consent(count: remaining.count))
                    .privacySensitive()
                destinationCheck(route)
                if !plan.edits.isEmpty {
                    Label("另有 \(plan.edits.count) 張會沿用本機版本，無需再次上傳或收費。", systemImage: "arrow.triangle.2.circlepath")
                }
                Label("修圖失敗時不會自動重送。", systemImage: "arrow.clockwise")
                Label("會要求 Google 不儲存這次互動。原相會保留在裝置。", systemImage: "lock.shield")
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
            if let record = delivery.pendingRecord {
                Text("對方已確認 \(record.confirmedCount) 張 · 尚餘 \(record.remainingCount) 張")
                    .font(Theme.Typography.label.monospacedDigit())
            }
            Text(delivery.kind == .nearby ? "請在對方裝置接受邀請，並等候逐張確認。" : "正在準備檔案及等候 iCloud 確認上載。")
                .foregroundStyle(Theme.Text.secondary)
        }
    }

    private var result: some View {
        Group {
            if let error = delivery.error {
                heading("尚有 \(delivery.remaining.count) 張未確認", symbol: "exclamationmark.triangle")
                Label(error, systemImage: "exclamationmark.triangle")
                    .padding(Theme.Space.gutter)
                    .galleryPanel()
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
                    Text("對方已確認收到 \(delivery.confirmed) 張相片，尚餘 0 張。")
                } else {
                    heading("已上載到 iCloud", symbol: "checkmark.icloud")
                    Text("共 \(delivery.confirmed) 張相片，iPad 連線後自動更新。")
                }
                Button("完成") { dismiss() }.buttonStyle(GoldButtonStyle())
            }
        }
    }
}
