import Foundation

/// 不可變且符合 Sendable 的通用 JSON 值，用於原樣傳遞 JSON Schema 及嚴格解碼。
public enum JSONValue: Equatable, Hashable, Codable, Sendable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let boolValue = try? container.decode(Bool.self) {
            self = .bool(boolValue)
        } else if let intValue = try? container.decode(Int.self) {
            self = .int(intValue)
        } else if let doubleValue = try? container.decode(Double.self) {
            guard doubleValue.isFinite else {
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "Non-finite floating-point value is not valid JSON"
                )
            }
            self = .double(doubleValue)
        } else if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
        } else if let arrayValue = try? container.decode([JSONValue].self) {
            self = .array(arrayValue)
        } else if let objectValue = try? container.decode([String: JSONValue].self) {
            self = .object(objectValue)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value"
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .int(let value):
            try container.encode(value)
        case .double(let value):
            guard value.isFinite else {
                throw EncodingError.invalidValue(
                    value,
                    EncodingError.Context(
                        codingPath: encoder.codingPath,
                        debugDescription: "Non-finite floating-point value cannot be encoded as JSON"
                    )
                )
            }
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        }
    }

    /// 以嚴格 RFC 8259 模式解析頂層 JSON 物件或陣列，準確區分 Bool、Int 與 Double。
    internal static func parseStrict(data: Data) throws -> JSONValue {
        guard !data.isEmpty else {
            throw AIError.structuredResponseInvalid
        }
        let rawObject: Any
        do {
            rawObject = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw AIError.structuredResponseInvalid
        }
        return try fromJSONObject(rawObject)
    }

    private static func fromJSONObject(_ raw: Any) throws -> JSONValue {
        if raw is NSNull {
            return .null
        }
        if let string = raw as? String {
            return .string(string)
        }
        if let number = raw as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return .bool(number.boolValue)
            }
            if CFNumberIsFloatType(number) {
                let doubleValue = number.doubleValue
                guard doubleValue.isFinite else {
                    throw AIError.structuredResponseInvalid
                }
                return .double(doubleValue)
            }
            if let intValue = Int(exactly: number) {
                return .int(intValue)
            }
            let doubleValue = number.doubleValue
            guard doubleValue.isFinite else {
                throw AIError.structuredResponseInvalid
            }
            return .double(doubleValue)
        }
        if let array = raw as? [Any] {
            return .array(try array.map { try fromJSONObject($0) })
        }
        if let dict = raw as? [String: Any] {
            var mapped: [String: JSONValue] = [:]
            mapped.reserveCapacity(dict.count)
            for (key, value) in dict {
                mapped[key] = try fromJSONObject(value)
            }
            return .object(mapped)
        }
        throw AIError.structuredResponseInvalid
    }
}

extension JSONValue: ExpressibleByNilLiteral {
    public init(nilLiteral: ()) {
        self = .null
    }
}

extension JSONValue: ExpressibleByBooleanLiteral {
    public init(booleanLiteral value: Bool) {
        self = .bool(value)
    }
}

extension JSONValue: ExpressibleByIntegerLiteral {
    public init(integerLiteral value: Int) {
        self = .int(value)
    }
}

extension JSONValue: ExpressibleByFloatLiteral {
    public init(floatLiteral value: Double) {
        self = .double(value)
    }
}

extension JSONValue: ExpressibleByStringLiteral {
    public init(stringLiteral value: String) {
        self = .string(value)
    }
}

extension JSONValue: ExpressibleByArrayLiteral {
    public init(arrayLiteral elements: JSONValue...) {
        self = .array(elements)
    }
}

extension JSONValue: ExpressibleByDictionaryLiteral {
    public init(dictionaryLiteral elements: (String, JSONValue)...) {
        var dict: [String: JSONValue] = [:]
        dict.reserveCapacity(elements.count)
        for (key, value) in elements {
            dict[key] = value
        }
        self = .object(dict)
    }
}

/// Gemini 多模態結構化文字分析客戶端協定，與圖像編輯共用同一已確認路線及 API Key。
public protocol StructuredVisionClient: Sendable {
    func generateStructured<T: Decodable & Sendable>(
        images: [ImageInput],
        prompt: String,
        schema: JSONValue,
        responseType: T.Type,
        apiKey: String,
        route: GeminiRoute
    ) async throws -> T
}

public extension StructuredVisionClient {
    func generateStructured<T: Decodable & Sendable>(
        images: [ImageInput],
        prompt: String,
        schema: JSONValue,
        apiKey: String,
        route: GeminiRoute
    ) async throws -> T {
        try await generateStructured(
            images: images,
            prompt: prompt,
            schema: schema,
            responseType: T.self,
            apiKey: apiKey,
            route: route
        )
    }
}

/// 依已確認的 GeminiRoute 發送 Gemini Interactions 結構化文字請求，使用 ephemeral 無快取 session、不重試、不跟隨重新導向、不容許回應改變路線或模型。
public final class GeminiStructuredClient: StructuredVisionClient, @unchecked Sendable {
    public static let defaultModelName = "gemini-3.8-flash"
    public static let apiRevision = GeminiImageClient.apiRevision

