import Foundation
import Security

/// Gemini API Key 儲存介面，便於測試注入與實際 Keychain 隔離。
public protocol APIKeyStore: Sendable {
    func saveAPIKey(_ key: String) throws
    func loadAPIKey() throws -> String?
    func deleteAPIKey() throws
}

public enum APIKeyStoreError: LocalizedError, Equatable, Sendable {
    case emptyKey
    case invalidEncoding
    case keychainFailure(status: Int32)

    public var errorDescription: String? {
        switch self {
        case .emptyKey:
            return "Gemini API Key 不可為空白。"
        case .invalidEncoding:
            return "無法讀取本機 Keychain 中的 API Key 編碼格式。"
        case .keychainFailure(let status):
            return "本機 Keychain 存取失敗（狀態碼：\(status)）。"
        }
    }
}

/// 使用 iOS Keychain 儲存 Gemini API Key：僅限此裝置、解鎖時可存取、不同步至 iCloud。
public final class KeychainAPIKeyStore: APIKeyStore, @unchecked Sendable {
    public static let defaultService = "com.example.ePhotoFrame.gemini"
    public static let defaultAccount = "gemini-api-key"

    private let service: String
    private let account: String

    public init(
        service: String = KeychainAPIKeyStore.defaultService,
        account: String = KeychainAPIKeyStore.defaultAccount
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

    public func saveAPIKey(_ key: String) throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw APIKeyStoreError.emptyKey
        }
        guard let data = trimmed.data(using: .utf8) else {
            throw APIKeyStoreError.invalidEncoding
        }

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
                throw APIKeyStoreError.keychainFailure(status: addStatus)
            }
            return
        }

        throw APIKeyStoreError.keychainFailure(status: updateStatus)
    }

    public func loadAPIKey() throws -> String? {
        var query = baseQuery
        query[kSecReturnData as String] = kCFBooleanTrue!
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw APIKeyStoreError.keychainFailure(status: status)
        }
        guard let data = result as? Data,
              let key = String(data: data, encoding: .utf8) else {
            throw APIKeyStoreError.invalidEncoding
        }
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public func deleteAPIKey() throws {
        let status = SecItemDelete(baseQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw APIKeyStoreError.keychainFailure(status: status)
        }
    }
}

/// 記憶體內 Mock 儲存，供單元測試使用，避免與真實 Keychain 互動。
public final class InMemoryAPIKeyStore: APIKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storedKey: String?

    public init(initialKey: String? = nil) {
        self.storedKey = initialKey?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func saveAPIKey(_ key: String) throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw APIKeyStoreError.emptyKey
        }
        lock.withLock {
            storedKey = trimmed
        }
    }

    public func loadAPIKey() throws -> String? {
        lock.withLock {
            guard let storedKey, !storedKey.isEmpty else { return nil }
            return storedKey
        }
    }

    public func deleteAPIKey() throws {
        lock.withLock {
            storedKey = nil
        }
    }
}
