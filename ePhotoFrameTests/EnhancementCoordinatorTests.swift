import XCTest
@testable import ePhotoFrame

@MainActor
final class EnhancementCoordinatorTests: XCTestCase {
    private var tempDir: URL!
    private var storage: PhotoStorage!
    private var libraryStore: LibraryStore!
    private var keyStore: InMemoryAPIKeyStore!
    private var session: URLSession!
    private var client: GeminiImageClient!

    override func setUp() async throws {
        MockURLProtocol.reset()
        tempDir = try TestFixtures.makeTemporaryDirectory(prefix: "EnhancementCoordinatorTests")
        storage = PhotoStorage(baseDirectory: tempDir)
        libraryStore = LibraryStore(storage: storage)
        keyStore = InMemoryAPIKeyStore(initialKey: "AIza-TEST-KEY")
        session = MockURLProtocol.makeSession()
        client = GeminiImageClient(session: session)
    }

    override func tearDown() async throws {
        MockURLProtocol.reset()
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    func testSkipPoseWhenNoPersonAndSkipAllMakesZeroAPICalls() async throws {
        // 4:3 相片，又無人像
        let fourByThree = TestFixtures.makeImageData(width: 400, height: 300, color: .blue)
        let added = try libraryStore.add(imageDataList: [fourByThree])
        let photoID = added[0].id

        // 先關閉畫質修復；擴圖因已 4:3 略過；修姿因無人像略過 -> 全部略過，唔發任何 API 請求
        libraryStore.setOption(photo: photoID, option: .quality, value: false)

        let detector = StubPersonDetector(containsPerson: false)
        let planner = EnhancementPlanner(personDetector: detector)
        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            planner: planner,
            client: client
        )

        MockURLProtocol.setHandler { _, _ in
            XCTFail("All options skipped; API should not be called")
            throw URLError(.badURL)
        }

        let outcome = try await coordinator.enhance(photoID: photoID, consentGranted: false)
        XCTAssertEqual(outcome, .usedOriginal(reasons: [.alreadyFourByThree, .noPersonDetected]))
        XCTAssertEqual(MockURLProtocol.requests().count, 0)
        XCTAssertEqual(detector.callCount, 1)
    }

    func testMasterDisabledUsesOriginalDirectly() async throws {
        let wide = TestFixtures.makeImageData(width: 400, height: 225, color: .green)
        let added = try libraryStore.add(imageDataList: [wide])
        libraryStore.setMaster(false)

        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            planner: EnhancementPlanner(personDetector: StubPersonDetector(containsPerson: true)),
            client: client
        )