    public let modelName: String
    internal let session: URLSession
    public let bundleIdentifier: String?

    public static func makeDefaultSessionConfiguration() -> URLSessionConfiguration {
        GeminiHTTPTransport.makeDefaultSessionConfiguration()
    }

    public static let defaultSession = GeminiHTTPTransport.defaultSession

    public init(
        modelName: String = GeminiStructuredClient.defaultModelName,
        session: URLSession = GeminiStructuredClient.defaultSession,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) {
        self.modelName = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.session = session
        self.bundleIdentifier = GeminiHTTPTransport.normalizeBundleIdentifier(bundleIdentifier)
    }

    public func generateStructured<T: Decodable & Sendable>(
        images: [ImageInput],
        prompt: String,
        schema: JSONValue,
        responseType: T.Type,
        apiKey: String,
        route: GeminiRoute
    ) async throws -> T {
        let trimmedKey = try GeminiHTTPTransport.validateAPIKey(apiKey)
        try GeminiHTTPTransport.checkCancelled()
        guard !modelName.isEmpty else {
            throw AIError.invalidResponse
        }

        let inputItems: [GeminiInteractionInputItem] = [.text(prompt)] + images.map {
            .image(data: $0.data.base64EncodedString(), mimeType: $0.mimeType)
        }
        let requestBody = GeminiStructuredInteractionRequest(
            model: modelName,
            store: false,
            input: inputItems,
            response_format: GeminiStructuredInteractionRequest.ResponseFormat(
                type: "text",
                mime_type: "application/json",
                schema: schema
            )
        )

        let bodyData: Data
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
            bodyData = try encoder.encode(requestBody)
        } catch {
            throw AIError.invalidResponse
        }

        let request = GeminiHTTPTransport.makeJSONInteractionRequest(
            route: route,
            apiKey: trimmedKey,
            bundleIdentifier: bundleIdentifier,
            apiRevision: Self.apiRevision,
            body: bodyData
        )

        let (data, httpResponse) = try await GeminiHTTPTransport.performRequest(request, session: session)

