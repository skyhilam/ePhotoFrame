import CoreGraphics
import CoreML
import Foundation
import Vision

/// 偵測結果中的單一人臉或人物框（標準化座標，左下角原點 0...1，附信心值）。
public struct DetectedSubjectBox: Equatable, Sendable {
    public let boundingBox: CGRect
    public let confidence: Float

    public init(boundingBox: CGRect, confidence: Float = 1.0) {
        self.boundingBox = boundingBox
        self.confidence = confidence
    }
}

/// 單張直立相片的主體偵測結果（臉框列表與人物框列表）。
public struct PoseSubjectDetection: Equatable, Sendable {
    public let faces: [DetectedSubjectBox]
    public let humans: [DetectedSubjectBox]

    public init(faces: [DetectedSubjectBox], humans: [DetectedSubjectBox]) {
        self.faces = faces
        self.humans = humans
    }
}

/// 本機主體偵測失敗錯誤（需與「沒有人物」區分，不可誤判為無人）。
public enum PoseSubjectDetectionError: Error, Equatable, Sendable {
    case invalidImage
    case detectionFailed
}

/// 可注入的直立圖臉部與人物偵測介面，方便單元測試替換可控替身。
public protocol PoseSubjectDetecting: Sendable {
    func detectSubjects(in uprightImage: CGImage) async throws -> PoseSubjectDetection
}

/// 使用 Apple Vision 在同一 handler 偵測人臉及人物範圍，並於背景優先級執行。
public final class VisionPoseSubjectDetector: PoseSubjectDetecting, @unchecked Sendable {
    public init() {}

    public func detectSubjects(in uprightImage: CGImage) async throws -> PoseSubjectDetection {
        try await Task.detached(priority: .userInitiated) {
            let faceRequest = VNDetectFaceRectanglesRequest()
            let humanRequest = VNDetectHumanRectanglesRequest()
            humanRequest.upperBodyOnly = false

            #if targetEnvironment(simulator)
            Self.configureCPUComputeDevice(for: faceRequest)
            Self.configureCPUComputeDevice(for: humanRequest)
            #endif

            let handler = VNImageRequestHandler(cgImage: uprightImage, orientation: .up, options: [:])
            do {
                try handler.perform([faceRequest, humanRequest])
            } catch {
                throw PoseSubjectDetectionError.detectionFailed
            }

            let faces = (faceRequest.results ?? []).map {
                DetectedSubjectBox(boundingBox: $0.boundingBox, confidence: $0.confidence)
            }
            let humans = (humanRequest.results ?? []).map {
                DetectedSubjectBox(boundingBox: $0.boundingBox, confidence: $0.confidence)
            }
            return PoseSubjectDetection(faces: faces, humans: humans)
        }.value
    }

    /// 便利介面：先按 EXIF 方向解碼為直立圖再進行 Vision 偵測。
    public func detectSubjects(in imageData: Data) async throws -> PoseSubjectDetection {
        let upright = try await Task.detached(priority: .userInitiated) {
            do {
                return try OrientedImageCodec.decodeUpright(from: imageData)
            } catch {
                throw PoseSubjectDetectionError.invalidImage
            }
        }.value
        return try await detectSubjects(in: upright.cgImage)
    }

    #if targetEnvironment(simulator)
    private static func configureCPUComputeDevice(for request: VNRequest) {
        guard let stageDevices = try? request.supportedComputeStageDevices,
              let mainDevices = stageDevices[.main],
              let cpuDevice = mainDevices.first(where: {
                  if case .cpu = $0 { return true }
                  return false
              }) else {
            return
        }
        request.setComputeDevice(cpuDevice, for: .main)
    }
    #endif
}
