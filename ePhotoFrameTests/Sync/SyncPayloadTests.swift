import XCTest
@testable import ePhotoFrame

@MainActor
final class SyncPayloadTests: XCTestCase {
    private var tempDir: URL!
    private var storage: PhotoStorage!
    private var libraryStore: LibraryStore!

    override func setUp() async throws {
        tempDir = try TestFixtures.makeTemporaryDirectory(prefix: "SyncPayloadTests")
        storage = PhotoStorage(baseDirectory: tempDir)
        libraryStore = LibraryStore(storage: storage)
    }

    override func tearDown() async throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    func testManifestEncodingDecodingRoundTripAndSanitizesPathTraversal() throws {
        let photoID = UUID()
        let transferID = UUID()
        let sentAt = Date(timeIntervalSince1970: 1_790_000_000)
        let data = TestFixtures.makeImageData(width: 400, height: 300, color: .systemBlue)
        let expectedSHA = SyncPayload.sha256Hex(for: data)

        let payload = SyncPayload(
            photoID: photoID,
            itemVersion: 2,
            variant: .processed,
            sha256: expectedSHA.uppercased(),
            filename: "../../etc/evil-photo.jpg",
            byteCount: data.count,
            senderDeviceName: "  Jason 的 iPhone  ",
            sentAt: sentAt,
            transferID: transferID
        )

        let encoded = try payload.encodedJSONData()
        let decoded = try SyncPayload.decodeJSON(from: encoded)

        XCTAssertEqual(decoded.version, SyncPayload.currentVersion)
        XCTAssertEqual(decoded.transferID, transferID)
        XCTAssertEqual(decoded.senderDeviceName, "Jason 的 iPhone")
        XCTAssertEqual(decoded.sentAt, sentAt)
        XCTAssertEqual(decoded.items.count, 1)

        let item = try XCTUnwrap(decoded.items.first)
        XCTAssertEqual(item.photoID, photoID)
        XCTAssertEqual(item.version, 2)
        XCTAssertEqual(item.variant, .processed)
        XCTAssertEqual(item.sha256, expectedSHA)
        XCTAssertEqual(item.filename, "evil-photo.jpg")
        XCTAssertFalse(item.filename.contains(".."))
        XCTAssertFalse(item.filename.contains("/"))
        XCTAssertEqual(item.byteCount, data.count)

        let rawJSON = try XCTUnwrap(String(data: encoded, encoding: .utf8))
        XCTAssertTrue(rawJSON.contains("\"photo_id\""))
        XCTAssertTrue(rawJSON.contains("\"version\""))
        XCTAssertTrue(rawJSON.contains("\"variant\""))
        XCTAssertTrue(rawJSON.contains("\"sha256\""))
        XCTAssertTrue(rawJSON.contains("\"filename\""))
        XCTAssertTrue(rawJSON.contains("\"sender_device_name\""))
        XCTAssertTrue(rawJSON.contains("\"sent_at\""))
    }

    func testManifestDecodingRejectsUnsupportedVersionOrEmptyItems() throws {
        let badVersionJSON = """
        {
          "version": 99,
          "transfer_id": "\(UUID().uuidString)",
          "sender_device_name": "iPhone",
          "sent_at": "2026-12-15T10:00:00Z",
          "items": []
        }
        """.data(using: .utf8)!

        XCTAssertThrowsError(try SyncPayload.decodeJSON(from: badVersionJSON)) { error in
            XCTAssertEqual(error as? SyncError, .invalidManifest)
        }
    }

