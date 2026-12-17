import CoreGraphics
import Foundation
import ImageIO

public enum PoseCandidateStoreError: LocalizedError, Equatable, Sendable {
    case storageLimitExceeded
    case candidateNotFound(UUID)
    case encodingFailed
    case persistenceFailed(String)

    public var errorDescription: String? {
        switch self {
        case .storageLimitExceeded:
            return "修姿候選暫存空間已達上限，未能寫入新候選圖。"
        case .candidateNotFound:
            return "找不到暫存的修姿候選相片。"
        case .encodingFailed:
            return "未能建立修姿候選縮圖。"
        case .persistenceFailed(let detail):
            return "儲存修姿候選暫存時發生錯誤：\(detail)"
        }
    }
}

/// 暫存目錄內的單一候選檔案紀錄（僅記載檔名與位元組大小，絕不持有全解像圖資料）。
public struct PoseCandidateFileEntry: Codable, Equatable, Sendable {
    public let candidateID: UUID
    public let proposalIndex: Int
    public let pngFilename: String
    public let thumbnailFilename: String
    public let byteCount: Int

    public init(
        candidateID: UUID,
        proposalIndex: Int,
        pngFilename: String,
        thumbnailFilename: String,
        byteCount: Int
    ) {
        self.candidateID = candidateID
        self.proposalIndex = proposalIndex
        self.pngFilename = pngFilename
        self.thumbnailFilename = thumbnailFilename
        self.byteCount = byteCount
    }
}

/// 單次修姿執行於 `candidates/<runID>/metadata.json` 保存的私密中繼資訊，便於設定／路線／刪相變更時自動清理。
public struct PoseCandidateRunMetadata: Codable, Equatable, Sendable {
    public let runID: UUID
    public let photoID: UUID
    public let intent: PoseIntent
    public let createdAt: Date
    public let originalFilename: String
    public let originalDigest: String
    public let masterEnabled: Bool
    public let options: EnhancementOptions
    public let routeURLString: String
    public var entries: [PoseCandidateFileEntry]

    public init(
        runID: UUID,
        photoID: UUID,
        intent: PoseIntent,
        createdAt: Date = Date(),
        originalFilename: String,
        originalDigest: String,
        masterEnabled: Bool,
        options: EnhancementOptions,
        routeURLString: String,
        entries: [PoseCandidateFileEntry] = []
    ) {
        self.runID = runID
        self.photoID = photoID
        self.intent = intent
        self.createdAt = createdAt
        self.originalFilename = originalFilename
        self.originalDigest = originalDigest
        self.masterEnabled = masterEnabled
        self.options = options
        self.routeURLString = routeURLString
        self.entries = entries
    }
}

/// 儲存單一候選圖後的輕量回傳結果；記憶體內只保留縮圖 `CGImage`，全解像 PNG 僅存於磁碟。
public struct StoredPoseCandidate: Sendable {
    public let entry: PoseCandidateFileEntry
    public let thumbnail: CGImage?
    public let fullResolutionURL: URL
    public let thumbnailURL: URL

    public init(
        entry: PoseCandidateFileEntry,
        thumbnail: CGImage?,
        fullResolutionURL: URL,
        thumbnailURL: URL
    ) {
        self.entry = entry
        self.thumbnail = thumbnail
        self.fullResolutionURL = fullResolutionURL
        self.thumbnailURL = thumbnailURL
    }
}

/// 位於 `Application Support/ePhotoFrame/candidates/<runID>/` 的私有修姿候選暫存管理。
/// 所有目錄及檔案均設 `isExcludedFromBackup` 及 `completeUntilFirstUserAuthentication` 保護；
/// 記憶體只留縮圖，並受總容量與執行批數上限保護，絕不寫入 `processed/`、`library.json` 或任何快取／輪播／同步位置。
public final class PoseCandidateStore: @unchecked Sendable {
    public static let defaultMaxTotalBytes: Int = 128 * 1024 * 1024
    public static let defaultMaxRunCount: Int = 16
    public static let defaultThumbnailMaxPixelSize: Int = 400
    public static let candidatesDirectoryName = "candidates"
    private static let metadataFilename = "metadata.json"