        if (200...299).contains(httpResponse.statusCode) {
            return try Self.parseStructuredResponse(
                data,
                statusCode: httpResponse.statusCode,
                route: route,
                as: responseType
            )
        }
        throw GeminiHTTPTransport.mapHTTPFailure(statusCode: httpResponse.statusCode, data: data, route: route)
    }

    static func parseStructuredResponse<T: Decodable>(
        _ data: Data,
        statusCode: Int,
        route: GeminiRoute,
        as type: T.Type
    ) throws -> T {
        guard !data.isEmpty,
              let jsonObject = try? JSONSerialization.jsonObject(with: data, options: []),
              let rootDict = jsonObject as? [String: Any] else {
            throw AIError.structuredResponseInvalid
        }

        if let embedded = GeminiErrorClassifier.classifyExplicitErrorPayloadDetailed(
            jsonObject: jsonObject,
            route: route
        ) {
            if embedded.category != .unknown {
                if embedded.category == .invalidRequest {
                    GeminiHTTPTransport.currentRejectionContext?.record(embedded.requestRejectionDetail)
                }
                throw AIError.rejected(status: statusCode, category: embedded.category)
            }
            if containsRefusalOrSafetyError(rootDict["error"]) {
                throw AIError.modelRefused
            }
            throw AIError.structuredResponseInvalid
        }

        if hasRefusalOrSafetyMarkers(in: rootDict) {
            throw AIError.modelRefused
        }

        let rootStatus = normalizedLowerString(rootDict["status"])
        let rootFinishReason = normalizedUpperString(rootDict["finish_reason"] ?? rootDict["finishReason"])
        if let rootFinishReason, isRefusalFinishReason(rootFinishReason) {
            throw AIError.modelRefused
        }

        guard let steps = rootDict["steps"] as? [Any], !steps.isEmpty else {
            throw AIError.structuredResponseInvalid
        }

        var extractedTexts: [String] = []
        var hasInvalidStepOrText = false
        for rawStep in steps {
            guard let stepDict = rawStep as? [String: Any] else {
                hasInvalidStepOrText = true
                continue
            }

            if hasStepRefusalOrSafetyMarkers(stepDict) {
                throw AIError.modelRefused
            }

            if let stepError = stepDict["error"], !(stepError is NSNull) {
                if containsRefusalOrSafetyError(stepError) {
                    throw AIError.modelRefused
                }
                hasInvalidStepOrText = true
                continue
            }

            guard let stepType = normalizedLowerString(stepDict["type"]) else {
                hasInvalidStepOrText = true
                continue
            }

            if let contents = stepDict["content"] as? [Any] {
                for rawItem in contents {
                    guard let itemDict = rawItem as? [String: Any] else {
                        hasInvalidStepOrText = true
                        continue
                    }
                    if hasContentRefusalOrSafetyMarkers(itemDict) {
                        throw AIError.modelRefused
                    }
                }
            }

            guard stepType == "model_output" else {
                continue
            }

            if let stepStatus = normalizedLowerString(stepDict["status"]),
               !isAllowedStepCompletionStatus(stepStatus) {
                hasInvalidStepOrText = true
            }

            if let stepFinishReason = normalizedUpperString(stepDict["finish_reason"] ?? stepDict["finishReason"]) {
                if isRefusalFinishReason(stepFinishReason) {
                    throw AIError.modelRefused
                }
                if stepFinishReason != "STOP" {
                    hasInvalidStepOrText = true
                }
            }

            guard let contents = stepDict["content"] as? [Any] else {
                hasInvalidStepOrText = true
                continue
            }

            for rawItem in contents {
                guard let itemDict = rawItem as? [String: Any] else {
                    hasInvalidStepOrText = true
                    continue
                }
                guard normalizedLowerString(itemDict["type"]) == "text" else {
                    continue
                }
                guard let rawText = itemDict["text"] as? String else {
                    hasInvalidStepOrText = true
                    continue
                }
                let trimmedText = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedText.isEmpty else {
                    hasInvalidStepOrText = true
                    continue
                }
                extractedTexts.append(trimmedText)
            }
        }

        if let rootStatus, !isAllowedCompletionStatus(rootStatus) {
            throw AIError.structuredResponseInvalid
        }
        if let rootFinishReason, rootFinishReason != "STOP" {
            throw AIError.structuredResponseInvalid
        }
        if hasInvalidStepOrText {
            throw AIError.structuredResponseInvalid
        }

        guard extractedTexts.count == 1, let payloadText = extractedTexts.first else {
            throw AIError.structuredResponseInvalid
        }

        let payloadData = Data(payloadText.utf8)
        let parsedValue = try JSONValue.parseStrict(data: payloadData)

        do {
            return try StrictJSONDecoder.decode(type, from: parsedValue)
        } catch {
            throw AIError.structuredResponseInvalid
        }
    }

    // MARK: - Protocol-level Refusal & Safety Detection

    private static let refusalStatuses: Set<String> = [
        "blocked", "refused", "safety", "filtered", "prohibited", "rejected"
    ]

    private static let allowedCompletionStatuses: Set<String> = [
        "completed"
    ]

    private static let allowedStepCompletionStatuses: Set<String> = [
        "completed", "done"
    ]

    private static let refusalFinishReasons: Set<String> = [
        "SAFETY", "RECITATION", "PROHIBITED_CONTENT", "BLOCKLIST",
        "SPII", "IMAGE_SAFETY", "IMAGE_PROHIBITED_CONTENT", "REFUSAL",
        "CONTENT_FILTER", "BLOCKED"
    ]

    private static let refusalStepTypes: Set<String> = [
        "refusal", "safety", "blocked"
    ]

    private static func isAllowedCompletionStatus(_ status: String) -> Bool {
        allowedCompletionStatuses.contains(status)
    }

    private static func isAllowedStepCompletionStatus(_ status: String) -> Bool {
        allowedStepCompletionStatuses.contains(status)
    }

    private static func isRefusalFinishReason(_ reason: String) -> Bool {
        refusalFinishReasons.contains(reason) || reason.contains("SAFETY") || reason.contains("REFUSAL")
    }

    private static func hasRefusalOrSafetyMarkers(in dict: [String: Any]) -> Bool {
        if let status = normalizedLowerString(dict["status"]), refusalStatuses.contains(status) {
            return true
        }
        if isTruthyRefusalField(dict["refusal"]) {
            return true
        }
        if hasNonEmptyString(dict["block_reason"]) || hasNonEmptyString(dict["blockReason"]) {
            return true
        }
        if let finishReason = normalizedUpperString(dict["finish_reason"] ?? dict["finishReason"]),
           isRefusalFinishReason(finishReason) {
            return true
        }
        if hasBlockedSafetyRating(dict["safety_ratings"] ?? dict["safetyRatings"]) {
            return true
        }
        if let feedback = (dict["prompt_feedback"] ?? dict["promptFeedback"]) as? [String: Any] {
            if hasNonEmptyString(feedback["block_reason"]) || hasNonEmptyString(feedback["blockReason"]) {
                return true
            }
            if hasBlockedSafetyRating(feedback["safety_ratings"] ?? feedback["safetyRatings"]) {
                return true
            }
        }
        return false
    }

    private static func hasStepRefusalOrSafetyMarkers(_ step: [String: Any]) -> Bool {
        if let type = normalizedLowerString(step["type"]), refusalStepTypes.contains(type) {
            return true
        }
        return hasRefusalOrSafetyMarkers(in: step)
    }

    private static func hasContentRefusalOrSafetyMarkers(_ item: [String: Any]) -> Bool {
        if let type = normalizedLowerString(item["type"]), refusalStepTypes.contains(type) {
            return true
        }
        if let blocked = item["blocked"] as? Bool, blocked {
            return true
        }
        return hasRefusalOrSafetyMarkers(in: item)
    }

    private static func containsRefusalOrSafetyError(_ value: Any?) -> Bool {
        guard let value, !(value is NSNull) else {
            return false
        }
        if let string = value as? String {
            let lower = string.lowercased()
            return lower.contains("safety") ||
                lower.contains("refus") ||
                lower.contains("prohibited") ||
                lower.contains("content_filter") ||
                lower.contains("policy")
        }
        guard let dict = value as? [String: Any] else {
            return false
        }
        if hasRefusalOrSafetyMarkers(in: dict) {
            return true
        }
        for key in ["code", "status", "message", "reason"] {
            if let text = dict[key] as? String {
                let lower = text.lowercased()
                if lower.contains("safety") ||
                    lower.contains("refus") ||
                    lower.contains("prohibited") ||
                    lower.contains("content_filter") ||
                    lower.contains("blocked_by_safety") {
                    return true
                }
            }
        }
        return false
    }

    private static func isTruthyRefusalField(_ value: Any?) -> Bool {
        guard let value, !(value is NSNull) else {
            return false
        }
        if let boolValue = value as? Bool {
            return boolValue
        }
        if let stringValue = value as? String {
            return !stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if let dictValue = value as? [String: Any] {
            return !dictValue.isEmpty
        }
        if let arrayValue = value as? [Any] {
            return !arrayValue.isEmpty
        }
        return true
    }

    private static func hasBlockedSafetyRating(_ value: Any?) -> Bool {
        guard let ratings = value as? [Any] else {
            return false
        }
        for item in ratings {
            if let dict = item as? [String: Any],
               let blocked = dict["blocked"] as? Bool,
               blocked {
                return true
            }
        }
        return false
    }

    private static func hasNonEmptyString(_ value: Any?) -> Bool {
        guard let str = value as? String else {
            return false
        }
        return !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func normalizedLowerString(_ value: Any?) -> String? {
        guard let str = value as? String else {
            return nil
        }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func normalizedUpperString(_ value: Any?) -> String? {
        guard let str = value as? String else {
            return nil
        }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return trimmed.isEmpty ? nil : trimmed
    }
}

// MARK: - Strict Request DTO

private struct GeminiStructuredInteractionRequest: Encodable {
    let model: String
    let store: Bool
    let input: [GeminiInteractionInputItem]
    let response_format: ResponseFormat

    struct ResponseFormat: Encodable {
        let type: String
        let mime_type: String
        let schema: JSONValue
    }
}

// MARK: - Strict JSON Decoder (Rejects Missing Keys, Type Mismatches, and Unknown Keys)

private enum StrictJSONDecoder {
    static func decode<T: Decodable>(_ type: T.Type, from value: JSONValue) throws -> T {
        let rootAuditBox = KeyAuditBox(objectKeys: [], wasQueried: true)
        let decoder = StrictJSONDecoderImpl(
            value: value,
            codingPath: [],
            parentBox: rootAuditBox
        )
        let result = try T(from: decoder)
        try rootAuditBox.validateAll()
        return result
    }
}

private final class KeyAuditBox {
    let objectKeys: Set<String>
    var children: [KeyAuditBox] = []
    private var keyCheckers: [(String) -> Bool] = []
    private var wasQueried: Bool

    init(objectKeys: Set<String>, wasQueried: Bool = false) {
        self.objectKeys = objectKeys
        self.wasQueried = wasQueried
    }

    func recordKeyedContainer<Key: CodingKey>(_ type: Key.Type) {
        wasQueried = true
        keyCheckers.append { Key(stringValue: $0) != nil }
    }

    func validateAll() throws {
        if wasQueried {
            for key in objectKeys {
                let isKnown = keyCheckers.contains { $0(key) }
                if !isKnown {
                    throw DecodingError.dataCorrupted(
                        DecodingError.Context(
                            codingPath: [],
                            debugDescription: "Unknown key '\(key)'"
                        )
                    )
                }
            }
        } else if !objectKeys.isEmpty {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: [],
                    debugDescription: "Unqueried keys in JSON object"
                )
            )
        }

        for child in children {
            try child.validateAll()
        }
    }
}

