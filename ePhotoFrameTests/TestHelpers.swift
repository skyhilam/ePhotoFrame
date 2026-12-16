import CoreGraphics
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
        rendererFormat.preferredRange = .standard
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

    /// 建立含清晰背景、受保護頭面及可修身體區域的直立人像合成圖（便於驗證頭面保護及背景不變）。
    static func makePortraitSceneData(
        width: Int = 240,
        height: Int = 320,
        backgroundColor: UIColor = UIColor(red: 0.18, green: 0.28, blue: 0.42, alpha: 1.0),
        rightBackgroundColor: UIColor? = nil,
        headColor: UIColor = UIColor(red: 0.92, green: 0.76, blue: 0.65, alpha: 1.0),
        bodyColor: UIColor = UIColor(red: 0.22, green: 0.52, blue: 0.36, alpha: 1.0),
        regions: PoseProtectionRegions = PoseSubjectDetection.defaultRegions,
        format: TestImageFormat = .png
    ) -> Data {
        let rendererFormat = UIGraphicsImageRendererFormat()
        rendererFormat.scale = 1.0
        rendererFormat.opaque = true
        rendererFormat.preferredRange = .standard
        let renderer = UIGraphicsImageRenderer(
            size: CGSize(width: width, height: height),
            format: rendererFormat
        )
        let image = renderer.image { context in
            let cg = context.cgContext
            backgroundColor.setFill()
            cg.fill(CGRect(x: 0, y: 0, width: width, height: height))

            if let rightBackgroundColor {
                rightBackgroundColor.setFill()
                cg.fill(CGRect(x: width / 2, y: 0, width: width - (width / 2), height: height))
            }

            let bodyRect = topDownRect(fromVisionNormalized: regions.editableBodyBox, width: width, height: height)
            bodyColor.setFill()
            cg.fill(bodyRect)

            let headRect = topDownRect(fromVisionNormalized: regions.protectedBox, width: width, height: height)
            headColor.setFill()
            cg.fill(headRect)

            let faceRect = topDownRect(fromVisionNormalized: regions.faceBox, width: width, height: height)
            UIColor(red: 0.85, green: 0.60, blue: 0.50, alpha: 1.0).setFill()
            cg.fill(faceRect.insetBy(dx: 2, dy: 2))
        }

        switch format {
        case .jpeg:
            return image.jpegData(compressionQuality: 0.92) ?? Data()
        case .png:
            return image.pngData() ?? Data()
        }
    }

    /// 把直立 RGBA8 CGImage 反向編碼成指定 EXIF 方向（支援 1...8 含鏡像 2/4/5/7）的原始檔案位元組。
    static func makeOrientedData(
        fromUpright uprightImage: CGImage,
        orientation: CGImagePropertyOrientation,
        format: TestImageFormat = .jpeg
    ) throws -> Data {
        let uprightWidth = uprightImage.width
        let uprightHeight = uprightImage.height
        let swapsDimensions = (5...8).contains(orientation.rawValue)
        let rawWidth = swapsDimensions ? uprightHeight : uprightWidth
        let rawHeight = swapsDimensions ? uprightWidth : uprightHeight

        let inverse = inverseTransform(for: orientation, uprightWidth: CGFloat(uprightWidth), uprightHeight: CGFloat(uprightHeight))
        var rawBytes = Data(count: rawWidth * rawHeight * 4)
        let drawn = rawBytes.withUnsafeMutableBytes { buf -> Bool in
            guard let base = buf.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: rawWidth,
                      height: rawHeight,
                      bitsPerComponent: 8,
                      bytesPerRow: rawWidth * 4,
                      space: OrientedImageCodec.srgbColorSpace,
                      bitmapInfo: OrientedImageCodec.rgbaBitmapInfo.rawValue
                  ) else {
                return false
            }
            ctx.interpolationQuality = .none
            ctx.setBlendMode(.copy)
            ctx.concatenate(inverse)
            ctx.draw(uprightImage, in: CGRect(x: 0, y: 0, width: uprightWidth, height: uprightHeight))
            return true
        }
        guard drawn else {
            throw OrientedImageCodecError.renderFailed
        }

        let rawCGImage = try OrientedImageCodec.makeCGImage(from: rawBytes, width: rawWidth, height: rawHeight)
        let mutableData = NSMutableData()
        let utType = (format == .png ? UTType.png : UTType.jpeg).identifier as CFString
        guard let dest = CGImageDestinationCreateWithData(mutableData, utType, 1, nil) else {
            throw OrientedImageCodecError.encodingFailed
        }
        var props: [CFString: Any] = [
            kCGImagePropertyOrientation: Int(orientation.rawValue)
        ]
        if format == .jpeg {
            props[kCGImageDestinationLossyCompressionQuality] = 0.98
        }
        CGImageDestinationAddImage(dest, rawCGImage, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw OrientedImageCodecError.encodingFailed
        }
        return mutableData as Data
    }

    static func topDownRect(fromVisionNormalized box: CGRect, width: Int, height: Int) -> CGRect {
        CGRect(
            x: box.minX * CGFloat(width),
            y: (1.0 - box.maxY) * CGFloat(height),
            width: box.width * CGFloat(width),
            height: box.height * CGFloat(height)
        )
    }

    private static func inverseTransform(
        for orientation: CGImagePropertyOrientation,
        uprightWidth: CGFloat,
        uprightHeight: CGFloat
    ) -> CGAffineTransform {
        // 反向變換：將直立座標 (uprightWidth x uprightHeight) 映射至儲存在檔案內的原始像素空間。
        switch orientation {
        case .up:
            return .identity
        case .upMirrored:
            return CGAffineTransform(translationX: uprightWidth, y: 0).scaledBy(x: -1, y: 1)
        case .down:
            return CGAffineTransform(translationX: uprightWidth, y: uprightHeight).rotated(by: .pi)
        case .downMirrored:
            return CGAffineTransform(translationX: 0, y: uprightHeight).scaledBy(x: 1, y: -1)
        case .leftMirrored:
            // 正向為 (x, y) -> (H0 - y, W0 - x) = (H0 - y, H_upright - x)，對合 (involution)。
            return CGAffineTransform(translationX: uprightHeight, y: uprightWidth)
                .rotated(by: -.pi / 2)
                .scaledBy(x: 1, y: -1)
        case .right:
            // 正向：EXIF 6 (raw W0xH0 -> upright H0xW0) 的逆變換為 EXIF 8 (.left)。
            return CGAffineTransform(translationX: uprightHeight, y: 0).rotated(by: .pi / 2)
        case .rightMirrored:
            // 正向為 (x, y) -> (y, x)，對合 (involution)。
            return CGAffineTransform(rotationAngle: .pi / 2).scaledBy(x: 1, y: -1)
        case .left:
            // 正向：EXIF 8 的逆變換為 EXIF 6 (.right)。
            return CGAffineTransform(translationX: 0, y: uprightWidth).rotated(by: -.pi / 2)
        @unknown default:
            return .identity
        }
    }

    static func makeTemporaryDirectory(prefix: String = "ePhotoFrameTests") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