    public let baseDirectory: URL
    public let candidatesDirectory: URL
    public let maxTotalBytes: Int
    public let maxRunCount: Int

    private let fileManager: FileManager
    private let lock = NSLock()
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private var lastMetadataTimestamp: TimeInterval = 0

    public init(
        baseDirectory: URL = PhotoStorage.defaultBaseDirectory(),
        maxTotalBytes: Int = PoseCandidateStore.defaultMaxTotalBytes,
        maxRunCount: Int = PoseCandidateStore.defaultMaxRunCount,
        fileManager: FileManager = .default
    ) {
        self.baseDirectory = baseDirectory
        self.candidatesDirectory = baseDirectory.appendingPathComponent(Self.candidatesDirectoryName, isDirectory: true)
        self.maxTotalBytes = max(0, maxTotalBytes)
        self.maxRunCount = max(1, maxRunCount)
        self.fileManager = fileManager

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.encoder = encoder

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        self.decoder = decoder
    }

    public func runDirectory(for runID: UUID) -> URL {
        candidatesDirectory.appendingPathComponent(runID.uuidString, isDirectory: true)
    }

    public func fullResolutionURL(runID: UUID, candidateID: UUID) -> URL {
        runDirectory(for: runID).appendingPathComponent("\(candidateID.uuidString).png", isDirectory: false)
    }

    public func thumbnailURL(runID: UUID, candidateID: UUID) -> URL {
        runDirectory(for: runID).appendingPathComponent("\(candidateID.uuidString)-thumb.png", isDirectory: false)
    }

    /// 將單一驗收通過的候選全解像 PNG 寫入私有暫存並於磁碟產生縮圖；只將縮圖保留於記憶體，不保留全解像位元組。
    public func saveCandidate(
        runID: UUID,
        candidateID: UUID,
        proposalIndex: Int,
        photoID: UUID,
        intent: PoseIntent,
        originalFilename: String,
        originalDigest: String,
        masterEnabled: Bool,
        options: EnhancementOptions,
        route: GeminiRoute,
        pngData: Data,
        thumbnailMaxPixelSize: Int = PoseCandidateStore.defaultThumbnailMaxPixelSize
    ) throws -> StoredPoseCandidate {
        let thumbData = try Self.makeThumbnailPNGData(
            fromPNGData: pngData,
            maxPixelSize: max(1, thumbnailMaxPixelSize)
        )
        let neededBytes = pngData.count + thumbData.count

        return try lock.withLock {
            try ensureCandidatesDirectoryLocked()

            let runDir = runDirectory(for: runID)
            let metadataURL = runDir.appendingPathComponent(Self.metadataFilename, isDirectory: false)
            var metadata: PoseCandidateRunMetadata
            if let existingData = try? Data(contentsOf: metadataURL),
               let existing = try? decoder.decode(PoseCandidateRunMetadata.self, from: existingData) {
                metadata = existing
            } else {
                let nowTimestamp = Date().timeIntervalSince1970
                let monotonicTimestamp = max(nowTimestamp, lastMetadataTimestamp + 0.000_001)
                lastMetadataTimestamp = monotonicTimestamp
                metadata = PoseCandidateRunMetadata(
                    runID: runID,
                    photoID: photoID,
                    intent: intent,
                    createdAt: Date(timeIntervalSince1970: monotonicTimestamp),
                    originalFilename: originalFilename,
                    originalDigest: originalDigest,
                    masterEnabled: masterEnabled,
                    options: options,
                    routeURLString: route.baseURL.absoluteString,
                    entries: []
                )
            }

            let pngFilename = "\(candidateID.uuidString).png"
            let thumbFilename = "\(candidateID.uuidString)-thumb.png"
            let pngURL = runDir.appendingPathComponent(pngFilename, isDirectory: false)
            let thumbURL = runDir.appendingPathComponent(thumbFilename, isDirectory: false)

            let existingMetaBytes = (try? Data(contentsOf: metadataURL))?.count ?? 0
            let existingEntryBytes = metadata.entries
                .first(where: { $0.candidateID == candidateID })?
                .byteCount ?? 0

            let entry = PoseCandidateFileEntry(
                candidateID: candidateID,
                proposalIndex: proposalIndex,
                pngFilename: pngFilename,
                thumbnailFilename: thumbFilename,
                byteCount: neededBytes
            )
            var updatedMetadata = metadata
            updatedMetadata.entries.removeAll { $0.candidateID == candidateID }
            updatedMetadata.entries.append(entry)
            let encodedMetaData = try encoder.encode(updatedMetadata)
            let netAddedBytes = max(0, neededBytes - existingEntryBytes) + max(0, encodedMetaData.count - existingMetaBytes)

            evictOtherRunsIfNeededLocked(excluding: runID, requiredAdditionalBytes: netAddedBytes)
            let totalAfterEvict = totalStoredBytesLocked()
            if totalAfterEvict + netAddedBytes > maxTotalBytes {
                if metadata.entries.isEmpty {
                    try? fileManager.removeItem(at: runDir)
                }
                throw PoseCandidateStoreError.storageLimitExceeded
            }

            try ensureDirectoryProtectedLocked(runDir)

            do {
                try writeProtectedDataLocked(pngData, to: pngURL)
                try writeProtectedDataLocked(thumbData, to: thumbURL)
                try writeProtectedDataLocked(encodedMetaData, to: metadataURL)

                let thumbCGImage = Self.decodeThumbnailCGImage(
                    fromFileAt: thumbURL,
                    maxPixelSize: max(1, thumbnailMaxPixelSize)
                )
                return StoredPoseCandidate(
                    entry: entry,
                    thumbnail: thumbCGImage,
                    fullResolutionURL: pngURL,
                    thumbnailURL: thumbURL
                )
            } catch let storeError as PoseCandidateStoreError {
                throw storeError
            } catch {
                try? fileManager.removeItem(at: pngURL)
                try? fileManager.removeItem(at: thumbURL)
                if metadata.entries.isEmpty {
                    try? fileManager.removeItem(at: runDir)
                }
                throw PoseCandidateStoreError.persistenceFailed(error.localizedDescription)
            }
        }
    }

