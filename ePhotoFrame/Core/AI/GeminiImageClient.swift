import Foundation

public struct ImageInput: Equatable, Sendable {
    public let data: Data
    public let mimeType: String

    public init(data: Data, mimeType: String) {
        self.data = data
        self.mimeType = mimeType
    }
}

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
        apiKey: String,
        route: GeminiRoute
    ) async throws -> EnhancedImageResult

    func enhanceImage(
        images: [ImageInput],
        prompt: String,
        apiKey: String,
        route: GeminiRoute
    ) async throws -> EnhancedImageResult
}

public extension ImageEnhancingClient {
    func enhanceImage(
        images: [ImageInput],
        prompt: String,
        apiKey: String,
        route: GeminiRoute
    ) async throws -> EnhancedImageResult {
        guard let primary = images.first else {
            throw AIError.invalidResponse
        }
        return try await enhanceImage(
            imageData: primary.data,
            mimeType: primary.mimeType,
            prompt: prompt,
            expandToFourByThree: false,
            apiKey: apiKey,
            route: route
        )
    }
}

public protocol GeminiModelChecking: Sendable {
    func checkModelAccess(apiKey: String, route: GeminiRoute) async throws
}

/// 依傳入的 GeminiRoute（預設直連官方 Google Gemini，或經使用者自訂的 HTTPS 代理）發送 Nano Banana 3 REST 請求，不跨主機退回、不跟隨重新導向。
public final class GeminiImageClient: ImageEnhancingClient, GeminiModelChecking, @unchecked Sendable {
    public static let modelName = "gemini-nano-banana-3"
    public static let apiRevision = "2026-05-20"
    public static let outputMimeType = "image/jpeg"

    internal let session: URLSession
    public let bundleIdentifier: String?

    public static func makeDefaultSessionConfiguration() -> URLSessionConfiguration {
        GeminiHTTPTransport.makeDefaultSessionConfiguration()
    }

    public static let defaultSession = GeminiHTTPTransport.defaultSession

    public init(
        session: URLSession = GeminiImageClient.defaultSession,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) {
        self.session = session
        self.bundleIdentifier = GeminiHTTPTransport.normalizeBundleIdentifier(bundleIdentifier)
    }

    public func enhanceImage(
        imageData: Data,
        mimeType: String,
        prompt: String,
        expandToFourByThree: Bool,
        apiKey: String,
        route: GeminiRoute
    ) async throws -> EnhancedImageResult {
        try await enhanceImage(
            images: [ImageInput(data: imageData, mimeType: mimeType)],
            prompt: prompt,
            expandToFourByThree: expandToFourByThree,
            apiKey: apiKey,
            route: route
        )
    }

    public func enhanceImage(
        images: [ImageInput],
        prompt: String,
        apiKey: String,
        route: GeminiRoute
    ) async throws -> EnhancedImageResult {
        try await enhanceImage(
            images: images,
            prompt: prompt,
            expandToFourByThree: false,
            apiKey: apiKey,
            route: route
        )
    }

