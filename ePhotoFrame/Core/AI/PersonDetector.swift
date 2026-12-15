import Foundation
import Vision

/// 偵測相片中是否包含人物的介面，方便單元測試替換成 mock。
public protocol PersonDetector: Sendable {
    func containsPerson(in imageData: Data) async -> Bool
}

/// 使用 Apple Vision 框架進行本機端人物偵測，無需上傳即可決定是否略過自然修姿。
public final class VisionPersonDetector: PersonDetector, @unchecked Sendable {
    public init() {}

    public func containsPerson(in imageData: Data) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            let request = VNDetectHumanRectanglesRequest()
            request.upperBodyOnly = false
            let handler = VNImageRequestHandler(data: imageData, options: [:])
            do {
                try handler.perform([request])
                return !(request.results?.isEmpty ?? true)
            } catch {
                return false
            }
        }.value
    }
}