    public func candidateExists(runID: UUID, candidateID: UUID) -> Bool {
        lock.withLock {
            let pngURL = fullResolutionURL(runID: runID, candidateID: candidateID)
            guard fileManager.fileExists(atPath: pngURL.path) else {
                return false
            }
            let metadataURL = runDirectory(for: runID).appendingPathComponent(Self.metadataFilename, isDirectory: false)
            guard let data = try? Data(contentsOf: metadataURL),
                  let metadata = try? decoder.decode(PoseCandidateRunMetadata.self, from: data) else {
                return false
            }
            return metadata.entries.contains { $0.candidateID == candidateID }
        }
    }

    public func loadFullResolutionPNG(runID: UUID, candidateID: UUID) throws -> Data {
        try lock.withLock {
            let pngURL = fullResolutionURL(runID: runID, candidateID: candidateID)
            guard fileManager.fileExists(atPath: pngURL.path) else {
                throw PoseCandidateStoreError.candidateNotFound(candidateID)
            }
            return try Data(contentsOf: pngURL)
        }
    }

    public func loadThumbnail(
        runID: UUID,
        candidateID: UUID,
        maxPixelSize: Int = PoseCandidateStore.defaultThumbnailMaxPixelSize
    ) -> CGImage? {
        lock.withLock {
            let thumbURL = thumbnailURL(runID: runID, candidateID: candidateID)
            guard fileManager.fileExists(atPath: thumbURL.path) else {
                return nil
            }
            return Self.decodeThumbnailCGImage(fromFileAt: thumbURL, maxPixelSize: max(1, maxPixelSize))
        }
    }

    public func metadata(for runID: UUID) -> PoseCandidateRunMetadata? {
        lock.withLock {
            let metadataURL = runDirectory(for: runID).appendingPathComponent(Self.metadataFilename, isDirectory: false)
            guard let data = try? Data(contentsOf: metadataURL) else {
                return nil
            }
            return try? decoder.decode(PoseCandidateRunMetadata.self, from: data)
        }
    }