    public func enhanceImage(
        images: [ImageInput],
        prompt: String,
        expandToFourByThree: Bool,
        apiKey: String,
        route: GeminiRoute
    ) async throws -> EnhancedImageResult {
        let trimmedKey = try GeminiHTTPTransport.validateAPIKey(apiKey)
        try GeminiHTTPTransport.checkCancelled()
        guard !images.isEmpty else {
            throw AIError.invalidResponse
        }

        let inputItems: [GeminiInteractionInputItem] = [.text(prompt)] + images.map {
            .image(data: $0.data.base64EncodedString(), mimeType: $0.mimeType)
        }
        let requestBody = GeminiImageInteractionRequest(
            model: Self.modelName,
            store: false,
            input: inputItems,
            response_format: GeminiImageInteractionRequest.ResponseFormat(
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

        let request = GeminiHTTPTransport.makeJSONInteractionRequest(
            route: route,
            apiKey: trimmedKey,
            bundleIdentifier: bundleIdentifier,
            apiRevision: Self.apiRevision,
            body: bodyData
        )

        let (data, httpResponse) = try await GeminiHTTPTransport.performRequest(request, session: session)

        if (200...299).contains(httpResponse.statusCode) {
            return try Self.parseImageResponse(data)
        }
        throw GeminiHTTPTransport.mapHTTPFailure(statusCode: httpResponse.statusCode, data: data, route: route)
    }

    /// 僅發送唯讀 GET 查詢模型資料（無相片、無 prompt、不建立 interaction），並驗證模型 metadata。
    public func checkModelAccess(apiKey: String, route: GeminiRoute) async throws {
        let trimmedKey = try GeminiHTTPTransport.validateAPIKey(apiKey)
        try GeminiHTTPTransport.checkCancelled()

        let request = GeminiHTTPTransport.makeBaseRequest(
            url: route.modelURL(Self.modelName),
            method: "GET",
            apiKey: trimmedKey,
            bundleIdentifier: bundleIdentifier
        )
        let (data, httpResponse) = try await GeminiHTTPTransport.performRequest(request, session: session)

        if (200...299).contains(httpResponse.statusCode) {
            try Self.validateModelMetadataResponse(data, statusCode: httpResponse.statusCode, route: route)
            return
        }
        throw GeminiHTTPTransport.mapHTTPFailure(statusCode: httpResponse.statusCode, data: data, route: route)
    }

    static func parseImageResponse(_ data: Data) throws -> EnhancedImageResult {
        let decoded: GeminiImageInteractionResponse
        do {
            decoded = try JSONDecoder().decode(GeminiImageInteractionResponse.self, from: data)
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

    static func validateModelMetadataResponse(_ data: Data, statusCode: Int, route: GeminiRoute) throws {
        guard !data.isEmpty,
              let jsonObject = try? JSONSerialization.jsonObject(with: data, options: []) else {
            throw AIError.invalidResponse
        }

        if let embedded = GeminiErrorClassifier.classifyExplicitErrorPayloadDetailed(jsonObject: jsonObject, route: route) {
            if embedded.category != .unknown {
                if embedded.category == .invalidRequest {
                    GeminiHTTPTransport.currentRejectionContext?.record(embedded.requestRejectionDetail)
                }
                throw AIError.rejected(status: statusCode, category: embedded.category)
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

// MARK: - Shared Gemini HTTP Transport

/// 共用的無快取、不跟隨重新導向、支援任務取消的 Gemini HTTP 傳輸元件。
internal enum GeminiHTTPTransport {
    final class RequestRejectionContext: @unchecked Sendable {
        private let lock = NSLock()
        private var storedDetail: GeminiRequestRejectionDetail?

        var detail: GeminiRequestRejectionDetail? {
            lock.withLock { storedDetail }
        }

        func record(_ detail: GeminiRequestRejectionDetail?) {
            guard let detail else { return }
            lock.withLock {
                storedDetail = detail
            }
        }
    }

    @TaskLocal
    static var currentRejectionContext: RequestRejectionContext?

    static func makeDefaultSessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        return configuration
    }

    static let defaultSession = URLSession(
        configuration: makeDefaultSessionConfiguration(),
        delegate: RedirectBlockingDelegate(),
        delegateQueue: nil
    )

    static func normalizeBundleIdentifier(_ bundleIdentifier: String?) -> String? {
        let trimmedBundleID = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmedBundleID?.isEmpty == false) ? trimmedBundleID : nil
    }

    static func validateAPIKey(_ apiKey: String) throws -> String {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw AIError.missingKey
        }
        return trimmedKey
    }

    static func checkCancelled() throws {
        if Task.isCancelled {
            throw AIError.cancelled
        }
    }

    static func makeBaseRequest(
        url: URL,
        method: String,
        apiKey: String,
        bundleIdentifier: String?
    ) -> URLRequest {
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

    static func makeJSONInteractionRequest(
        route: GeminiRoute,
        apiKey: String,
        bundleIdentifier: String?,
        apiRevision: String,
        body: Data
    ) -> URLRequest {
        var request = makeBaseRequest(
            url: route.interactionsURL,
            method: "POST",
            apiKey: apiKey,
            bundleIdentifier: bundleIdentifier
        )
        request.setValue(apiRevision, forHTTPHeaderField: "Api-Revision")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return request
    }

    static func performRequest(_ request: URLRequest, session: URLSession) async throws -> (Data, HTTPURLResponse) {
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

    static func mapURLError(_ error: URLError) -> AIError {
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

    static func mapTransportError(_ error: any Error) -> AIError {
        if error is CancellationError {
            return .cancelled
        }
        if let urlError = error as? URLError {
            return mapURLError(urlError)
        }
        return .offline
    }

    static func mapHTTPFailure(statusCode: Int, data: Data, route: GeminiRoute) -> AIError {
        switch statusCode {
        case 401:
            return .unauthorized
        case 429:
            return .rateLimited
        case 400, 403, 404, 413:
            let classification = GeminiErrorClassifier.classifyDetailed(statusCode: statusCode, data: data, route: route)
            if classification.category == .invalidRequest {
                currentRejectionContext?.record(classification.requestRejectionDetail)
            }
            return .rejected(status: statusCode, category: classification.category)
        case 300...399:
            return .server(status: statusCode, message: "GEM-REDIRECT-BLOCKED")
        default:
            let category = GeminiErrorClassifier.classify(statusCode: statusCode, data: data, route: route)
            return .server(status: statusCode, message: category.code)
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
            finish(with: .failure(GeminiHTTPTransport.mapTransportError(error)))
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

// MARK: - Shared & Image Request / Response DTOs

internal enum GeminiInteractionInputItem: Encodable {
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

private struct GeminiImageInteractionRequest: Encodable {
    let model: String
    let store: Bool
    let input: [GeminiInteractionInputItem]
    let response_format: ResponseFormat

    struct ResponseFormat: Encodable {
        let type: String
        let mime_type: String
        let aspect_ratio: String?
    }
}

private struct GeminiImageInteractionResponse: Decodable {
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