extension PoseSubjectDetection {
    static let defaultFaceBox = CGRect(x: 0.40, y: 0.66, width: 0.20, height: 0.18)
    static let defaultHumanBox = CGRect(x: 0.22, y: 0.08, width: 0.56, height: 0.84)

    static let defaultSingleSubject = PoseSubjectDetection(
        faces: [DetectedSubjectBox(boundingBox: defaultFaceBox, confidence: 0.96)],
        humans: [DetectedSubjectBox(boundingBox: defaultHumanBox, confidence: 0.95)]
    )

    static var defaultRegions: PoseProtectionRegions {
        switch PoseSubjectEligibility.evaluate(defaultSingleSubject) {
        case .eligible(let regions):
            return regions
        case .skipped:
            fatalError("Default single subject must be eligible")
        }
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

/// 可控偵測器：可固定臉框與人框，或分別設定第一次及第二次（及後續）偵測結果或錯誤，並記錄收到的直立 CGImage。
final class ControllablePoseSubjectDetector: PoseSubjectDetecting, @unchecked Sendable {
    typealias Outcome = Result<PoseSubjectDetection, any Error>

    static var singlePerson: ControllablePoseSubjectDetector {
        ControllablePoseSubjectDetector(detection: .defaultSingleSubject)
    }

    static var noPerson: ControllablePoseSubjectDetector {
        ControllablePoseSubjectDetector(detection: PoseSubjectDetection(faces: [], humans: []))
    }

    private let lock = NSLock()
    private var outcomes: [Outcome]
    private var images: [CGImage] = []

    init(detection: PoseSubjectDetection = .defaultSingleSubject) {
        self.outcomes = [.success(detection)]
    }

    init(error: any Error) {
        self.outcomes = [.failure(error)]
    }

    init(first: Outcome, second: Outcome) {
        self.outcomes = [first, second]
    }

    init(outcomes: [Outcome]) {
        self.outcomes = outcomes.isEmpty ? [.success(.defaultSingleSubject)] : outcomes
    }

    var callCount: Int {
        lock.withLock { images.count }
    }

    var recordedImages: [CGImage] {
        lock.withLock { images }
    }

    func setDetection(_ detection: PoseSubjectDetection) {
        lock.withLock { outcomes = [.success(detection)] }
    }

    func setFirstAndSecond(first: Outcome, second: Outcome) {
        lock.withLock { outcomes = [first, second] }
    }

    func detectSubjects(in uprightImage: CGImage) async throws -> PoseSubjectDetection {
        let outcome: Outcome = lock.withLock {
            let index = images.count
            images.append(uprightImage)
            if outcomes.indices.contains(index) {
                return outcomes[index]
            }
            return outcomes.last ?? .success(.defaultSingleSubject)
        }
        return try outcome.get()
    }
}

/// 與未更新範圍測試相容的偵測器包裝，底層採用新的 `PoseSubjectDetecting`。
final class RecordingPersonDetector: PoseSubjectDetecting, @unchecked Sendable {
    private let lock = NSLock()
    private var containsPersonValue: Bool
    private var images: [CGImage] = []

    init(containsPerson: Bool) {
        self.containsPersonValue = containsPerson
    }

    var callCount: Int {
        lock.withLock { images.count }
    }

    var recordedInputs: [CGImage] {
        lock.withLock { images }
    }

    func setResult(_ value: Bool) {
        lock.withLock { containsPersonValue = value }
    }

    func detectSubjects(in uprightImage: CGImage) async throws -> PoseSubjectDetection {
        let hasPerson = lock.withLock { () -> Bool in
            images.append(uprightImage)
            return containsPersonValue
        }
        return hasPerson ? .defaultSingleSubject : PoseSubjectDetection(faces: [], humans: [])
    }
}

extension EnhancementPlanner {
    init(personDetector: any PoseSubjectDetecting) {
        self.init(subjectDetector: personDetector)
    }
}

/// 假 client：根據原相把受保護頭面區塗成另一顏色、可修身體區改色，保留背景不變（亦支援模擬背景移位或畫幅變化）。
actor PosePaintingImageClient: ImageEnhancingClient {
    struct Call: Equatable, Sendable {
        let imageData: Data
        let mimeType: String
        let prompt: String
        let expandToFourByThree: Bool
        let apiKey: String
        let route: GeminiRoute
    }

    private(set) var calls: [Call] = []
    private let regions: PoseProtectionRegions
    private let headColor: UIColor
    private let bodyColor: UIColor
    private let backgroundShiftPixels: Int
    private let overrideSize: CGSize?
    private let format: TestImageFormat
    private let delayNanoseconds: UInt64
    private let customHandler: (@Sendable (Int, Call) async throws -> EnhancedImageResult)?

    init(
        regions: PoseProtectionRegions = PoseSubjectDetection.defaultRegions,
        headColor: UIColor = .magenta,
        bodyColor: UIColor = .systemGreen,
        backgroundShiftPixels: Int = 0,
        overrideSize: CGSize? = nil,
        format: TestImageFormat = .png,
        delayNanoseconds: UInt64 = 0,
        customHandler: (@Sendable (Int, Call) async throws -> EnhancedImageResult)? = nil
    ) {
        self.regions = regions
        self.headColor = headColor
        self.bodyColor = bodyColor
        self.backgroundShiftPixels = backgroundShiftPixels
        self.overrideSize = overrideSize
        self.format = format
        self.delayNanoseconds = delayNanoseconds
        self.customHandler = customHandler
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

        if delayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: delayNanoseconds)
        }

        if let customHandler {
            return try await customHandler(index, call)
        }

        return try Self.paintResponse(
            for: imageData,
            regions: regions,
            headColor: headColor,
            bodyColor: bodyColor,
            backgroundShiftPixels: backgroundShiftPixels,
            overrideSize: overrideSize,
            format: format
        )
    }

