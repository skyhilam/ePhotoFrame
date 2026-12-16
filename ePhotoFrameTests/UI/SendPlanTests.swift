import XCTest
@testable import ePhotoFrame

@MainActor
final class SendPlanTests: XCTestCase {
    private var library: LibraryStore!
    private var keys: InMemoryAPIKeyStore!
    private var enhancer: EnhancementCoordinator!

    override func setUp() async throws {
        MockURLProtocol.reset()
        library = try makeTestLibrary()
        try library.add(imageDataList: [TestFixtures.makeImageData(width: 64, height: 36)])
        keys = InMemoryAPIKeyStore(initialKey: UUID().uuidString)
        enhancer = EnhancementCoordinator(
            libraryStore: library, apiKeyStore: keys,
            planner: EnhancementPlanner(personDetector: StubPersonDetector(containsPerson: false)),
            client: GeminiImageClient(session: MockURLProtocol.makeSession())
        )
    }

    override func tearDown() async throws {
        MockURLProtocol.reset()
    }

    private func makePlan() -> SendPlan {
        SendPlan(library: library, enhancer: enhancer, keys: keys)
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
        XCTAssertNotNil(plan.selectedEdits[photo.id]?.processedFilename)
        XCTAssertEqual(MockURLProtocol.requests().count, 1)

        try keys.deleteAPIKey()
        let cached = makePlan()
        await cached.check()
        XCTAssertEqual(cached.step, .review)
        XCTAssertTrue(cached.uploads.isEmpty)
        XCTAssertEqual(cached.selectedEdits, plan.selectedEdits)
        XCTAssertEqual(MockURLProtocol.requests().count, 1)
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

        // 3. iOS 限制下更換 Key 後，須由使用者主動重試。
        MockURLProtocol.setHandler { request, _ in
            let url = try XCTUnwrap(request.url)
            let response = HTTPURLResponse(url: url, statusCode: 403, httpVersion: nil, headerFields: nil)
            return (try XCTUnwrap(response), Data(#"{"error":{"details":[{"reason":"API_KEY_IOS_APP_BLOCKED"}]}}"#.utf8))
        }
        let restrictedPlan = makePlan()
        await restrictedPlan.check()
        restrictedPlan.consent()
        await restrictedPlan.process()
        XCTAssertEqual(restrictedPlan.step, .issue)
        XCTAssertEqual(restrictedPlan.issueCategory, .iosAppRestricted)
        XCTAssertTrue(restrictedPlan.needsKey)
        XCTAssertTrue((restrictedPlan.issueSuggestion ?? "").contains("Bundle ID"))
        XCTAssertFalse(restrictedPlan.issueRecommendsRetry)

        try keys.saveAPIKey("mock-replacement-key")
        restrictedPlan.keySaved()
        XCTAssertFalse(restrictedPlan.needsKey)
        XCTAssertNil(restrictedPlan.issueCategory)
        XCTAssertNil(restrictedPlan.issueSuggestion)
        XCTAssertTrue(restrictedPlan.issueAllowsRetry)
        XCTAssertTrue(restrictedPlan.issueRecommendsRetry)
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

    func testGoogleRejectionsOfferSpecificReasonsWithoutAutomaticRetry() async throws {
        struct ErrorCase {
            let status: Int
            let body: String
            let expectedNeedsKey: Bool
            let expectedCode: String
            let expectedSubstring: String
            let forbidRetryText: Bool
        }

        let cases: [ErrorCase] = [
            ErrorCase(
                status: 400,
                body: #"{"error":{"code":400,"message":"User location is not supported for the API use.","status":"FAILED_PRECONDITION"}}"#,
                expectedNeedsKey: false,
                expectedCode: "GEM-LOCATION",
                expectedSubstring: "不支援此所在地",
                forbidRetryText: true
            ),
            ErrorCase(
                status: 400,
                body: #"{"error":{"code":403,"message":"Requests from this iOS client application are blocked.","details":[{"reason":"API_KEY_IOS_APP_BLOCKED"}]}}"#,
                expectedNeedsKey: true,
                expectedCode: "GEM-KEY-IOS",
                expectedSubstring: "iOS 應用程式限制",
                forbidRetryText: true
            ),
            ErrorCase(
                status: 403,
                body: #"{"error":"Forbidden"}"#,
                expectedNeedsKey: false,
                expectedCode: "GEM-PERMISSION",
                expectedSubstring: "拒絕存取",
                forbidRetryText: true
            ),
            ErrorCase(
                status: 403,
                body: #"{"error":{"code":403,"message":"Caller does not have permission","status":"PERMISSION_DENIED"}}"#,
                expectedNeedsKey: false,
                expectedCode: "GEM-PERMISSION",
                expectedSubstring: "拒絕存取",
                forbidRetryText: true
            ),
            ErrorCase(
                status: 413,
                body: #"{"error":"Request entity too large"}"#,
                expectedNeedsKey: false,
                expectedCode: "GEM-PAYLOAD-TOO-LARGE",
                expectedSubstring: "過大",
                forbidRetryText: true
            ),
            ErrorCase(
                status: 400,
                body: #"{"error":{"code":400,"message":"private-detail-secret-string"}}"#,
                expectedNeedsKey: false,
                expectedCode: "GEM-UNKNOWN",
                expectedSubstring: "無法安全判斷",
                forbidRetryText: true
            )
        ]

        for testCase in cases {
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
            libraryStore: library, apiKeyStore: keys,
            planner: EnhancementPlanner(personDetector: StubPersonDetector(containsPerson: false)),
            client: client
        )
        let plan = SendPlan(library: library, enhancer: coordinator, keys: keys)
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
        XCTAssertEqual(MockURLProtocol.requests().count, 2)
        next.useOriginals()
        XCTAssertTrue(next.selectedEdits.isEmpty)
    }
}

private struct EditingClient: ImageEnhancingClient {
    let duringRequest: @MainActor @Sendable () -> Void

    func enhanceImage(
        imageData: Data, mimeType: String, prompt: String, expandToFourByThree: Bool, apiKey: String
    ) async throws -> EnhancedImageResult {
        await duringRequest()
        return EnhancedImageResult(imageData: imageData)
    }
}