    func testPayloadNeverContainsAPIKeyOrKeychainContent() throws {
        let sentinelAPIKey = "AIza-SECRET-KEYCHAIN-DO-NOT-SYNC-987654"
        let keyStore = InMemoryAPIKeyStore()
        try keyStore.saveAPIKey(sentinelAPIKey)
        XCTAssertEqual(try keyStore.loadAPIKey(), sentinelAPIKey)

        let original = TestFixtures.makeImageData(width: 600, height: 400, color: .systemTeal)
        let processed = TestFixtures.makeImageData(width: 800, height: 600, color: .systemYellow)
        let added = try libraryStore.add(imageDataList: [original])
        let photoID = added[0].id
        let processedName = try storage.saveProcessed(
            data: processed,
            photoID: photoID,
            fingerprint: "fp-test-001",
            fileExtension: "jpg"
        )
        libraryStore.attachProcessedResult(
            photoID: photoID,
            processedFilename: processedName,
            fingerprint: "fp-test-001"
        )

        let batch = try SyncPayloadBuilder.prepareBatch(
            from: libraryStore,
            senderDeviceName: "iPhone 17 Pro"
        )
        let jsonData = try batch.payload.encodedJSONData()
        let jsonString = try XCTUnwrap(String(data: jsonData, encoding: .utf8))

        XCTAssertFalse(jsonString.contains(sentinelAPIKey))
        XCTAssertFalse(jsonString.localizedCaseInsensitiveContains("apiKey"))
        XCTAssertFalse(jsonString.localizedCaseInsensitiveContains("api_key"))
        XCTAssertFalse(jsonString.localizedCaseInsensitiveContains("keychain"))
        XCTAssertFalse(jsonString.localizedCaseInsensitiveContains("gemini"))

        let controlData = try SyncPayload.makeEncoder().encode(NearbyControlMessage.manifest(batch.payload))
        let controlString = try XCTUnwrap(String(data: controlData, encoding: .utf8))
        XCTAssertFalse(controlString.contains(sentinelAPIKey))
    }

    func testPayloadBuilderSelectsProcessedWhenAIEnabledAndOriginalWhenDisabled() throws {
        let original = TestFixtures.makeImageData(width: 400, height: 225, color: .red)
        let processed = TestFixtures.makeImageData(width: 400, height: 300, color: .green)

        let added = try libraryStore.add(imageDataList: [original])
        let photoID = added[0].id
        let procName = try storage.saveProcessed(
            data: processed,
            photoID: photoID,
            fingerprint: "fp-xyz",
            fileExtension: "jpg"
        )
        libraryStore.attachProcessedResult(photoID: photoID, processedFilename: procName, fingerprint: "fp-xyz")

        // AI 開啟且有處理版本 -> 傳送 processed
        let processedBatch = try SyncPayloadBuilder.prepareBatch(from: libraryStore)
        XCTAssertEqual(processedBatch.payload.items.first?.variant, .processed)
        XCTAssertEqual(
            processedBatch.payload.items.first?.sha256,
            SyncPayload.sha256Hex(for: processed)
        )

        // 關閉 AI 總開關 -> 直接傳送原相
        libraryStore.setMaster(false)
        let originalBatch = try SyncPayloadBuilder.prepareBatch(from: libraryStore)
        XCTAssertEqual(originalBatch.payload.items.first?.variant, .original)
        XCTAssertEqual(
            originalBatch.payload.items.first?.sha256,
            SyncPayload.sha256Hex(for: original)
        )
    }

    func testProcessedVariantOverrideThrowsMissingLocalFileInsteadOfFallingBackToOriginal() throws {
        let original = TestFixtures.makeImageData(width: 400, height: 300, color: .orange)
        let added = try libraryStore.add(imageDataList: [original])
        let photoID = added[0].id

        // 情況 1：未曾儲存修圖檔，指定 .processed 絕不可靜靜改傳原相
        XCTAssertThrowsError(
            try SyncPayloadBuilder.prepareBatch(
                from: libraryStore,
                photoIDs: [photoID],
                variantOverride: .processed
            )
        ) { error in
            guard case SyncError.missingLocalFile = error else {
                return XCTFail("Expected SyncError.missingLocalFile, got \(error)")
            }
        }

        // 情況 2：曾經附掛修圖檔名，但磁碟修圖檔已遺失，指定 .processed 必須拋出 missingLocalFile
        let processed = TestFixtures.makeImageData(width: 400, height: 300, color: .purple)
        let procName = try storage.saveProcessed(
            data: processed,
            photoID: photoID,
            fingerprint: "fp-missing-test",
            fileExtension: "jpg"
        )
        libraryStore.attachProcessedResult(
            photoID: photoID,
            processedFilename: procName,
            fingerprint: "fp-missing-test"
        )
        try FileManager.default.removeItem(at: storage.processedURL(for: procName))

        XCTAssertThrowsError(
            try SyncPayloadBuilder.prepareBatch(
                from: libraryStore,
                photoIDs: [photoID],
                variantOverride: .processed
            )
        ) { error in
            XCTAssertEqual(error as? SyncError, .missingLocalFile(procName))
        }
    }