private struct AnyCodingKey: CodingKey {
    let stringValue: String
    let intValue: Int?

    init?(stringValue: String) {
        self.stringValue = stringValue
        self.intValue = nil
    }

    init?(intValue: Int) {
        self.stringValue = "\(intValue)"
        self.intValue = intValue
    }

    init(index: Int) {
        self.stringValue = "Index \(index)"
        self.intValue = index
    }
}

private final class StrictJSONDecoderImpl: Decoder {
    let value: JSONValue
    let codingPath: [any CodingKey]
    var userInfo: [CodingUserInfoKey: Any] { [:] }
    let objectBox: KeyAuditBox?
    let parentBox: KeyAuditBox?

    init(
        value: JSONValue,
        codingPath: [any CodingKey],
        parentBox: KeyAuditBox?,
        existingObjectBox: KeyAuditBox? = nil
    ) {
        self.value = value
        self.codingPath = codingPath
        self.parentBox = parentBox
        if let existingObjectBox {
            self.objectBox = existingObjectBox
        } else if case .object(let dict) = value {
            let box = KeyAuditBox(objectKeys: Set(dict.keys))
            parentBox?.children.append(box)
            self.objectBox = box
        } else {
            self.objectBox = nil
        }
    }

    func container<Key: CodingKey>(keyedBy type: Key.Type) throws -> KeyedDecodingContainer<Key> {
        guard case .object(let dict) = value else {
            throw DecodingError.typeMismatch(
                [String: Any].self,
                DecodingError.Context(codingPath: codingPath, debugDescription: "Expected JSON object")
            )
        }
        guard let objectBox else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: codingPath, debugDescription: "Missing object audit box")
            )
        }
        objectBox.recordKeyedContainer(type)
        let container = StrictKeyedDecodingContainer<Key>(
            dictionary: dict,
            codingPath: codingPath,
            objectBox: objectBox
        )
        return KeyedDecodingContainer(container)
    }

    func unkeyedContainer() throws -> any UnkeyedDecodingContainer {
        guard case .array(let array) = value else {
            throw DecodingError.typeMismatch(
                [Any].self,
                DecodingError.Context(codingPath: codingPath, debugDescription: "Expected JSON array")
            )
        }
        return StrictUnkeyedDecodingContainer(
            array: array,
            codingPath: codingPath,
            parentBox: objectBox ?? parentBox
        )
    }

    func singleValueContainer() throws -> any SingleValueDecodingContainer {
        StrictSingleValueDecodingContainer(
            value: value,
            codingPath: codingPath,
            parentBox: parentBox,
            existingObjectBox: objectBox
        )
    }
}

