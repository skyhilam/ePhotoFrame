import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 圖片像素尺寸與比例資訊（已考慮 EXIF 方向旋轉）。
public struct ImageDimensions: Equatable, Sendable {
    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    public var aspectRatio: Double {
        guard height > 0 else { return 0 }
        return Double(width) / Double(height)
    }

    /// 是否已經屬於 4:3 橫向相框比例（容許些微四捨五入誤差）。
    public var isFourByThree: Bool {
        guard width > 0, height > 0 else { return false }
        return abs(aspectRatio - (4.0 / 3.0)) <= 0.02
    }
}

/// 圖片中繼資料與 ImageIO 讀取工具。
public enum ImageMetadata {
    public static func dimensions(of data: Data) -> ImageDimensions? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let rawWidth = properties[kCGImagePropertyPixelWidth] as? Int,
              let rawHeight = properties[kCGImagePropertyPixelHeight] as? Int,
              rawWidth > 0, rawHeight > 0 else {
            return nil
        }

        let orientation = (properties[kCGImagePropertyOrientation] as? Int) ?? 1
        // EXIF 方向 5, 6, 7, 8 代表旋轉 90° 或 270°，需要對調寬高。
        if (5...8).contains(orientation) {
            return ImageDimensions(width: rawHeight, height: rawWidth)
        }
        return ImageDimensions(width: rawWidth, height: rawHeight)
    }

    public static func isValidImageData(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return false
        }
        return CGImageSourceGetCount(source) > 0
    }

    public static func preferredExtension(for data: Data, fallback: String? = nil) -> String {
        if let source = CGImageSourceCreateWithData(data as CFData, nil),
           let typeIdentifier = CGImageSourceGetType(source) as String?,
           let utType = UTType(typeIdentifier),
           let ext = utType.preferredFilenameExtension,
           !ext.isEmpty {
            return ext.lowercased()
        }

        if let fallback = fallback?
            .trimmingCharacters(in: CharacterSet(charactersIn: ". \n\t"))
            .lowercased(),
           !fallback.isEmpty {
            return fallback
        }

        return "jpg"
    }

    public static func mimeType(for data: Data, filename: String? = nil) -> String {
        if let source = CGImageSourceCreateWithData(data as CFData, nil),
           let typeIdentifier = CGImageSourceGetType(source) as String?,
           let utType = UTType(typeIdentifier),
           let mime = utType.preferredMIMEType,
           !mime.isEmpty {
            return mime
        }

        if let filename {
            let ext = (filename as NSString).pathExtension.lowercased()
            if let utType = UTType(filenameExtension: ext),
               let mime = utType.preferredMIMEType {
                return mime
            }
        }

        return "image/jpeg"
    }
}

public enum PhotoStorageError: LocalizedError, Equatable, Sendable {
    case invalidImageData
    case fileNotFound(String)

    public var errorDescription: String? {
        switch self {
        case .invalidImageData:
            return "無法識別相片格式，請選擇有效的圖片檔案。"
        case .fileNotFound(let filename):
            return "找不到相片檔案（\(filename)）。"
        }
    }
}

/// 載入相片庫的結果，包含可能從損毀 JSON 復原的錯誤訊息。
public struct LibraryLoadResult: Equatable, Sendable {
    public let manifest: LibraryManifest
    public let recoveryError: String?
    public let corruptedBackupURL: URL?

    public init(
        manifest: LibraryManifest,
        recoveryError: String? = nil,
        corruptedBackupURL: URL? = nil
    ) {
        self.manifest = manifest
        self.recoveryError = recoveryError
        self.corruptedBackupURL = corruptedBackupURL
    }
}

/// 相片落盤儲存介面，便於測試與擴充。
public protocol PhotoStoring: AnyObject, Sendable {
    var baseDirectory: URL { get }
    var originalsDirectory: URL { get }
    var processedDirectory: URL { get }
    var libraryFileURL: URL { get }

    func load() -> LibraryLoadResult
    func save(_ manifest: LibraryManifest) throws
    func saveOriginal(data: Data, preferredExtension: String?, id: UUID) throws -> String
    func saveProcessed(data: Data, photoID: UUID, fingerprint: String, fileExtension: String) throws -> String
    func loadOriginalData(filename: String) throws -> Data
    func loadProcessedData(filename: String) throws -> Data
    func originalURL(for filename: String) -> URL
    func processedURL(for filename: String) -> URL
    func processedFileExists(filename: String) -> Bool
    func thumbnail(for filename: String, isProcessed: Bool, maxPixelSize: Int) -> CGImage?
    func cleanupUnreferencedFiles(referencedOriginals: Set<String>, referencedProcessed: Set<String>)
}

