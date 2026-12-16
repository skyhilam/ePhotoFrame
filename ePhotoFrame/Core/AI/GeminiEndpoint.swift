import Foundation

/// 自訂 Gemini 代理基址的驗證錯誤，提供香港繁體中文說明。
public enum GeminiEndpointValidationError: LocalizedError, Equatable, Hashable, Sendable {
    case empty
    case mustUseHTTPS
    case missingHost
    case userInfoNotAllowed
    case queryNotAllowed
    case fragmentNotAllowed
    case backslashNotAllowed
    case whitespaceOrControlCharacters
    case percentEncodingNotAllowed
    case nonASCIIOrIDNNotAllowed
    case ipAddressNotAllowed
    case invalidHost
    case invalidPort
    case invalidPath
    case misplacedVersionSegment

    public var errorDescription: String? {
        switch self {
        case .empty:
            return "請輸入自訂代理基址，不可留空。"
        case .mustUseHTTPS:
            return "必須使用 HTTPS 網址。"
        case .missingHost:
            return "網址缺少有效的主機名稱。"
        case .userInfoNotAllowed:
            return "網址不可包含帳號或密碼（@）。"
        case .queryNotAllowed:
            return "代理基址不可包含查詢參數（?）。"
        case .fragmentNotAllowed:
            return "代理基址不可包含片段識別符（#）。"
        case .backslashNotAllowed:
            return "網址不可包含反斜線（\\）。"
        case .whitespaceOrControlCharacters:
            return "網址不可包含空白或控制字元。"
        case .percentEncodingNotAllowed:
            return "網址不可包含百分號編碼（%）。"
        case .nonASCIIOrIDNNotAllowed:
            return "網址不可包含非 ASCII 字元或國際化域名（IDN）。"
        case .ipAddressNotAllowed:
            return "只接受標準域名，不可使用 IP 位址或數字／十六進位混淆寫法。"
        case .invalidHost:
            return "主機名稱格式不正確，須為至少兩段英文、數字或連字號組成的域名，且不可有結尾點。"
        case .invalidPort:
            return "連接埠必須為 1 至 65535 之間的整數。"
        case .invalidPath:
            return "路徑包含不安全字元或格式不正確（不可包含 // 或 ..）。"
        case .misplacedVersionSegment:
            return "路徑中的 v1beta 只可出現喺最後一段，不可重複或放在中間。"
        }
    }
}

/// Gemini API 請求路線：預設直連官方 Google Gemini，或經使用者自訂且驗證通過的 HTTPS 代理。
public enum GeminiRoute: Equatable, Hashable, Sendable {
    case direct
    case custom(URL)

    public var isCustom: Bool {
        switch self {
        case .direct:
            return false
        case .custom:
            return true
        }
    }

    public var baseURL: URL {
        switch self {
        case .direct:
            return GeminiEndpoint.officialBaseURL
        case .custom(let url):
            return url
        }
    }

    public var interactionsURL: URL {
        baseURL.appendingPathComponent("interactions", isDirectory: false)
    }

    public func modelURL(_ modelName: String) -> URL {
        let trimmed = modelName.trimmingCharacters(in: CharacterSet(charactersIn: "/ \t\n\r"))
        let modelsBase = baseURL.appendingPathComponent("models", isDirectory: true)
        guard !trimmed.isEmpty else {
            return modelsBase
        }
        return modelsBase.appendingPathComponent(trimmed, isDirectory: false)
    }

    public var displayHost: String {
        let url = baseURL
        guard let host = url.host(percentEncoded: false)?.lowercased(), !host.isEmpty else {
            return url.absoluteString
        }
        if let port = url.port {
            return "\(host):\(port)"
        }
        return host
    }
}

/// 官方 Gemini 基址常數及自訂代理基址驗證正規化工具。
public enum GeminiEndpoint {
    public static let officialHost = "generativelanguage.googleapis.com"
    public static let officialBaseURL = URL(string: "https://generativelanguage.googleapis.com/v1beta")!
    public static let versionSegment = "v1beta"