        let outcome = try await coordinator.enhance(photoID: added[0].id, consentGranted: false)
        XCTAssertEqual(outcome, .usedOriginal(reasons: [.masterDisabled]))
        XCTAssertEqual(MockURLProtocol.requests().count, 0)
    }

    func testConsentRequiredBeforeUploadAndFingerprintDeduplicationPreventsDoubleBilling() async throws {
        let wide = TestFixtures.makeImageData(width: 640, height: 360, color: .orange)
        let added = try libraryStore.add(imageDataList: [wide])
        let photoID = added[0].id

        let detector = StubPersonDetector(containsPerson: false)
        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            planner: EnhancementPlanner(personDetector: detector),
            client: client
        )

        let processedImage = TestFixtures.makeImageData(width: 640, height: 480, color: .yellow)
        let responseJSON: [String: Any] = [
            "steps": [[
                "type": "model_output",
                "content": [[
                    "type": "image",
                    "mime_type": "image/jpeg",
                    "data": processedImage.base64EncodedString()
                ]]
            ]]
        ]
        let responseData = try JSONSerialization.data(withJSONObject: responseJSON)
        MockURLProtocol.setHandler { request, _ in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, responseData)
        }

        // 未同意上傳前不得呼叫 API
        do {
            _ = try await coordinator.enhance(photoID: photoID, consentGranted: false)
            XCTFail("Expected consentRequired")
        } catch let error as AIError {
            XCTAssertEqual(error, .consentRequired)
        }
        XCTAssertEqual(MockURLProtocol.requests().count, 0)

        // 同意後呼叫 1 次 API
        let firstOutcome = try await coordinator.enhance(photoID: photoID, consentGranted: true)
        guard case .enhanced(let filename1, let fp1) = firstOutcome else {
            return XCTFail("Expected .enhanced")
        }
        XCTAssertEqual(MockURLProtocol.requests().count, 1)

        // 確認 Prompt 無包含「自然修姿」（因無人）但包含畫質修復及智能擴圖
        let reqBody = try XCTUnwrap(MockURLProtocol.requests().first?.bodyData)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: reqBody) as? [String: Any])
        let input = try XCTUnwrap(json["input"] as? [[String: Any]])
        let prompt = try XCTUnwrap(input.first?["text"] as? String)
        XCTAssertTrue(prompt.contains("畫質修復"))
        XCTAssertTrue(prompt.contains("智能擴圖"))
        XCTAssertFalse(prompt.contains("自然修姿"))

        // 再次觸發同一張相相同設定：應重用指紋快取，唔重複呼叫 API
        let secondOutcome = try await coordinator.enhance(photoID: photoID, consentGranted: true)
        XCTAssertEqual(secondOutcome, .reusedCached(processedFilename: filename1, fingerprint: fp1))
        XCTAssertEqual(MockURLProtocol.requests().count, 1)

        // 關閉擴圖後指紋改變，應再次呼叫 API
        libraryStore.setOption(photo: photoID, option: .expand, value: false)
        let thirdOutcome = try await coordinator.enhance(photoID: photoID, consentGranted: true)
        guard case .enhanced(let filename2, let fp2) = thirdOutcome else {
            return XCTFail("Expected .enhanced after option change")
        }
        XCTAssertNotEqual(fp1, fp2)
        XCTAssertNotEqual(filename1, filename2)
        XCTAssertEqual(MockURLProtocol.requests().count, 2)
    }

    func testSingleInFlightRequestPerPhotoAndCancellation() async throws {
        let wide = TestFixtures.makeImageData(width: 640, height: 360, color: .systemTeal)
        let added = try libraryStore.add(imageDataList: [wide])
        let photoID = added[0].id

        let coordinator = EnhancementCoordinator(
            libraryStore: libraryStore,
            apiKeyStore: keyStore,
            planner: EnhancementPlanner(personDetector: StubPersonDetector(containsPerson: true)),
            client: client
        )

        let processedImage = TestFixtures.makeImageData(width: 640, height: 480, color: .cyan)
        let responseJSON: [String: Any] = [
            "steps": [[
                "type": "model_output",
                "content": [[
                    "type": "image",
                    "mime_type": "image/jpeg",
                    "data": processedImage.base64EncodedString()
                ]]
            ]]
        ]
        let responseData = try JSONSerialization.data(withJSONObject: responseJSON)
        MockURLProtocol.setHandler(delayNanoseconds: 150_000_000) { request, _ in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, responseData)
        }

        // 同時觸發兩個請求同一張相，實際只應發送 1 次網路請求
        async let first = coordinator.enhance(photoID: photoID, consentGranted: true)
        async let second = coordinator.enhance(photoID: photoID, consentGranted: true)
        let (r1, r2) = try await (first, second)
        XCTAssertEqual(r1, r2)
        XCTAssertEqual(MockURLProtocol.requests().count, 1)

        // 更改設定觸發新請求並取消
        libraryStore.setOption(photo: photoID, option: .quality, value: false)
        MockURLProtocol.setHandler(delayNanoseconds: 500_000_000) { request, _ in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, responseData)
        }

        let cancelTask = Task {
            try await coordinator.enhance(photoID: photoID, consentGranted: true)
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        coordinator.cancel(photoID: photoID)

        do {
            _ = try await cancelTask.value
            XCTFail("Expected cancellation error")
        } catch let error as AIError {
            XCTAssertEqual(error, .cancelled)
        }
    }
}
