import Foundation
import Security

/// Gemini 路線與自訂代理基址本機儲存介面，僅限裝置本機存取。
public protocol GeminiEndpointStore: Sendable {
    func loadRoute() throws -> GeminiRoute
    func loadSavedCustomBase() throws -> URL?
    func saveCustom(_ url: URL) throws
    func selectDirect() throws
    func deleteCustom() throws
}

public enum GeminiEndpointStoreError: LocalizedError, Equatable, Hashable, Sendable {
    case corruptedData
    case missingCustomBase
    case invalidCustomBase(GeminiEndpointValidationError)
    case keychainFailure(status: Int32)
    case readFailed

    public var errorDescription: String? {
        switch self {
        case .corruptedData:
            return "無法讀取本機 Keychain 中的代理路線設定格式。"
        case .missingCustomBase:
            return "已選擇自訂代理模式，但本機未儲存有效的代理基址。"
        case .invalidCustomBase(let validationError):
            return validationError.errorDescription ?? "已儲存的自訂代理基址無效。"
        case .keychainFailure(let status):
            return "本機 Keychain 存取失敗（狀態碼：\(status)）。"
        case .readFailed:
            return "無法讀取本機代理路線設定。"
        }
    }
}

private enum StoredRouteMode: String, Codable {
    case direct
    case custom
}

private struct StoredEndpointRecord: Codable, Equatable {
    let mode: StoredRouteMode
    let customBase: String?
}

private enum GeminiEndpointRecordCodec {
    static func encode(_ record: StoredEndpointRecord) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        do {
            return try encoder.encode(record)
        } catch {
            throw GeminiEndpointStoreError.corruptedData
        }
    }

    static func decodeRecord(from data: Data) throws -> StoredEndpointRecord {
        let decoder = JSONDecoder()
        do {
            return try decoder.decode(StoredEndpointRecord.self, from: data)
        } catch {
            throw GeminiEndpointStoreError.corruptedData
        }
    }

    static func route(from data: Data?) throws -> GeminiRoute {
        guard let data else {
            return .direct
        }
        let record = try decodeRecord(from: data)
        switch record.mode {
        case .direct:
            return .direct
        case .custom:
            let url = try validateStoredCustomBase(record.customBase, requirePresent: true)
            guard let url else {
                throw GeminiEndpointStoreError.missingCustomBase
            }
            return .custom(url)
        }
    }

    static func savedCustomBase(from data: Data?) throws -> URL? {
        guard let data else {
            return nil
        }
        let record = try decodeRecord(from: data)
        return try validateStoredCustomBase(
            record.customBase,
            requirePresent: record.mode == .custom
        )
    }

    static func validateCustomURL(_ url: URL) throws -> URL {
        do {
            return try GeminiEndpoint.normalizeCustomBase(url.absoluteString)
        } catch let error as GeminiEndpointValidationError {
            throw GeminiEndpointStoreError.invalidCustomBase(error)
        }
    }

    private static func validateStoredCustomBase(
        _ raw: String?,
        requirePresent: Bool
    ) throws -> URL? {
        guard let raw else {
            if requirePresent {
                throw GeminiEndpointStoreError.missingCustomBase
            }
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            if requirePresent {
                throw GeminiEndpointStoreError.missingCustomBase
            }
            return nil
        }
        do {
            return try GeminiEndpoint.normalizeCustomBase(trimmed)
        } catch let error as GeminiEndpointValidationError {
            throw GeminiEndpointStoreError.invalidCustomBase(error)
        }
    }
}

/// 使用 iOS Keychain 儲存 Gemini 路線設定：僅限此裝置、解鎖時可存取、不同步至 iCloud，且與 API Key 分開服務識別。
public final class KeychainGeminiEndpointStore: GeminiEndpointStore, @unchecked Sendable {
    public static let defaultService = "com.example.ePhotoFrame.gemini-route"
    public static let defaultAccount = "gemini-route"

    private let service: String
    private let account: String