    public func storedRunIDs() -> [UUID] {
        lock.withLock {
            listRunsLocked().map(\.runID)
        }
    }

    public func totalStoredBytes() -> Int {
        lock.withLock {
            totalStoredBytesLocked()
        }
    }

    public func discard(runID: UUID) {
        lock.withLock {
            let dir = runDirectory(for: runID)
            if fileManager.fileExists(atPath: dir.path) {
                try? fileManager.removeItem(at: dir)
            }
        }
    }

    public func discardRuns(forPhotoID photoID: UUID) {
        lock.withLock {
            guard fileManager.fileExists(atPath: candidatesDirectory.path),
                  let items = try? fileManager.contentsOfDirectory(
                      at: candidatesDirectory,
                      includingPropertiesForKeys: nil,
                      options: [.skipsHiddenFiles]
                  ) else {
                return
            }
            for dirURL in items {
                let metaURL = dirURL.appendingPathComponent(Self.metadataFilename, isDirectory: false)
                if let data = try? Data(contentsOf: metaURL),
                   let meta = try? decoder.decode(PoseCandidateRunMetadata.self, from: data) {
                    if meta.photoID == photoID {
                        try? fileManager.removeItem(at: dirURL)
                    }
                } else {
                    try? fileManager.removeItem(at: dirURL)
                }
            }
        }
    }

    public func cleanupInvalidRuns(
        validPhotos: [Photo],
        masterEnabled: Bool,
        currentRoute: GeminiRoute? = nil
    ) {
        lock.withLock {
            guard fileManager.fileExists(atPath: candidatesDirectory.path),
                  let items = try? fileManager.contentsOfDirectory(
                      at: candidatesDirectory,
                      includingPropertiesForKeys: nil,
                      options: [.skipsHiddenFiles]
                  ) else {
                return
            }
            let photosByID = Dictionary(uniqueKeysWithValues: validPhotos.map { ($0.id, $0) })
            for dirURL in items {
                let metaURL = dirURL.appendingPathComponent(Self.metadataFilename, isDirectory: false)
                guard let data = try? Data(contentsOf: metaURL),
                      let meta = try? decoder.decode(PoseCandidateRunMetadata.self, from: data),
                      let photo = photosByID[meta.photoID],
                      masterEnabled,
                      meta.masterEnabled == masterEnabled,
                      photo.options == meta.options,
                      photo.options.activePoseIntent == meta.intent,
                      photo.originalFilename == meta.originalFilename else {
                    try? fileManager.removeItem(at: dirURL)
                    continue
                }
                if let currentRoute, meta.routeURLString != currentRoute.baseURL.absoluteString {
                    try? fileManager.removeItem(at: dirURL)
                }
            }
        }
    }

    public func clearAll() {
        lock.withLock {
            guard fileManager.fileExists(atPath: candidatesDirectory.path),
                  let items = try? fileManager.contentsOfDirectory(
                      at: candidatesDirectory,
                      includingPropertiesForKeys: nil,
                      options: [.skipsHiddenFiles]
                  ) else {
                return
            }
            for item in items {
                try? fileManager.removeItem(at: item)
            }
        }
    }

    // MARK: - Static Convenience Cleanup for LibraryStore

    static func discardRuns(forPhotoID photoID: UUID, in baseDirectory: URL, fileManager: FileManager = .default) {
        let candidatesDir = baseDirectory.appendingPathComponent(candidatesDirectoryName, isDirectory: true)
        guard fileManager.fileExists(atPath: candidatesDir.path) else { return }
        PoseCandidateStore(baseDirectory: baseDirectory, fileManager: fileManager)
            .discardRuns(forPhotoID: photoID)
    }

    static func cleanupInvalidRuns(
        validPhotos: [Photo],
        masterEnabled: Bool,
        in baseDirectory: URL,
        fileManager: FileManager = .default
    ) {
        let candidatesDir = baseDirectory.appendingPathComponent(candidatesDirectoryName, isDirectory: true)
        guard fileManager.fileExists(atPath: candidatesDir.path) else { return }
        PoseCandidateStore(baseDirectory: baseDirectory, fileManager: fileManager)
            .cleanupInvalidRuns(validPhotos: validPhotos, masterEnabled: masterEnabled)
    }

