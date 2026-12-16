import Foundation

public struct EnhancedImageResult: Equatable, Sendable {
    public let imageData: Data
    public let mimeType: String

    public init(imageData: Data, mimeType: String = "image/jpeg") {
        self.imageData = imageData
        self.mimeType = mimeType
    }
}

public protocol ImageEnhancingClient: Sendable {
    func enhanceImage(
        imageData: Data,
        mimeType: String,
        prompt: String,
        expandToFourByThree: Bool,
        apiKey: String
    ) async throws -> EnhancedImageResult
}

public protocol GeminiModelChecking: Sendable {
    func checkModelAccess(apiKey: String) async throws
}

/// 經既有 Cloud Run HTTPS 代理轉交 Google Gemini Nano Banana 3 REST 請求，不自動直連、不跟隨重新導向。
public final class GeminiImageClient: ImageEnhancingClient, GeminiModelChecking, @unchecked Sendable {
    public static let proxyHost = "gemini-proxy-7q2xnikoga-uc.a.run.app"
    public static let baseURL = URL(string: "https://\(proxyHost)/v1beta")!
    public static let endpointURL = URL(string: "https://\(proxyHost)/v1beta/interactions")!
    public static let modelName = "gemini-nano-banana-3"
    public static let modelCheckURL = URL(string: "https://\(proxyHost)/v1beta/models/\(modelName)")!
    public static let apiRevision = "2026-05-20"
    public static let outputMimeType = "image/jpeg"

    internal let session: URLSession
    public let endpointURL: URL
    public let modelCheckURL: URL
    public let bundleIdentifier: String?

