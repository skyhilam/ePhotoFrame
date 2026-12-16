import SwiftUI

struct SendView: View {
    let session: FrameSync
    let plan: SendPlan
    private var delivery: Delivery { plan.delivery }
    @State private var checkedFiles = false
    @State private var changingFiles = false
    @State private var confirmingAbandon = false
    @State private var confirmingRemoval = false
    @Environment(LibraryStore.self) private var library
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
            .navigationTitle(delivery.pendingRecord != nil || plan.step == .unreadable
                             ? "附近傳送" : "傳送 \(delivery.total > 0 ? delivery.total : plan.photos.count) 張相片")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if plan.step != .sending {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(plan.step == .result ? "關閉" : "取消", action: { dismiss() })
                            .keyboardShortcut(.cancelAction)
                    }
                }
            }
        }
        .disabled(changingFiles)
        .interactiveDismissDisabled(plan.step == .sending || changingFiles)
        .onChange(of: plan.step) { _, newStep in
            if newStep != .destination { checkedFiles = false }
            if newStep == .review || newStep == .pending || newStep == .versions {
                session.sync.stopNearbyBrowsing()
            }
        }
        .task(id: plan.step) { [step = plan.step] in
            guard !Task.isCancelled else { return }
            switch step {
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
        .onDisappear { session.sync.stopNearbyBrowsing() }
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
                    Text("請返回「相片」加入相片。")
                }
            }
            .padding(Theme.Space.gutter)
            .galleryPanel()
        case .versions:
            versionChoices
                .task(id: library.photos) { await plan.loadVersions() }
                .id(library.aiSettings.masterEnabled)
        case .review:
            ComparisonView(plan: plan)
                .id(plan.reviewIndex)
        case .destination:
            if delivery.pendingRecord != nil && !checkedFiles {
                ProgressView("正在核對本機檔案…")
            } else if plan.outdatedReviewIndex != nil {
                Label("相片或設定已更改，請重新確認傳送版本。", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Theme.Status.warning)
                Button("返回逐張比較") { plan.review() }
                    .buttonStyle(GoldButtonStyle())
                Button("重新選擇版本") { plan.returnToVersions() }
                    .frame(minHeight: Theme.Space.tap)
            } else {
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

    private var versionChoices: some View {
        let matching = plan.matchingCount
        let total = plan.existingEdits.count
        let old = plan.oldCount
        let unreadable = total - matching - old
        let ready = plan.versionsReady
        return VStack(spacing: Theme.Space.lg) {
            heading("選擇版本", symbol: "photo.on.rectangle.angled")
            VStack(spacing: Theme.Space.sm) {
                if ready {
                    Button("使用已有修圖（\(matching) 張）", systemImage: "checkmark.circle") {
                        plan.useExistingEdits()
                    }
                    .buttonStyle(GoldButtonStyle())
                    .disabled(matching == 0)
                    .opacity(matching == 0 ? 0.55 : 1)
                    .accessibilityLabel(matching == 0
                        ? "使用已有修圖，沒有符合目前設定的修圖"
                        : matching == plan.photos.count
                            ? "使用已有修圖，全部 \(matching) 張都符合目前設定"
                            : "使用已有修圖，\(matching) 張符合目前設定，其餘 \(plan.photos.count - matching) 張用原相")
                    if matching > 0 {
                        Text(matching == plan.photos.count ? "全部修圖都符合目前設定。" : "只用符合目前設定的修圖，其餘 \(plan.photos.count - matching) 張用原相。")
                    } else {
                        Text("沒有符合目前設定的修圖。")
                    }
                    if unreadable > 0 {
                        Label("未能讀取 \(unreadable) 張預覽，請逐張檢查或用原相。", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(Theme.Status.warning)
                    }
                } else {
                    ProgressView(value: Double(plan.results.count), total: Double(max(1, total))) {
                        Text("正在核對本機版本 · \(plan.results.count) / \(total) 張")
                    }
                    .frame(minHeight: Theme.Space.tap)
                }
            }
            .font(Theme.Typography.body)
            .foregroundStyle(Theme.Text.secondary)
            VStack(spacing: Theme.Space.md) {
                SendOption(title: "逐張比較（\(total) 張）", symbol: "rectangle.split.2x1",
                           detail: ready && old > 0 ? "有 \(old) 張舊修圖，逐張選用才會傳送。" : "逐張選用原相或修圖。",
                           action: plan.review)
                SendOption(title: "全部用原相（\(plan.photos.count) 張）", symbol: "photo",
                           detail: "保留本機修圖，這次只傳原相。", action: plan.useOriginals)
            }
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

/// Version and destination cards share the same adaptive layout.
struct SendOption: View {
    let title: String
    let symbol: String
    let detail: String
    var unavailable = false
    let action: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let stacked = typeSize.isAccessibilitySize
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.Space.sm))
            : AnyLayout(HStackLayout(spacing: Theme.Space.md))
        return Button(action: action) {
            layout {
                Image(systemName: symbol)
                    .font(.title2)
                    .foregroundStyle(unavailable ? Theme.Text.secondary : Theme.Accent.gold)
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    Text(title).font(Theme.Typography.action)
                        .foregroundStyle(unavailable ? Theme.Text.secondary : Theme.Text.primary)
                    Text(detail).font(.subheadline).foregroundStyle(Theme.Text.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if !stacked {
                    Image(systemName: unavailable ? "exclamationmark.circle" : "chevron.right")
                        .foregroundStyle(Theme.Text.secondary)
                }
            }
            .padding(Theme.Space.gutter)
            .frame(minHeight: Theme.Space.tap)
            .galleryPanel()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .multilineTextAlignment(.leading)
        .accessibilityLabel(title)
        .accessibilityHint(detail)
    }
}