private struct StrictKeyedDecodingContainer<Key: CodingKey>: KeyedDecodingContainerProtocol {
    let dictionary: [String: JSONValue]
    let codingPath: [any CodingKey]
    let objectBox: KeyAuditBox

    var allKeys: [Key] {
        dictionary.keys.compactMap { Key(stringValue: $0) }
    }

    func contains(_ key: Key) -> Bool {
        dictionary[key.stringValue] != nil
    }

    private func value(for key: Key) throws -> JSONValue {
        guard let val = dictionary[key.stringValue] else {
            throw DecodingError.keyNotFound(
                key,
                DecodingError.Context(
                    codingPath: codingPath,
                    debugDescription: "Missing key '\(key.stringValue)'"
                )
            )
        }
        return val
    }

    func decodeNil(forKey key: Key) throws -> Bool {
        guard let val = dictionary[key.stringValue] else {
            return true
        }
        if case .null = val {
            return true
        }
        return false
    }

    func decode(_ type: Bool.Type, forKey key: Key) throws -> Bool {
        try StrictUnboxing.unboxBool(try value(for: key), codingPath: codingPath + [key])
    }

    func decode(_ type: String.Type, forKey key: Key) throws -> String {
        try StrictUnboxing.unboxString(try value(for: key), codingPath: codingPath + [key])
    }

    func decode(_ type: Double.Type, forKey key: Key) throws -> Double {
        try StrictUnboxing.unboxDouble(try value(for: key), codingPath: codingPath + [key])
    }

    func decode(_ type: Float.Type, forKey key: Key) throws -> Float {
        try StrictUnboxing.unboxFloat(try value(for: key), codingPath: codingPath + [key])
    }

    func decode(_ type: Int.Type, forKey key: Key) throws -> Int {
        try StrictUnboxing.unboxInteger(Int.self, from: try value(for: key), codingPath: codingPath + [key])
    }

    func decode(_ type: Int8.Type, forKey key: Key) throws -> Int8 {
        try StrictUnboxing.unboxInteger(Int8.self, from: try value(for: key), codingPath: codingPath + [key])
    }

    func decode(_ type: Int16.Type, forKey key: Key) throws -> Int16 {
        try StrictUnboxing.unboxInteger(Int16.self, from: try value(for: key), codingPath: codingPath + [key])
    }

    func decode(_ type: Int32.Type, forKey key: Key) throws -> Int32 {
        try StrictUnboxing.unboxInteger(Int32.self, from: try value(for: key), codingPath: codingPath + [key])
    }

    func decode(_ type: Int64.Type, forKey key: Key) throws -> Int64 {
        try StrictUnboxing.unboxInteger(Int64.self, from: try value(for: key), codingPath: codingPath + [key])
    }

    func decode(_ type: UInt.Type, forKey key: Key) throws -> UInt {
        try StrictUnboxing.unboxInteger(UInt.self, from: try value(for: key), codingPath: codingPath + [key])
    }

    func decode(_ type: UInt8.Type, forKey key: Key) throws -> UInt8 {
        try StrictUnboxing.unboxInteger(UInt8.self, from: try value(for: key), codingPath: codingPath + [key])
    }

    func decode(_ type: UInt16.Type, forKey key: Key) throws -> UInt16 {
        try StrictUnboxing.unboxInteger(UInt16.self, from: try value(for: key), codingPath: codingPath + [key])
    }

    func decode(_ type: UInt32.Type, forKey key: Key) throws -> UInt32 {
        try StrictUnboxing.unboxInteger(UInt32.self, from: try value(for: key), codingPath: codingPath + [key])
    }

    func decode(_ type: UInt64.Type, forKey key: Key) throws -> UInt64 {
        try StrictUnboxing.unboxInteger(UInt64.self, from: try value(for: key), codingPath: codingPath + [key])
    }