    public static func makeDefaultSessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        return configuration
    }

    public static let defaultSession = URLSession(
        configuration: makeDefaultSessionConfiguration(),
        delegate: RedirectBlockingDelegate(),
        delegateQueue: nil
    )

    public init(
        session: URLSession = GeminiImageClient.defaultSession,
        endpointURL: URL = GeminiImageClient.endpointURL,
        modelCheckURL: URL? = nil,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) {
        self.session = session
        self.endpointURL = endpointURL
        self.modelCheckURL = modelCheckURL ?? Self.defaultModelCheckURL(for: endpointURL)
        let trimmedBundleID = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.bundleIdentifier = (trimmedBundleID?.isEmpty == false) ? trimmedBundleID : nil
    }

    public func enhanceImage(
        imageData: Data,
        mimeType: String,
        prompt: String,
        expandToFourByThree: Bool,
        apiKey: String
    ) async throws -> EnhancedImageResult {
        let trimmedKey = try validateAPIKey(apiKey)
        try checkCancelled()

        let requestBody = GeminiInteractionRequest(
            model: Self.modelName,
            store: false,
            input: [
                .text(prompt),
                .image(data: imageData.base64EncodedString(), mimeType: mimeType)
            ],
            response_format: GeminiInteractionRequest.ResponseFormat(
                type: "image",
                mime_type: Self.outputMimeType,
                aspect_ratio: expandToFourByThree ? "4:3" : nil
            )
        )

        let bodyData: Data
        do {
            bodyData = try JSONEncoder().encode(requestBody)
        } catch {
            throw AIError.invalidResponse
        }

        var request = makeBaseRequest(url: endpointURL, method: "POST", apiKey: trimmedKey)
        request.setValue(Self.apiRevision, forHTTPHeaderField: "Api-Revision")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = bodyData

        let (data, httpResponse) = try await performRequest(request)

        if (200...299).contains(httpResponse.statusCode) {
            return try Self.parseImageResponse(data)
        }
        throw Self.mapHTTPFailure(statusCode: httpResponse.statusCode, data: data)
    }

    /// 僅發送唯讀 GET 查詢模型資料（無相片、無 prompt、不建立 interaction），並驗證模型 metadata。
    public func checkModelAccess(apiKey: String) async throws {
        let trimmedKey = try validateAPIKey(apiKey)
        try checkCancelled()

        let request = makeBaseRequest(url: modelCheckURL, method: "GET", apiKey: trimmedKey)
        let (data, httpResponse) = try await performRequest(request)

        if (200...299).contains(httpResponse.statusCode) {
            try Self.validateModelMetadataResponse(data, statusCode: httpResponse.statusCode)
            return
        }
        throw Self.mapHTTPFailure(statusCode: httpResponse.statusCode, data: data)
    }

    private func validateAPIKey(_ apiKey: String) throws -> String {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw AIError.missingKey
        }
        return trimmedKey
    }

    private func makeBaseRequest(url: URL, method: String, apiKey: String) -> URLRequest {
        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 60
        )
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        if let bundleIdentifier {
            request.setValue(bundleIdentifier, forHTTPHeaderField: "X-Ios-Bundle-Identifier")
        }
        return request
    }

    private func performRequest(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try checkCancelled()
        let coordinator = RequestTaskCoordinator()
        let (data, httpResponse): (Data, HTTPURLResponse) = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request)
                let delegate = RequestTaskDelegate { result in
                    coordinator.finish()
                    continuation.resume(with: result)
                }
                task.delegate = delegate
                coordinator.start(task: task, delegate: delegate)
            }
        } onCancel: {
            coordinator.cancel()
        }

        try checkCancelled()
        return (data, httpResponse)
    }

    private func checkCancelled() throws {
        if Task.isCancelled {
            throw AIError.cancelled
        }
    }

    private static func mapURLError(_ error: URLError) -> AIError {
        switch error.code {
        case .cancelled:
            return .cancelled
        case .notConnectedToInternet,
             .networkConnectionLost,
             .dataNotAllowed,
             .internationalRoamingOff,
             .cannotFindHost,
             .cannotConnectToHost,
             .dnsLookupFailed,
             .timedOut:
            return .offline
        default:
            return .offline
        }
    }

    fileprivate static func mapTransportError(_ error: any Error) -> AIError {
        if error is CancellationError {
            return .cancelled
        }
        if let urlError = error as? URLError {
            return mapURLError(urlError)
        }
        return .offline
    }

    private static func mapHTTPFailure(statusCode: Int, data: Data) -> AIError {
        switch statusCode {
        case 401:
            return .unauthorized
        case 429:
            return .rateLimited
        case 400, 403, 404, 413:
            let category = GeminiErrorClassifier.classify(statusCode: statusCode, data: data)
            return .rejected(status: statusCode, category: category)
        case 300...399:
            return .server(status: statusCode, message: "GEM-REDIRECT-BLOCKED")
        default:
            let category = GeminiErrorClassifier.classify(statusCode: statusCode, data: data)
            return .server(status: statusCode, message: category.code)
        }
    }

    private static func defaultModelCheckURL(for endpointURL: URL) -> URL {
        if endpointURL == Self.endpointURL {
            return Self.modelCheckURL
        }
        if endpointURL.lastPathComponent == "interactions" {
            return endpointURL
                .deletingLastPathComponent()
                .appendingPathComponent("models")
                .appendingPathComponent(Self.modelName)
        }
        if endpointURL.lastPathComponent == "v1beta" {
            return endpointURL
                .appendingPathComponent("models")
                .appendingPathComponent(Self.modelName)
        }
        return Self.modelCheckURL
    }

    static func parseImageResponse(_ data: Data) throws -> EnhancedImageResult {
        let decoded: GeminiInteractionResponse
        do {
            decoded = try JSONDecoder().decode(GeminiInteractionResponse.self, from: data)
        } catch {
            throw AIError.invalidResponse
        }

        guard let steps = decoded.steps else {
            throw AIError.noImage
        }

        for step in steps where step.type == "model_output" {
            guard let contents = step.content else { continue }
            for item in contents where item.type == "image" {
                guard let rawBase64 = item.data?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                    !rawBase64.isEmpty else {
                    continue
                }

                let base64Payload: String
                if let range = rawBase64.range(of: "base64,") {
                    base64Payload = String(rawBase64[range.upperBound...])
                } else {
                    base64Payload = rawBase64
                }

                guard let imageBytes = Data(
                    base64Encoded: base64Payload,
                    options: [.ignoreUnknownCharacters]
                ) else {
                    throw AIError.invalidResponse
                }
                guard !imageBytes.isEmpty else {
                    throw AIError.noImage
                }

                return EnhancedImageResult(
                    imageData: imageBytes,
                    mimeType: item.mime_type ?? outputMimeType
                )
            }
        }

        throw AIError.noImage
    }

    static func validateModelMetadataResponse(_ data: Data, statusCode: Int) throws {
        guard !data.isEmpty,
              let jsonObject = try? JSONSerialization.jsonObject(with: data, options: []) else {
            throw AIError.invalidResponse
        }

        if let embeddedCategory = GeminiErrorClassifier.classifyExplicitErrorPayload(jsonObject: jsonObject) {
            if embeddedCategory != .unknown {
                throw AIError.rejected(status: statusCode, category: embeddedCategory)
            }
            throw AIError.invalidResponse
        }

        guard let dict = jsonObject as? [String: Any],
              let rawName = dict["name"] as? String else {
            throw AIError.invalidResponse
        }

        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseModelId = (dict["baseModelId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidModelMetadata(name: name, baseModelId: baseModelId) else {
            throw AIError.invalidResponse
        }
    }

    private static func isValidModelMetadata(name: String, baseModelId: String?) -> Bool {
        guard isValidModelResourceName(name) else {
            return false
        }
        if name == "models/\(modelName)" || name.hasPrefix("models/\(modelName)-") {
            return true
        }
        return baseModelId == modelName
    }

    private static func isValidModelResourceName(_ name: String) -> Bool {
        let prefix = "models/"
        guard name.hasPrefix(prefix) else {
            return false
        }
        let identifier = name.dropFirst(prefix.count)
        guard !identifier.isEmpty else {
            return false
        }
        return identifier.allSatisfy { character in
            character.isASCII && (character.isLetter || character.isNumber || character == "." || character == "_" || character == "-")
        }
    }
}

