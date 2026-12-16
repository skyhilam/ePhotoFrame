import XCTest
@testable import ePhotoFrame

@MainActor
final class SendPlanTests: XCTestCase {
    private var library: LibraryStore!
    private var keys: InMemoryAPIKeyStore!
    private var routes: InMemoryGeminiEndpointStore!
    private var enhancer: EnhancementCoordinator!

    override func setUp() async throws {
        MockURLProtocol.reset()
        library = try makeTestLibrary()
        try library.add(imageDataList: [TestFixtures.makeImageData(width: 64, height: 36)])
        keys = InMemoryAPIKeyStore(initialKey: UUID().uuidString)
        routes = InMemoryGeminiEndpointStore()
        enhancer = EnhancementCoordinator(
            libraryStore: library, apiKeyStore: keys, routeStore: routes,
            planner: EnhancementPlanner(personDetector: StubPersonDetector(containsPerson: false)),
            client: GeminiImageClient(session: MockURLProtocol.makeSession())
        )
    }

    override func tearDown() async throws {
        MockURLProtocol.reset()
    }

    private func makePlan() -> SendPlan {
        SendPlan(library: library, enhancer: enhancer, keys: keys, routes: routes)
    }

    func testExistingEditLosesAutomaticSelectionWhenMasterTurnsOff() async throws {
        try routes.saveCustom(try GeminiEndpoint.normalizeCustomBase("https://test.invalid"))
        try mockSuccess()
        let first = makePlan()
        await first.check()
        first.consent()
        await first.process()
        let cached = try XCTUnwrap(library.selectedPhoto)
        try library.add(imageDataList: [TestFixtures.makeImageData(width: 56, height: 32)])
        try keys.deleteAPIKey()
        let plan = makePlan()
        await plan.check()
        XCTAssertEqual(plan.step, .missingKey)
        plan.useExistingEdits()
        XCTAssertNotNil(plan.selectedEdits[cached.id])
        library.setMaster(false)
        XCTAssertNil(plan.selectedEdits[cached.id])
        XCTAssertEqual(MockURLProtocol.requests().count, 2)
    }

    func testOldFileRequiresExplicitOptInBeforeDelivery() throws {
        let photo = try XCTUnwrap(library.selectedPhoto)
        let name = try library.storage.saveProcessed(
            data: TestFixtures.makeImageData(width: 80, height: 60), photoID: photo.id,
            fingerprint: "old", fileExtension: "jpg"
        )
        library.attachProcessedResult(photoID: photo.id, processedFilename: name, fingerprint: "old")
        library.setMaster(false)
        let plan = makePlan()
        plan.useExistingEdits()
        XCTAssertEqual(plan.reviewPhotos.first?.processedFilename, name)
        XCTAssertTrue(plan.selectedEdits.isEmpty)
        XCTAssertTrue(MockURLProtocol.requests().isEmpty)
    }

    func testExistingPreviewChecksEffectiveOptionsWithoutKeyAndRejectsLateResult() async throws {
        library.applyToAll(.pose, value: false)
        let photo = try XCTUnwrap(library.selectedPhoto)
        let data = try library.storage.loadOriginalData(filename: photo.originalFilename)
        let fingerprint = EnhancementCoordinator.makeFingerprint(originalData: data, effectiveOptions: photo.options)
        let filename = try library.storage.saveProcessed(
            data: data, photoID: photo.id, fingerprint: fingerprint, fileExtension: "jpg"
        )
        library.attachProcessedResult(photoID: photo.id, processedFilename: filename, fingerprint: fingerprint)
        let plan = SendPlan(
            library: library, enhancer: enhancer, keys: UnexpectedKeyStore(), routes: UnexpectedEndpointStore()
        )
        plan.useExistingEdits()
        XCTAssertTrue(plan.selectedEdits.isEmpty)
        let current = await EditorPreview.load(library.photos[0], masterEnabled: true, storage: library.storage)
        plan.acceptPreview(current)
        XCTAssertTrue(current.identical)
        XCTAssertEqual(plan.results[photo.id], .reusedCached)
        XCTAssertTrue(plan.usesEdit(photo.id))

        plan.chooseDestination()
        XCTAssertNil(plan.outdatedReviewIndex)
        library.setOption(photo: photo.id, option: .quality, value: false)
        XCTAssertEqual(plan.outdatedReviewIndex, 0)
        plan.review()
        let stale = await EditorPreview.load(library.photos[0], masterEnabled: true, storage: library.storage)
        plan.acceptPreview(stale)
        XCTAssertNil(plan.outdatedReviewIndex)
        plan.acceptPreview(current)
        XCTAssertEqual(plan.results[photo.id], .stale)
        XCTAssertFalse(plan.usesEdit(photo.id))
        plan.selectEdit(true, for: photo.id)
        plan.acceptPreview(stale)
        XCTAssertEqual(plan.selectedEdits[photo.id]?.processedFilename, filename)
        XCTAssertTrue(MockURLProtocol.requests().isEmpty)
    }

    func testMixedCacheCanReopenExistingEditsAfterChoosingOriginalsWithoutKey() async throws {
        try routes.saveCustom(try GeminiEndpoint.normalizeCustomBase("https://test.invalid"))
        try mockSuccess()
        let first = makePlan()
        await first.check()
        first.consent()
        await first.process()
        let cached = try XCTUnwrap(library.selectedPhoto)
        let old = try library.add(imageDataList: [TestFixtures.makeImageData(width: 56, height: 32)])[0]
        let name = try library.storage.saveProcessed(
            data: TestFixtures.makeImageData(width: 80, height: 60), photoID: old.id,
            fingerprint: "older", fileExtension: "jpg"
        )
        library.attachProcessedResult(photoID: old.id, processedFilename: name, fingerprint: "older")
        try keys.deleteAPIKey()
        let plan = makePlan()
        await plan.check()
        XCTAssertEqual(plan.step, .missingKey)
        plan.useOriginals()
        XCTAssertTrue(plan.offersExistingEdits)
        plan.useExistingEdits()
        XCTAssertEqual(plan.step, .review)
        XCTAssertEqual(plan.reviewPhotos.map(\.id), [cached.id, old.id])
        XCTAssertEqual(Set(plan.selectedEdits.keys), [cached.id])
        XCTAssertEqual(MockURLProtocol.requests().count, 2)
    }