    func testSelectionBatchMixesVariantsPreservesOrderAndDetectsMissingOrTamperedFiles() async throws {
        let orig1 = TestFixtures.makeImageData(width: 300, height: 200, color: .red)
        let orig2 = TestFixtures.makeImageData(width: 300, height: 200, color: .green)
        let orig3 = TestFixtures.makeImageData(width: 300, height: 200, color: .blue)
        let proc1 = TestFixtures.makeImageData(width: 400, height: 300, color: .yellow)
        let proc3 = TestFixtures.makeImageData(width: 400, height: 300, color: .cyan)

        let added = try libraryStore.add(imageDataList: [orig1, orig2, orig3])
        let p1 = added[0]
        let p2 = added[1]
        let p3 = added[2]

        let proc1Name = try storage.saveProcessed(
            data: proc1, photoID: p1.id, fingerprint: "fp-1", fileExtension: "jpg"
        )
        let proc3Name = try storage.saveProcessed(
            data: proc3, photoID: p3.id, fingerprint: "fp-3", fileExtension: "jpg"
        )

        // 即使關閉 AI 總開關且 LibraryStore 未記錄 processedFilename，指定清單仍可混合傳送
        libraryStore.setMaster(false)
        let selections = [
            SyncPhotoSelection(
                photoID: p1.id,
                variant: .processed,
                filename: proc1Name,
                expectedSHA256: SyncPayload.sha256Hex(for: proc1)
            ),
            SyncPhotoSelection(
                photoID: p2.id,
                variant: .original,
                filename: p2.originalFilename,
                expectedSHA256: SyncPayload.sha256Hex(for: orig2)
            ),
            SyncPhotoSelection(
                photoID: p3.id,
                variant: .processed,
                filename: proc3Name,
                expectedSHA256: SyncPayload.sha256Hex(for: proc3)
            )
        ]

        let prepared = await SyncPayloadBuilder.prepareValidatedBatch(
            selections: selections,
            storage: storage,
            senderDeviceName: "iPhone"
        )
        XCTAssertTrue(prepared.issues.isEmpty)
        let batch = try XCTUnwrap(prepared.batch)
        XCTAssertEqual(batch.payload.version, SyncPayload.currentVersion)
        XCTAssertEqual(batch.payload.items.map(\.photoID), [p1.id, p2.id, p3.id])
        XCTAssertEqual(batch.payload.items.map(\.variant), [.processed, .original, .processed])
        XCTAssertEqual(batch.payload.items.map(\.version), [2, 1, 2])
        XCTAssertEqual(batch.payload.items.map(\.sha256), [
            SyncPayload.sha256Hex(for: proc1),
            SyncPayload.sha256Hex(for: orig2),
            SyncPayload.sha256Hex(for: proc3)
        ])

        // 竄改 p1 修圖檔、刪除 p3 修圖檔：不得改用原相替代，須回報兩者問題並仍建構 p2
        try Data("tampered-bytes".utf8).write(to: storage.processedURL(for: proc1Name), options: [.atomic])
        try FileManager.default.removeItem(at: storage.processedURL(for: proc3Name))

        let validatedAfterDamage = await SyncPayloadBuilder.prepareValidatedBatch(
            selections: selections,
            storage: storage,
            senderDeviceName: "iPhone"
        )
        XCTAssertEqual(validatedAfterDamage.issues.count, 2)
        guard case .fileChanged(let changedName, _, _) = validatedAfterDamage.issues[0].kind else {
            return XCTFail("Expected .fileChanged for p1")
        }
        XCTAssertEqual(changedName, proc1Name)
        guard case .missingFile(let missingName) = validatedAfterDamage.issues[1].kind else {
            return XCTFail("Expected .missingFile for p3")
        }
        XCTAssertEqual(missingName, proc3Name)

        let partialBatch = try XCTUnwrap(validatedAfterDamage.batch)
        XCTAssertEqual(partialBatch.payload.items.map(\.photoID), [p2.id])
        XCTAssertEqual(partialBatch.payload.items.first?.variant, .original)
    }