/// 阻止 HTTP 重新導向及 URLCache 快取，避免在重新導向或快取中洩漏 API Key 或相片。
class RedirectBlockingDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        willCacheResponse proposedResponse: CachedURLResponse,
        completionHandler: @escaping (CachedURLResponse?) -> Void
    ) {
        completionHandler(nil)
    }
}

private final class RequestTaskCoordinator: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var task: URLSessionDataTask?
    private var delegate: RequestTaskDelegate?

    func start(task: URLSessionDataTask, delegate: RequestTaskDelegate) {
        let shouldCancelImmediately = lock.withLock {
            if cancelled {
                return true
            }
            self.task = task
            self.delegate = delegate
            return false
        }

        if shouldCancelImmediately {
            task.cancel()
            delegate.completeWithCancellation()
        } else {
            task.resume()
        }
    }

    func cancel() {
        let activeTask = lock.withLock { () -> URLSessionDataTask? in
            cancelled = true
            return task
        }
        activeTask?.cancel()
    }

    func finish() {
        lock.withLock {
            task = nil
            delegate = nil
        }
    }
}

private final class RequestTaskDelegate: RedirectBlockingDelegate, @unchecked Sendable {
    typealias Completion = @Sendable (Result<(Data, HTTPURLResponse), any Error>) -> Void

    private let lock = NSLock()
    private var response: URLResponse?
    private var buffer = Data()
    private var completion: Completion?

    init(completion: @escaping Completion) {
        self.completion = completion
        super.init()
    }

    func completeWithCancellation() {
        finish(with: .failure(AIError.cancelled))
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        lock.withLock {
            self.response = response
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.withLock {
            buffer.append(data)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if let error {
            finish(with: .failure(GeminiImageClient.mapTransportError(error)))
            return
        }

        let (capturedResponse, capturedData) = lock.withLock { (response, buffer) }
        guard let httpResponse = capturedResponse as? HTTPURLResponse else {
            finish(with: .failure(AIError.invalidResponse))
            return
        }
        finish(with: .success((capturedData, httpResponse)))
    }

    private func finish(with result: Result<(Data, HTTPURLResponse), any Error>) {
        let handler = lock.withLock { () -> Completion? in
            let current = completion
            completion = nil
            return current
        }
        handler?(result)
    }
}

// MARK: - Request / Response DTOs

private struct GeminiInteractionRequest: Encodable {
    let model: String
    let store: Bool
    let input: [InputItem]
    let response_format: ResponseFormat

    enum InputItem: Encodable {
        case text(String)
        case image(data: String, mimeType: String)

        enum CodingKeys: String, CodingKey {
            case type
            case text
            case data
            case mime_type
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .text(let text):
                try container.encode("text", forKey: .type)
                try container.encode(text, forKey: .text)
            case .image(let data, let mimeType):
                try container.encode("image", forKey: .type)
                try container.encode(data, forKey: .data)
                try container.encode(mimeType, forKey: .mime_type)
            }
        }
    }

    struct ResponseFormat: Encodable {
        let type: String
        let mime_type: String
        let aspect_ratio: String?
    }
}

private struct GeminiInteractionResponse: Decodable {
    let steps: [Step]?

    struct Step: Decodable {
        let type: String?
        let content: [ContentItem]?
    }

    struct ContentItem: Decodable {
        let type: String?
        let data: String?
        let mime_type: String?
    }
}