    public static func normalizeCustomBase(_ input: String) throws -> URL {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw GeminiEndpointValidationError.empty
        }

        try validateRawCharacters(trimmed)

        let remainder = try extractHTTPSRemainder(from: trimmed)
        let (authority, rawPath) = splitAuthorityAndPath(remainder)
        let (host, port) = try parseAndValidateAuthority(authority)
        let normalizedSegments = try parseAndNormalizePath(rawPath)

        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.port = port
        components.path = "/" + normalizedSegments.joined(separator: "/")

        guard let url = components.url else {
            throw GeminiEndpointValidationError.invalidPath
        }
        return url
    }

    private static func validateRawCharacters(_ value: String) throws {
        for scalar in value.unicodeScalars {
            guard scalar.isASCII else {
                throw GeminiEndpointValidationError.nonASCIIOrIDNNotAllowed
            }
            if scalar.value <= 0x20 || scalar.value == 0x7F {
                throw GeminiEndpointValidationError.whitespaceOrControlCharacters
            }
        }

        if value.contains("\\") {
            throw GeminiEndpointValidationError.backslashNotAllowed
        }
        if value.contains("%") {
            throw GeminiEndpointValidationError.percentEncodingNotAllowed
        }
        if value.contains("@") {
            throw GeminiEndpointValidationError.userInfoNotAllowed
        }
        if value.contains("?") {
            throw GeminiEndpointValidationError.queryNotAllowed
        }
        if value.contains("#") {
            throw GeminiEndpointValidationError.fragmentNotAllowed
        }
    }

    private static func extractHTTPSRemainder(from value: String) throws -> Substring {
        guard let schemeSeparator = value.range(of: "://") else {
            throw GeminiEndpointValidationError.mustUseHTTPS
        }
        let scheme = value[..<schemeSeparator.lowerBound]
        guard scheme.lowercased() == "https" else {
            throw GeminiEndpointValidationError.mustUseHTTPS
        }
        return value[schemeSeparator.upperBound...]
    }

    private static func splitAuthorityAndPath(_ remainder: Substring) -> (authority: Substring, path: Substring) {
        guard let slashIndex = remainder.firstIndex(of: "/") else {
            return (remainder, "")
        }
        return (remainder[..<slashIndex], remainder[slashIndex...])
    }

    private static func parseAndValidateAuthority(_ authority: Substring) throws -> (host: String, port: Int?) {
        guard !authority.isEmpty else {
            throw GeminiEndpointValidationError.missingHost
        }
        if authority.contains("[") || authority.contains("]") {
            throw GeminiEndpointValidationError.ipAddressNotAllowed
        }

        let parts = authority.split(separator: ":", omittingEmptySubsequences: false)
        switch parts.count {
        case 1:
            let host = try validateHost(parts[0])
            return (host, nil)
        case 2:
            guard !parts[0].isEmpty else {
                throw GeminiEndpointValidationError.missingHost
            }
            let host = try validateHost(parts[0])
            let port = try parsePort(parts[1])
            return (host, port)
        default:
            if parts.allSatisfy({ $0.isEmpty || isHexDigits($0) || $0.allSatisfy({ isASCIIDigit($0) || $0 == "." }) }) {
                throw GeminiEndpointValidationError.ipAddressNotAllowed
            }
            throw GeminiEndpointValidationError.invalidPort
        }
    }

    private static func parsePort(_ portSubstring: Substring) throws -> Int {
        guard !portSubstring.isEmpty,
              portSubstring.allSatisfy(isASCIIDigit),
              portSubstring.first != "0",
              let port = Int(portSubstring),
              (1...65535).contains(port) else {
            throw GeminiEndpointValidationError.invalidPort
        }
        return port
    }

    private static func validateHost(_ rawHost: Substring) throws -> String {
        let host = rawHost.lowercased()
        guard !host.isEmpty else {
            throw GeminiEndpointValidationError.missingHost
        }
        guard !host.hasPrefix("."), !host.hasSuffix("."), !host.contains("..") else {
            throw GeminiEndpointValidationError.invalidHost
        }
        guard host.count <= 253 else {
            throw GeminiEndpointValidationError.invalidHost
        }

        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        for label in labels {
            guard !label.isEmpty,
                  label.count <= 63,
                  !label.hasPrefix("-"),
                  !label.hasSuffix("-"),
                  label.allSatisfy(isValidHostLabelCharacter) else {
                throw GeminiEndpointValidationError.invalidHost
            }
            if label.hasPrefix("xn--") {
                throw GeminiEndpointValidationError.nonASCIIOrIDNNotAllowed
            }
        }

        if labels.count == 1 {
            if isDecimalDigits(labels[0]) || isPrefixedHexLiteral(labels[0]) {
                throw GeminiEndpointValidationError.ipAddressNotAllowed
            }
            throw GeminiEndpointValidationError.invalidHost
        }

        if labels.allSatisfy({ isDecimalDigits($0) || isPrefixedHexLiteral($0) }) {
            throw GeminiEndpointValidationError.ipAddressNotAllowed
        }
        if let lastLabel = labels.last, isDecimalDigits(lastLabel) || isPrefixedHexLiteral(lastLabel) {
            throw GeminiEndpointValidationError.ipAddressNotAllowed
        }

        return host
    }

    private static func parseAndNormalizePath(_ rawPath: Substring) throws -> [String] {
        guard !rawPath.isEmpty else {
            return [versionSegment]
        }
        if rawPath.contains("//") {
            throw GeminiEndpointValidationError.invalidPath
        }

        var pathBody = rawPath.dropFirst()
        if pathBody.hasSuffix("/") {
            pathBody = pathBody.dropLast()
        }

        let segments: [String]
        if pathBody.isEmpty {
            segments = []
        } else {
            segments = pathBody
                .split(separator: "/", omittingEmptySubsequences: false)
                .map(String.init)
        }

        for segment in segments {
            guard !segment.isEmpty,
                  segment != ".",
                  segment != "..",
                  !segment.contains(".."),
                  segment.allSatisfy(isSafePathCharacter) else {
                throw GeminiEndpointValidationError.invalidPath
            }
        }

        for (index, segment) in segments.enumerated() where segment.lowercased() == versionSegment {
            if index != segments.count - 1 {
                throw GeminiEndpointValidationError.misplacedVersionSegment
            }
        }

        var normalized = segments
        if let last = normalized.last, last.lowercased() == versionSegment {
            normalized.removeLast()
        }
        normalized.append(versionSegment)
        return normalized
    }

    private static func isASCIIDigit(_ character: Character) -> Bool {
        character >= "0" && character <= "9"
    }

    private static func isHexDigits(_ text: Substring) -> Bool {
        !text.isEmpty && text.allSatisfy {
            ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f") || ($0 >= "A" && $0 <= "F")
        }
    }

    private static func isDecimalDigits(_ text: Substring) -> Bool {
        !text.isEmpty && text.allSatisfy(isASCIIDigit)
    }

    private static func isPrefixedHexLiteral(_ text: Substring) -> Bool {
        text.hasPrefix("0x") && text.count > 2 && text.dropFirst(2).allSatisfy {
            ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f")
        }
    }

    private static func isValidHostLabelCharacter(_ character: Character) -> Bool {
        (character >= "a" && character <= "z") ||
        (character >= "0" && character <= "9") ||
        character == "-"
    }

    private static func isSafePathCharacter(_ character: Character) -> Bool {
        (character >= "A" && character <= "Z") ||
        (character >= "a" && character <= "z") ||
        (character >= "0" && character <= "9") ||
        character == "." ||
        character == "_" ||
        character == "~" ||
        character == "-"
    }
}