    func testOldEditIsComparableButNeverSelectedByDefault() async throws {
        let photo = try XCTUnwrap(library.selectedPhoto)
        let name = try library.storage.saveProcessed(
            data: TestFixtures.makeImageData(width: 80, height: 60), photoID: photo.id,
            fingerprint: "older", fileExtension: "jpg"
        )
        library.attachProcessedResult(photoID: photo.id, processedFilename: name, fingerprint: "older")
        let plan = makePlan()
        await plan.check()
        XCTAssertEqual(plan.step, .consent)
        plan.useExistingEdits()
        XCTAssertEqual(plan.reviewPhotos.first?.processedFilename, name)
        XCTAssertNil(plan.selectedEdits[photo.id])
        let preview = await EditorPreview.load(library.photos[0], masterEnabled: true, storage: library.storage)
        plan.acceptPreview(preview)
        XCTAssertEqual(plan.results[photo.id], .stale)
        XCTAssertEqual(plan.resultTitle(for: photo.id), "舊修圖，未套用")
        XCTAssertFalse(plan.usesEdit(photo.id))
        plan.selectEdit(true, for: photo.id)
        XCTAssertEqual(plan.resultTitle(for: photo.id), "已選舊修圖")
        XCTAssertEqual(plan.selectedEdits[photo.id]?.processedFilename, name)
        plan.selectEdit(false, for: photo.id)
        XCTAssertTrue(plan.selectedEdits.isEmpty)
        plan.consent()
        await plan.process()
        XCTAssertTrue(MockURLProtocol.requests().isEmpty)
        XCTAssertTrue(library.storage.processedFileExists(filename: name))
    }