    public init(
        service: String = KeychainGeminiEndpointStore.defaultService,
        account: String = KeychainGeminiEndpointStore.defaultAccount
    ) {
        self.service = service
        self.account = account
    }

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse!
        ]
    }

    public func loadRoute() throws -> GeminiRoute {
        let data = try readRawData()
        return try GeminiEndpointRecordCodec.route(from: data)
    }

    public func loadSavedCustomBase() throws -> URL? {
        let data = try readRawData()
        return try GeminiEndpointRecordCodec.savedCustomBase(from: data)
    }

    public func saveCustom(_ url: URL) throws {
        let normalized = try GeminiEndpointRecordCodec.validateCustomURL(url)
        let record = StoredEndpointRecord(mode: .custom, customBase: normalized.absoluteString)
        let data = try GeminiEndpointRecordCodec.encode(record)
        try writeRawData(data)
    }

    public func selectDirect() throws {
        guard let data = try readRawData() else {
            return
        }
        let existing = try GeminiEndpointRecordCodec.decodeRecord(from: data)
        let updated = StoredEndpointRecord(mode: .direct, customBase: existing.customBase)
        let encoded = try GeminiEndpointRecordCodec.encode(updated)
        try writeRawData(encoded)
    }

    public func deleteCustom() throws {
        let status = SecItemDelete(baseQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw GeminiEndpointStoreError.keychainFailure(status: status)
        }
    }

    private func readRawData() throws -> Data? {
        var query = baseQuery
        query[kSecReturnData as String] = kCFBooleanTrue!
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw GeminiEndpointStoreError.keychainFailure(status: status)
        }
        guard let data = result as? Data else {
            throw GeminiEndpointStoreError.corruptedData
        }
        return data
    }

    private func writeRawData(_ data: Data) throws {
        let updateAttributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]

        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, updateAttributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }

        if updateStatus == errSecItemNotFound {
            var addQuery = baseQuery
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly

            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw GeminiEndpointStoreError.keychainFailure(status: addStatus)
            }
            return
        }

        throw GeminiEndpointStoreError.keychainFailure(status: updateStatus)
    }
}

/// 記憶體內 Mock 儲存，供單元測試使用，支援模擬損壞或讀取失敗。
public final class InMemoryGeminiEndpointStore: GeminiEndpointStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storedData: Data?
    private var simulatedReadError: GeminiEndpointStoreError?

    public init(
        initialRoute: GeminiRoute = .direct,
        savedCustomBase: URL? = nil,
        simulatedReadError: GeminiEndpointStoreError? = nil
    ) {
        self.simulatedReadError = simulatedReadError
        switch initialRoute {
        case .direct:
            if let savedCustomBase {
                let record = StoredEndpointRecord(
                    mode: .direct,
                    customBase: savedCustomBase.absoluteString
                )
                self.storedData = try? GeminiEndpointRecordCodec.encode(record)
            } else {
                self.storedData = nil
            }
        case .custom(let url):
            let effectiveBase = savedCustomBase ?? url
            let record = StoredEndpointRecord(
                mode: .custom,
                customBase: effectiveBase.absoluteString
            )
            self.storedData = try? GeminiEndpointRecordCodec.encode(record)
        }
    }

    public func setSimulatedReadError(_ error: GeminiEndpointStoreError?) {
        lock.withLock {
            simulatedReadError = error
        }
    }

    public func injectCorruptedData(_ data: Data) {
        lock.withLock {
            storedData = data
        }
    }

    public func loadRoute() throws -> GeminiRoute {
        let data = try readRawData()
        return try GeminiEndpointRecordCodec.route(from: data)
    }

    public func loadSavedCustomBase() throws -> URL? {
        let data = try readRawData()
        return try GeminiEndpointRecordCodec.savedCustomBase(from: data)
    }

    public func saveCustom(_ url: URL) throws {
        let normalized = try GeminiEndpointRecordCodec.validateCustomURL(url)
        let record = StoredEndpointRecord(mode: .custom, customBase: normalized.absoluteString)
        let data = try GeminiEndpointRecordCodec.encode(record)
        lock.withLock {
            storedData = data
        }
    }

    public func selectDirect() throws {
        let data = try readRawData()
        guard let data else {
            return
        }
        let existing = try GeminiEndpointRecordCodec.decodeRecord(from: data)
        let updated = StoredEndpointRecord(mode: .direct, customBase: existing.customBase)
        let encoded = try GeminiEndpointRecordCodec.encode(updated)
        lock.withLock {
            storedData = encoded
        }
    }

    public func deleteCustom() throws {
        lock.withLock {
            storedData = nil
        }
    }

    private func readRawData() throws -> Data? {
        try lock.withLock {
            if let simulatedReadError {
                throw simulatedReadError
            }
            return storedData
        }
    }
}