public extension PhotoStoring {
    var candidatesDirectory: URL {
        baseDirectory.appendingPathComponent(PoseCandidateStore.candidatesDirectoryName, isDirectory: true)
    }
}

/// 以 Application Support/ePhotoFrame/ 為基礎的原子落盤儲存實作。
public final class PhotoStorage: PhotoStoring, @unchecked Sendable {
    public let baseDirectory: URL
    public let originalsDirectory: URL
    public let processedDirectory: URL
    public let candidatesDirectory: URL
    public let libraryFileURL: URL

    private let fileManager: FileManager
    private let thumbnailCache = NSCache<NSString, CGImage>()
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public static func defaultBaseDirectory(fileManager: FileManager = .default) -> URL {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return appSupport.appendingPathComponent("ePhotoFrame", isDirectory: true)
    }

    public init(
        baseDirectory: URL = PhotoStorage.defaultBaseDirectory(),
        fileManager: FileManager = .default
    ) {
        self.baseDirectory = baseDirectory
        self.originalsDirectory = baseDirectory.appendingPathComponent("originals", isDirectory: true)
        self.processedDirectory = baseDirectory.appendingPathComponent("processed", isDirectory: true)
        self.candidatesDirectory = baseDirectory.appendingPathComponent(PoseCandidateStore.candidatesDirectoryName, isDirectory: true)
        self.libraryFileURL = baseDirectory.appendingPathComponent("library.json", isDirectory: false)
        self.fileManager = fileManager

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.encoder = encoder

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        self.decoder = decoder

        self.thumbnailCache.countLimit = 200
        ensureDirectoriesExist()
    }

    private func ensureDirectoriesExist() {
        try? fileManager.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        try? fileManager.createDirectory(at: originalsDirectory, withIntermediateDirectories: true)
        try? fileManager.createDirectory(at: processedDirectory, withIntermediateDirectories: true)
    }

    public func load() -> LibraryLoadResult {
        ensureDirectoriesExist()

        guard fileManager.fileExists(atPath: libraryFileURL.path) else {
            return LibraryLoadResult(manifest: LibraryManifest())
        }

        do {
            let data = try Data(contentsOf: libraryFileURL)
            let manifest = try decoder.decode(LibraryManifest.self, from: data)
            guard (1...LibraryManifest.currentSchemaVersion).contains(manifest.schemaVersion) else {
                return recoverFromCorruptedLibrary(reason: "相片庫版本不受支援（v\(manifest.schemaVersion)）")
            }
            return LibraryLoadResult(manifest: manifest)
        } catch {
            return recoverFromCorruptedLibrary(reason: "相片庫資料格式損毀")
        }
    }

    private func recoverFromCorruptedLibrary(reason: String) -> LibraryLoadResult {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let timestamp = formatter.string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        var backupURL = baseDirectory.appendingPathComponent("library.corrupted.\(timestamp).json")
        if fileManager.fileExists(atPath: backupURL.path) {
            backupURL = baseDirectory.appendingPathComponent(
                "library.corrupted.\(timestamp)-\(UUID().uuidString.prefix(8)).json"
            )
        }

        var movedBackupURL: URL?
        if fileManager.fileExists(atPath: libraryFileURL.path) {
            do {
                try fileManager.moveItem(at: libraryFileURL, to: backupURL)
                movedBackupURL = backupURL
            } catch {
                // 若無法搬移，嘗試複製備份並保留紀錄
                if let rawData = try? Data(contentsOf: libraryFileURL) {
                    try? rawData.write(to: backupURL, options: [.atomic])
                    movedBackupURL = backupURL
                }
            }
        }

        let emptyManifest = LibraryManifest()
        try? save(emptyManifest)

        let backupNote = movedBackupURL.map { "，已備份至 \($0.lastPathComponent)" } ?? ""
        let message = "\(reason)\(backupNote)，並已以空白相片庫啟動。"
        return LibraryLoadResult(
            manifest: emptyManifest,
            recoveryError: message,
            corruptedBackupURL: movedBackupURL
        )
    }

    public func save(_ manifest: LibraryManifest) throws {
        ensureDirectoriesExist()
        let data = try encoder.encode(manifest)
        try data.write(to: libraryFileURL, options: [.atomic])
    }

