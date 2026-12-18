import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers
import Vision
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
        faceBox: CGRect = PoseSubjectDetection.defaultFaceBox,
        headBox: CGRect = PoseSubjectDetection.defaultHeadBox,
        bodyBox: CGRect = PoseSubjectDetection.defaultBodyBox,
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

            let bodyRect = topDownRect(fromVisionNormalized: bodyBox, width: width, height: height)
            bodyColor.setFill()
            cg.fill(bodyRect)

            let headRect = topDownRect(fromVisionNormalized: headBox, width: width, height: height)
            headColor.setFill()
            cg.fill(headRect)

            let faceRect = topDownRect(fromVisionNormalized: faceBox, width: width, height: height)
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

    /// 把直立 RGBA8 CGImage 反向編碼成指定 EXIF 方向（支援 1...8 含鏡像 2/4/5/7）及可選 35mm 等效焦距的原始檔案位元組。
    static func makeOrientedData(
        fromUpright uprightImage: CGImage,
        orientation: CGImagePropertyOrientation,
        format: TestImageFormat = .jpeg,
        focalLength35mm: Double? = nil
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
        if let focalLength35mm {
            props[kCGImagePropertyExifDictionary] = [
                kCGImagePropertyExifFocalLenIn35mmFilm: Int(round(focalLength35mm))
            ]
        }
        if format == .jpeg {
            props[kCGImageDestinationLossyCompressionQuality] = 0.98
        }
        CGImageDestinationAddImage(dest, rawCGImage, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw OrientedImageCodecError.encodingFailed
        }
        return mutableData as Data
    }

    /// 建立具清晰五官、衣服紋理及可選高斯模糊的合成直立人像圖，用於測試實機／Simulator Laplacian 模糊檢測與方向轉換。
    static func makeTexturedPortraitData(
        width: Int = 360,
        height: Int = 480,
        blurRadius: Double = 0,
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
        let sharpImage = renderer.image { context in
            let cg = context.cgContext
            UIColor(red: 0.22, green: 0.34, blue: 0.48, alpha: 1.0).setFill()
            cg.fill(CGRect(x: 0, y: 0, width: width, height: height))

            // 高對比度條紋衣服（軀幹）
            let bodyRect = topDownRect(fromVisionNormalized: PoseSubjectDetection.defaultBodyBox, width: width, height: height)
            UIColor(red: 0.16, green: 0.44, blue: 0.32, alpha: 1.0).setFill()
            cg.fill(bodyRect)
            UIColor.white.setFill()
            var y = bodyRect.minY + 6
            while y < bodyRect.maxY - 6 {
                cg.fill(CGRect(x: bodyRect.minX + 6, y: y, width: max(8, bodyRect.width - 12), height: 4))
                y += 14
            }

            // 臉部與清晰五官特徵（眼、鼻、嘴）
            let faceRect = topDownRect(fromVisionNormalized: PoseSubjectDetection.defaultFaceBox, width: width, height: height)
            UIColor(red: 0.92, green: 0.76, blue: 0.65, alpha: 1.0).setFill()
            cg.fillEllipse(in: faceRect)

            UIColor.black.setFill()
            let eyeW = max(4, faceRect.width * 0.14)
            let eyeH = max(3, faceRect.height * 0.09)
            cg.fillEllipse(in: CGRect(x: faceRect.minX + faceRect.width * 0.25, y: faceRect.minY + faceRect.height * 0.32, width: eyeW, height: eyeH))
            cg.fillEllipse(in: CGRect(x: faceRect.minX + faceRect.width * 0.61, y: faceRect.minY + faceRect.height * 0.32, width: eyeW, height: eyeH))
            UIColor(red: 0.55, green: 0.20, blue: 0.20, alpha: 1.0).setFill()
            cg.fill(CGRect(x: faceRect.minX + faceRect.width * 0.34, y: faceRect.minY + faceRect.height * 0.72, width: faceRect.width * 0.32, height: max(3, faceRect.height * 0.08)))
        }

        let finalImage: UIImage
        if blurRadius > 0, let ciInput = CIImage(image: sharpImage),
           let filter = CIFilter(name: "CIGaussianBlur") {
            let clamped = ciInput.clampedToExtent()
            filter.setValue(clamped, forKey: kCIInputImageKey)
            filter.setValue(blurRadius, forKey: kCIInputRadiusKey)
            let ciContext = CIContext(options: [.useSoftwareRenderer: true])
            if let output = filter.outputImage?.cropped(to: ciInput.extent),
               let cgOut = ciContext.createCGImage(output, from: ciInput.extent) {
                finalImage = UIImage(cgImage: cgOut)
            } else {
                finalImage = sharpImage
            }
        } else {
            finalImage = sharpImage
        }

        switch format {
        case .jpeg:
            return finalImage.jpegData(compressionQuality: 0.92) ?? Data()
        case .png:
            return finalImage.pngData() ?? Data()
        }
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
    static let defaultHeadBox = CGRect(x: 0.33, y: 0.58, width: 0.34, height: 0.36)
    static let defaultBodyBox = CGRect(x: 0.18, y: 0.05, width: 0.64, height: 0.50)
    static let defaultHumanBox = CGRect(x: 0.22, y: 0.08, width: 0.56, height: 0.84)

    static let defaultSingleSubject = PoseSubjectDetection(
        faces: [DetectedSubjectBox(boundingBox: defaultFaceBox, confidence: 0.96)],
        humans: [DetectedSubjectBox(boundingBox: defaultHumanBox, confidence: 0.95)]
    )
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
    nonisolated(unsafe) private static var deliverAsynchronously = false

    static func reset() {
        lock.withLock {
            requestHandler = nil
            recordedRequests = []
            responseDelayNanoseconds = 0
            deliverAsynchronously = false
        }
    }

    static func setHandler(
        delayNanoseconds: UInt64 = 0,
        asyncDelivery: Bool = false,
        _ handler: @escaping Handler
    ) {
        lock.withLock {
            recordedRequests = []
            responseDelayNanoseconds = delayNanoseconds
            deliverAsynchronously = asyncDelivery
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
        let (handler, delay, asyncDelivery) = Self.lock.withLock {
            Self.recordedRequests.append(RecordedRequest(request: request, bodyData: bodyData))
            return (Self.requestHandler, Self.responseDelayNanoseconds, Self.deliverAsynchronously)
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
        } else if asyncDelivery {
            DispatchQueue.global().async {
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
            return EnhancedImageResult(imageData: call.imageData, mimeType: call.mimeType)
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

/// 供 `PoseBodyAnalysis` 與 `PoseInputGate` 測試使用的骨架、人臉特徵點、人物遮罩建構器與假分析器。
enum PoseAnalysisFixtures {
    static let defaultDimensions = ImageDimensions(width: 900, height: 1200)
    static let defaultFaceBox = CGRect(x: 0.44, y: 0.78, width: 0.12, height: 0.10)
    static let defaultSharpness = RegionSharpnessMetrics(
        faceLaplacianVariance: 140.0,
        torsoLaplacianVariance: 95.0
    )

    static func makeFaceLandmarks(
        in faceBox: CGRect = defaultFaceBox,
        confidence: Float = 0.95,
        includeEyes: Bool = true,
        includeNose: Bool = true,
        includeMouth: Bool = true
    ) -> AnalyzedFaceLandmarks {
        func pt(_ rx: CGFloat, _ ry: CGFloat) -> AnalyzedLandmarkPoint {
            AnalyzedLandmarkPoint(
                location: CGPoint(
                    x: faceBox.minX + rx * faceBox.width,
                    y: faceBox.minY + ry * faceBox.height
                ),
                confidence: confidence
            )
        }

        return AnalyzedFaceLandmarks(
            leftEye: includeEyes ? [pt(0.28, 0.62), pt(0.35, 0.65), pt(0.42, 0.62), pt(0.35, 0.59)] : [],
            rightEye: includeEyes ? [pt(0.58, 0.62), pt(0.65, 0.65), pt(0.72, 0.62), pt(0.65, 0.59)] : [],
            leftPupil: includeEyes ? [pt(0.35, 0.62)] : [],
            rightPupil: includeEyes ? [pt(0.65, 0.62)] : [],
            leftEyebrow: includeEyes ? [pt(0.24, 0.74), pt(0.35, 0.76), pt(0.44, 0.74)] : [],
            rightEyebrow: includeEyes ? [pt(0.56, 0.74), pt(0.65, 0.76), pt(0.76, 0.74)] : [],
            nose: includeNose ? [pt(0.43, 0.44), pt(0.50, 0.42), pt(0.57, 0.44)] : [],
            noseCrest: includeNose ? [pt(0.50, 0.60), pt(0.50, 0.52), pt(0.50, 0.45)] : [],
            outerLips: includeMouth ? [pt(0.36, 0.25), pt(0.50, 0.28), pt(0.64, 0.25), pt(0.50, 0.21)] : [],
            innerLips: includeMouth ? [pt(0.40, 0.25), pt(0.50, 0.26), pt(0.60, 0.25), pt(0.50, 0.23)] : [],
            faceContour: [pt(0.14, 0.55), pt(0.25, 0.22), pt(0.50, 0.06), pt(0.75, 0.22), pt(0.86, 0.55)],
            confidence: confidence
        )
    }

    static func makeFace(
        boundingBox: CGRect = defaultFaceBox,
        confidence: Float = 0.96,
        roll: Double? = 0.0,
        yaw: Double? = 0.0,
        pitch: Double? = 0.0,
        withLandmarks: Bool = true
    ) -> AnalyzedFace {
        AnalyzedFace(
            boundingBox: boundingBox,
            confidence: confidence,
            roll: roll,
            yaw: yaw,
            pitch: pitch,
            landmarks: withLandmarks ? makeFaceLandmarks(in: boundingBox, confidence: confidence) : nil
        )
    }

    /// 建立標準直立全身 19 關節字典（左下角原點 0...1），可再以參數微調旋轉或剔除關節。
    static func makeStandingJoints(
        centerX: CGFloat = 0.50,
        confidence: Float = 0.94,
        omitting: Set<VNHumanBodyPoseObservation.JointName> = [],
        overrides: [VNHumanBodyPoseObservation.JointName: CGPoint] = [:]
    ) -> [VNHumanBodyPoseObservation.JointName: AnalyzedJoint] {
        var coords: [VNHumanBodyPoseObservation.JointName: CGPoint] = [
            .nose: CGPoint(x: centerX, y: 0.83),
            .leftEye: CGPoint(x: centerX + 0.025, y: 0.85),
            .rightEye: CGPoint(x: centerX - 0.025, y: 0.85),
            .leftEar: CGPoint(x: centerX + 0.045, y: 0.84),
            .rightEar: CGPoint(x: centerX - 0.045, y: 0.84),
            .neck: CGPoint(x: centerX, y: 0.74),
            .leftShoulder: CGPoint(x: centerX + 0.11, y: 0.71),
            .rightShoulder: CGPoint(x: centerX - 0.11, y: 0.71),
            .leftElbow: CGPoint(x: centerX + 0.15, y: 0.58),
            .rightElbow: CGPoint(x: centerX - 0.15, y: 0.58),
            .leftWrist: CGPoint(x: centerX + 0.17, y: 0.46),
            .rightWrist: CGPoint(x: centerX - 0.17, y: 0.46),
            .root: CGPoint(x: centerX, y: 0.46),
            .leftHip: CGPoint(x: centerX + 0.08, y: 0.46),
            .rightHip: CGPoint(x: centerX - 0.08, y: 0.46),
            .leftKnee: CGPoint(x: centerX + 0.08, y: 0.27),
            .rightKnee: CGPoint(x: centerX - 0.08, y: 0.27),
            .leftAnkle: CGPoint(x: centerX + 0.08, y: 0.09),
            .rightAnkle: CGPoint(x: centerX - 0.08, y: 0.09)
        ]

        for (name, pt) in overrides {
            coords[name] = pt
        }
        for name in omitting {
            coords.removeValue(forKey: name)
        }
        return coords.mapValues { AnalyzedJoint(location: $0, confidence: confidence) }
    }

    static func makeHalfBodyJoints(
        centerX: CGFloat = 0.50,
        confidence: Float = 0.94,
        omitting: Set<VNHumanBodyPoseObservation.JointName> = []
    ) -> [VNHumanBodyPoseObservation.JointName: AnalyzedJoint] {
        let lowerBody: Set<VNHumanBodyPoseObservation.JointName> = [
            .leftKnee, .rightKnee, .leftAnkle, .rightAnkle
        ]
        return makeStandingJoints(
            centerX: centerX,
            confidence: confidence,
            omitting: lowerBody.union(omitting)
        )
    }

    static func makeSittingJoints(
        centerX: CGFloat = 0.46,
        confidence: Float = 0.93,
        includeAnkles: Bool = false
    ) -> [VNHumanBodyPoseObservation.JointName: AnalyzedJoint] {
        var omitting: Set<VNHumanBodyPoseObservation.JointName> = []
        if !includeAnkles {
            omitting.formUnion([.leftAnkle, .rightAnkle])
        }
        return makeStandingJoints(
            centerX: centerX,
            confidence: confidence,
            omitting: omitting,
            overrides: [
                .leftKnee: CGPoint(x: centerX + 0.20, y: 0.44),
                .rightKnee: CGPoint(x: centerX + 0.14, y: 0.43),
                .leftAnkle: CGPoint(x: centerX + 0.21, y: 0.22),
                .rightAnkle: CGPoint(x: centerX + 0.15, y: 0.22)
            ]
        )
    }

    /// 依比例化像素座標旋轉指定骨架與臉部（逆時針 `degrees` 為正），模擬正常相機傾斜或肩髖同向斜角。
    static func makeRotatedAnalysis(
        tiltDegrees: Double,
        dimensions: ImageDimensions = defaultDimensions,
        sceneTiltDegrees: Double? = nil,
        extraShoulderTiltDegrees: Double = 0,
        torsoLeanDegrees: Double = 0,
        headHorizontalOffset: CGFloat = 0,
        yaw: Double? = 0.0
    ) -> PoseBodyAnalysis {
        let aspect = max(0.1, dimensions.aspectRatio)
        let pivot = CGPoint(x: 0.50, y: 0.46)

        func rotate(_ pt: CGPoint, by deg: Double) -> CGPoint {
            let rad = deg * .pi / 180.0
            let px = (pt.x - pivot.x) * aspect
            let py = pt.y - pivot.y
            let rx = px * cos(rad) - py * sin(rad)
            let ry = px * sin(rad) + py * cos(rad)
            return CGPoint(x: pivot.x + rx / aspect, y: pivot.y + ry)
        }

        let baseJoints = makeStandingJoints()
        var rotatedJoints: [VNHumanBodyPoseObservation.JointName: AnalyzedJoint] = [:]

        for (name, joint) in baseJoints {
            var p = joint.location
            if name == .nose || name == .leftEye || name == .rightEye || name == .leftEar || name == .rightEar {
                p.x += headHorizontalOffset
            }
            if torsoLeanDegrees != 0 && (name == .neck || name == .leftShoulder || name == .rightShoulder ||
                name == .nose || name == .leftEye || name == .rightEye || name == .leftEar || name == .rightEar) {
                p = rotate(p, by: torsoLeanDegrees)
            }
            if extraShoulderTiltDegrees != 0 && (name == .leftShoulder || name == .rightShoulder) {
                let sCenter = CGPoint(x: 0.50, y: 0.71)
                let rad = extraShoulderTiltDegrees * .pi / 180.0
                let dx = (p.x - sCenter.x) * aspect
                let dy = p.y - sCenter.y
                p = CGPoint(
                    x: sCenter.x + (dx * cos(rad) - dy * sin(rad)) / aspect,
                    y: sCenter.y + (dx * sin(rad) + dy * cos(rad))
                )
            }
            rotatedJoints[name] = AnalyzedJoint(location: rotate(p, by: tiltDegrees), confidence: joint.confidence)
        }

        let nosePt = rotatedJoints[.nose]?.location ?? rotate(CGPoint(x: 0.50 + headHorizontalOffset, y: 0.83), by: tiltDegrees)
        let faceBox = CGRect(x: nosePt.x - 0.06, y: nosePt.y - 0.05, width: 0.12, height: 0.10)
        let face = makeFace(
            boundingBox: faceBox,
            roll: tiltDegrees * .pi / 180.0,
            yaw: yaw
        )

        return makeAnalysis(
            dimensions: dimensions,
            faces: [face],
            bodies: [AnalyzedBodyPose(joints: rotatedJoints, confidence: 0.94)],
            sceneTiltDegrees: sceneTiltDegrees
        )
    }

    static func makeMask(
        width: Int = 64,
        height: Int = 80,
        foregroundRect: CGRect = CGRect(x: 0.28, y: 0.06, width: 0.44, height: 0.86),
        fillValue: UInt8 = 255
    ) -> PersonSegmentationMask {
        var bytes = Data(count: width * height)
        let x0 = max(0, Int(floor(foregroundRect.minX * Double(width))))
        let x1 = min(width, Int(ceil(foregroundRect.maxX * Double(width))))
        let y0 = max(0, Int(floor((1.0 - foregroundRect.maxY) * Double(height))))
        let y1 = min(height, Int(ceil((1.0 - foregroundRect.minY) * Double(height))))

        bytes.withUnsafeMutableBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            for y in y0..<y1 {
                for x in x0..<x1 {
                    ptr[y * width + x] = fillValue
                }
            }
        }
        return PersonSegmentationMask(width: width, height: height, bytes: bytes)
    }

    static func makeHand(
        chirality: HandChirality = .left,
        origin: CGPoint = CGPoint(x: 0.67, y: 0.45),
        confidence: Float = 0.90
    ) -> AnalyzedHandPose {
        var joints: [VNHumanHandPoseObservation.JointName: AnalyzedJoint] = [:]
        for (idx, name) in AnalyzedHandPose.supportedJointNames.enumerated() {
            let offset = CGFloat(idx % 5) * 0.008
            let row = CGFloat(idx / 5) * 0.010
            joints[name] = AnalyzedJoint(
                location: CGPoint(x: origin.x + offset, y: origin.y - row),
                confidence: confidence
            )
        }
        return AnalyzedHandPose(chirality: chirality, joints: joints, confidence: confidence)
    }

    static func makeAnalysis(
        dimensions: ImageDimensions = defaultDimensions,
        focalLength35mm: Double? = 35.0,
        faces: [AnalyzedFace] = [makeFace()],
        bodies: [AnalyzedBodyPose] = [AnalyzedBodyPose(joints: makeStandingJoints(), confidence: 0.95)],
        hands: [AnalyzedHandPose]? = [makeHand()],
        personMask: PersonSegmentationMask? = makeMask(),
        maskSource: MaskSource? = nil,
        sharpness: RegionSharpnessMetrics? = defaultSharpness,
        sceneTiltDegrees: Double? = nil,
        sittingSupportHint: Bool = false
    ) -> PoseBodyAnalysis {
        PoseBodyAnalysis(
            imageDimensions: dimensions,
            focalLength35mm: focalLength35mm,
            faces: faces,
            bodies: bodies,
            hands: hands,
            personMask: personMask,
            maskSource: maskSource,
            sharpness: sharpness,
            sceneTiltDegrees: sceneTiltDegrees,
            sittingSupportHint: sittingSupportHint
        )
    }
}

/// 可控的假全身分析器，供單元測試驗證注入替身行為與傳入的直立影像、焦距。
final class ControllablePoseBodyAnalyzer: PoseBodyAnalyzing, @unchecked Sendable {
    typealias Handler = @Sendable (CGImage, Double?) throws -> PoseBodyAnalysis

    private let lock = NSLock()
    private var handler: Handler
    private var images: [CGImage] = []
    private var focalLengths: [Double?] = []

    init(analysis: PoseBodyAnalysis) {
        self.handler = { _, _ in analysis }
    }

    init(error: any Error) {
        self.handler = { _, _ in throw error }
    }

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    var callCount: Int {
        lock.withLock { images.count }
    }

    var recordedImages: [CGImage] {
        lock.withLock { images }
    }

    var recordedFocalLengths: [Double?] {
        lock.withLock { focalLengths }
    }

    func analyze(in uprightImage: CGImage, focalLength35mm: Double?) async throws -> PoseBodyAnalysis {
        let currentHandler: Handler = lock.withLock {
            images.append(uprightImage)
            focalLengths.append(focalLength35mm)
            return handler
        }
        return try currentHandler(uprightImage, focalLength35mm)
    }
}

/// 供 `PosePipelineTests` 使用的可控結構化多模態假客戶端。
actor RecordingStructuredVisionClient: StructuredVisionClient {
    struct Call: Sendable {
        let images: [ImageInput]
        let prompt: String
        let schema: JSONValue
        let responseTypeName: String
        let apiKey: String
        let route: GeminiRoute
    }

    typealias Handler = @Sendable (Int, Call) async throws -> Any

    private(set) var calls: [Call] = []
    private let handler: Handler

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    func generateStructured<T: Decodable & Sendable>(
        images: [ImageInput],
        prompt: String,
        schema: JSONValue,
        responseType: T.Type,
        apiKey: String,
        route: GeminiRoute
    ) async throws -> T {
        let index = calls.count
        let call = Call(
            images: images,
            prompt: prompt,
            schema: schema,
            responseTypeName: String(describing: responseType),
            apiKey: apiKey,
            route: route
        )
        calls.append(call)
        let raw = try await handler(index, call)
        guard let typed = raw as? T else {
            throw AIError.structuredResponseInvalid
        }
        return typed
    }
}

/// 供 `PosePipelineTests` 建立可通過真實 `PoseFidelityEvaluator` 及 `AlignedFaceCompositor` 之合成人像與 Gemini JSON 信封。
enum PosePipelineFixtures {
    struct SyntheticPortraitSpec {
        var width: Int = 480
        var height: Int = 640
        var faceCenter: CGPoint = CGPoint(x: 0.50, y: 0.83)
        var faceWidth: CGFloat = 0.14
        var faceHeight: CGFloat = 0.11
        var faceRollDegrees: Double = 0.0
        var faceYawDegrees: Double = 0.0
        var facePitchDegrees: Double = 0.0
        var mouthOpenness: CGFloat = 0.25
        var eyeOpenness: CGFloat = 0.42
        var pupilHorizontalOffset: CGFloat = 0.0
        var eyebrowLift: CGFloat = 0.0
        var swapFaceAppearance: Bool = false
        var joints: [VNHumanBodyPoseObservation.JointName: AnalyzedJoint] = PoseAnalysisFixtures.makeStandingJoints()
        var hands: [AnalyzedHandPose]? = [PoseAnalysisFixtures.makeHand()]
        var warpBackgroundLines: Bool = false
        var globalColorTint: (r: CGFloat, g: CGFloat, b: CGFloat)? = nil
        var globalColorTintAlpha: CGFloat = 0.32
        var sittingHint: Bool = false
    }

    static func renderSyntheticPortrait(_ spec: SyntheticPortraitSpec = SyntheticPortraitSpec()) throws -> (analyzed: PoseAnalyzedImage, pngData: Data) {
        let width = spec.width
        let height = spec.height
        let bytesPerRow = width * 4
        var rgba = Data(count: bytesPerRow * height)

        let drawn = rgba.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: OrientedImageCodec.srgbColorSpace,
                      bitmapInfo: OrientedImageCodec.rgbaBitmapInfo.rawValue
                  ) else {
                return false
            }

            let w = CGFloat(width)
            let h = CGFloat(height)

            ctx.setFillColor(red: 0.86, green: 0.88, blue: 0.91, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

            // 建築牆面垂直線條、非週期性窗框橫線與地面線（供背景配準與保留區一致性檢查）
            ctx.setStrokeColor(red: 0.28, green: 0.34, blue: 0.42, alpha: 1.0)
            ctx.setLineWidth(5.0)
            for fracX in [0.08, 0.20, 0.80, 0.91] as [CGFloat] {
                let x = fracX * w
                ctx.beginPath()
                if spec.warpBackgroundLines {
                    ctx.move(to: CGPoint(x: x, y: h * 0.12))
                    ctx.addCurve(
                        to: CGPoint(x: x, y: h * 0.92),
                        control1: CGPoint(x: x + w * 0.08, y: h * 0.38),
                        control2: CGPoint(x: x - w * 0.08, y: h * 0.66)
                    )
                } else {
                    ctx.move(to: CGPoint(x: x, y: h * 0.12))
                    ctx.addLine(to: CGPoint(x: x, y: h * 0.92))
                }
                ctx.strokePath()
            }
            for fracY in [0.22, 0.47, 0.81] as [CGFloat] {
                let y = fracY * h
                ctx.beginPath()
                ctx.move(to: CGPoint(x: 0.04 * w, y: y))
                ctx.addLine(to: CGPoint(x: 0.23 * w, y: y))
                ctx.move(to: CGPoint(x: 0.77 * w, y: y))
                ctx.addLine(to: CGPoint(x: 0.96 * w, y: y))
                ctx.strokePath()
            }
            ctx.setFillColor(red: 0.42, green: 0.48, blue: 0.56, alpha: 1.0)
            ctx.fill(CGRect(x: 0.06 * w, y: 0.58 * h, width: 0.07 * w, height: 0.08 * h))
            ctx.fill(CGRect(x: 0.85 * w, y: 0.30 * h, width: 0.08 * w, height: 0.09 * h))

            ctx.setStrokeColor(red: 0.35, green: 0.30, blue: 0.28, alpha: 1.0)
            ctx.setLineWidth(5.0)
            ctx.beginPath()
            ctx.move(to: CGPoint(x: 0.04 * w, y: 0.10 * h))
            ctx.addLine(to: CGPoint(x: 0.96 * w, y: 0.10 * h))
            ctx.strokePath()

            func px(_ pt: CGPoint) -> CGPoint {
                CGPoint(x: pt.x * w, y: pt.y * h)
            }

            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)

            if let ls = spec.joints[.leftShoulder]?.location,
               let rs = spec.joints[.rightShoulder]?.location,
               let lh = spec.joints[.leftHip]?.location,
               let rh = spec.joints[.rightHip]?.location {
                if let neck = spec.joints[.neck]?.location {
                    ctx.setStrokeColor(red: 0.88, green: 0.72, blue: 0.60, alpha: 1.0)
                    ctx.setLineWidth(w * 0.045)
                    ctx.beginPath()
                    ctx.move(to: px(neck))
                    ctx.addLine(to: px(spec.faceCenter))
                    ctx.strokePath()
                }
                ctx.setFillColor(red: 0.22, green: 0.44, blue: 0.68, alpha: 1.0)
                ctx.beginPath()
                ctx.move(to: px(ls))
                ctx.addLine(to: px(rs))
                ctx.addLine(to: px(rh))
                ctx.addLine(to: px(lh))
                ctx.closePath()
                ctx.fillPath()
            }

            let limbPairs: [(VNHumanBodyPoseObservation.JointName, VNHumanBodyPoseObservation.JointName, CGFloat)] = [
                (.leftShoulder, .leftElbow, 0.032),
                (.leftElbow, .leftWrist, 0.026),
                (.rightShoulder, .rightElbow, 0.032),
                (.rightElbow, .rightWrist, 0.026),
                (.leftHip, .leftKnee, 0.038),
                (.leftKnee, .leftAnkle, 0.030),
                (.rightHip, .rightKnee, 0.038),
                (.rightKnee, .rightAnkle, 0.030)
            ]
            for (a, b, relWidth) in limbPairs {
                guard let pa = spec.joints[a]?.location, let pb = spec.joints[b]?.location else { continue }
                ctx.setStrokeColor(red: 0.20, green: 0.26, blue: 0.36, alpha: 1.0)
                ctx.setLineWidth(w * relWidth)
                ctx.beginPath()
                ctx.move(to: px(pa))
                ctx.addLine(to: px(pb))
                ctx.strokePath()
            }

            // 臉部結構
            let fcx = spec.faceCenter.x * w
            let fcy = spec.faceCenter.y * h
            let fw = spec.faceWidth * w
            let fh = spec.faceHeight * h

            ctx.saveGState()
            ctx.translateBy(x: fcx, y: fcy)
            ctx.rotate(by: CGFloat(spec.faceRollDegrees * .pi / 180.0))

            if spec.swapFaceAppearance {
                ctx.setFillColor(red: 0.56, green: 0.38, blue: 0.30, alpha: 1.0)
            } else {
                ctx.setFillColor(red: 0.94, green: 0.78, blue: 0.66, alpha: 1.0)
            }
            ctx.fillEllipse(in: CGRect(x: -fw * 0.5, y: -fh * 0.5, width: fw, height: fh))

            ctx.setStrokeColor(red: 0.16, green: 0.12, blue: 0.10, alpha: 1.0)
            ctx.setLineWidth(max(2.0, fh * 0.04))
            let browY = fh * (0.24 + spec.eyebrowLift)
            ctx.beginPath()
            ctx.move(to: CGPoint(x: -fw * 0.26, y: browY))
            ctx.addLine(to: CGPoint(x: -fw * 0.06, y: browY + fh * 0.02))
            ctx.move(to: CGPoint(x: fw * 0.06, y: browY + fh * 0.02))
            ctx.addLine(to: CGPoint(x: fw * 0.26, y: browY))
            ctx.strokePath()

            let eyeY = fh * 0.12
            let eyeH = fh * max(0.06, spec.eyeOpenness * 0.18)
            for side in [-1.0, 1.0] as [CGFloat] {
                let ex = side * fw * 0.15
                if spec.swapFaceAppearance {
                    ctx.setFillColor(red: 0.04, green: 0.04, blue: 0.05, alpha: 1.0)
                    ctx.fill(CGRect(x: ex - fw * 0.11, y: eyeY - eyeH * 0.8, width: fw * 0.22, height: eyeH * 1.6))
                } else {
                    ctx.setFillColor(red: 0.98, green: 0.98, blue: 0.98, alpha: 1.0)
                    ctx.fillEllipse(in: CGRect(x: ex - fw * 0.08, y: eyeY - eyeH * 0.5, width: fw * 0.16, height: eyeH))
                    ctx.setFillColor(red: 0.12, green: 0.10, blue: 0.09, alpha: 1.0)
                    let pxOff = spec.pupilHorizontalOffset * fw * 0.08
                    ctx.fillEllipse(in: CGRect(x: ex + pxOff - fw * 0.035, y: eyeY - eyeH * 0.4, width: fw * 0.07, height: eyeH * 0.8))
                }
            }

            if spec.swapFaceAppearance {
                ctx.setFillColor(red: 0.95, green: 0.85, blue: 0.30, alpha: 1.0)
                ctx.fill(CGRect(x: -fw * 0.08, y: -fh * 0.12, width: fw * 0.16, height: fh * 0.16))
            } else {
                ctx.setFillColor(red: 0.78, green: 0.58, blue: 0.46, alpha: 1.0)
                ctx.beginPath()
                ctx.move(to: CGPoint(x: 0, y: fh * 0.06))
                ctx.addLine(to: CGPoint(x: -fw * 0.06, y: -fh * 0.10))
                ctx.addLine(to: CGPoint(x: fw * 0.06, y: -fh * 0.10))
                ctx.closePath()
                ctx.fillPath()
            }

            let mouthY = -fh * 0.25
            let mouthH = fh * max(0.04, spec.mouthOpenness * 0.22)
            if spec.swapFaceAppearance {
                ctx.setFillColor(red: 0.12, green: 0.25, blue: 0.82, alpha: 1.0)
                ctx.fill(CGRect(x: -fw * 0.15, y: mouthY - mouthH * 0.6, width: fw * 0.30, height: mouthH * 1.2))
            } else {
                ctx.setFillColor(red: 0.76, green: 0.26, blue: 0.28, alpha: 1.0)
                ctx.fillEllipse(in: CGRect(x: -fw * 0.14, y: mouthY - mouthH * 0.5, width: fw * 0.28, height: mouthH))
            }
            ctx.restoreGState()

            if let tint = spec.globalColorTint {
                ctx.setFillColor(red: tint.r, green: tint.g, blue: tint.b, alpha: spec.globalColorTintAlpha)
                ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            }
            return true
        }
        guard drawn else {
            throw OrientedImageCodecError.renderFailed
        }

        let cgImage = try OrientedImageCodec.makeCGImage(from: rgba, width: width, height: height)
        let upright = UprightRGBAImage(
            width: width,
            height: height,
            bytesPerRow: bytesPerRow,
            rgbaBytes: rgba,
            cgImage: cgImage,
            sourceTypeIdentifier: UTType.png.identifier
        )
        let pngData = try OrientedImageCodec.encodeLosslessPNG(cgImage: cgImage)

        let aspect = Double(width) / Double(height)
        let landmarks = buildRotatedFaceLandmarks(
            faceCenter: spec.faceCenter,
            faceWidth: spec.faceWidth,
            faceHeight: spec.faceHeight,
            rollDegrees: spec.faceRollDegrees,
            aspectRatio: aspect,
            mouthOpenness: spec.mouthOpenness,
            eyeOpenness: spec.eyeOpenness,
            pupilOffset: spec.pupilHorizontalOffset,
            eyebrowLift: spec.eyebrowLift
        )
        let faceBox = CGRect(
            x: spec.faceCenter.x - spec.faceWidth * 0.5,
            y: spec.faceCenter.y - spec.faceHeight * 0.5,
            width: spec.faceWidth,
            height: spec.faceHeight
        )
        let face = AnalyzedFace(
            boundingBox: faceBox,
            confidence: 0.96,
            roll: spec.faceRollDegrees * .pi / 180.0,
            yaw: spec.faceYawDegrees * .pi / 180.0,
            pitch: spec.facePitchDegrees * .pi / 180.0,
            landmarks: landmarks
        )

        var pts = spec.joints.values.map(\.location)
        pts.append(CGPoint(x: faceBox.minX, y: faceBox.minY))
        pts.append(CGPoint(x: faceBox.maxX, y: faceBox.maxY))
        let maskRect = CGRect(
            x: max(0.0, (pts.map(\.x).min() ?? 0.30) - 0.03),
            y: max(0.0, (pts.map(\.y).min() ?? 0.06) - 0.03),
            width: min(1.0, (pts.map(\.x).max() ?? 0.70) + 0.03) - max(0.0, (pts.map(\.x).min() ?? 0.30) - 0.03),
            height: min(1.0, (pts.map(\.y).max() ?? 0.92) + 0.03) - max(0.0, (pts.map(\.y).min() ?? 0.06) - 0.03)
        )

        let analysis = PoseBodyAnalysis(
            imageDimensions: ImageDimensions(width: width, height: height),
            focalLength35mm: 35.0,
            faces: [face],
            bodies: [AnalyzedBodyPose(joints: spec.joints, confidence: 0.95)],
            hands: spec.hands,
            personMask: PoseAnalysisFixtures.makeMask(foregroundRect: maskRect),
            sharpness: PoseAnalysisFixtures.defaultSharpness,
            sittingSupportHint: spec.sittingHint
        )
        return (PoseAnalyzedImage(analysis: analysis, image: upright), pngData)
    }

    private static func buildRotatedFaceLandmarks(
        faceCenter: CGPoint,
        faceWidth: CGFloat,
        faceHeight: CGFloat,
        rollDegrees: Double,
        aspectRatio: Double,
        mouthOpenness: CGFloat,
        eyeOpenness: CGFloat,
        pupilOffset: CGFloat,
        eyebrowLift: CGFloat
    ) -> AnalyzedFaceLandmarks {
        let rad = rollDegrees * .pi / 180.0
        let cosA = cos(rad)
        let sinA = sin(rad)

        func pt(_ rx: CGFloat, _ ry: CGFloat) -> AnalyzedLandmarkPoint {
            let dxIso = Double(rx * faceWidth) * aspectRatio
            let dyIso = Double(ry * faceHeight)
            let rotX = dxIso * cosA - dyIso * sinA
            let rotY = dxIso * sinA + dyIso * cosA
            return AnalyzedLandmarkPoint(
                location: CGPoint(
                    x: faceCenter.x + CGFloat(rotX / aspectRatio),
                    y: faceCenter.y + CGFloat(rotY)
                ),
                confidence: 0.96
            )
        }

        let eyeHalfH = max(0.02, eyeOpenness * 0.09)
        let mouthHalfH = max(0.02, mouthOpenness * 0.11)
        let browY = 0.24 + eyebrowLift

        return AnalyzedFaceLandmarks(
            leftEye: [pt(-0.23, 0.12), pt(-0.15, 0.12 + eyeHalfH), pt(-0.07, 0.12), pt(-0.15, 0.12 - eyeHalfH)],
            rightEye: [pt(0.07, 0.12), pt(0.15, 0.12 + eyeHalfH), pt(0.23, 0.12), pt(0.15, 0.12 - eyeHalfH)],
            leftPupil: [pt(-0.15 + pupilOffset * 0.07, 0.12)],
            rightPupil: [pt(0.15 + pupilOffset * 0.07, 0.12)],
            leftEyebrow: [pt(-0.25, browY), pt(-0.15, browY + 0.02), pt(-0.06, browY)],
            rightEyebrow: [pt(0.06, browY), pt(0.15, browY + 0.02), pt(0.25, browY)],
            nose: [pt(-0.06, -0.09), pt(0.0, -0.06), pt(0.06, -0.09)],
            noseCrest: [pt(0.0, 0.08), pt(0.0, 0.0), pt(0.0, -0.08)],
            outerLips: [pt(-0.14, -0.25), pt(0.0, -0.25 + mouthHalfH), pt(0.14, -0.25), pt(0.0, -0.25 - mouthHalfH)],
            innerLips: [pt(-0.10, -0.25), pt(0.0, -0.25 + mouthHalfH * 0.6), pt(0.10, -0.25), pt(0.0, -0.25 - mouthHalfH * 0.6)],
            faceContour: [pt(-0.42, 0.05), pt(-0.28, -0.28), pt(0.0, -0.44), pt(0.28, -0.28), pt(0.42, 0.05)],
            confidence: 0.96
        )
    }

    static func renderPostureImprovementPair(
        width: Int = 240,
        height: Int = 320
    ) throws -> (original: (analyzed: PoseAnalyzedImage, pngData: Data), candidate: (analyzed: PoseAnalyzedImage, pngData: Data)) {
        let orig = try renderSyntheticPortrait(
            SyntheticPortraitSpec(
                width: width,
                height: height,
                faceCenter: CGPoint(x: 0.43, y: 0.82),
                joints: PoseAnalysisFixtures.makeStandingJoints(overrides: [
                    .leftShoulder: CGPoint(x: 0.61, y: 0.74),
                    .rightShoulder: CGPoint(x: 0.39, y: 0.68),
                    .neck: CGPoint(x: 0.45, y: 0.74),
                    .nose: CGPoint(x: 0.43, y: 0.82)
                ])
            )
        )
        let cand = try renderSyntheticPortrait(
            SyntheticPortraitSpec(
                width: width,
                height: height,
                faceCenter: CGPoint(x: 0.50, y: 0.85),
                faceRollDegrees: 3.0,
                joints: PoseAnalysisFixtures.makeStandingJoints(overrides: [
                    .leftShoulder: CGPoint(x: 0.61, y: 0.71),
                    .rightShoulder: CGPoint(x: 0.39, y: 0.71),
                    .neck: CGPoint(x: 0.50, y: 0.75),
                    .nose: CGPoint(x: 0.50, y: 0.85)
                ])
            )
        )
        return (orig, cand)
    }

    static func makeArrangePlanDictionary() -> [String: Any] {
        makePlanDictionary(
            postureIssues: ["none"],
            proposals: [
                [
                    "joint_targets": [
                        ["joint": "left_wrist", "direction": "up_right", "amplitude": 0.12]
                    ],
                    "summary": "輕抬左手臂令站姿更舒展自然。"
                ]
            ]
        )
    }

    static func makeArrangePlan() -> PosePlan {
        makeValidPlan(
            postureIssues: [.none],
            proposals: [
                .init(
                    jointTargets: [.init(joint: .leftWrist, direction: .upRight, amplitude: 0.12)],
                    summary: "輕抬左手臂令站姿更舒展自然。"
                )
            ]
        )
    }

    static func renderArrangeCandidate(
        from originalAnalysis: PoseBodyAnalysis,
        width: Int = 240,
        height: Int = 320
    ) throws -> (analyzed: PoseAnalyzedImage, pngData: Data) {
        let origBody = originalAnalysis.primaryBody ?? AnalyzedBodyPose(joints: PoseAnalysisFixtures.makeStandingJoints())
        let plan = makeArrangePlan()
        let aspect = Double(width) / Double(max(1, height))
        let target = PoseTargetSkeleton.compute(
            from: origBody,
            plan: plan,
            proposalIndex: 0,
            intent: .arrange,
            aspectRatio: aspect
        )
        var joints = origBody.confidentJoints()
        for (jointName, point) in target.joints {
            if let existing = joints[jointName] {
                joints[jointName] = AnalyzedJoint(location: point, confidence: existing.confidence)
            }
        }
        let faceBox = originalAnalysis.primaryFace?.boundingBox ?? CGRect(x: 0.43, y: 0.765, width: 0.14, height: 0.11)
        return try renderSyntheticPortrait(
            SyntheticPortraitSpec(
                width: width,
                height: height,
                faceCenter: CGPoint(x: faceBox.midX, y: faceBox.midY),
                faceWidth: faceBox.width,
                faceHeight: faceBox.height,
                joints: joints
            )
        )
    }

    static func makePlanDictionary(
        postureIssues: [String] = ["shoulder_tilt"],
        noClearImprovement: Bool = false,
        proposals: [[String: Any]]? = nil
    ) -> [String: Any] {
        let resolvedProposals: [[String: Any]] = proposals ?? [
            [
                "joint_targets": [
                    ["joint": "left_shoulder", "direction": "down", "amplitude": 0.03],
                    ["joint": "right_shoulder", "direction": "up", "amplitude": 0.03]
                ],
                "summary": "雙肩水平回正並自然帶動頭頸。"
            ]
        ]
        return [
            "scene": ["environment": "indoor", "scene_type": "home_interior"],
            "posture_issues": postureIssues,
            "body_support": "standing",
            "supports": [
                [
                    "type": "ground",
                    "position": ["x": 0.50, "y": 0.09],
                    "contact_joints": ["left_ankle", "right_ankle"]
                ]
            ],
            "held_objects": [],
            "occlusions": [],
            "lighting": ["direction": "front", "quality": "soft"],
            "movable_joints": [
                "neck", "left_shoulder", "right_shoulder",
                "left_elbow", "left_wrist", "right_elbow", "right_wrist",
                "nose", "left_eye", "right_eye", "left_ear", "right_ear"
            ],
            "fixed_joints": ["left_hip", "right_hip", "root", "left_knee", "right_knee", "left_ankle", "right_ankle"],
            "no_clear_improvement": noClearImprovement,
            "proposals": resolvedProposals
        ]
    }

    static func makeJudgeDictionary(
        identitySame: Bool = true,
        expressionSame: Bool = true,
        poseChanged: Bool = true,
        poseImproved: Bool = true,
        confidence: Double = 0.92,
        rejectReasons: [String] = []
    ) -> [String: Any] {
        [
            "identity_same": identitySame,
            "expression_same": expressionSame,
            "gaze_same": true,
            "body_shape_same": true,
            "head_body_ratio_ok": true,
            "hands_ok": true,
            "feet_grounded": true,
            "supports_continuous": true,
            "held_objects_intact": true,
            "clothing_logo_intact": true,
            "background_lines_ok": true,
            "occlusion_fill_ok": true,
            "lighting_shadow_ok": true,
            "pose_changed": poseChanged,
            "pose_improved": poseImproved,
            "confidence": confidence,
            "reject_reasons": rejectReasons
        ]
    }

    static func makeStructuredEnvelopeData(payloadObject: [String: Any]) throws -> Data {
        let payloadData = try JSONSerialization.data(withJSONObject: payloadObject, options: [.sortedKeys])
        let payloadText = String(decoding: payloadData, as: UTF8.self)
        let envelope: [String: Any] = [
            "status": "completed",
            "steps": [
                [
                    "type": "model_output",
                    "content": [
                        ["type": "text", "text": payloadText]
                    ]
                ]
            ]
        ]
        return try JSONSerialization.data(withJSONObject: envelope, options: [])
    }

    static func makeImageEnvelopeData(imageData: Data, mimeType: String = "image/png") throws -> Data {
        let envelope: [String: Any] = [
            "status": "completed",
            "steps": [
                [
                    "type": "model_output",
                    "content": [
                        [
                            "type": "image",
                            "data": imageData.base64EncodedString(),
                            "mime_type": mimeType
                        ]
                    ]
                ]
            ]
        ]
        return try JSONSerialization.data(withJSONObject: envelope, options: [])
    }

    static func makePassingJudge(confidence: Double = 0.92) -> PoseJudge {
        PoseJudge(
            identitySame: true,
            expressionSame: true,
            gazeSame: true,
            bodyShapeSame: true,
            headBodyRatioOK: true,
            handsOK: true,
            feetGrounded: true,
            supportsContinuous: true,
            heldObjectsIntact: true,
            clothingLogoIntact: true,
            backgroundLinesOK: true,
            occlusionFillOK: true,
            lightingShadowOK: true,
            poseChanged: true,
            poseImproved: true,
            confidence: confidence,
            rejectReasons: []
        )
    }

    static func makeStaticPortraitAnalysis(
        width: Int,
        height: Int,
        faceCenter: CGPoint = CGPoint(x: 0.50, y: 0.75),
        faceWidth: CGFloat = 0.20,
        faceHeight: CGFloat = 0.18
    ) -> PoseBodyAnalysis {
        let aspect = Double(width) / Double(max(1, height))
        let landmarks = buildRotatedFaceLandmarks(
            faceCenter: faceCenter,
            faceWidth: faceWidth,
            faceHeight: faceHeight,
            rollDegrees: 0.0,
            aspectRatio: aspect,
            mouthOpenness: 0.25,
            eyeOpenness: 0.42,
            pupilOffset: 0.0,
            eyebrowLift: 0.0
        )
        let faceBox = CGRect(
            x: faceCenter.x - faceWidth * 0.5,
            y: faceCenter.y - faceHeight * 0.5,
            width: faceWidth,
            height: faceHeight
        )
        let face = AnalyzedFace(
            boundingBox: faceBox,
            confidence: 0.96,
            roll: 0.0,
            yaw: 0.0,
            pitch: 0.0,
            landmarks: landmarks
        )
        return PoseBodyAnalysis(
            imageDimensions: ImageDimensions(width: width, height: height),
            focalLength35mm: 35.0,
            faces: [face],
            bodies: [AnalyzedBodyPose(joints: PoseAnalysisFixtures.makeStandingJoints(), confidence: 0.95)],
            hands: [PoseAnalysisFixtures.makeHand()],
            personMask: PoseAnalysisFixtures.makeMask(),
            sharpness: PoseAnalysisFixtures.defaultSharpness,
            sittingSupportHint: false
        )
    }

    static func makeValidPlan(
        postureIssues: [PostureIssue] = [.shoulderTilt],
        noClearImprovement: Bool = false,
        proposals: [PosePlan.Proposal]? = nil
    ) -> PosePlan {
        PosePlan(
            scene: .init(environment: .indoor, sceneType: .homeInterior),
            postureIssues: postureIssues,
            bodySupport: .standing,
            supports: [.init(type: .ground, position: .init(x: 0.50, y: 0.09), contactJoints: [.leftAnkle, .rightAnkle])],
            heldObjects: [],
            occlusions: [],
            lighting: .init(direction: .front, quality: .soft),
            movableJoints: [.leftShoulder, .rightShoulder, .leftElbow, .leftWrist, .rightElbow, .rightWrist, .neck, .nose],
            fixedJoints: [.leftHip, .rightHip, .root, .leftAnkle, .rightAnkle],
            noClearImprovement: noClearImprovement,
            proposals: proposals ?? [
                .init(jointTargets: [.init(joint: .leftShoulder, direction: .down, amplitude: 0.03)], summary: "微調肩線")
            ]
        )
    }

    static func makeDefaultStructuredClient() -> RecordingStructuredVisionClient {
        RecordingStructuredVisionClient { _, call in
            if call.responseTypeName == "PosePlan" {
                return makeValidPlan()
            }
            return makePassingJudge()
        }
    }

    static func makeMatchingAnalyzer(
        _ entries: [(image: CGImage, analysis: PoseBodyAnalysis)],
        fallback: PoseBodyAnalysis
    ) -> ControllablePoseBodyAnalyzer {
        let sampledEntries = entries.map { (sample: thumbnailSample(of: $0.image), analysis: $0.analysis) }
        return ControllablePoseBodyAnalyzer { image, _ in
            let targetSample = thumbnailSample(of: image)
            var bestAnalysis: PoseBodyAnalysis?
            var bestDiff = Int.max
            for entry in sampledEntries where entry.sample.count == targetSample.count {
                var diff = 0
                for idx in 0..<targetSample.count {
                    diff += abs(Int(targetSample[idx]) - Int(entry.sample[idx]))
                }
                if diff < bestDiff {
                    bestDiff = diff
                    bestAnalysis = entry.analysis
                }
            }
            return bestAnalysis ?? fallback
        }
    }

    private static func thumbnailSample(of image: CGImage) -> [UInt8] {
        let width = 48
        let height = 64
        let bytesPerRow = width * 4
        var bytes = [UInt8](repeating: 0, count: bytesPerRow * height)
        bytes.withUnsafeMutableBytes { raw in
            if let base = raw.baseAddress,
               let ctx = CGContext(
                   data: base,
                   width: width,
                   height: height,
                   bitsPerComponent: 8,
                   bytesPerRow: bytesPerRow,
                   space: OrientedImageCodec.srgbColorSpace,
                   bitmapInfo: OrientedImageCodec.rgbaBitmapInfo.rawValue
               ) {
                ctx.interpolationQuality = .medium
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            }
        }
        return bytes
    }
}