    func testHTTP400IdentifiesApprovedProxyWithoutDisclosingDestination() async throws {
        library.applyToAll(.pose, value: false)
        let photo = try XCTUnwrap(library.selectedPhoto)
        let name = try library.storage.saveProcessed(
            data: TestFixtures.makeImageData(width: 80, height: 60), photoID: photo.id,
            fingerprint: "older", fileExtension: "jpg"
        )
        library.attachProcessedResult(photoID: photo.id, processedFilename: name, fingerprint: "older")
        try routes.saveCustom(try GeminiEndpoint.normalizeCustomBase("https://private.invalid"))
        MockURLProtocol.setHandler { request, _ in
            let response = HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 400,
                                           httpVersion: nil, headerFields: nil)
            return (try XCTUnwrap(response), Data(#"{"error":{"message":"private.invalid"}}"#.utf8))
        }
        let plan = makePlan()
        await plan.check()
        plan.consent()
        await plan.process()
        XCTAssertEqual(plan.step, .issue)
        XCTAssertTrue(plan.issue.contains("自訂代理 · HTTP 400"))
        XCTAssertEqual(plan.results[plan.photos[0].id], .failed("自訂代理 · HTTP 400"))
        XCTAssertFalse(plan.issue.contains("private.invalid"))
        plan.useExistingEdits()
        let preview = await EditorPreview.load(library.photos[0], masterEnabled: true, storage: library.storage)
        plan.acceptPreview(preview)
        XCTAssertEqual(plan.priorFailures[photo.id], "自訂代理 · HTTP 400")
        XCTAssertEqual(plan.resultTitle(for: photo.id), "舊修圖，未套用")
        XCTAssertTrue(plan.selectedEdits.isEmpty)
        XCTAssertEqual(MockURLProtocol.requests().count, 1)
    }

    func testReopeningPendingSendSkipsChecksAndKeyEvenWithNewPhotos() async throws {
        let photo = try XCTUnwrap(library.selectedPhoto)
        let data = try library.storage.loadOriginalData(filename: photo.originalFilename)
        let store = PendingSendStore(storage: library.storage)
        let record = try store.create(items: [
            PendingSendItem(photoID: photo.id, variant: .original, originalFilename: photo.originalFilename,
                            originalSHA256: SyncPayload.sha256Hex(for: data), byteCount: data.count)
        ])
        try library.add(imageDataList: [TestFixtures.makeImageData(width: 48, height: 48)])
        let savedBytes = try Data(contentsOf: store.fileURL)
        let detector = StubPersonDetector(containsPerson: false)
        let noKey = UnexpectedKeyStore()
        let noRoutes = UnexpectedEndpointStore()
        let coordinator = EnhancementCoordinator(
            libraryStore: library, apiKeyStore: noKey, routeStore: noRoutes,
            planner: EnhancementPlanner(personDetector: detector),
            client: GeminiImageClient(session: MockURLProtocol.makeSession())
        )
        let plan = SendPlan(library: library, enhancer: coordinator, keys: noKey, routes: noRoutes)
        plan.useExistingEdits()
        XCTAssertNotEqual(plan.step, .checking)
        await plan.check()
        plan.consent()
        await plan.process()
        plan.useOriginals()
        XCTAssertNotEqual(plan.step, .destination)
        XCTAssertEqual(plan.checked, 0)
        XCTAssertTrue(plan.uploads.isEmpty)
        XCTAssertEqual(detector.callCount, 0)
        XCTAssertTrue(MockURLProtocol.requests().isEmpty)
        guard case .pending(let saved) = store.load() else { return XCTFail("Missing batch") }
        XCTAssertEqual(saved.batchID, record.batchID)
        XCTAssertEqual(saved.unconfirmedItems.map(\.photoID), [photo.id])
        XCTAssertEqual(try Data(contentsOf: store.fileURL), savedBytes)
    }

    func testUnreadablePendingSendNeverStartsNewChecksSilently() async throws {
        let store = PendingSendStore(storage: library.storage)
        try Data("damaged".utf8).write(to: store.fileURL)
        let plan = makePlan()
        await plan.check()
        XCTAssertEqual(plan.checked, 0)
        XCTAssertNotEqual(plan.step, .checking)
        XCTAssertNotEqual(plan.step, .consent)
        XCTAssertTrue(MockURLProtocol.requests().isEmpty)
    }

    private func requestPrompts() throws -> [String] {
        try MockURLProtocol.requests().map { recorded in
            let body = try XCTUnwrap(recorded.bodyData)
            let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
            let input = try XCTUnwrap(json["input"] as? [[String: Any]])
            return try XCTUnwrap(input.first?["text"] as? String)
        }
    }

    private func mockSuccess() throws {
        let image = TestFixtures.makeImageData(width: 64, height: 48, color: .blue)
        let response = try JSONSerialization.data(withJSONObject: [
            "steps": [["type": "model_output", "content": [
                ["type": "image", "mime_type": "image/jpeg", "data": image.base64EncodedString()]
            ]]]
        ])
        MockURLProtocol.setHandler { request, _ in
            let url = try XCTUnwrap(request.url)
            let http = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
            return (try XCTUnwrap(http), response)
        }
    }

    func testConsentGatesUploadAndCacheGoesStraightToReviewWithoutKey() async throws {
        try mockSuccess()
        let plan = makePlan()
        let photo = try XCTUnwrap(library.selectedPhoto)
        await plan.check()
        XCTAssertEqual(plan.step, .consent)
        XCTAssertEqual(plan.uploads, [photo])
        await plan.process()
        XCTAssertTrue(MockURLProtocol.requests().isEmpty)

        plan.consent()
        await plan.process()
        XCTAssertEqual(plan.step, .review)
        XCTAssertEqual(plan.processed, 1)
        XCTAssertEqual(plan.reviewPhotos, library.photos)
        XCTAssertEqual(plan.results[photo.id], .enhanced)
        XCTAssertNotNil(plan.selectedEdits[photo.id]?.processedFilename)
        XCTAssertEqual(MockURLProtocol.requests().count, 2)
        let prompts = try requestPrompts()
        XCTAssertTrue(prompts[0].contains("畫質修復"))
        XCTAssertFalse(prompts[0].contains("擴圖"))
        XCTAssertTrue(prompts[1].contains("智能擴圖"))
        XCTAssertFalse(prompts[1].contains("畫質"))

        try keys.deleteAPIKey()
        let cached = makePlan()
        await cached.check()
        XCTAssertEqual(cached.step, .review)
        XCTAssertEqual(cached.results[photo.id], .reusedCached)
        XCTAssertTrue(cached.uploads.isEmpty)
        XCTAssertEqual(cached.selectedEdits, plan.selectedEdits)
        XCTAssertEqual(MockURLProtocol.requests().count, 2)
        cached.useOriginals()
        XCTAssertEqual(cached.step, .destination)
        XCTAssertTrue(cached.selectedEdits.isEmpty)
        XCTAssertEqual(library.photos, plan.reviewPhotos)
    }

    func testMasterOffAndSkippedOptionsBypassConsentAndUpload() async throws {
        library.setMaster(false)
        XCTAssertEqual(makePlan().step, .destination)
        library.setMaster(true)
        library.applyToAll(.quality, value: false)
        library.applyToAll(.expand, value: false)
        let plan = makePlan()
        await plan.check()
        XCTAssertEqual(plan.step, .destination)
        XCTAssertTrue(plan.uploads.isEmpty)
        XCTAssertEqual(plan.results[plan.photos[0].id], .usedOriginal([.noPersonDetected]))
        XCTAssertTrue(MockURLProtocol.requests().isEmpty)
    }

    func testMissingKeyBeforeConsentAndKeyRemovedDuringProcessingAllowOriginals() async throws {
        try keys.deleteAPIKey()
        let plan = makePlan()
        await plan.check()
        XCTAssertEqual(plan.step, .missingKey)
        XCTAssertFalse(plan.issue.isEmpty)
        plan.consent()
        XCTAssertEqual(plan.step, .missingKey)

        try keys.saveAPIKey(UUID().uuidString)
        plan.keySaved()
        XCTAssertEqual(plan.step, .consent)
        plan.consent()
        try keys.deleteAPIKey()
        await plan.process()
        XCTAssertEqual(plan.step, .issue)
        XCTAssertTrue(plan.needsKey)
        XCTAssertEqual(plan.issue, AIError.missingKey.localizedDescription)
        plan.useOriginals()
        XCTAssertEqual(plan.step, .destination)
        XCTAssertTrue(plan.selectedEdits.isEmpty)
        XCTAssertTrue(MockURLProtocol.requests().isEmpty)
    }

    func testHTTPAndOfflineIssuesOfferOriginalsWithoutAutomaticRetry() async throws {
        let cases: [(Int?, String, Bool)] = [
            (401, "401", true), (429, "429", false), (503, "503", false), (nil, "離線", false)
        ]
        for (status, expected, needsKey) in cases {
            MockURLProtocol.setHandler { request, _ in
                guard let status else { throw URLError(.notConnectedToInternet) }
                let url = try XCTUnwrap(request.url)
                let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)
                return (try XCTUnwrap(response), Data(#"{"error":{"message":"private-detail"}}"#.utf8))
            }
            let plan = makePlan()
            await plan.check()
            plan.consent()
            await plan.process()
            XCTAssertEqual(plan.step, .issue)
            XCTAssertEqual(plan.needsKey, needsKey)
            XCTAssertTrue(plan.issue.contains(expected))
            XCTAssertFalse(plan.issue.contains("private-detail"))
            XCTAssertEqual(plan.processed, 0)
            plan.useOriginals()
            await plan.process()
            XCTAssertEqual(plan.step, .destination)
            XCTAssertTrue(plan.selectedEdits.isEmpty)
            XCTAssertEqual(MockURLProtocol.requests().count, 1)
        }
    }

    func testHTTP400InvalidKeyOffersKeyChangeWithoutGenericMessage() async throws {
        let payload = #"[{"error":{"code":400,"message":"API key not valid. Please pass a valid API key.","status":"INVALID_ARGUMENT","details":[{"reason":"API_KEY_INVALID"}]}}]"#
        MockURLProtocol.setHandler { request, _ in
            let url = try XCTUnwrap(request.url)
            let response = HTTPURLResponse(url: url, statusCode: 400, httpVersion: nil, headerFields: nil)
            return (try XCTUnwrap(response), Data(payload.utf8))
        }

        let plan = makePlan()
        await plan.check()
        plan.consent()
        await plan.process()

        XCTAssertEqual(plan.step, .issue)
        XCTAssertTrue(plan.needsKey)
        XCTAssertFalse(plan.issue.contains("Google 未能完成修圖"))
        XCTAssertFalse(plan.issue.contains("請稍後再試"))
        XCTAssertTrue(plan.issue.contains("GEM-KEY-INVALID"))
        XCTAssertEqual(MockURLProtocol.requests().count, 1)

        plan.useOriginals()
        XCTAssertEqual(plan.step, .destination)
        XCTAssertTrue(plan.selectedEdits.isEmpty)
    }

    func testIssueMetadataSuppressesRetryForUnknownAndLocationAndResetsAfterKeySaved() async throws {
        // 1. 未知 400：不允許/不建議重試，提供安全建議
        MockURLProtocol.setHandler { request, _ in
            let url = try XCTUnwrap(request.url)
            let response = HTTPURLResponse(url: url, statusCode: 400, httpVersion: nil, headerFields: nil)
            return (try XCTUnwrap(response), Data(#"{"error":{"code":400,"message":"opaque-server-detail"}}"#.utf8))
        }
        let unknownPlan = makePlan()
        await unknownPlan.check()
        unknownPlan.consent()
        await unknownPlan.process()
        XCTAssertEqual(unknownPlan.step, .issue)
        XCTAssertEqual(unknownPlan.issueCategory, .unknown)
        XCTAssertFalse(unknownPlan.issueAllowsRetry)
        XCTAssertFalse(unknownPlan.issueRecommendsRetry)
        XCTAssertFalse((unknownPlan.issueSuggestion ?? "").contains("重試"))
        XCTAssertFalse((unknownPlan.issueSuggestion ?? "").contains("稍後再試"))
        XCTAssertFalse((unknownPlan.issueSuggestion ?? "").contains("opaque-server-detail"))

        // 2. 地區不支援：公開 locationUnsupported 類別以顯示官方支援地區連結，且不建議重試
        MockURLProtocol.setHandler { request, _ in
            let url = try XCTUnwrap(request.url)
            let response = HTTPURLResponse(url: url, statusCode: 400, httpVersion: nil, headerFields: nil)
            return (try XCTUnwrap(response), Data(#"{"error":{"code":400,"message":"User location is not supported for the API use.","status":"FAILED_PRECONDITION"}}"#.utf8))
        }
        let locationPlan = makePlan()
        await locationPlan.check()
        locationPlan.consent()
        await locationPlan.process()
        XCTAssertEqual(locationPlan.step, .issue)
        XCTAssertEqual(locationPlan.issueCategory, .locationUnsupported)
        XCTAssertFalse(locationPlan.issueAllowsRetry)
        XCTAssertFalse(locationPlan.issueRecommendsRetry)
        XCTAssertTrue((locationPlan.issueSuggestion ?? "").contains("支援地區"))

        // 3. 自訂代理 403：需向代理管理者確認此 Key 或改回直連；儲存新 Key 後清除舊類別並允許主按鈕重試
        try routes.saveCustom(try XCTUnwrap(URL(string: "https://proxy.example.invalid")))
        MockURLProtocol.setHandler { request, _ in
            let url = try XCTUnwrap(request.url)
            let response = HTTPURLResponse(url: url, statusCode: 403, httpVersion: nil, headerFields: nil)
            return (try XCTUnwrap(response), Data(#"{"error":"Forbidden"}"#.utf8))
        }
        let proxyPlan = makePlan()
        await proxyPlan.check()
        proxyPlan.consent()
        await proxyPlan.process()
        XCTAssertEqual(proxyPlan.step, .issue)
        XCTAssertEqual(proxyPlan.issueCategory, .proxyForbidden)
        XCTAssertTrue(proxyPlan.needsKey)
        XCTAssertTrue(proxyPlan.issue.contains("自訂代理拒絕存取"))
        XCTAssertFalse(proxyPlan.issue.contains("白名單"))
        XCTAssertFalse(proxyPlan.issue.contains("proxy.example.invalid"))
        XCTAssertTrue((proxyPlan.issueSuggestion ?? "").contains("直連 Google"))
        XCTAssertFalse((proxyPlan.issueSuggestion ?? "").contains("白名單"))
        XCTAssertFalse((proxyPlan.issueSuggestion ?? "").contains("proxy.example.invalid"))
        XCTAssertFalse(proxyPlan.issueRecommendsRetry)
        try routes.selectDirect()

        try keys.saveAPIKey("AIza-NEW-WHITELISTED")
        proxyPlan.keySaved()
        XCTAssertFalse(proxyPlan.needsKey)
        XCTAssertNil(proxyPlan.issueCategory)
        XCTAssertNil(proxyPlan.issueSuggestion)
        XCTAssertTrue(proxyPlan.issueAllowsRetry)
        XCTAssertTrue(proxyPlan.issueRecommendsRetry)
        XCTAssertEqual(MockURLProtocol.requests().count, 1)

        // 4. 413 檔案過大與圖片格式錯誤：不建議重試，保留安全建議
        for (status, body, expectedCategory) in [
            (413, #"{"error":"Payload too large"}"#, GeminiErrorCategory.payloadTooLarge),
            (400, #"{"error":{"code":400,"message":"Unsupported MIME type: image/heic"}}"#, GeminiErrorCategory.imageRejected),
            (400, #"{"error":{"code":"parameter_unknown","message":"Unknown field"}}"#, GeminiErrorCategory.invalidRequest)
        ] {
            MockURLProtocol.setHandler { request, _ in
                let url = try XCTUnwrap(request.url)
                let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)
                return (try XCTUnwrap(response), Data(body.utf8))
            }
            let rejectedPlan = makePlan()
            await rejectedPlan.check()
            rejectedPlan.consent()
            await rejectedPlan.process()
            XCTAssertEqual(rejectedPlan.step, .issue)
            XCTAssertEqual(rejectedPlan.issueCategory, expectedCategory)
            XCTAssertFalse(rejectedPlan.issueAllowsRetry)
            XCTAssertFalse(rejectedPlan.issueRecommendsRetry)
            XCTAssertNotNil(rejectedPlan.issueSuggestion)
        }

        // 5. 503 伺服器暫時失敗：允許並推薦重試
        MockURLProtocol.setHandler { request, _ in
            let url = try XCTUnwrap(request.url)
            let response = HTTPURLResponse(url: url, statusCode: 503, httpVersion: nil, headerFields: nil)
            return (try XCTUnwrap(response), Data(#"{"error":{"message":"backend-secret"}}"#.utf8))
        }
        let serverPlan = makePlan()
        await serverPlan.check()
        serverPlan.consent()
        await serverPlan.process()
        XCTAssertEqual(serverPlan.step, .issue)
        XCTAssertNil(serverPlan.issueCategory)
        XCTAssertFalse(serverPlan.needsKey)
        XCTAssertTrue(serverPlan.issueAllowsRetry)
        XCTAssertTrue(serverPlan.issueRecommendsRetry)
        XCTAssertFalse((serverPlan.issueSuggestion ?? "").contains("backend-secret"))
    }

    func testHTTP400AndProxyIssuesOfferSpecificReasonsWithoutAutomaticRetry() async throws {
        struct ErrorCase {
            let useCustomRoute: Bool
            let status: Int
            let body: String
            let expectedNeedsKey: Bool
            let expectedCode: String
            let expectedSubstring: String
            let forbidProxyWords: Bool
            let forbidRetryText: Bool
        }

        let cases: [ErrorCase] = [
            ErrorCase(
                useCustomRoute: false,
                status: 400,
                body: #"{"error":{"code":400,"message":"User location is not supported for the API use.","status":"FAILED_PRECONDITION"}}"#,
                expectedNeedsKey: false,
                expectedCode: "GEM-LOCATION",
                expectedSubstring: "不支援此所在地",
                forbidProxyWords: true,
                forbidRetryText: true
            ),
            ErrorCase(
                useCustomRoute: false,
                status: 400,
                body: #"{"error":{"code":403,"message":"Requests from this iOS client application are blocked.","details":[{"reason":"API_KEY_IOS_APP_BLOCKED"}]}}"#,
                expectedNeedsKey: true,
                expectedCode: "GEM-KEY-IOS",
                expectedSubstring: "iOS 應用程式限制",
                forbidProxyWords: true,
                forbidRetryText: true
            ),
            ErrorCase(
                useCustomRoute: true,
                status: 403,
                body: #"{"error":"Forbidden"}"#,
                expectedNeedsKey: true,
                expectedCode: "GEM-PROXY-FORBIDDEN",
                expectedSubstring: "自訂代理拒絕存取",
                forbidProxyWords: false,
                forbidRetryText: true
            ),
            ErrorCase(
                useCustomRoute: false,
                status: 403,
                body: #"{"error":"Forbidden"}"#,
                expectedNeedsKey: false,
                expectedCode: "GEM-PERMISSION",
                expectedSubstring: "拒絕存取",
                forbidProxyWords: true,
                forbidRetryText: true
            ),
            ErrorCase(
                useCustomRoute: false,
                status: 403,
                body: #"{"error":{"code":403,"message":"Caller does not have permission","status":"PERMISSION_DENIED"}}"#,
                expectedNeedsKey: false,
                expectedCode: "GEM-PERMISSION",
                expectedSubstring: "拒絕存取",
                forbidProxyWords: true,
                forbidRetryText: true
            ),
            ErrorCase(
                useCustomRoute: false,
                status: 413,
                body: #"{"error":"Request entity too large"}"#,
                expectedNeedsKey: false,
                expectedCode: "GEM-PAYLOAD-TOO-LARGE",
                expectedSubstring: "超出伺服器傳輸上限",
                forbidProxyWords: true,
                forbidRetryText: true
            ),
            ErrorCase(
                useCustomRoute: false,
                status: 400,
                body: #"{"error":{"code":400,"message":"private-detail-secret-string prompt and image data"}}"#,
                expectedNeedsKey: false,
                expectedCode: "GEM-UNKNOWN",
                expectedSubstring: "無法安全判斷",
                forbidProxyWords: true,
                forbidRetryText: true
            )
        ]

        let customBase = try XCTUnwrap(URL(string: "https://proxy.example.invalid"))
        for testCase in cases {
            if testCase.useCustomRoute {
                try routes.saveCustom(customBase)
            } else {
                try routes.selectDirect()
            }

            MockURLProtocol.setHandler { request, _ in
                let url = try XCTUnwrap(request.url)
                let response = HTTPURLResponse(url: url, statusCode: testCase.status, httpVersion: nil, headerFields: nil)
                return (try XCTUnwrap(response), Data(testCase.body.utf8))
            }

            let plan = makePlan()
            await plan.check()
            plan.consent()
            await plan.process()

            XCTAssertEqual(plan.step, .issue)
            XCTAssertEqual(plan.needsKey, testCase.expectedNeedsKey)
            XCTAssertTrue(plan.issue.contains(testCase.expectedCode))
            XCTAssertTrue(plan.issue.contains(testCase.expectedSubstring))
            XCTAssertFalse(plan.issue.contains("private-detail-secret-string"))
            XCTAssertFalse(plan.issue.contains("Google 未能完成修圖"))
            XCTAssertFalse(plan.issue.contains("白名單"))
            XCTAssertFalse(plan.issue.contains("proxy.example.invalid"))
            XCTAssertFalse(plan.issue.contains("generativelanguage.googleapis.com"))
            XCTAssertFalse(plan.issue.contains("https://"))
            if testCase.forbidProxyWords {
                XCTAssertFalse(plan.issue.contains("代理"))
                XCTAssertFalse((plan.issueSuggestion ?? "").contains("代理"))
            }
            if testCase.forbidRetryText {
                XCTAssertFalse(plan.issue.contains("請稍後再試"))
                XCTAssertFalse(plan.issue.contains("重試"))
            }
            XCTAssertEqual(MockURLProtocol.requests().count, 1)

            plan.useOriginals()
            await plan.process()
            XCTAssertEqual(plan.step, .destination)
            XCTAssertTrue(plan.selectedEdits.isEmpty)
            XCTAssertEqual(MockURLProtocol.requests().count, 1)
        }
    }

    func testChangedOptionsOrMasterAfterConsentRejectUpload() async throws {
        let photo = try XCTUnwrap(library.selectedPhoto)
        for changeMaster in [false, true] {
            let plan = makePlan()
            await plan.check()
            plan.consent()
            if changeMaster {
                library.setMaster(false)
            } else {
                library.setOption(photo: photo.id, option: .quality, value: false)
            }
            await plan.process()
            XCTAssertEqual(plan.step, .issue)
            XCTAssertTrue(plan.issue.contains("設定已更改"))
            XCTAssertTrue(plan.edits.isEmpty)
            plan.resume(skipCurrent: true)
            await plan.process()
            XCTAssertEqual(plan.step, .destination)
            XCTAssertTrue(MockURLProtocol.requests().isEmpty)
        }
    }

    func testSettingsChangedDuringEnhancementNeverEnterReview() async throws {
        let library = try XCTUnwrap(library)
        let photo = try XCTUnwrap(library.selectedPhoto)
        let client = EditingClient {
            library.setOption(photo: photo.id, option: .quality, value: false)
        }
        let coordinator = EnhancementCoordinator(
            libraryStore: library, apiKeyStore: keys, routeStore: routes,
            planner: EnhancementPlanner(personDetector: StubPersonDetector(containsPerson: false)),
            client: client
        )
        let plan = SendPlan(library: library, enhancer: coordinator, keys: keys, routes: routes)
        await plan.check()
        plan.consent()
        await plan.process()
        XCTAssertFalse(library.photos[0].options.quality)
        XCTAssertEqual(plan.step, .issue)
        XCTAssertTrue(plan.reviewPhotos.isEmpty)
        XCTAssertTrue(plan.selectedEdits.isEmpty)
    }

    func testLaterImportsStayOutOfPlanAndOnlyNewFingerprintNeedsConsent() async throws {
        try mockSuccess()
        let second = try library.add(imageDataList: [TestFixtures.makeImageData(width: 48, height: 48)])[0]
        let firstPlan = makePlan()
        await firstPlan.check()
        firstPlan.consent()
        await firstPlan.process()
        XCTAssertEqual(firstPlan.reviewPhotos.count, 2)
        library.setOption(photo: second.id, option: .quality, value: false)
        let next = makePlan()
        try library.add(imageDataList: [TestFixtures.makeImageData(width: 32, height: 32)])
        await next.check()
        XCTAssertEqual(next.step, .consent)
        XCTAssertEqual(next.photos.count, 2)
        XCTAssertEqual(next.uploads.map(\.id), [second.id])
        XCTAssertEqual(next.reviewPhotos, Array(firstPlan.reviewPhotos.prefix(1)))
        XCTAssertEqual(MockURLProtocol.requests().count, 4)
        next.useOriginals()
        XCTAssertTrue(next.selectedEdits.isEmpty)
    }

    func testConsentSnapshotBindsApprovedRouteAndNeverSendsToChangedDestination() async throws {
        try mockSuccess()
        let plan = makePlan()
        await plan.check()
        XCTAssertEqual(plan.step, .consent)
        XCTAssertEqual(plan.route, .direct)
        XCTAssertTrue(plan.issue.isEmpty)

        // 同意畫面上見到直連時，store 被改為自訂代理
        let customBase = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid")
        try routes.saveCustom(customBase)

        // 點擊同意只記錄當時展示的直連路線，不可用舊同意傳去新目的地
        plan.consent()
        await plan.process()
        XCTAssertEqual(MockURLProtocol.requests().count, 0)
        XCTAssertEqual(plan.step, .consent)
        XCTAssertEqual(plan.route, .custom(customBase))
        XCTAssertEqual(plan.issue, "連線路線已更改，請重新確認")

        // 重新確認後才會傳送到新目的地（64x36 無人物共執行畫質修復與智能擴圖 2 步）
        plan.consent()
        await plan.process()
        XCTAssertEqual(plan.step, .review)
        XCTAssertEqual(MockURLProtocol.requests().count, 2)
        XCTAssertEqual(
            MockURLProtocol.requests().map { $0.request.url?.absoluteString },
            [
                "https://proxy.example.invalid/v1beta/interactions",
                "https://proxy.example.invalid/v1beta/interactions"
            ]
        )
    }

    func testRouteChangeMidBatchStopsBeforeNextPhotoAndRequiresReconsent() async throws {
        try library.add(imageDataList: [TestFixtures.makeImageData(width: 64, height: 36, color: .green)])
        let editedImage = TestFixtures.makeImageData(width: 64, height: 48, color: .yellow)
        let responseData = try JSONSerialization.data(withJSONObject: [
            "steps": [["type": "model_output", "content": [
                ["type": "image", "mime_type": "image/jpeg", "data": editedImage.base64EncodedString()]
            ]]]
        ])
        let customBase = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid/edge")
        let routeStore = self.routes!
        MockURLProtocol.setHandler { request, _ in
            if request.url?.host == GeminiEndpoint.officialHost {
                try routeStore.saveCustom(customBase)
            }
            let url = try XCTUnwrap(request.url)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, responseData)
        }

        let plan = makePlan()
        await plan.check()
        XCTAssertEqual(plan.step, .consent)
        XCTAssertEqual(plan.route, .direct)

        plan.consent()
        await plan.process()

        XCTAssertEqual(MockURLProtocol.requests().count, 1)
        XCTAssertEqual(MockURLProtocol.requests().first?.request.url?.host, GeminiEndpoint.officialHost)
        // 第 1 張第 1 步後即改路線，第 1 張未完成第 2 步不可計作完成
        XCTAssertEqual(plan.processed, 0)
        XCTAssertTrue(plan.edits.isEmpty)
        XCTAssertTrue(plan.reviewPhotos.isEmpty)
        XCTAssertNil(library.photos[0].processedFilename)
        XCTAssertEqual(enhancer.lastFailure?.photoID, library.photos[0].id)
        XCTAssertEqual(enhancer.lastFailure?.step, .expand)
        XCTAssertEqual(enhancer.lastFailure?.stepIndex, 2)
        XCTAssertEqual(enhancer.lastFailure?.totalSteps, 2)
        XCTAssertEqual(enhancer.lastFailure?.error, .consentRequired)
        XCTAssertEqual(plan.step, .consent)
        XCTAssertEqual(plan.route, .custom(customBase))
        XCTAssertEqual(plan.issue, "連線路線已更改，請重新確認")

        plan.consent()
        await plan.process()
        XCTAssertEqual(plan.step, .review)
        XCTAssertEqual(plan.processed, 2)
        XCTAssertEqual(plan.reviewPhotos.count, 2)
        XCTAssertNil(enhancer.lastFailure)
        XCTAssertEqual(
            MockURLProtocol.requests().map { $0.request.url?.absoluteString },
            [
                "https://generativelanguage.googleapis.com/v1beta/interactions",
                "https://proxy.example.invalid/edge/v1beta/interactions",
                "https://proxy.example.invalid/edge/v1beta/interactions",
                "https://proxy.example.invalid/edge/v1beta/interactions",
                "https://proxy.example.invalid/edge/v1beta/interactions"
            ]
        )
        let prompts = try requestPrompts()
        XCTAssertTrue(prompts[0].contains("畫質修復"))
        XCTAssertTrue(prompts[1].contains("畫質修復"))
        XCTAssertTrue(prompts[2].contains("智能擴圖"))
        XCTAssertTrue(prompts[3].contains("畫質修復"))
        XCTAssertTrue(prompts[4].contains("智能擴圖"))
    }

    func testRouteChangeAfterFirstPhotoCompletesStopsBeforeSecondPhotoAndRequiresReconsent() async throws {
        try library.add(imageDataList: [TestFixtures.makeImageData(width: 64, height: 36, color: .green)])
        let editedImage = TestFixtures.makeImageData(width: 64, height: 48, color: .yellow)
        let responseData = try JSONSerialization.data(withJSONObject: [
            "steps": [["type": "model_output", "content": [
                ["type": "image", "mime_type": "image/jpeg", "data": editedImage.base64EncodedString()]
            ]]]
        ])
        let customBase = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid/edge")
        let routeStore = self.routes!
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func next() -> Int { lock.withLock { value += 1; return value } }
        }
        let directCounter = Counter()
        MockURLProtocol.setHandler { request, _ in
            if request.url?.host == GeminiEndpoint.officialHost, directCounter.next() == 2 {
                try routeStore.saveCustom(customBase)
            }
            let url = try XCTUnwrap(request.url)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, responseData)
        }

        let plan = makePlan()
        await plan.check()
        XCTAssertEqual(plan.step, .consent)
        XCTAssertEqual(plan.route, .direct)

        plan.consent()
        await plan.process()

        XCTAssertEqual(MockURLProtocol.requests().count, 2)
        XCTAssertEqual(
            MockURLProtocol.requests().map { $0.request.url?.host },
            [GeminiEndpoint.officialHost, GeminiEndpoint.officialHost]
        )
        XCTAssertEqual(plan.processed, 1)
        XCTAssertEqual(plan.edits.count, 1)
        XCTAssertEqual(plan.step, .consent)
        XCTAssertEqual(plan.route, .custom(customBase))
        XCTAssertEqual(plan.issue, "連線路線已更改，請重新確認")
        XCTAssertEqual(enhancer.lastFailure?.photoID, library.photos[1].id)
        XCTAssertEqual(enhancer.lastFailure?.step, .quality)
        XCTAssertEqual(enhancer.lastFailure?.stepIndex, 1)
        XCTAssertEqual(enhancer.lastFailure?.error, .consentRequired)

        plan.consent()
        await plan.process()
        XCTAssertEqual(plan.step, .review)
        XCTAssertEqual(plan.processed, 2)
        XCTAssertEqual(plan.reviewPhotos.count, 2)
        XCTAssertNil(enhancer.lastFailure)
        XCTAssertEqual(
            MockURLProtocol.requests().map { $0.request.url?.absoluteString },
            [
                "https://generativelanguage.googleapis.com/v1beta/interactions",
                "https://generativelanguage.googleapis.com/v1beta/interactions",
                "https://proxy.example.invalid/edge/v1beta/interactions",
                "https://proxy.example.invalid/edge/v1beta/interactions"
            ]
        )
    }

    func testRouteReadFailureBeforeConsentAndDuringProcessShowsNonRetryableIssue() async throws {
        routes.setSimulatedReadError(.corruptedData)
        let preCheckPlan = makePlan()
        await preCheckPlan.check()
        XCTAssertEqual(preCheckPlan.step, .issue)
        XCTAssertNil(preCheckPlan.route)
        XCTAssertFalse(preCheckPlan.needsKey)
        XCTAssertFalse(preCheckPlan.issueAllowsRetry)
        XCTAssertFalse(preCheckPlan.issueRecommendsRetry)
        XCTAssertTrue((preCheckPlan.issueSuggestion ?? "").contains("設定"))
        XCTAssertTrue(MockURLProtocol.requests().isEmpty)

        routes.setSimulatedReadError(nil)
        let midProcessPlan = makePlan()
        await midProcessPlan.check()
        XCTAssertEqual(midProcessPlan.step, .consent)
        midProcessPlan.consent()
        routes.setSimulatedReadError(.missingCustomBase)
        await midProcessPlan.process()
        XCTAssertEqual(midProcessPlan.step, .issue)
        XCTAssertNil(midProcessPlan.route)
        XCTAssertFalse(midProcessPlan.needsKey)
        XCTAssertFalse(midProcessPlan.issueAllowsRetry)
        XCTAssertFalse(midProcessPlan.issueRecommendsRetry)
        XCTAssertTrue(MockURLProtocol.requests().isEmpty)
        midProcessPlan.useOriginals()
        XCTAssertEqual(midProcessPlan.step, .destination)
    }

    private func createPendingBatch() throws -> PendingSendRecord {
        let photo = try XCTUnwrap(library.selectedPhoto)
        let data = try library.storage.loadOriginalData(filename: photo.originalFilename)
        let store = PendingSendStore(storage: library.storage)
        return try store.create(items: [
            PendingSendItem(
                photoID: photo.id,
                variant: .original,
                originalFilename: photo.originalFilename,
                originalSHA256: SyncPayload.sha256Hex(for: data),
                byteCount: data.count
            )
        ])
    }

    func testPendingSendStepGuardsAndDestinationResumeTransitions() throws {
        let record = try createPendingBatch()
        let plan = makePlan()

        XCTAssertEqual(plan.step, .pending)
        XCTAssertEqual(plan.delivery.activeBatchID, record.batchID)

        plan.chooseDestination()
        XCTAssertEqual(plan.step, .pending)
        plan.review()
        XCTAssertEqual(plan.step, .pending)
        plan.startSending()
        XCTAssertEqual(plan.step, .pending)
        plan.useOriginals()
        XCTAssertEqual(plan.step, .pending)
        XCTAssertTrue(plan.originals.isEmpty)
        plan.consent()
        XCTAssertEqual(plan.step, .pending)
        plan.restartAfterReadError()
        XCTAssertEqual(plan.step, .pending)

        plan.continueNearby()
        XCTAssertEqual(plan.step, .destination)
        XCTAssertNil(plan.delivery.destination)

        XCTAssertGreaterThan(plan.delivery.total, 0)
        XCTAssertNotNil(plan.delivery.pendingRecord)
        plan.review()
        XCTAssertEqual(plan.step, .destination)
        plan.useOriginals()
        XCTAssertTrue(plan.originals.isEmpty)
        XCTAssertEqual(plan.step, .destination)
        plan.returnToPending()
        XCTAssertEqual(plan.step, .pending)
        XCTAssertTrue(MockURLProtocol.requests().isEmpty)
    }

    func testInitWithInjectedPendingRecordAndResumeImmediatelyStartsAtDestination() throws {
        let diskRecord = try createPendingBatch()
        let plan = SendPlan(
            library: library,
            enhancer: enhancer,
            keys: keys,
            routes: routes,
            pending: .pending(diskRecord),
            resumeImmediately: true
        )
        XCTAssertEqual(plan.step, .destination)
        XCTAssertEqual(plan.delivery.activeBatchID, diskRecord.batchID)
        XCTAssertNil(plan.delivery.destination)
        XCTAssertGreaterThan(plan.delivery.total, 0)

        let injectedRecord = PendingSendRecord(batchID: UUID(), items: diskRecord.items)
        let injectedPlan = SendPlan(
            library: library,
            enhancer: enhancer,
            keys: keys,
            routes: routes,
            pending: .pending(injectedRecord),
            resumeImmediately: true
        )
        XCTAssertEqual(injectedPlan.step, .destination)
        XCTAssertEqual(injectedPlan.delivery.activeBatchID, injectedRecord.batchID)
        XCTAssertNil(injectedPlan.delivery.destination)
        XCTAssertTrue(MockURLProtocol.requests().isEmpty)
    }

    func testUnreadablePendingSendGuardsAndRestartAfterReadError() throws {
        let store = PendingSendStore(storage: library.storage)
        try Data("damaged".utf8).write(to: store.fileURL)

        let plan = makePlan()
        XCTAssertEqual(plan.step, .unreadable)

        plan.chooseDestination()
        XCTAssertEqual(plan.step, .unreadable)
        plan.review()
        XCTAssertEqual(plan.step, .unreadable)
        plan.startSending()
        XCTAssertEqual(plan.step, .unreadable)
        plan.useOriginals()
        XCTAssertEqual(plan.step, .unreadable)
        XCTAssertTrue(plan.originals.isEmpty)
        plan.consent()
        XCTAssertEqual(plan.step, .unreadable)
        plan.continueNearby()
        XCTAssertEqual(plan.step, .unreadable)
        plan.returnToPending()
        XCTAssertEqual(plan.step, .unreadable)

        plan.restartAfterReadError()
        XCTAssertEqual(plan.step, .checking)
        XCTAssertTrue(MockURLProtocol.requests().isEmpty)

        library.setMaster(false)
        try Data("damaged".utf8).write(to: store.fileURL)
        let masterOffPlan = makePlan()
        XCTAssertEqual(masterOffPlan.step, .unreadable)
        masterOffPlan.restartAfterReadError()
        XCTAssertEqual(masterOffPlan.step, .destination)
        XCTAssertTrue(MockURLProtocol.requests().isEmpty)
    }

    func testReviewAndDestinationGuardsWithExistingEditsAndActiveDelivery() async throws {
        try mockSuccess()
        let plan = makePlan()
        XCTAssertEqual(plan.step, .checking)
        plan.chooseDestination()
        plan.startSending()
        plan.returnToPending()
        XCTAssertEqual(plan.step, .checking)

        await plan.check()
        XCTAssertEqual(plan.step, .consent)
        plan.chooseDestination()
        plan.startSending()
        XCTAssertEqual(plan.step, .consent)

        plan.consent()
        await plan.process()
        XCTAssertEqual(plan.step, .review)
        XCTAssertFalse(plan.edits.isEmpty)

        plan.chooseDestination()
        XCTAssertEqual(plan.step, .destination)
        plan.returnToPending()
        XCTAssertEqual(plan.step, .destination)
        XCTAssertEqual(plan.delivery.total, 0)

        plan.review()
        XCTAssertEqual(plan.step, .review)

        plan.chooseDestination()
        XCTAssertEqual(plan.step, .destination)
        plan.delivery.select(.iCloudDrive, photos: plan.photos)
        XCTAssertGreaterThan(plan.delivery.total, 0)
        plan.review()
        XCTAssertEqual(plan.step, .destination)

        plan.startSending()
        XCTAssertEqual(plan.step, .sending)
    }

    func testAllConfirmedPendingSendClearsOnLoadAndBlocksResumeWhenInjected() throws {
        let record = try createPendingBatch()
        let item = try XCTUnwrap(record.items.first)
        let store = PendingSendStore(storage: library.storage)
        let confirmedRecord = try store.markConfirmed(photoID: item.photoID, sha256: item.originalSHA256)
        XCTAssertTrue(confirmedRecord.isAllConfirmed)

        XCTAssertEqual(SendPlan.loadPending(from: store), .none)
        XCTAssertEqual(store.load(), .none)

        let plan = SendPlan(
            library: library,
            enhancer: enhancer,
            keys: keys,
            routes: routes,
            pending: .pending(confirmedRecord),
            resumeImmediately: true
        )
        XCTAssertEqual(plan.step, .pending)
        XCTAssertEqual(plan.delivery.activeBatchID, confirmedRecord.batchID)
        XCTAssertEqual(plan.delivery.total, 1)
        XCTAssertEqual(plan.delivery.confirmed, 1)
        XCTAssertFalse(plan.offersExistingEdits)

        plan.continueNearby()
        XCTAssertEqual(plan.step, .pending)
        plan.useOriginals()
        XCTAssertEqual(plan.step, .pending)
        plan.chooseDestination()
        XCTAssertEqual(plan.step, .pending)
        plan.review()
        XCTAssertEqual(plan.step, .pending)
        plan.startSending()
        XCTAssertEqual(plan.step, .pending)
        XCTAssertNil(plan.delivery.destination)
        XCTAssertTrue(MockURLProtocol.requests().isEmpty)
    }

    func testExistingEditsInUnreadableAndDestinationStatesAndDeletedFileGuard() throws {
        let photo = try XCTUnwrap(library.selectedPhoto)
        let editedData = TestFixtures.makeImageData(width: 64, height: 48, color: .yellow)
        let procName = try library.storage.saveProcessed(
            data: editedData, photoID: photo.id, fingerprint: "earlier", fileExtension: "jpg"
        )
        library.attachProcessedResult(photoID: photo.id, processedFilename: procName, fingerprint: "earlier")

        let store = PendingSendStore(storage: library.storage)
        try Data("damaged".utf8).write(to: store.fileURL)

        let stalePlan = makePlan()
        XCTAssertEqual(stalePlan.step, .unreadable)
        XCTAssertEqual(Set(stalePlan.existingEdits.keys), [photo.id])
        XCTAssertTrue(stalePlan.offersExistingEdits)
        XCTAssertFalse(stalePlan.usingExistingEdits)

        try FileManager.default.removeItem(at: library.storage.processedURL(for: procName))
        stalePlan.useExistingEdits()
        XCTAssertEqual(stalePlan.step, .unreadable)
        XCTAssertTrue(stalePlan.existingEdits.isEmpty)
        XCTAssertFalse(stalePlan.offersExistingEdits)
        XCTAssertFalse(stalePlan.usingExistingEdits)

        let restoredName = try library.storage.saveProcessed(
            data: editedData, photoID: photo.id, fingerprint: "earlier", fileExtension: "jpg"
        )
        library.attachProcessedResult(photoID: photo.id, processedFilename: restoredName, fingerprint: "earlier")
        try Data("damaged".utf8).write(to: store.fileURL)

        let recoverablePlan = makePlan()
        XCTAssertEqual(recoverablePlan.step, .unreadable)
        XCTAssertTrue(recoverablePlan.offersExistingEdits)
        recoverablePlan.useExistingEdits()
        XCTAssertEqual(recoverablePlan.step, .review)
        XCTAssertTrue(recoverablePlan.usingExistingEdits)
        XCTAssertFalse(recoverablePlan.offersExistingEdits)
        XCTAssertEqual(recoverablePlan.reviewPhotos.map(\.id), [photo.id])
        XCTAssertTrue(recoverablePlan.originals.isEmpty)
        XCTAssertEqual(recoverablePlan.reviewIndex, 0)

        recoverablePlan.chooseDestination()
        XCTAssertEqual(recoverablePlan.step, .destination)
        recoverablePlan.review()
        XCTAssertEqual(recoverablePlan.step, .review)

        try store.clear()
        library.setMaster(false)
        let destPlan = makePlan()
        XCTAssertEqual(destPlan.step, .destination)
        XCTAssertTrue(destPlan.edits.isEmpty)
        XCTAssertTrue(destPlan.offersExistingEdits)
        destPlan.delivery.select(.iCloudDrive, photos: destPlan.photos)
        XCTAssertFalse(destPlan.offersExistingEdits)
        destPlan.useExistingEdits()
        XCTAssertEqual(destPlan.step, .destination)
        XCTAssertFalse(destPlan.usingExistingEdits)
        XCTAssertTrue(MockURLProtocol.requests().isEmpty)
    }

    func testResultStepResumeAndRetryGuards() throws {
        let record = try createPendingBatch()
        let pendingPlan = makePlan()
        pendingPlan.continueNearby()
        XCTAssertEqual(pendingPlan.step, .destination)
        pendingPlan.delivery.selectDestination(.nearbyPeer(SyncPeer(id: "p1", displayName: "iPad")))
        XCTAssertNotNil(pendingPlan.delivery.destination)
        pendingPlan.startSending()
        XCTAssertEqual(pendingPlan.step, .sending)
        pendingPlan.showResult()
        XCTAssertEqual(pendingPlan.step, .result)

        pendingPlan.review()
        XCTAssertEqual(pendingPlan.step, .result)
        pendingPlan.useOriginals()
        XCTAssertEqual(pendingPlan.step, .result)
        XCTAssertTrue(pendingPlan.originals.isEmpty)

        pendingPlan.continueNearby()
        XCTAssertEqual(pendingPlan.step, .destination)
        XCTAssertNil(pendingPlan.delivery.destination)
        XCTAssertEqual(pendingPlan.delivery.activeBatchID, record.batchID)

        let store = PendingSendStore(storage: library.storage)
        try store.clear()
        library.setMaster(false)
        let cloudPlan = makePlan()
        XCTAssertEqual(cloudPlan.step, .destination)
        cloudPlan.delivery.select(.iCloudDrive, photos: cloudPlan.photos)
        cloudPlan.startSending()
        XCTAssertEqual(cloudPlan.step, .sending)
        cloudPlan.showResult()
        XCTAssertEqual(cloudPlan.step, .result)

        cloudPlan.continueNearby()
        XCTAssertEqual(cloudPlan.step, .result)
        cloudPlan.chooseDestination()
        XCTAssertEqual(cloudPlan.step, .destination)
        cloudPlan.startSending()
        cloudPlan.showResult()
        XCTAssertEqual(cloudPlan.step, .result)
        cloudPlan.startSending()
        XCTAssertEqual(cloudPlan.step, .sending)
        XCTAssertTrue(MockURLProtocol.requests().isEmpty)
    }
}

private struct UnexpectedKeyStore: APIKeyStore {
    func loadAPIKey() throws -> String? { XCTFail("Unexpected key lookup"); return nil }
    func saveAPIKey(_ key: String) throws { XCTFail("Unexpected key write") }
    func deleteAPIKey() throws { XCTFail("Unexpected key deletion") }
}

private struct UnexpectedEndpointStore: GeminiEndpointStore {
    func loadRoute() throws -> GeminiRoute { XCTFail("Unexpected route lookup"); return .direct }
    func loadSavedCustomBase() throws -> URL? { XCTFail("Unexpected custom base lookup"); return nil }
    func saveCustom(_ url: URL) throws { XCTFail("Unexpected route write") }
    func selectDirect() throws { XCTFail("Unexpected route write") }
    func deleteCustom() throws { XCTFail("Unexpected route deletion") }
}

private struct EditingClient: ImageEnhancingClient {
    let duringRequest: @MainActor @Sendable () -> Void

    func enhanceImage(
        imageData: Data, mimeType: String, prompt: String, expandToFourByThree: Bool, apiKey: String, route: GeminiRoute
    ) async throws -> EnhancedImageResult {
        await duringRequest()
        return EnhancedImageResult(imageData: imageData)
    }
}
