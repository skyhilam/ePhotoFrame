import SwiftUI

/// App 啟動設定與核心依賴注入容器。
@main
struct ePhotoFrameApp: App {
    @State private var libraryStore: LibraryStore
    @State private var slideshowController: SlideshowController
    @State private var enhancementCoordinator: EnhancementCoordinator

    private let apiKeyStore: any APIKeyStore
    private let endpointStore: any GeminiEndpointStore

    init() {
        let storageDirectory = Self.resolveStorageDirectory(arguments: ProcessInfo.processInfo.arguments)
        let storage = PhotoStorage(baseDirectory: storageDirectory)
        let library = LibraryStore(storage: storage)
        let keyStore = KeychainAPIKeyStore()
        let endpointStore = KeychainGeminiEndpointStore()
        let coordinator = EnhancementCoordinator(
            libraryStore: library,
            apiKeyStore: keyStore,
            routeStore: endpointStore
        )

        _libraryStore = State(initialValue: library)
        _slideshowController = State(initialValue: SlideshowController())
        _enhancementCoordinator = State(initialValue: coordinator)
        self.apiKeyStore = keyStore
        self.endpointStore = endpointStore
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(libraryStore)
                .environment(slideshowController)
                .environment(enhancementCoordinator)
                .preferredColorScheme(.dark)
        }
    }

    /// 支援 CI 或測試啟動參數 `--storage-dir <path>` 與 `--ephemeral-storage`，避免寫入本機使用者資料。
    static func resolveStorageDirectory(arguments: [String]) -> URL {
        if let dirFlagIndex = arguments.firstIndex(of: "--storage-dir"),
           arguments.indices.contains(dirFlagIndex + 1) {
            let path = arguments[dirFlagIndex + 1]
            if !path.isEmpty {
                return URL(fileURLWithPath: path, isDirectory: true)
            }
        }

        if arguments.contains("--ephemeral-storage") {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("ePhotoFrame-ephemeral-\(UUID().uuidString)", isDirectory: true)
        }

        return PhotoStorage.defaultBaseDirectory()
    }
}
