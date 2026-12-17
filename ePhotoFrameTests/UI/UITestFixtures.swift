import XCTest
@testable import ePhotoFrame

extension XCTestCase {
    @MainActor
    func makeTestLibrary() throws -> LibraryStore {
        let directory = try TestFixtures.makeTemporaryDirectory(prefix: "UIState")
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return LibraryStore(storage: PhotoStorage(baseDirectory: directory))
    }
}

extension TestFixtures {
    @MainActor
    static func localPlan(for library: LibraryStore, resumeImmediately: Bool = false) -> SendPlan {
        SendPlan(library: library, resumeImmediately: resumeImmediately)
    }

    static func receivedPhoto(source: SyncTransportKind = .nearby) -> SyncReceivedPhoto {
        let data = makeImageData(width: 64, height: 48)
        let item = SyncPhotoItem(
            photoID: UUID(), variant: .original, sha256: SyncPayload.sha256Hex(for: data),
            filename: "sample.jpg", byteCount: data.count
        )
        let payload = SyncPayload(senderDeviceName: "iPhone", sentAt: Date(), items: [item])
        return SyncReceivedPhoto(payload: payload, item: item, data: data, source: source)
    }
}

/// Keep a coordinator attached to the same library as the send sheet. A missing
/// key or broken route must never be consulted, even when retrying or resuming.
@MainActor
final class SendIsolationProbe {
    private let client = RecordingImageEnhancingClient()
    private let analyzer = ControllablePoseBodyAnalyzer(analysis: PoseAnalysisFixtures.makeAnalysis(faces: [], bodies: []))
    private let coordinator: EnhancementCoordinator

    init(library: LibraryStore) {
        coordinator = EnhancementCoordinator(
            libraryStore: library, apiKeyStore: UnexpectedKeyStore(), routeStore: UnexpectedEndpointStore(),
            planner: EnhancementPlanner(bodyAnalyzer: analyzer), client: client
        )
    }

    func assertIdle(file: StaticString = #filePath, line: UInt = #line) async {
        let calls = await client.calls
        XCTAssertTrue(calls.isEmpty, file: file, line: line)
        XCTAssertEqual(analyzer.callCount, 0, file: file, line: line)
    }
}

private struct UnexpectedKeyStore: APIKeyStore {
    func loadAPIKey() throws -> String? { XCTFail("Unexpected key lookup"); return nil }
    func saveAPIKey(_ key: String) throws { XCTFail("Unexpected key write") }
    func deleteAPIKey() throws { XCTFail("Unexpected key deletion") }
}

private struct UnexpectedEndpointStore: GeminiEndpointStore {
    func loadRoute() throws -> GeminiRoute { XCTFail("Unexpected route lookup"); throw GeminiEndpointStoreError.readFailed }
    func loadSavedCustomBase() throws -> URL? { XCTFail("Unexpected custom base lookup"); return nil }
    func saveCustom(_ url: URL) throws { XCTFail("Unexpected route write") }
    func selectDirect() throws { XCTFail("Unexpected route write") }
    func deleteCustom() throws { XCTFail("Unexpected route deletion") }
}
