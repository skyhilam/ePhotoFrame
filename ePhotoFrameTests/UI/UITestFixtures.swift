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
        let keys = InMemoryAPIKeyStore()
        let routes = InMemoryGeminiEndpointStore()
        let enhancer = EnhancementCoordinator(
            libraryStore: library, apiKeyStore: keys, routeStore: routes,
            planner: EnhancementPlanner(personDetector: StubPersonDetector(containsPerson: false)),
            client: GeminiImageClient(session: MockURLProtocol.makeSession())
        )
        return SendPlan(
            library: library, enhancer: enhancer, keys: keys, routes: routes,
            resumeImmediately: resumeImmediately
        )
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