    func decode<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T {
        let val = try value(for: key)
        if case .null = val {
            throw DecodingError.valueNotFound(
                type,
                DecodingError.Context(codingPath: codingPath + [key], debugDescription: "Unexpected null value")
            )
        }
        return try StrictUnboxing.decodeValue(
            type,
            from: val,
            codingPath: codingPath + [key],
            parentBox: objectBox
        )
    }

    func nestedContainer<NestedKey: CodingKey>(
        keyedBy type: NestedKey.Type,
        forKey key: Key
    ) throws -> KeyedDecodingContainer<NestedKey> {
        let nestedPath = codingPath + [key]
        let val = try value(for: key)
        guard case .object(let nestedDict) = val else {
            throw DecodingError.typeMismatch(
                [String: Any].self,
                DecodingError.Context(codingPath: nestedPath, debugDescription: "Expected JSON object")
            )
        }
        let nestedBox = KeyAuditBox(objectKeys: Set(nestedDict.keys))
        objectBox.children.append(nestedBox)
        nestedBox.recordKeyedContainer(type)
        return KeyedDecodingContainer(
            StrictKeyedDecodingContainer<NestedKey>(
                dictionary: nestedDict,
                codingPath: nestedPath,
                objectBox: nestedBox
            )
        )
    }

    func nestedUnkeyedContainer(forKey key: Key) throws -> any UnkeyedDecodingContainer {
        let nestedPath = codingPath + [key]
        let val = try value(for: key)
        guard case .array(let nestedArray) = val else {
            throw DecodingError.typeMismatch(
                [Any].self,
                DecodingError.Context(codingPath: nestedPath, debugDescription: "Expected JSON array")
            )
        }
        return StrictUnkeyedDecodingContainer(
            array: nestedArray,
            codingPath: nestedPath,
            parentBox: objectBox
        )
    }

    func superDecoder() throws -> any Decoder {
        StrictJSONDecoderImpl(
            value: .object(dictionary),
            codingPath: codingPath,
            parentBox: nil,
            existingObjectBox: objectBox
        )
    }

    func superDecoder(forKey key: Key) throws -> any Decoder {
        let val = dictionary[key.stringValue] ?? .null
        return StrictJSONDecoderImpl(
            value: val,
            codingPath: codingPath + [key],
            parentBox: objectBox
        )
    }
}

private final class StrictUnkeyedDecodingContainer: UnkeyedDecodingContainer {
    let array: [JSONValue]
    let codingPath: [any CodingKey]
    let parentBox: KeyAuditBox?
    var currentIndex: Int = 0

    init(array: [JSONValue], codingPath: [any CodingKey], parentBox: KeyAuditBox?) {
        self.array = array
        self.codingPath = codingPath
        self.parentBox = parentBox
    }

    var count: Int? { array.count }
    var isAtEnd: Bool { currentIndex >= array.count }

    private func nextValue<T>(_ expectedType: T.Type) throws -> (JSONValue, [any CodingKey]) {
        guard !isAtEnd else {
            throw DecodingError.valueNotFound(
                expectedType,
                DecodingError.Context(
                    codingPath: codingPath + [AnyCodingKey(index: currentIndex)],
                    debugDescription: "Unkeyed container is at end"
                )
            )
        }
        let path = codingPath + [AnyCodingKey(index: currentIndex)]
        let val = array[currentIndex]
        return (val, path)
    }

    func decodeNil() throws -> Bool {
        let (val, _) = try nextValue((Any?).self)
        if case .null = val {
            currentIndex += 1
            return true
        }
        return false
    }

    func decode(_ type: Bool.Type) throws -> Bool {
        let (val, path) = try nextValue(type)
        let result = try StrictUnboxing.unboxBool(val, codingPath: path)
        currentIndex += 1
        return result
    }

    func decode(_ type: String.Type) throws -> String {
        let (val, path) = try nextValue(type)
        let result = try StrictUnboxing.unboxString(val, codingPath: path)
        currentIndex += 1
        return result
    }

    func decode(_ type: Double.Type) throws -> Double {
        let (val, path) = try nextValue(type)
        let result = try StrictUnboxing.unboxDouble(val, codingPath: path)
        currentIndex += 1
        return result
    }

    func decode(_ type: Float.Type) throws -> Float {
        let (val, path) = try nextValue(type)
        let result = try StrictUnboxing.unboxFloat(val, codingPath: path)
        currentIndex += 1
        return result
    }

    func decode(_ type: Int.Type) throws -> Int {
        let (val, path) = try nextValue(type)
        let result = try StrictUnboxing.unboxInteger(Int.self, from: val, codingPath: path)
        currentIndex += 1
        return result
    }

    func decode(_ type: Int8.Type) throws -> Int8 {
        let (val, path) = try nextValue(type)
        let result = try StrictUnboxing.unboxInteger(Int8.self, from: val, codingPath: path)
        currentIndex += 1
        return result
    }

    func decode(_ type: Int16.Type) throws -> Int16 {
        let (val, path) = try nextValue(type)
        let result = try StrictUnboxing.unboxInteger(Int16.self, from: val, codingPath: path)
        currentIndex += 1
        return result
    }