    // MARK: - Locked Filesystem & Protection Helpers

    private func ensureCandidatesDirectoryLocked() throws {
        try ensureDirectoryProtectedLocked(candidatesDirectory)
    }

    private func ensureDirectoryProtectedLocked(_ url: URL) throws {
        if !fileManager.fileExists(atPath: url.path) {
            try fileManager.createDirectory(
                at: url,
                withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
            )
        } else {
            try? fileManager.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: url.path
            )
        }
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableURL.setResourceValues(values)
    }

    private func writeProtectedDataLocked(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try? fileManager.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableURL.setResourceValues(values)
    }

    private func listRunsLocked() -> [(runID: UUID, url: URL, createdAt: Date, bytes: Int)] {
        guard fileManager.fileExists(atPath: candidatesDirectory.path),
              let items = try? fileManager.contentsOfDirectory(
                  at: candidatesDirectory,
                  includingPropertiesForKeys: [.creationDateKey],
                  options: [.skipsHiddenFiles]
              ) else {
            return []
        }

        var runs: [(runID: UUID, url: URL, createdAt: Date, bytes: Int)] = []
        for dirURL in items {
            let metaURL = dirURL.appendingPathComponent(Self.metadataFilename, isDirectory: false)
            let createdAt: Date
            let runID: UUID
            if let data = try? Data(contentsOf: metaURL),
               let meta = try? decoder.decode(PoseCandidateRunMetadata.self, from: data) {
                runID = meta.runID
                createdAt = meta.createdAt
            } else if let parsedID = UUID(uuidString: dirURL.lastPathComponent) {
                runID = parsedID
                let attrs = try? dirURL.resourceValues(forKeys: [.creationDateKey])
                createdAt = attrs?.creationDate ?? .distantPast
            } else {
                continue
            }
            let bytes = directorySizeLocked(at: dirURL)
            runs.append((runID: runID, url: dirURL, createdAt: createdAt, bytes: bytes))
        }
        return runs.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt {
                return lhs.createdAt < rhs.createdAt
            }
            return lhs.runID.uuidString < rhs.runID.uuidString
        }
    }

    private func totalStoredBytesLocked() -> Int {
        directorySizeLocked(at: candidatesDirectory)
    }

    private func directorySizeLocked(at directory: URL) -> Int {
        guard fileManager.fileExists(atPath: directory.path),
              let enumerator = fileManager.enumerator(
                  at: directory,
                  includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                  options: [.skipsHiddenFiles]
              ) else {
            return 0
        }
        var total = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true else {
                continue
            }
            total += values.fileSize ?? 0
        }
        return total
    }

    private func evictOtherRunsIfNeededLocked(excluding activeRunID: UUID, requiredAdditionalBytes: Int) {
        var runs = listRunsLocked().filter { $0.runID != activeRunID }
        var currentTotal = totalStoredBytesLocked()

        // 預留至少 1 個席位給目前進行中的 runID（合計不超過 maxRunCount）。
        let maxOtherRuns = max(0, maxRunCount - 1)
        while !runs.isEmpty && (currentTotal + requiredAdditionalBytes > maxTotalBytes || runs.count > maxOtherRuns) {
            let oldest = runs.removeFirst()
            try? fileManager.removeItem(at: oldest.url)
            currentTotal = max(0, currentTotal - oldest.bytes)
        }
    }

    // MARK: - Low-Memory Thumbnail Generation

    private static func makeThumbnailPNGData(fromPNGData pngData: Data, maxPixelSize: Int) throws -> Data {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(pngData as CFData, sourceOptions) else {
            throw PoseCandidateStoreError.encodingFailed
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: false,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let thumbCG = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
            throw PoseCandidateStoreError.encodingFailed
        }
        do {
            return try OrientedImageCodec.encodeLosslessPNG(cgImage: thumbCG)
        } catch {
            throw PoseCandidateStoreError.encodingFailed
        }
    }

    private static func decodeThumbnailCGImage(fromFileAt url: URL, maxPixelSize: Int) -> CGImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) else {
            return nil
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary)
    }
}