    public func saveOriginal(data: Data, preferredExtension: String?, id: UUID) throws -> String {
        ensureDirectoriesExist()
        guard ImageMetadata.isValidImageData(data) else {
            throw PhotoStorageError.invalidImageData
        }

        let ext = ImageMetadata.preferredExtension(for: data, fallback: preferredExtension)
        let filename = "\(id.uuidString).\(ext)"
        let destination = originalURL(for: filename)
        // 原封保留原相 bytes，不作任何重新壓縮或改寫。
        try data.write(to: destination, options: [.atomic])
        return filename
    }

    public func saveProcessed(
        data: Data,
        photoID: UUID,
        fingerprint: String,
        fileExtension: String = "jpg"
    ) throws -> String {
        ensureDirectoriesExist()
        let prefix = String(fingerprint.prefix(12))
        let safeExt = fileExtension
            .trimmingCharacters(in: CharacterSet(charactersIn: ". \n\t"))
            .lowercased()
        let ext = safeExt.isEmpty ? "jpg" : safeExt
        let filename = "\(photoID.uuidString)-\(prefix).\(ext)"
        let destination = processedURL(for: filename)
        try data.write(to: destination, options: [.atomic])
        return filename
    }

    public func loadOriginalData(filename: String) throws -> Data {
        let url = originalURL(for: filename)
        guard fileManager.fileExists(atPath: url.path) else {
            throw PhotoStorageError.fileNotFound(filename)
        }
        return try Data(contentsOf: url)
    }

    public func loadProcessedData(filename: String) throws -> Data {
        let url = processedURL(for: filename)
        guard fileManager.fileExists(atPath: url.path) else {
            throw PhotoStorageError.fileNotFound(filename)
        }
        return try Data(contentsOf: url)
    }

    public func originalURL(for filename: String) -> URL {
        originalsDirectory.appendingPathComponent(filename, isDirectory: false)
    }

    public func processedURL(for filename: String) -> URL {
        processedDirectory.appendingPathComponent(filename, isDirectory: false)
    }

    public func processedFileExists(filename: String) -> Bool {
        fileManager.fileExists(atPath: processedURL(for: filename).path)
    }

    public func thumbnail(for filename: String, isProcessed: Bool, maxPixelSize: Int) -> CGImage? {
        let clampedSize = max(1, maxPixelSize)
        let cacheKey = "\(isProcessed ? "p" : "o"):\(filename):\(clampedSize)" as NSString
        if let cached = thumbnailCache.object(forKey: cacheKey) {
            return cached
        }

        let fileURL = isProcessed ? processedURL(for: filename) : originalURL(for: filename)
        guard fileManager.fileExists(atPath: fileURL.path) else {
            return nil
        }

        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let imageSource = CGImageSourceCreateWithURL(fileURL as CFURL, sourceOptions) else {
            return nil
        }

        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: clampedSize
        ]

        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(
            imageSource,
            0,
            thumbnailOptions as CFDictionary
        ) else {
            return nil
        }

        thumbnailCache.setObject(cgImage, forKey: cacheKey)
        return cgImage
    }

    public func cleanupUnreferencedFiles(
        referencedOriginals: Set<String>,
        referencedProcessed: Set<String>
    ) {
        let protection = PendingSendStore.inspectForCleanup(
            baseDirectory: baseDirectory,
            fileManager: fileManager
        )
        switch protection {
        case .none:
            removeOrphanedFiles(in: originalsDirectory, keeping: referencedOriginals)
            removeOrphanedFiles(in: processedDirectory, keeping: referencedProcessed)
        case .preserve(let pendingOriginals, let pendingProcessed):
            removeOrphanedFiles(
                in: originalsDirectory,
                keeping: referencedOriginals.union(pendingOriginals)
            )
            removeOrphanedFiles(
                in: processedDirectory,
                keeping: referencedProcessed.union(pendingProcessed)
            )
        case .unreadable:
            // 續傳紀錄存在但無法讀取時採保守處理，這次不刪除目錄內檔案以免誤刪待續傳資源。
            return
        }
    }

    private func removeOrphanedFiles(in directory: URL, keeping referencedFilenames: Set<String>) {
        guard let items = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        for itemURL in items where !referencedFilenames.contains(itemURL.lastPathComponent) {
            try? fileManager.removeItem(at: itemURL)
        }
    }
}
