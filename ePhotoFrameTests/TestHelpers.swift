import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers
@testable import ePhotoFrame

enum TestImageFormat {
    case jpeg
    case png
}

enum TestFixtures {
    static func makeImageData(
        width: Int,
        height: Int,
        color: UIColor = .systemOrange,
        format: TestImageFormat = .jpeg
    ) -> Data {
        let rendererFormat = UIGraphicsImageRendererFormat()
        rendererFormat.scale = 1.0
        rendererFormat.opaque = true
        let renderer = UIGraphicsImageRenderer(
            size: CGSize(width: width, height: height),
            format: rendererFormat
        )
        let image = renderer.image { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }

        switch format {
        case .jpeg:
            return image.jpegData(compressionQuality: 0.85) ?? Data()
        case .png:
            return image.pngData() ?? Data()
        }
    }

    static func makeTemporaryDirectory(prefix: String = "ePhotoFrameTests") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

/// 攔截 URLSession 請求的 mock protocol，確保所有測試不連真實網絡。
final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest, Data?) throws -> (HTTPURLResponse, Data)

    struct RecordedRequest {
        let request: URLRequest
        let bodyData: Data?
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var requestHandler: Handler?
    nonisolated(unsafe) private static var recordedRequests: [RecordedRequest] = []
    nonisolated(unsafe) private static var responseDelayNanoseconds: UInt64 = 0

    static func reset() {
        lock.withLock {
            requestHandler = nil
            recordedRequests = []
            responseDelayNanoseconds = 0
        }
    }

    static func setHandler(
        delayNanoseconds: UInt64 = 0,
        _ handler: @escaping Handler
    ) {
        lock.withLock {
            recordedRequests = []
            responseDelayNanoseconds = delayNanoseconds
            requestHandler = handler
        }
    }

    static func requests() -> [RecordedRequest] {
        lock.withLock { recordedRequests }
    }

    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    private var cancelled = false
    private var loadingCancelled: Bool { Self.lock.withLock { cancelled } }

    override func startLoading() {
        let bodyData = Self.extractBody(from: request)
        let (handler, delay) = Self.lock.withLock {
            Self.recordedRequests.append(RecordedRequest(request: request, bodyData: bodyData))
            return (Self.requestHandler, Self.responseDelayNanoseconds)
        }

        let deliver: @Sendable () -> Void = { [weak self] in
            guard let self, !self.loadingCancelled else { return }
            guard let handler else {
                self.client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }

            do {
                let (response, data) = try handler(self.request, bodyData)
                guard !self.loadingCancelled else { return }
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: data)
                self.client?.urlProtocolDidFinishLoading(self)
            } catch {
                guard !self.loadingCancelled else { return }
                self.client?.urlProtocol(self, didFailWithError: error)
            }
        }

        if delay > 0 {
            DispatchQueue.global().asyncAfter(deadline: .now() + .nanoseconds(Int(delay))) {
                deliver()
            }
        } else {
            deliver()
        }
    }

    override func stopLoading() {
        Self.lock.withLock { cancelled = true }
    }

    private static func extractBody(from request: URLRequest) -> Data? {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else {
            return nil
        }
        stream.open()
        defer { stream.close() }

        var data = Data()
        let bufferSize = 4096
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }

        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: bufferSize)
            if read > 0 {
                data.append(buffer, count: read)
            } else {
                break
            }
        }
        return data
    }
}

final class StubPersonDetector: PersonDetector, @unchecked Sendable {
    private let lock = NSLock()
    private var result: Bool
    private var calls = 0

    init(containsPerson: Bool) {
        self.result = containsPerson
    }

    var callCount: Int {
        lock.withLock { calls }
    }

    func setResult(_ value: Bool) {
        lock.withLock { result = value }
    }

    func containsPerson(in imageData: Data) async -> Bool {
        lock.withLock {
            calls += 1
            return result
        }
    }
}

final class RecordingPersonDetector: PersonDetector, @unchecked Sendable {
    private let lock = NSLock()
    private var result: Bool
    private var inputs: [Data] = []

    init(containsPerson: Bool) {
        self.result = containsPerson
    }

    var callCount: Int {
        lock.withLock { inputs.count }
    }

    var recordedInputs: [Data] {
        lock.withLock { inputs }
    }

    func setResult(_ value: Bool) {
        lock.withLock { result = value }
    }

    func containsPerson(in imageData: Data) async -> Bool {
        lock.withLock {
            inputs.append(imageData)
            return result
        }
    }
}

actor RecordingImageEnhancingClient: ImageEnhancingClient {
    struct Call: Equatable, Sendable {
        let imageData: Data
        let mimeType: String
        let prompt: String
        let expandToFourByThree: Bool
        let apiKey: String
        let route: GeminiRoute
    }

    typealias StepHandler = @Sendable (Int, Call) async throws -> EnhancedImageResult

    private(set) var calls: [Call] = []
    private var stepHandler: StepHandler

    init(responses: [EnhancedImageResult] = []) {
        self.stepHandler = { index, _ in
            if responses.indices.contains(index) {
                return responses[index]
            }
            if let last = responses.last {
                return last
            }
            return EnhancedImageResult(imageData: Data("mock-\(index)".utf8), mimeType: "image/jpeg")
        }
    }

    init(handler: @escaping StepHandler) {
        self.stepHandler = handler
    }

    func setHandler(_ handler: @escaping StepHandler) {
        self.stepHandler = handler
    }

    func enhanceImage(
        imageData: Data,
        mimeType: String,
        prompt: String,
        expandToFourByThree: Bool,
        apiKey: String,
        route: GeminiRoute
    ) async throws -> EnhancedImageResult {
        let index = calls.count
        let call = Call(
            imageData: imageData,
            mimeType: mimeType,
            prompt: prompt,
            expandToFourByThree: expandToFourByThree,
            apiKey: apiKey,
            route: route
        )
        calls.append(call)
        return try await stepHandler(index, call)
    }
}

@MainActor
final class MockSlideshowClock: SlideshowClock {
    private final class Token: SlideshowTimerToken, @unchecked Sendable {
        var isCancelled = false
        func cancel() {
            isCancelled = true
        }
    }

    private var activeToken: Token?
    private var activeInterval: TimeInterval = 5.0
    private var activeHandler: (@MainActor () -> Void)?
    private var accumulated: TimeInterval = 0

    private(set) var scheduledIntervals: [TimeInterval] = []

    func scheduleRepeating(
        interval: TimeInterval,
        handler: @escaping @MainActor () -> Void
    ) -> any SlideshowTimerToken {
        activeToken?.cancel()
        let token = Token()
        activeToken = token
        activeInterval = interval
        activeHandler = handler
        accumulated = 0
        scheduledIntervals.append(interval)
        return token
    }

    func advance(by seconds: TimeInterval) {
        guard let token = activeToken, !token.isCancelled, let handler = activeHandler else {
            return
        }
        accumulated += seconds
        while accumulated + 1e-9 >= activeInterval {
            guard !token.isCancelled else { break }
            accumulated -= activeInterval
            handler()
        }
    }
}