    static func paintResponse(
        for inputData: Data,
        regions: PoseProtectionRegions = PoseSubjectDetection.defaultRegions,
        headColor: UIColor = .magenta,
        bodyColor: UIColor = .systemGreen,
        backgroundShiftPixels: Int = 0,
        overrideSize: CGSize? = nil,
        format: TestImageFormat = .png
    ) throws -> EnhancedImageResult {
        let upright = try OrientedImageCodec.decodeUpright(from: inputData)
        let targetWidth = Int(overrideSize?.width ?? CGFloat(upright.width))
        let targetHeight = Int(overrideSize?.height ?? CGFloat(upright.height))

        let rendererFormat = UIGraphicsImageRendererFormat()
        rendererFormat.scale = 1.0
        rendererFormat.opaque = true
        rendererFormat.preferredRange = .standard
        let renderer = UIGraphicsImageRenderer(
            size: CGSize(width: targetWidth, height: targetHeight),
            format: rendererFormat
        )
        let rendered = renderer.image { ctx in
            let cg = ctx.cgContext
            // 先繪製原相（或橫向位移的背景以測試背景驗證失敗）
            if backgroundShiftPixels != 0 {
                UIColor.black.setFill()
                cg.fill(CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
                UIImage(cgImage: upright.cgImage).draw(
                    in: CGRect(x: backgroundShiftPixels, y: 0, width: targetWidth, height: targetHeight)
                )
                UIImage(cgImage: upright.cgImage).draw(
                    in: CGRect(x: backgroundShiftPixels - targetWidth, y: 0, width: targetWidth, height: targetHeight)
                )
            } else {
                UIImage(cgImage: upright.cgImage).draw(
                    in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight)
                )
            }

            let bodyRect = TestFixtures.topDownRect(
                fromVisionNormalized: regions.editableBodyBox,
                width: targetWidth,
                height: targetHeight
            )
            bodyColor.setFill()
            cg.fill(bodyRect)

            let headRect = TestFixtures.topDownRect(
                fromVisionNormalized: regions.protectedBox,
                width: targetWidth,
                height: targetHeight
            )
            headColor.setFill()
            cg.fill(headRect)
        }

        let data: Data
        let mime: String
        switch format {
        case .png:
            data = rendered.pngData() ?? Data()
            mime = "image/png"
        case .jpeg:
            data = rendered.jpegData(compressionQuality: 0.92) ?? Data()
            mime = "image/jpeg"
        }
        return EnhancedImageResult(imageData: data, mimeType: mime)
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
        self.stepHandler = { index, call in
            if responses.indices.contains(index) {
                return responses[index]
            }
            if let last = responses.last {
                return last
            }
            return try PosePaintingImageClient.paintResponse(for: call.imageData)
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