    func decode(_ type: Int32.Type) throws -> Int32 {
        let (val, path) = try nextValue(type)
        let result = try StrictUnboxing.unboxInteger(Int32.self, from: val, codingPath: path)
        currentIndex += 1
        return result
    }

    func decode(_ type: Int64.Type) throws -> Int64 {
        let (val, path) = try nextValue(type)
        let result = try StrictUnboxing.unboxInteger(Int64.self, from: val, codingPath: path)
        currentIndex += 1
        return result
    }

    func decode(_ type: UInt.Type) throws -> UInt {
        let (val, path) = try nextValue(type)
        let result = try StrictUnboxing.unboxInteger(UInt.self, from: val, codingPath: path)
        currentIndex += 1
        return result
    }

    func decode(_ type: UInt8.Type) throws -> UInt8 {
        let (val, path) = try nextValue(type)
        let result = try StrictUnboxing.unboxInteger(UInt8.self, from: val, codingPath: path)
        currentIndex += 1
        return result
    }

    func decode(_ type: UInt16.Type) throws -> UInt16 {
        let (val, path) = try nextValue(type)
        let result = try StrictUnboxing.unboxInteger(UInt16.self, from: val, codingPath: path)
        currentIndex += 1
        return result
    }

    func decode(_ type: UInt32.Type) throws -> UInt32 {
        let (val, path) = try nextValue(type)
        let result = try StrictUnboxing.unboxInteger(UInt32.self, from: val, codingPath: path)
        currentIndex += 1
        return result
    }

    func decode(_ type: UInt64.Type) throws -> UInt64 {
        let (val, path) = try nextValue(type)
        let result = try StrictUnboxing.unboxInteger(UInt64.self, from: val, codingPath: path)
        currentIndex += 1
        return result
    }

    func decode<T: Decodable>(_ type: T.Type) throws -> T {
        let (val, path) = try nextValue(type)
        if case .null = val {
            throw DecodingError.valueNotFound(
                type,
                DecodingError.Context(codingPath: path, debugDescription: "Unexpected null in array")
            )
        }
        let result = try StrictUnboxing.decodeValue(type, from: val, codingPath: path, parentBox: parentBox)
        currentIndex += 1
        return result
    }

    func nestedContainer<NestedKey: CodingKey>(
        keyedBy type: NestedKey.Type
    ) throws -> KeyedDecodingContainer<NestedKey> {
        let (val, path) = try nextValue([String: Any].self)
        guard case .object(let dict) = val else {
            throw DecodingError.typeMismatch(
                [String: Any].self,
                DecodingError.Context(codingPath: path, debugDescription: "Expected JSON object")
            )
        }
        currentIndex += 1
        let nestedBox = KeyAuditBox(objectKeys: Set(dict.keys))
        parentBox?.children.append(nestedBox)
        nestedBox.recordKeyedContainer(type)
        return KeyedDecodingContainer(
            StrictKeyedDecodingContainer<NestedKey>(
                dictionary: dict,
                codingPath: path,
                objectBox: nestedBox
            )
        )
    }

    func nestedUnkeyedContainer() throws -> any UnkeyedDecodingContainer {
        let (val, path) = try nextValue([Any].self)
        guard case .array(let nestedArray) = val else {
            throw DecodingError.typeMismatch(
                [Any].self,
                DecodingError.Context(codingPath: path, debugDescription: "Expected JSON array")
            )
        }
        currentIndex += 1
        return StrictUnkeyedDecodingContainer(array: nestedArray, codingPath: path, parentBox: parentBox)
    }

    func superDecoder() throws -> any Decoder {
        let (val, path) = try nextValue(Any.self)
        currentIndex += 1
        return StrictJSONDecoderImpl(value: val, codingPath: path, parentBox: parentBox)
    }
}

private struct StrictSingleValueDecodingContainer: SingleValueDecodingContainer {
    let value: JSONValue
    let codingPath: [any CodingKey]
    let parentBox: KeyAuditBox?
    let existingObjectBox: KeyAuditBox?

    func decodeNil() -> Bool {
        if case .null = value { return true }
        return false
    }

    func decode(_ type: Bool.Type) throws -> Bool {
        try StrictUnboxing.unboxBool(value, codingPath: codingPath)
    }

    func decode(_ type: String.Type) throws -> String {
        try StrictUnboxing.unboxString(value, codingPath: codingPath)
    }

    func decode(_ type: Double.Type) throws -> Double {
        try StrictUnboxing.unboxDouble(value, codingPath: codingPath)
    }

    func decode(_ type: Float.Type) throws -> Float {
        try StrictUnboxing.unboxFloat(value, codingPath: codingPath)
    }

    func decode(_ type: Int.Type) throws -> Int {
        try StrictUnboxing.unboxInteger(Int.self, from: value, codingPath: codingPath)
    }

    func decode(_ type: Int8.Type) throws -> Int8 {
        try StrictUnboxing.unboxInteger(Int8.self, from: value, codingPath: codingPath)
    }

    func decode(_ type: Int16.Type) throws -> Int16 {
        try StrictUnboxing.unboxInteger(Int16.self, from: value, codingPath: codingPath)
    }