    func testStreamingFileHandleSHA256MatchesWholeDataAcrossMultipleChunks() async throws {
        // 建立大於預設 chunkSize 的本機檔案（約 700 KiB），驗證分段串流與背景計算結果一致
        var bigBytes = Data(count: 700 * 1024)
        bigBytes.withUnsafeMutableBytes { rawBuffer in
            guard let ptr = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return }
            for i in 0..<rawBuffer.count {
                ptr[i] = UInt8((i * 31 + 7) & 0xFF)
            }
        }

        let bigURL = tempDir.appendingPathComponent("big-sample.bin")
        try bigBytes.write(to: bigURL, options: [.atomic])

        let expectedSHA = SyncPayload.sha256Hex(for: bigBytes)
        let streamedDigest = try await Task.detached {
            XCTAssertFalse(Thread.isMainThread)
            return try SyncPayloadBuilder.computeSHA256AndByteCount(forFileAt: bigURL, chunkSize: 16 * 1024)
        }.value

        XCTAssertEqual(streamedDigest.sha256, expectedSHA)
        XCTAssertEqual(streamedDigest.byteCount, bigBytes.count)
    }

    func testCoordinatorSendSelectionsMixesVariantsAndReportsMissingFilesWithoutFallback() async throws {
        let orig1 = TestFixtures.makeImageData(width: 240, height: 180, color: .red)
        let orig2 = TestFixtures.makeImageData(width: 240, height: 180, color: .green)
        let proc1 = TestFixtures.makeImageData(width: 320, height: 240, color: .yellow)
        let added = try libraryStore.add(imageDataList: [orig1, orig2])
        let proc1Name = try storage.saveProcessed(
            data: proc1, photoID: added[0].id, fingerprint: "fp-coord-1", fileExtension: "jpg"
        )

        let fakeNearby = FakeSyncTransport(kind: .nearby)
        let coordinator = SyncCoordinator(
            libraryStore: libraryStore,
            transport: fakeNearby,
            deviceNameProvider: { "iPhone" }
        )
        let peer = SyncPeer(id: "ipad-1", displayName: "iPad")

        let selections = [
            SyncPhotoSelection(
                photoID: added[0].id,
                variant: .processed,
                filename: proc1Name,
                expectedSHA256: SyncPayload.sha256Hex(for: proc1)
            ),
            SyncPhotoSelection(
                photoID: added[1].id,
                variant: .original,
                filename: added[1].originalFilename,
                expectedSHA256: SyncPayload.sha256Hex(for: orig2)
            )
        ]

        let outcome = await coordinator.send(selections: selections, via: .nearby, to: .nearbyPeer(peer))
        guard case .confirmedByPeer(_, let count, _) = outcome else {
            return XCTFail("Expected confirmedByPeer, got \(outcome)")
        }
        XCTAssertEqual(count, 2)
        XCTAssertEqual(fakeNearby.sentBatches.count, 1)
        XCTAssertEqual(fakeNearby.sentBatches[0].payload.items.map(\.variant), [.processed, .original])

        // 刪除修圖檔後再送：只傳有效第 2 張，第 1 張回報缺檔失敗，絕不回退成原相
        try FileManager.default.removeItem(at: storage.processedURL(for: proc1Name))
        let partialOutcome = await coordinator.send(selections: selections, via: .nearby, to: .nearbyPeer(peer))
        guard case .failed(_, let retryable, let succeeded) = partialOutcome else {
            return XCTFail("Expected partial .failed, got \(partialOutcome)")
        }
        XCTAssertEqual(succeeded, [added[1].id])
        XCTAssertEqual(retryable.map(\.photoID), [added[0].id])
        XCTAssertEqual(fakeNearby.sentBatches.count, 2)
        XCTAssertEqual(fakeNearby.sentBatches[1].payload.items.map(\.photoID), [added[1].id])
    }

    func testPayloadBuilderDefaultSelectionRespectsProcessedOriginAndPreservesOverrides() async throws {
        let origData = TestFixtures.makeImageData(width: 200, height: 150, color: .systemBlue, format: .png)
        let procData = TestFixtures.makeImageData(width: 240, height: 180, color: .systemYellow, format: .png)
        let added = try libraryStore.add(imageDataList: Array(repeating: origData, count: 7))

        let fpPosture = EnhancementCoordinator.makePoseFingerprint(
            originalData: origData,
            intent: .posture
        )
        let sigPosture = ProtectedPoseSignature.make(intent: .posture)
        let sigRedesign = ProtectedPoseSignature.make(intent: .redesign)
        let sigLegacyV3 = ProtectedPoseSignature.make(styles: [.posture])

        // p0: .protectedPose v4 簽名相符
        let proc0 = try storage.saveProcessed(data: procData, photoID: added[0].id, fingerprint: fpPosture, fileExtension: "png")
        libraryStore.attachProtectedPoseResult(
            photoID: added[0].id, processedFilename: proc0, fingerprint: fpPosture, signature: sigPosture
        )

        // p1: .protectedPose v4 簽名不符（不同檔位 redesign vs 目前 posture）
        let proc1 = try storage.saveProcessed(data: procData, photoID: added[1].id, fingerprint: "fp-redesign", fileExtension: "png")
        libraryStore.attachProtectedPoseResult(
            photoID: added[1].id, processedFilename: proc1, fingerprint: "fp-redesign", signature: sigRedesign
        )

        // p2: .received（即使本機 pose 關閉仍預設採用）
        let proc2 = try storage.saveProcessed(data: procData, photoID: added[2].id, fingerprint: "sync-sha", fileExtension: "png")
        libraryStore.attachProcessedResult(photoID: added[2].id, processedFilename: proc2, fingerprint: "sync-sha")
        libraryStore.setOption(photo: added[2].id, option: .pose, value: false)

        // p5: .protectedPose 簽名相符但磁碟缺檔 -> 預設安全回落原相
        let proc5 = try storage.saveProcessed(data: procData, photoID: added[5].id, fingerprint: fpPosture, fileExtension: "png")
        libraryStore.attachProtectedPoseResult(
            photoID: added[5].id, processedFilename: proc5, fingerprint: fpPosture, signature: sigPosture
        )
        try FileManager.default.removeItem(at: storage.processedURL(for: proc5))

        // p6: .protectedPose 舊 v3 樣式簽名 -> 絕不預設採用，僅可於明確 override 時送出
        let proc6 = try storage.saveProcessed(data: procData, photoID: added[6].id, fingerprint: "fp-v3", fileExtension: "png")
        libraryStore.attachProtectedPoseResult(
            photoID: added[6].id, processedFilename: proc6, fingerprint: "fp-v3", signature: sigLegacyV3
        )

        // p3 (.legacyLocal) 與 p4 (nil) 須於 attachProtectedPoseResult 之後再寫入檔案並保存到 manifest，避免被清理孤立檔移除
        let proc3 = try storage.saveProcessed(data: procData, photoID: added[3].id, fingerprint: fpPosture, fileExtension: "png")
        let proc4 = try storage.saveProcessed(data: procData, photoID: added[4].id, fingerprint: fpPosture, fileExtension: "png")

        var manifestPhotos = libraryStore.photos
        manifestPhotos[3].processedFilename = proc3
        manifestPhotos[3].processedFingerprint = fpPosture
        manifestPhotos[3].processedOrigin = .legacyLocal
        manifestPhotos[4].processedFilename = proc4
        manifestPhotos[4].processedFingerprint = fpPosture
        manifestPhotos[4].processedOrigin = nil
        try storage.save(LibraryManifest(
            selectedPhotoID: libraryStore.selectedPhotoID,
            aiSettings: libraryStore.aiSettings,
            photos: manifestPhotos
        ))
        let reloaded = LibraryStore(storage: storage)
        XCTAssertNil(reloaded.photos[4].processedOrigin)

        // 1. masterEnabled == true，無 variantOverride：只有 p0 與 p2 送 .processed
        let syncBatch = try SyncPayloadBuilder.prepareBatch(from: reloaded, senderDeviceName: "iPhone")
        XCTAssertEqual(
            syncBatch.payload.items.map(\.variant),
            [.processed, .original, .processed, .original, .original, .original, .original]
        )
        await reloaded.waitForLegacyClassification()
        let asyncBatch = try await SyncPayloadBuilder.prepareBatchAsync(from: reloaded, senderDeviceName: "iPhone")
        XCTAssertEqual(asyncBatch.payload.items.map(\.variant), syncBatch.payload.items.map(\.variant))

        // 2. masterEnabled == false，無 variantOverride：全部送 .original
        reloaded.setMaster(false)
        let masterOffBatch = try SyncPayloadBuilder.prepareBatch(from: reloaded, senderDeviceName: "iPhone")
        XCTAssertEqual(masterOffBatch.payload.items.map(\.variant), Array(repeating: .original, count: 7))

        // 3. 明確 override 行為不變：.original 強制送原相；.processed 即使 masterOff 且屬 .legacyLocal／舊 v3 簽名仍送修圖；缺檔拋 missingLocalFile
        reloaded.setMaster(true)
        let forcedOriginal = try SyncPayloadBuilder.prepareBatch(
            from: reloaded,
            photoIDs: [added[0].id, added[2].id],
            variantOverride: .original
        )
        XCTAssertEqual(forcedOriginal.payload.items.map(\.variant), [.original, .original])

        reloaded.setMaster(false)
        let forcedProcessedLegacy = try SyncPayloadBuilder.prepareBatch(
            from: reloaded,
            photoIDs: [added[3].id, added[6].id],
            variantOverride: .processed
        )
        XCTAssertEqual(forcedProcessedLegacy.payload.items.map(\.variant), [.processed, .processed])
        XCTAssertEqual(forcedProcessedLegacy.payload.items.first?.sha256, SyncPayload.sha256Hex(for: procData))

        XCTAssertThrowsError(
            try SyncPayloadBuilder.prepareBatch(
                from: reloaded,
                photoIDs: [added[5].id],
                variantOverride: .processed
            )
        ) { error in
            XCTAssertEqual(error as? SyncError, .missingLocalFile(proc5))
        }
    }

    func testSyncPayloadIgnoresUnselectedAndDiscardedCandidatesAndMatchesAllV4Intents() async throws {
        let sentinelKey = "AIza-SYNC-CANDIDATE-ISOLATION-KEY"
        let keyStore = InMemoryAPIKeyStore(initialKey: sentinelKey)
        let routeStore = InMemoryGeminiEndpointStore()
        try routeStore.saveCustom(try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid/private"))
        XCTAssertEqual(try keyStore.loadAPIKey(), sentinelKey)

        let origData = TestFixtures.makeImageData(width: 200, height: 150, color: .systemBlue, format: .png)
        let arrangeData = TestFixtures.makeImageData(width: 240, height: 180, color: .systemYellow, format: .png)
        let redesignData = TestFixtures.makeImageData(width: 260, height: 195, color: .systemGreen, format: .png)
        let receivedData = TestFixtures.makeImageData(width: 220, height: 165, color: .systemTeal, format: .png)
        let candidateData = TestFixtures.makeImageData(width: 300, height: 225, color: .systemRed, format: .png)
        let origDigest = EnhancementCoordinator.sha256Hex(for: origData)

        let added = try libraryStore.add(imageDataList: Array(repeating: origData, count: 5))
        let candidateStore = PoseCandidateStore(baseDirectory: tempDir)

        // p0: 未選用之暫存候選 -> 只傳原相
        _ = try candidateStore.saveCandidate(
            runID: UUID(),
            candidateID: UUID(),
            proposalIndex: 0,
            photoID: added[0].id,
            intent: .posture,
            originalFilename: added[0].originalFilename,
            originalDigest: origDigest,
            masterEnabled: true,
            options: .default,
            route: .direct,
            pngData: candidateData
        )

        // p1: 已正式採用 .arrange v4 + 另有未選暫存候選 -> 只傳已採用 arrangeData
        libraryStore.setPoseIntent(photo: added[1].id, enabled: true, intent: .arrange)
        let fpArrange = EnhancementCoordinator.makePoseFingerprint(originalData: origData, intent: .arrange)
        let procArrange = try storage.saveProcessed(data: arrangeData, photoID: added[1].id, fingerprint: fpArrange, fileExtension: "png")
        libraryStore.attachProtectedPoseResult(
            photoID: added[1].id,
            processedFilename: procArrange,
            fingerprint: fpArrange,
            signature: ProtectedPoseSignature.make(intent: .arrange)
        )
        _ = try candidateStore.saveCandidate(
            runID: UUID(),
            candidateID: UUID(),
            proposalIndex: 0,
            photoID: added[1].id,
            intent: .arrange,
            originalFilename: added[1].originalFilename,
            originalDigest: origDigest,
            masterEnabled: true,
            options: libraryStore.photos[1].options,
            route: .direct,
            pngData: candidateData
        )

        // p2: 已正式採用 .redesign v4 + 已放棄暫存候選 -> 只傳已採用 redesignData
        libraryStore.setPoseIntent(photo: added[2].id, enabled: true, intent: .redesign)
        let fpRedesign = EnhancementCoordinator.makePoseFingerprint(originalData: origData, intent: .redesign)
        let procRedesign = try storage.saveProcessed(data: redesignData, photoID: added[2].id, fingerprint: fpRedesign, fileExtension: "png")
        libraryStore.attachProtectedPoseResult(
            photoID: added[2].id,
            processedFilename: procRedesign,
            fingerprint: fpRedesign,
            signature: ProtectedPoseSignature.make(intent: .redesign)
        )
        let discardedRun2 = UUID()
        _ = try candidateStore.saveCandidate(
            runID: discardedRun2,
            candidateID: UUID(),
            proposalIndex: 0,
            photoID: added[2].id,
            intent: .redesign,
            originalFilename: added[2].originalFilename,
            originalDigest: origDigest,
            masterEnabled: true,
            options: libraryStore.photos[2].options,
            route: .direct,
            pngData: candidateData
        )
        candidateStore.discard(runID: discardedRun2)

        // p3: 未修圖 + 已放棄暫存候選 -> 只傳原相
        let discardedRun3 = UUID()
        _ = try candidateStore.saveCandidate(
            runID: discardedRun3,
            candidateID: UUID(),
            proposalIndex: 0,
            photoID: added[3].id,
            intent: .posture,
            originalFilename: added[3].originalFilename,
            originalDigest: origDigest,
            masterEnabled: true,
            options: .default,
            route: .direct,
            pngData: candidateData
        )
        candidateStore.discard(runID: discardedRun3)

        // p4: .received（即使 pose=false）+ 未選暫存候選 -> 只傳 receivedData
        let procReceived = try storage.saveProcessed(data: receivedData, photoID: added[4].id, fingerprint: "sync-rx", fileExtension: "png")
        libraryStore.attachProcessedResult(photoID: added[4].id, processedFilename: procReceived, fingerprint: "sync-rx")
        libraryStore.setOption(photo: added[4].id, option: .pose, value: false)
        _ = try candidateStore.saveCandidate(
            runID: UUID(),
            candidateID: UUID(),
            proposalIndex: 0,
            photoID: added[4].id,
            intent: .posture,
            originalFilename: added[4].originalFilename,
            originalDigest: origDigest,
            masterEnabled: true,
            options: .default,
            route: .direct,
            pngData: candidateData
        )

        let syncBatch = try SyncPayloadBuilder.prepareBatch(from: libraryStore, senderDeviceName: "iPhone")
        let asyncBatch = try await SyncPayloadBuilder.prepareBatchAsync(from: libraryStore, senderDeviceName: "iPhone")

        for batch in [syncBatch, asyncBatch] {
            XCTAssertEqual(batch.payload.items.map(\.variant), [.original, .processed, .processed, .original, .processed])
            XCTAssertEqual(
                batch.payload.items.map(\.sha256),
                [
                    SyncPayload.sha256Hex(for: origData),
                    SyncPayload.sha256Hex(for: arrangeData),
                    SyncPayload.sha256Hex(for: redesignData),
                    SyncPayload.sha256Hex(for: origData),
                    SyncPayload.sha256Hex(for: receivedData)
                ]
            )
            XCTAssertFalse(batch.stagedPhotos.contains { $0.fileURL.path.contains(PoseCandidateStore.candidatesDirectoryName) })
            let encoded = try XCTUnwrap(String(data: try batch.payload.encodedJSONData(), encoding: .utf8))
            XCTAssertFalse(encoded.contains(sentinelKey))
            XCTAssertFalse(encoded.contains("proxy.example.invalid"))
            XCTAssertFalse(encoded.contains(PoseCandidateStore.candidatesDirectoryName))
        }
    }
}