    func decode(_ type: Int32.Type) throws -> Int32 {
        try StrictUnboxing.unboxInteger(Int32.self, from: value, codingPath: codingPath)
    }

    func decode(_ type: Int64.Type) throws -> Int64 {
        try StrictUnboxing.unboxInteger(Int64.self, from: value, codingPath: codingPath)
    }

    func decode(_ type: UInt.Type) throws -> UInt {
        try StrictUnboxing.unboxInteger(UInt.self, from: value, codingPath: codingPath)
    }

    func decode(_ type: UInt8.Type) throws -> UInt8 {
        try StrictUnboxing.unboxInteger(UInt8.self, from: value, codingPath: codingPath)
    }

    func decode(_ type: UInt16.Type) throws -> UInt16 {
        try StrictUnboxing.unboxInteger(UInt16.self, from: value, codingPath: codingPath)
    }

    func decode(_ type: UInt32.Type) throws -> UInt32 {
        try StrictUnboxing.unboxInteger(UInt32.self, from: value, codingPath: codingPath)
    }

    func decode(_ type: UInt64.Type) throws -> UInt64 {
        try StrictUnboxing.unboxInteger(UInt64.self, from: value, codingPath: codingPath)
    }

    func decode<T: Decodable>(_ type: T.Type) throws -> T {
        if case .null = value {
            throw DecodingError.valueNotFound(
                type,
                DecodingError.Context(codingPath: codingPath, debugDescription: "Unexpected null value")
            )
        }
        return try StrictUnboxing.decodeValue(
            type,
            from: value,
            codingPath: codingPath,
            parentBox: parentBox,
            existingObjectBox: existingObjectBox
        )
    }
}

private enum StrictUnboxing {
    static func unboxBool(_ value: JSONValue, codingPath: [any CodingKey]) throws -> Bool {
        guard case .bool(let b) = value else {
            throw DecodingError.typeMismatch(
                Bool.self,
                DecodingError.Context(codingPath: codingPath, debugDescription: "Expected Bool")
            )
        }
        return b
    }

    static func unboxString(_ value: JSONValue, codingPath: [any CodingKey]) throws -> String {
        guard case .string(let s) = value else {
            throw DecodingError.typeMismatch(
                String.self,
                DecodingError.Context(codingPath: codingPath, debugDescription: "Expected String")
            )
        }
        return s
    }

    static func unboxDouble(_ value: JSONValue, codingPath: [any CodingKey]) throws -> Double {
        switch value {
        case .double(let d):
            return d
        case .int(let i):
            return Double(i)
        default:
            throw DecodingError.typeMismatch(
                Double.self,
                DecodingError.Context(codingPath: codingPath, debugDescription: "Expected Double")
            )
        }
    }

    static func unboxFloat(_ value: JSONValue, codingPath: [any CodingKey]) throws -> Float {
        let d = try unboxDouble(value, codingPath: codingPath)
        let f = Float(d)
        guard f.isFinite else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: codingPath, debugDescription: "Float overflow")
            )
        }
        return f
    }

    static func unboxInteger<I: FixedWidthInteger>(
        _ type: I.Type,
        from value: JSONValue,
        codingPath: [any CodingKey]
    ) throws -> I {
        switch value {
        case .int(let i):
            guard let exact = I(exactly: i) else {
                throw DecodingError.dataCorrupted(
                    DecodingError.Context(codingPath: codingPath, debugDescription: "Integer out of range")
                )
            }
            return exact
        case .double(let d):
            guard d.isFinite, let exact = I(exactly: d) else {
                throw DecodingError.typeMismatch(
                    type,
                    DecodingError.Context(codingPath: codingPath, debugDescription: "Expected integer")
                )
            }
            return exact
        default:
            throw DecodingError.typeMismatch(
                type,
                DecodingError.Context(codingPath: codingPath, debugDescription: "Expected integer")
            )
        }
    }

    static func decodeValue<T: Decodable>(
        _ type: T.Type,
        from value: JSONValue,
        codingPath: [any CodingKey],
        parentBox: KeyAuditBox?,
        existingObjectBox: KeyAuditBox? = nil
    ) throws -> T {
        if type == Data.self {
            let base64 = try unboxString(value, codingPath: codingPath)
            guard let data = Data(base64Encoded: base64) else {
                throw DecodingError.dataCorrupted(
                    DecodingError.Context(codingPath: codingPath, debugDescription: "Invalid base64 Data")
                )
            }
            return data as! T
        }
        if type == URL.self {
            let raw = try unboxString(value, codingPath: codingPath)
            guard let url = URL(string: raw) else {
                throw DecodingError.dataCorrupted(
                    DecodingError.Context(codingPath: codingPath, debugDescription: "Invalid URL string")
                )
            }
            return url as! T
        }
        if type == Decimal.self {
            let d = try unboxDouble(value, codingPath: codingPath)
            return Decimal(d) as! T
        }

        let decoder = StrictJSONDecoderImpl(
            value: value,
            codingPath: codingPath,
            parentBox: parentBox,
            existingObjectBox: existingObjectBox
        )
        return try T(from: decoder)
    }
}
