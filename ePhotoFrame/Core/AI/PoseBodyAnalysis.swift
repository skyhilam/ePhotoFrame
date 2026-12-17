import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import Vision

/// 直立圖標準化座標下的單一特徵點（左下角原點 0...1，附信心值）。
public struct AnalyzedLandmarkPoint: Equatable, Sendable {
    public let location: CGPoint
    public let confidence: Float

    public init(location: CGPoint, confidence: Float = 1.0) {
        self.location = location
        self.confidence = confidence
    }
}

/// 單張人臉的 2D 關鍵特徵區域，所有點均已換算至直立圖標準化座標（左下角原點 0...1）。
public struct AnalyzedFaceLandmarks: Equatable, Sendable {
    public let leftEye: [AnalyzedLandmarkPoint]
    public let rightEye: [AnalyzedLandmarkPoint]
    public let leftPupil: [AnalyzedLandmarkPoint]
    public let rightPupil: [AnalyzedLandmarkPoint]
    public let leftEyebrow: [AnalyzedLandmarkPoint]
    public let rightEyebrow: [AnalyzedLandmarkPoint]
    public let nose: [AnalyzedLandmarkPoint]
    public let noseCrest: [AnalyzedLandmarkPoint]
    public let outerLips: [AnalyzedLandmarkPoint]
    public let innerLips: [AnalyzedLandmarkPoint]
    public let faceContour: [AnalyzedLandmarkPoint]
    public let confidence: Float

    public init(
        leftEye: [AnalyzedLandmarkPoint] = [],
        rightEye: [AnalyzedLandmarkPoint] = [],
        leftPupil: [AnalyzedLandmarkPoint] = [],
        rightPupil: [AnalyzedLandmarkPoint] = [],
        leftEyebrow: [AnalyzedLandmarkPoint] = [],
        rightEyebrow: [AnalyzedLandmarkPoint] = [],
        nose: [AnalyzedLandmarkPoint] = [],
        noseCrest: [AnalyzedLandmarkPoint] = [],
        outerLips: [AnalyzedLandmarkPoint] = [],
        innerLips: [AnalyzedLandmarkPoint] = [],
        faceContour: [AnalyzedLandmarkPoint] = [],
        confidence: Float = 1.0
    ) {
        self.leftEye = leftEye
        self.rightEye = rightEye
        self.leftPupil = leftPupil
        self.rightPupil = rightPupil
        self.leftEyebrow = leftEyebrow
        self.rightEyebrow = rightEyebrow
        self.nose = nose
        self.noseCrest = noseCrest
        self.outerLips = outerLips
        self.innerLips = innerLips
        self.faceContour = faceContour
        self.confidence = confidence
    }

    public var allPoints: [AnalyzedLandmarkPoint] {
        leftEye + rightEye + leftPupil + rightPupil + leftEyebrow + rightEyebrow +
        nose + noseCrest + outerLips + innerLips + faceContour
    }

    /// 眼、鼻、外唇至少具備核心區域，代表五官沒有嚴重遮擋或缺失。
    public var hasCoreFacialRegions: Bool {
        let hasEye = !leftEye.isEmpty || !rightEye.isEmpty
        let hasNose = !nose.isEmpty || !noseCrest.isEmpty
        let hasMouth = !outerLips.isEmpty || !innerLips.isEmpty
        let presentCount = (hasEye ? 1 : 0) + (hasNose ? 1 : 0) + (hasMouth ? 1 : 0)
        return presentCount >= 2 && hasEye
    }
}

/// 單張偵測人臉的框位、姿態角與標準化特徵點（直立圖左下角原點 0...1）。
public struct AnalyzedFace: Equatable, Sendable {
    public let boundingBox: CGRect
    public let confidence: Float
    /// 臉部繞視線軸逆時針傾角（弧度），nil 代表 Vision 未提供。
    public let roll: Double?
    /// 臉部左右轉向角（弧度），nil 代表 Vision 未提供。
    public let yaw: Double?
    /// 臉部俯仰角（弧度），nil 代表 Vision 未提供。
    public let pitch: Double?
    public let landmarks: AnalyzedFaceLandmarks?
    public let captureQuality: Float?

    public init(
        boundingBox: CGRect,
        confidence: Float = 1.0,
        roll: Double? = nil,
        yaw: Double? = nil,
        pitch: Double? = nil,
        landmarks: AnalyzedFaceLandmarks? = nil,
        captureQuality: Float? = nil
    ) {
        self.boundingBox = boundingBox
        self.confidence = confidence
        self.roll = roll
        self.yaw = yaw
        self.pitch = pitch
        self.landmarks = landmarks
        self.captureQuality = captureQuality
    }
}

/// 單一身體或手部關節座標（直立圖標準化座標，左下角原點 0...1）及信心值。
public struct AnalyzedJoint: Equatable, Sendable {
    public let location: CGPoint
    public let confidence: Float

    public init(location: CGPoint, confidence: Float = 1.0) {
        self.location = location
        self.confidence = confidence
    }
}

/// 單一人物的 2D 人體骨架關節集合（對應 `VNHumanBodyPoseObservation.JointName` 19 個關節）。
public struct AnalyzedBodyPose: Equatable, Sendable {
    public static let defaultMinimumJointConfidence: Float = 0.25

    public static let supportedJointNames: [VNHumanBodyPoseObservation.JointName] = [
        .nose, .leftEye, .rightEye, .leftEar, .rightEar,
        .leftShoulder, .rightShoulder, .neck,
        .leftElbow, .rightElbow, .leftWrist, .rightWrist,
        .leftHip, .rightHip, .root,
        .leftKnee, .rightKnee, .leftAnkle, .rightAnkle
    ]

    public let joints: [VNHumanBodyPoseObservation.JointName: AnalyzedJoint]
    public let confidence: Float
    public let boundingBox: CGRect

    public init(
        joints: [VNHumanBodyPoseObservation.JointName: AnalyzedJoint],
        confidence: Float = 1.0,
        boundingBox: CGRect? = nil
    ) {
        self.joints = joints
        self.confidence = confidence
        self.boundingBox = boundingBox ?? Self.deriveBoundingBox(from: joints)
    }

    public func joint(
        _ name: VNHumanBodyPoseObservation.JointName,
        minimumConfidence: Float = defaultMinimumJointConfidence
    ) -> AnalyzedJoint? {
        guard let point = joints[name],
              point.confidence >= minimumConfidence,
              point.location.x.isFinite,
              point.location.y.isFinite else {
            return nil
        }
        return point
    }

    public func confidentJoints(
        minimumConfidence: Float = defaultMinimumJointConfidence
    ) -> [VNHumanBodyPoseObservation.JointName: AnalyzedJoint] {
        joints.filter { _, point in
            point.confidence >= minimumConfidence && point.location.x.isFinite && point.location.y.isFinite
        }
    }

    static func deriveBoundingBox(
        from joints: [VNHumanBodyPoseObservation.JointName: AnalyzedJoint],
        minimumConfidence: Float = 0.15
    ) -> CGRect {
        let points = joints.values.compactMap { joint -> CGPoint? in
            guard joint.confidence >= minimumConfidence,
                  joint.location.x.isFinite,
                  joint.location.y.isFinite else {
                return nil
            }
            return joint.location
        }
        guard let first = points.first else { return .zero }
        var minX = first.x
        var maxX = first.x
        var minY = first.y
        var maxY = first.y
        for p in points.dropFirst() {
            minX = min(minX, p.x)
            maxX = max(maxX, p.x)
            minY = min(minY, p.y)
            maxY = max(maxY, p.y)
        }
        let spanX = maxX - minX
        let spanY = maxY - minY
        let padX = max(0.03, spanX * 0.18)
        let padY = max(0.03, spanY * 0.08)
        let clampedMinX = max(0.0, minX - padX)
        let clampedMaxX = min(1.0, maxX + padX)
        let clampedMinY = max(0.0, minY - padY)
        let clampedMaxY = min(1.0, maxY + padY)
        return CGRect(
            x: clampedMinX,
            y: clampedMinY,
            width: max(0.0, clampedMaxX - clampedMinX),
            height: max(0.0, clampedMaxY - clampedMinY)
        )
    }
}

/// 手部左右手分類。
public enum HandChirality: String, Equatable, Sendable {
    case left
    case right
    case unknown
}

/// 單隻手部的 21 個關鍵關節集合。
public struct AnalyzedHandPose: Equatable, Sendable {
    public static let supportedJointNames: [VNHumanHandPoseObservation.JointName] = [
        .wrist,
        .thumbCMC, .thumbMP, .thumbIP, .thumbTip,
        .indexMCP, .indexPIP, .indexDIP, .indexTip,
        .middleMCP, .middlePIP, .middleDIP, .middleTip,
        .ringMCP, .ringPIP, .ringDIP, .ringTip,
        .littleMCP, .littlePIP, .littleDIP, .littleTip
    ]

    public let chirality: HandChirality
    public let joints: [VNHumanHandPoseObservation.JointName: AnalyzedJoint]
    public let confidence: Float

    public init(
        chirality: HandChirality = .unknown,
        joints: [VNHumanHandPoseObservation.JointName: AnalyzedJoint],
        confidence: Float = 1.0
    ) {
        self.chirality = chirality
        self.joints = joints
        self.confidence = confidence
    }
}

/// 人物區域遮罩的實際來源，明確區分像素級分割與關節凸包啟發式估算。
public enum MaskSource: String, Equatable, Sendable {
    /// 由 `VNGeneratePersonSegmentationRequest` 產生的降採樣人物遮罩。
    case personSegmentation
    /// 分割遮罩不可用時，以身體／臉部／手部關節凸包擴張推算的人物區域（啟發式估算）。
    case keypointHull
    /// 沒有可用的遮罩或足夠關節座標。
    case none
}

/// 降採樣 8-bit 灰階人物遮罩（row-major 由上而下存放，`0` 背景、`255` 前景）。
public struct PersonSegmentationMask: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let bytes: Data

    public init(width: Int, height: Int, bytes: Data) {
        self.width = max(0, width)
        self.height = max(0, height)
        self.bytes = bytes
    }

    public var isValid: Bool {
        width > 0 && height > 0 && bytes.count == width * height
    }

    /// 以直立圖標準化座標（左下角原點 0...1）讀取前景權重（0.0...1.0）。
    public func alpha(atNormalizedPoint point: CGPoint) -> Double {
        guard isValid,
              point.x.isFinite,
              point.y.isFinite else {
            return 0.0
        }
        let clampedX = min(max(point.x, 0.0), 1.0)
        let clampedY = min(max(point.y, 0.0), 1.0)
        let px = min(width - 1, max(0, Int(floor(clampedX * Double(width)))))
        let py = min(height - 1, max(0, Int(floor((1.0 - clampedY) * Double(height)))))
        let value = bytes[py * width + px]
        return Double(value) / 255.0
    }

    /// 計算指定標準化矩形內（左下角原點 0...1）的前景像素比例。
    public func foregroundFraction(in normalizedRect: CGRect, threshold: UInt8 = 128) -> Double {
        guard isValid,
              normalizedRect.width > 0,
              normalizedRect.height > 0 else {
            return 0.0
        }
        let unitRect = normalizedRect.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !unitRect.isNull, unitRect.width > 0, unitRect.height > 0 else {
            return 0.0
        }

        let x0 = min(width - 1, max(0, Int(floor(unitRect.minX * Double(width)))))
        let x1 = min(width, max(x0 + 1, Int(ceil(unitRect.maxX * Double(width)))))
        let y0 = min(height - 1, max(0, Int(floor((1.0 - unitRect.maxY) * Double(height)))))
        let y1 = min(height, max(y0 + 1, Int(ceil((1.0 - unitRect.minY) * Double(height)))))

        var foreground = 0
        var total = 0
        bytes.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            for y in y0..<y1 {
                let rowBase = y * width
                for x in x0..<x1 {
                    if ptr[rowBase + x] >= threshold {
                        foreground += 1
                    }
                    total += 1
                }
            }
        }
        guard total > 0 else { return 0.0 }
        return Double(foreground) / Double(total)
    }

    /// 計算前景像素的標準化包圍框（左下角原點 0...1）。
    public func boundingBox(threshold: UInt8 = 128) -> CGRect? {
        guard isValid else { return nil }
        var minX = width
        var maxX = -1
        var minY = height
        var maxY = -1

        bytes.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            for y in 0..<height {
                let rowBase = y * width
                for x in 0..<width where ptr[rowBase + x] >= threshold {
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }

        guard maxX >= minX, maxY >= minY else { return nil }
        let normMinX = Double(minX) / Double(width)
        let normMaxX = Double(maxX + 1) / Double(width)
        let normMinY = 1.0 - (Double(maxY + 1) / Double(height))
        let normMaxY = 1.0 - (Double(minY) / Double(height))
        return CGRect(
            x: normMinX,
            y: normMinY,
            width: max(0.0, normMaxX - normMinX),
            height: max(0.0, normMaxY - normMinY)
        )
    }
}

/// 臉部與軀幹區域的影像清晰度（Laplacian 方差）量測。
public struct RegionSharpnessMetrics: Equatable, Sendable {
    public let faceLaplacianVariance: Double?
    public let torsoLaplacianVariance: Double?

    public init(faceLaplacianVariance: Double? = nil, torsoLaplacianVariance: Double? = nil) {
        self.faceLaplacianVariance = faceLaplacianVariance
        self.torsoLaplacianVariance = torsoLaplacianVariance
    }
}

/// 本機直立圖人臉特徵、人體骨架、手部關節、人物遮罩與幾何資訊的完整分析結果。
public struct PoseBodyAnalysis: Equatable, Sendable {
    public let imageDimensions: ImageDimensions
    public let analyzedDimensions: ImageDimensions
    public let focalLength35mm: Double?
    public let faces: [AnalyzedFace]
    public let bodies: [AnalyzedBodyPose]
    public let hands: [AnalyzedHandPose]?
    public let personMask: PersonSegmentationMask?
    public let maskSource: MaskSource
    /// 由關節與臉部位置擴張計算出的凸包多邊形頂點（直立圖標準化座標，左下角原點 0...1）；當 `maskSource == .keypointHull` 時作為啟發式人物範圍。
    public let keypointHull: [CGPoint]
    public let sharpness: RegionSharpnessMetrics?
    /// 場景／地平線相對影像水平的傾角（度，逆時針為正）；nil 表示未量測。
    public let sceneTiltDegrees: Double?
    /// 若明確偵測到環境支撐面（如椅面、欄杆等）時為 true。
    public let sittingSupportHint: Bool

    public init(
        imageDimensions: ImageDimensions,
        analyzedDimensions: ImageDimensions? = nil,
        focalLength35mm: Double? = nil,
        faces: [AnalyzedFace] = [],
        bodies: [AnalyzedBodyPose] = [],
        hands: [AnalyzedHandPose]? = nil,
        personMask: PersonSegmentationMask? = nil,
        maskSource: MaskSource? = nil,
        keypointHull: [CGPoint]? = nil,
        sharpness: RegionSharpnessMetrics? = nil,
        sceneTiltDegrees: Double? = nil,
        sittingSupportHint: Bool = false
    ) {
        self.imageDimensions = imageDimensions
        self.analyzedDimensions = analyzedDimensions ?? imageDimensions
        self.focalLength35mm = focalLength35mm
        self.faces = faces
        self.bodies = bodies
        self.hands = hands

        let validMask = (personMask?.isValid == true) ? personMask : nil
        self.personMask = validMask

        let computedHull = keypointHull ?? Self.computeExpandedKeypointHull(
            faces: faces,
            bodies: bodies,
            hands: hands
        )
        self.keypointHull = computedHull

        if let explicitSource = maskSource {
            if explicitSource == .personSegmentation, validMask == nil {
                self.maskSource = computedHull.isEmpty ? .none : .keypointHull
            } else {
                self.maskSource = explicitSource
            }
        } else if validMask != nil {
            self.maskSource = .personSegmentation
        } else if !computedHull.isEmpty {
            self.maskSource = .keypointHull
        } else {
            self.maskSource = .none
        }

        self.sharpness = sharpness
        self.sceneTiltDegrees = sceneTiltDegrees
        self.sittingSupportHint = sittingSupportHint
    }

    /// 人物區域是否僅來自關節凸包啟發式估算（而非真實人物分割遮罩）。
    public var isSubjectRegionHeuristic: Bool {
        maskSource == .keypointHull
    }

    /// 人物主要區域矩形（優先採用分割遮罩包圍框，不可用時退回擴張關節凸包或主體框）。
    public var subjectRegionBox: CGRect? {
        if maskSource == .personSegmentation, let maskBox = personMask?.boundingBox() {
            return maskBox
        }
        if !keypointHull.isEmpty {
            return Self.boundingBox(of: keypointHull)
        }
        if let body = primaryBody, !body.boundingBox.isEmpty {
            if let face = primaryFace, !face.boundingBox.isEmpty {
                return body.boundingBox.union(face.boundingBox)
            }
            return body.boundingBox
        }
        return primaryFace?.boundingBox
    }

    /// 畫面中最主要的人物骨架。
    public var primaryBody: AnalyzedBodyPose? {
        let validBodies = bodies.filter {
            !$0.confidentJoints(minimumConfidence: 0.15).isEmpty ||
            ($0.boundingBox.width > 0 && $0.boundingBox.height > 0)
        }
        return validBodies.max { lhs, rhs in
            bodyPriorityScore(lhs) < bodyPriorityScore(rhs)
        }
    }

    /// 與主要人物最匹配的清晰人臉（若無骨架則取面積最大且信心足夠的人臉）。
    public var primaryFace: AnalyzedFace? {
        let validFaces = faces.filter {
            $0.boundingBox.width > 0 &&
            $0.boundingBox.height > 0 &&
            $0.boundingBox.origin.x.isFinite &&
            $0.boundingBox.origin.y.isFinite &&
            $0.confidence >= 0.20
        }
        guard !validFaces.isEmpty else { return nil }

        if let body = primaryBody, !body.boundingBox.isEmpty {
            let expandedBody = body.boundingBox.insetBy(
                dx: -body.boundingBox.width * 0.12,
                dy: -body.boundingBox.height * 0.12
            )
            let inside = validFaces.filter { face in
                expandedBody.contains(CGPoint(x: face.boundingBox.midX, y: face.boundingBox.midY)) ||
                !face.boundingBox.intersection(expandedBody).isNull
            }
            if let matched = inside.max(by: { faceScore($0) < faceScore($1) }) {
                return matched
            }
        }
        return validFaces.max { faceScore($0) < faceScore($1) }
    }

    private func bodyPriorityScore(_ body: AnalyzedBodyPose) -> Double {
        let boxArea = Double(max(0.01, body.boundingBox.width * body.boundingBox.height))
        let jointCount = Double(max(1, body.confidentJoints().count))
        return boxArea * Double(max(body.confidence, 0.1)) * (1.0 + jointCount * 0.1)
    }

    private func faceScore(_ face: AnalyzedFace) -> Double {
        Double(face.boundingBox.width * face.boundingBox.height) * Double(max(face.confidence, 0.1))
    }

    /// 以主體（或全部有效人物）的關節及臉部位置擴張後，計算 2D 凸包多邊形頂點。
    public static func computeExpandedKeypointHull(
        faces: [AnalyzedFace],
        bodies: [AnalyzedBodyPose],
        hands: [AnalyzedHandPose]?
    ) -> [CGPoint] {
        var rawPoints: [CGPoint] = []

        for body in bodies {
            for joint in body.confidentJoints(minimumConfidence: 0.15).values {
                rawPoints.append(joint.location)
            }
        }
        for face in faces where face.boundingBox.width > 0 && face.boundingBox.height > 0 && face.confidence >= 0.20 {
            let b = face.boundingBox
            rawPoints.append(CGPoint(x: b.minX, y: b.minY))
            rawPoints.append(CGPoint(x: b.maxX, y: b.minY))
            rawPoints.append(CGPoint(x: b.maxX, y: b.maxY))
            rawPoints.append(CGPoint(x: b.minX, y: b.maxY))
        }
        if let hands {
            for hand in hands {
                for joint in hand.joints.values where joint.confidence >= 0.15 && joint.location.x.isFinite && joint.location.y.isFinite {
                    rawPoints.append(joint.location)
                }
            }
        }

        guard !rawPoints.isEmpty else { return [] }

        let bounds = boundingBox(of: rawPoints) ?? .zero
        let padX = max(0.035, min(0.09, bounds.width * 0.18))
        let padY = max(0.035, min(0.09, bounds.height * 0.08))

        var expanded: [CGPoint] = []
        expanded.reserveCapacity(rawPoints.count * 4)
        for p in rawPoints {
            let minX = max(0.0, min(1.0, p.x - padX))
            let maxX = max(0.0, min(1.0, p.x + padX))
            let minY = max(0.0, min(1.0, p.y - padY))
            let maxY = max(0.0, min(1.0, p.y + padY))
            expanded.append(CGPoint(x: minX, y: minY))
            expanded.append(CGPoint(x: maxX, y: minY))
            expanded.append(CGPoint(x: maxX, y: maxY))
            expanded.append(CGPoint(x: minX, y: maxY))
        }
        return convexHull(of: expanded)
    }

    static func boundingBox(of points: [CGPoint]) -> CGRect? {
        guard let first = points.first else { return nil }
        var minX = first.x
        var maxX = first.x
        var minY = first.y
        var maxY = first.y
        for p in points.dropFirst() {
            minX = min(minX, p.x)
            maxX = max(maxX, p.x)
            minY = min(minY, p.y)
            maxY = max(maxY, p.y)
        }
        return CGRect(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY))
    }

    /// Andrew's Monotone Chain 2D 凸包演算法（逆時針頂點順序）。
    static func convexHull(of points: [CGPoint]) -> [CGPoint] {
        let sorted = points
            .filter { $0.x.isFinite && $0.y.isFinite }
            .sorted { lhs, rhs in
                if abs(lhs.x - rhs.x) > 1e-9 { return lhs.x < rhs.x }
                return lhs.y < rhs.y
            }

        var unique: [CGPoint] = []
        for p in sorted {
            if let last = unique.last, abs(last.x - p.x) < 1e-9, abs(last.y - p.y) < 1e-9 {
                continue
            }
            unique.append(p)
        }
        guard unique.count >= 3 else { return unique }

        func cross(_ o: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
            (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x)
        }

        var lower: [CGPoint] = []
        for p in unique {
            while lower.count >= 2 && cross(lower[lower.count - 2], lower[lower.count - 1], p) <= 0 {
                lower.removeLast()
            }
            lower.append(p)
        }

        var upper: [CGPoint] = []
        for p in unique.reversed() {
            while upper.count >= 2 && cross(upper[upper.count - 2], upper[upper.count - 1], p) <= 0 {
                upper.removeLast()
            }
            upper.append(p)
        }

        lower.removeLast()
        upper.removeLast()
        return lower + upper
    }
}

/// 本機全身骨架與人臉分析失敗錯誤（必須與「畫面中沒有人物」區分）。
public enum PoseBodyAnalysisError: Error, Equatable, Sendable {
    case invalidImage
    case analysisFailed
}

/// 可注入的直立圖人臉特徵、人體骨架、手部與人物遮罩分析介面。
public protocol PoseBodyAnalyzing: Sendable {
    func analyze(in uprightImage: CGImage, focalLength35mm: Double?) async throws -> PoseBodyAnalysis
}

public extension PoseBodyAnalyzing {
    func analyze(in uprightImage: CGImage) async throws -> PoseBodyAnalysis {
        try await analyze(in: uprightImage, focalLength35mm: nil)
    }

    func analyze(imageData: Data) async throws -> PoseBodyAnalysis {
        let prepared = try await Task.detached(priority: .userInitiated) {
            try VisionPoseBodyAnalyzer.prepareInput(from: imageData)
        }.value
        return try await analyze(in: prepared.analysisImage, focalLength35mm: prepared.focalLength35mm)
    }
}

/// 使用 Apple Vision 在同一 handler 執行人臉特徵點、人體 19 關節、雙手關鍵點與人物遮罩分析，
/// 並自動處理 EXIF 方向／鏡像解碼、2048px 降採樣、Simulator CPU 裝置設定與手部／遮罩缺失降級。
public final class VisionPoseBodyAnalyzer: PoseBodyAnalyzing, @unchecked Sendable {
    public static let maxAnalysisLongEdge: Int = 2048
    public static let maxMaskLongEdge: Int = 256

    public struct PreparedInput: Sendable {
        public let analysisImage: CGImage
        public let originalDimensions: ImageDimensions
        public let analyzedDimensions: ImageDimensions
        public let focalLength35mm: Double?
    }

    public init() {}

    /// 讀取相片檔案的 EXIF 35mm 等效焦距（若無或非正值則回傳 `nil`）。
    public static func focalLength35mm(of data: Data) -> Double? {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] else {
            return nil
        }
        if let number = exif[kCGImagePropertyExifFocalLenIn35mmFilm] as? NSNumber {
            let value = number.doubleValue
            return (value.isFinite && value > 0) ? value : nil
        }
        if let value = exif[kCGImagePropertyExifFocalLenIn35mmFilm] as? Double,
           value.isFinite, value > 0 {
            return value
        }
        return nil
    }

    /// 先經 `OrientedImageCodec.decodeUpright` 轉正方向（含鏡像），並將長邊降採樣至不超過 2048 以控制記憶體。
    public static func prepareInput(from data: Data) throws -> PreparedInput {
        let upright: UprightRGBAImage
        do {
            upright = try OrientedImageCodec.decodeUpright(from: data)
        } catch {
            throw PoseBodyAnalysisError.invalidImage
        }

        let focal = focalLength35mm(of: data)
        let downsampled = try downsampleIfNeeded(upright.cgImage, maxLongEdge: maxAnalysisLongEdge)
        return PreparedInput(
            analysisImage: downsampled,
            originalDimensions: upright.dimensions,
            analyzedDimensions: ImageDimensions(width: downsampled.width, height: downsampled.height),
            focalLength35mm: focal
        )
    }

    public static func downsampleIfNeeded(_ uprightCGImage: CGImage, maxLongEdge: Int = maxAnalysisLongEdge) throws -> CGImage {
        let width = uprightCGImage.width
        let height = uprightCGImage.height
        guard width > 0, height > 0, maxLongEdge > 0 else {
            throw PoseBodyAnalysisError.invalidImage
        }
        let longEdge = max(width, height)
        guard longEdge > maxLongEdge else {
            return uprightCGImage
        }

        let scale = Double(maxLongEdge) / Double(longEdge)
        let targetWidth = max(1, Int(round(Double(width) * scale)))
        let targetHeight = max(1, Int(round(Double(height) * scale)))
        do {
            return try OrientedImageCodec.resizeToRGBA8(
                uprightCGImage,
                targetWidth: targetWidth,
                targetHeight: targetHeight
            ).cgImage
        } catch {
            throw PoseBodyAnalysisError.invalidImage
        }
    }

    public func analyze(imageData: Data) async throws -> PoseBodyAnalysis {
        let prepared = try await Task.detached(priority: .userInitiated) {
            try Self.prepareInput(from: imageData)
        }.value
        return try await runAnalysis(
            on: prepared.analysisImage,
            originalDimensions: prepared.originalDimensions,
            focalLength35mm: prepared.focalLength35mm
        )
    }

    public func analyze(in uprightImage: CGImage, focalLength35mm: Double?) async throws -> PoseBodyAnalysis {
        let originalDimensions = ImageDimensions(width: uprightImage.width, height: uprightImage.height)
        let analysisImage = try await Task.detached(priority: .userInitiated) {
            try Self.downsampleIfNeeded(uprightImage, maxLongEdge: Self.maxAnalysisLongEdge)
        }.value
        return try await runAnalysis(
            on: analysisImage,
            originalDimensions: originalDimensions,
            focalLength35mm: focalLength35mm
        )
    }

    private func runAnalysis(
        on analysisImage: CGImage,
        originalDimensions: ImageDimensions,
        focalLength35mm: Double?
    ) async throws -> PoseBodyAnalysis {
        try await Task.detached(priority: .userInitiated) {
            let faceRequest = VNDetectFaceLandmarksRequest()
            if VNDetectFaceLandmarksRequest.revision(
                faceRequest.revision,
                supportsConstellation: .constellation76Points
            ) {
                faceRequest.constellation = .constellation76Points
            }

            let bodyRequest = VNDetectHumanBodyPoseRequest()

            let handRequest = VNDetectHumanHandPoseRequest()
            handRequest.maximumHandCount = 2

            let segmentationRequest = VNGeneratePersonSegmentationRequest()
            segmentationRequest.qualityLevel = .balanced
            segmentationRequest.outputPixelFormat = kCVPixelFormatType_OneComponent8

            let allRequests: [VNRequest] = [faceRequest, bodyRequest, handRequest, segmentationRequest]
            #if targetEnvironment(simulator)
            for request in allRequests {
                VisionPoseSubjectDetector.configureCPUComputeDevice(for: request)
            }
            #endif

            let handler = VNImageRequestHandler(cgImage: analysisImage, orientation: .up, options: [:])
            do {
                try handler.perform(allRequests)
            } catch {
                // 若手部或人物遮罩於目前執行環境不可用，退回同一 handler 單獨執行核心人臉與骨架偵測，不因附屬功能不可用而中斷或假造資料。
                do {
                    try handler.perform([faceRequest, bodyRequest])
                } catch {
                    throw PoseBodyAnalysisError.analysisFailed
                }
                try? handler.perform([handRequest])
                try? handler.perform([segmentationRequest])
            }

            let faces = (faceRequest.results ?? []).map(Self.convertFaceObservation)
            let bodies = (bodyRequest.results ?? []).compactMap(Self.convertBodyObservation)

            let parsedHands = (handRequest.results ?? []).compactMap(Self.convertHandObservation)
            let hands: [AnalyzedHandPose]? = parsedHands.isEmpty ? nil : parsedHands

            let rawMask = segmentationRequest.results?.first.flatMap {
                Self.extractMask(from: $0, maxLongEdge: Self.maxMaskLongEdge)
            }
            let hasForegroundPersonMask: Bool = {
                guard let rawMask else { return false }
                return rawMask.boundingBox(threshold: 16) != nil
            }()
            let personMask: PersonSegmentationMask? = hasForegroundPersonMask ? rawMask : nil

            let analyzedDimensions = ImageDimensions(width: analysisImage.width, height: analysisImage.height)
            let keypointHull = PoseBodyAnalysis.computeExpandedKeypointHull(
                faces: faces,
                bodies: bodies,
                hands: hands
            )
            let maskSource: MaskSource
            if personMask != nil {
                maskSource = .personSegmentation
            } else if !keypointHull.isEmpty {
                maskSource = .keypointHull
            } else {
                maskSource = .none
            }

            let provisional = PoseBodyAnalysis(
                imageDimensions: originalDimensions,
                analyzedDimensions: analyzedDimensions,
                focalLength35mm: focalLength35mm,
                faces: faces,
                bodies: bodies,
                hands: hands,
                personMask: personMask,
                maskSource: maskSource,
                keypointHull: keypointHull
            )

            let sharpness = Self.measureSharpness(
                in: analysisImage,
                primaryFace: provisional.primaryFace,
                primaryBody: provisional.primaryBody
            )

            return PoseBodyAnalysis(
                imageDimensions: originalDimensions,
                analyzedDimensions: analyzedDimensions,
                focalLength35mm: focalLength35mm,
                faces: faces,
                bodies: bodies,
                hands: hands,
                personMask: personMask,
                maskSource: maskSource,
                keypointHull: keypointHull,
                sharpness: sharpness
            )
        }.value
    }

    // MARK: - Vision Result Conversions

    private static func convertFaceObservation(_ observation: VNFaceObservation) -> AnalyzedFace {
        let bbox = observation.boundingBox
        let landmarks = observation.landmarks.map {
            convertFaceLandmarks($0, faceBoundingBox: bbox, fallbackConfidence: observation.confidence)
        }
        return AnalyzedFace(
            boundingBox: bbox,
            confidence: observation.confidence,
            roll: observation.roll?.doubleValue,
            yaw: observation.yaw?.doubleValue,
            pitch: observation.pitch?.doubleValue,
            landmarks: landmarks,
            captureQuality: observation.faceCaptureQuality
        )
    }

    private static func convertFaceLandmarks(
        _ landmarks: VNFaceLandmarks2D,
        faceBoundingBox: CGRect,
        fallbackConfidence: Float
    ) -> AnalyzedFaceLandmarks {
        let conf = landmarks.confidence > 0 ? landmarks.confidence : fallbackConfidence
        func mapRegion(_ region: VNFaceLandmarkRegion2D?) -> [AnalyzedLandmarkPoint] {
            guard let region else { return [] }
            return region.normalizedPoints.compactMap { pt in
                guard pt.x.isFinite, pt.y.isFinite else { return nil }
                let imagePoint = CGPoint(
                    x: faceBoundingBox.origin.x + pt.x * faceBoundingBox.size.width,
                    y: faceBoundingBox.origin.y + pt.y * faceBoundingBox.size.height
                )
                guard imagePoint.x.isFinite, imagePoint.y.isFinite else { return nil }
                return AnalyzedLandmarkPoint(location: imagePoint, confidence: conf)
            }
        }

        return AnalyzedFaceLandmarks(
            leftEye: mapRegion(landmarks.leftEye),
            rightEye: mapRegion(landmarks.rightEye),
            leftPupil: mapRegion(landmarks.leftPupil),
            rightPupil: mapRegion(landmarks.rightPupil),
            leftEyebrow: mapRegion(landmarks.leftEyebrow),
            rightEyebrow: mapRegion(landmarks.rightEyebrow),
            nose: mapRegion(landmarks.nose),
            noseCrest: mapRegion(landmarks.noseCrest),
            outerLips: mapRegion(landmarks.outerLips),
            innerLips: mapRegion(landmarks.innerLips),
            faceContour: mapRegion(landmarks.faceContour),
            confidence: conf
        )
    }

    private static func mapRecognizedJoints<Key: Hashable>(
        _ recognized: [Key: VNRecognizedPoint],
        keys: [Key]
    ) -> [Key: AnalyzedJoint] {
        var mapped: [Key: AnalyzedJoint] = [:]
        for key in keys {
            guard let point = recognized[key],
                  point.confidence > 0,
                  point.location.x.isFinite,
                  point.location.y.isFinite else {
                continue
            }
            mapped[key] = AnalyzedJoint(location: point.location, confidence: point.confidence)
        }
        return mapped
    }

    private static func convertBodyObservation(_ observation: VNHumanBodyPoseObservation) -> AnalyzedBodyPose? {
        guard let recognized = try? observation.recognizedPoints(.all) else {
            return nil
        }
        let mapped = mapRecognizedJoints(recognized, keys: AnalyzedBodyPose.supportedJointNames)
        guard !mapped.isEmpty else { return nil }
        return AnalyzedBodyPose(joints: mapped, confidence: observation.confidence)
    }

    private static func convertHandObservation(_ observation: VNHumanHandPoseObservation) -> AnalyzedHandPose? {
        guard let recognized = try? observation.recognizedPoints(.all) else {
            return nil
        }
        let mapped = mapRecognizedJoints(recognized, keys: AnalyzedHandPose.supportedJointNames)
        guard !mapped.isEmpty else { return nil }
        let chirality: HandChirality = switch observation.chirality {
        case .left: .left
        case .right: .right
        default: .unknown
        }
        return AnalyzedHandPose(chirality: chirality, joints: mapped, confidence: observation.confidence)
    }

    private static func extractMask(
        from observation: VNPixelBufferObservation,
        maxLongEdge: Int
    ) -> PersonSegmentationMask? {
        let pixelBuffer = observation.pixelBuffer
        let srcWidth = CVPixelBufferGetWidth(pixelBuffer)
        let srcHeight = CVPixelBufferGetHeight(pixelBuffer)
        guard srcWidth > 0, srcHeight > 0 else { return nil }

        let longEdge = max(srcWidth, srcHeight)
        let dstWidth: Int
        let dstHeight: Int
        if longEdge > maxLongEdge {
            let scale = Double(maxLongEdge) / Double(longEdge)
            dstWidth = max(1, Int(round(Double(srcWidth) * scale)))
            dstHeight = max(1, Int(round(Double(srcHeight) * scale)))
        } else {
            dstWidth = srcWidth
            dstHeight = srcHeight
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            return nil
        }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
        guard pixelFormat == kCVPixelFormatType_OneComponent8 || pixelFormat == kCVPixelFormatType_OneComponent32Float else {
            return nil
        }

        var outBytes = Data(count: dstWidth * dstHeight)
        outBytes.withUnsafeMutableBytes { outRaw in
            guard let outPtr = outRaw.bindMemory(to: UInt8.self).baseAddress else { return }

            switch pixelFormat {
            case kCVPixelFormatType_OneComponent8:
                let srcPtr = baseAddress.assumingMemoryBound(to: UInt8.self)
                for dy in 0..<dstHeight {
                    let sy = min(srcHeight - 1, (dy * srcHeight) / dstHeight)
                    let srcRow = srcPtr.advanced(by: sy * bytesPerRow)
                    let dstRow = outPtr.advanced(by: dy * dstWidth)
                    for dx in 0..<dstWidth {
                        let sx = min(srcWidth - 1, (dx * srcWidth) / dstWidth)
                        dstRow[dx] = srcRow[sx]
                    }
                }
            case kCVPixelFormatType_OneComponent32Float:
                for dy in 0..<dstHeight {
                    let sy = min(srcHeight - 1, (dy * srcHeight) / dstHeight)
                    let srcRow = baseAddress.advanced(by: sy * bytesPerRow).assumingMemoryBound(to: Float.self)
                    let dstRow = outPtr.advanced(by: dy * dstWidth)
                    for dx in 0..<dstWidth {
                        let sx = min(srcWidth - 1, (dx * srcWidth) / dstWidth)
                        let clamped = min(max(srcRow[sx], 0.0), 1.0)
                        dstRow[dx] = UInt8(round(clamped * 255.0))
                    }
                }
            default:
                break
            }
        }

        return PersonSegmentationMask(width: dstWidth, height: dstHeight, bytes: outBytes)
    }

    // MARK: - Sharpness / Laplacian Variance

    private static func measureSharpness(
        in cgImage: CGImage,
        primaryFace: AnalyzedFace?,
        primaryBody: AnalyzedBodyPose?
    ) -> RegionSharpnessMetrics? {
        let faceRect = primaryFace?.boundingBox
        let torsoRect = computeTorsoRect(face: primaryFace, body: primaryBody)
        let faceVariance = faceRect.flatMap { computeLaplacianVariance(in: cgImage, normalizedRect: $0) }
        let torsoVariance = torsoRect.flatMap { computeLaplacianVariance(in: cgImage, normalizedRect: $0) }
        guard faceVariance != nil || torsoVariance != nil else { return nil }
        return RegionSharpnessMetrics(
            faceLaplacianVariance: faceVariance,
            torsoLaplacianVariance: torsoVariance
        )
    }

    private static func computeTorsoRect(face: AnalyzedFace?, body: AnalyzedBodyPose?) -> CGRect? {
        if let body {
            let torsoKeys: [VNHumanBodyPoseObservation.JointName] = [
                .leftShoulder, .rightShoulder, .leftHip, .rightHip, .neck
            ]
            let points = torsoKeys.compactMap { body.joint($0, minimumConfidence: 0.2)?.location }
            if points.count >= 2, let rawBox = PoseBodyAnalysis.boundingBox(of: points) {
                let width = max(rawBox.width, 0.08)
                let height = max(rawBox.height, 0.08)
                return CGRect(
                    x: max(0.0, rawBox.midX - width * 0.5),
                    y: max(0.0, rawBox.midY - height * 0.5),
                    width: min(1.0 - max(0.0, rawBox.midX - width * 0.5), width),
                    height: min(1.0 - max(0.0, rawBox.midY - height * 0.5), height)
                )
            }
        }
        if let face, face.boundingBox.minY > 0.12 {
            let f = face.boundingBox
            let w = min(1.0, f.width * 1.6)
            let h = min(f.minY, f.height * 1.6)
            let x = max(0.0, min(1.0 - w, f.midX - w * 0.5))
            let y = max(0.0, f.minY - h)
            if w > 0.03, h > 0.03 {
                return CGRect(x: x, y: y, width: w, height: h)
            }
        }
        return nil
    }

    /// 計算直立影像指定標準化矩形（左下角原點 0...1）的灰階 Laplacian 方差。
    public static func computeLaplacianVariance(
        in cgImage: CGImage,
        normalizedRect: CGRect,
        maxSampleLongEdge: Int = 256
    ) -> Double? {
        let imgW = cgImage.width
        let imgH = cgImage.height
        guard imgW > 4, imgH > 4 else { return nil }

        let unitRect = normalizedRect.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !unitRect.isNull, unitRect.width > 0, unitRect.height > 0 else { return nil }

        let pxMinX = max(0, min(imgW - 1, Int(floor(unitRect.minX * Double(imgW)))))
        let pxMaxX = max(pxMinX + 1, min(imgW, Int(ceil(unitRect.maxX * Double(imgW)))))
        let pxMinY = max(0, min(imgH - 1, Int(floor((1.0 - unitRect.maxY) * Double(imgH)))))
        let pxMaxY = max(pxMinY + 1, min(imgH, Int(ceil((1.0 - unitRect.minY) * Double(imgH)))))

        let cropRect = CGRect(x: pxMinX, y: pxMinY, width: pxMaxX - pxMinX, height: pxMaxY - pxMinY)
        guard cropRect.width >= 4, cropRect.height >= 4,
              let cropped = cgImage.cropping(to: cropRect) else {
            return nil
        }

        let longEdge = max(cropped.width, cropped.height)
        let sampleW: Int
        let sampleH: Int
        if longEdge > maxSampleLongEdge, maxSampleLongEdge >= 4 {
            let scale = Double(maxSampleLongEdge) / Double(longEdge)
            sampleW = max(4, Int(round(Double(cropped.width) * scale)))
            sampleH = max(4, Int(round(Double(cropped.height) * scale)))
        } else {
            sampleW = cropped.width
            sampleH = cropped.height
        }

        let bytesPerRow = sampleW * 4
        var rgba = Data(count: bytesPerRow * sampleH)
        let rendered: Bool = rgba.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: sampleW,
                      height: sampleH,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: OrientedImageCodec.srgbColorSpace,
                      bitmapInfo: OrientedImageCodec.rgbaBitmapInfo.rawValue
                  ) else {
                return false
            }
            ctx.interpolationQuality = (sampleW == cropped.width && sampleH == cropped.height) ? .none : .medium
            ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: sampleW, height: sampleH))
            return true
        }
        guard rendered else { return nil }

        var luma = [Double](repeating: 0.0, count: sampleW * sampleH)
        rgba.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            for i in 0..<(sampleW * sampleH) {
                let o = i * 4
                luma[i] = 0.299 * Double(ptr[o]) + 0.587 * Double(ptr[o + 1]) + 0.114 * Double(ptr[o + 2])
            }
        }

        var sum = 0.0
        var sumSq = 0.0
        var count = 0
        for y in 1..<(sampleH - 1) {
            let row = y * sampleW
            for x in 1..<(sampleW - 1) {
                let idx = row + x
                let lap = luma[idx - 1] + luma[idx + 1] + luma[idx - sampleW] + luma[idx + sampleW] - 4.0 * luma[idx]
                sum += lap
                sumSq += lap * lap
                count += 1
            }
        }
        guard count > 0 else { return nil }
        let mean = sum / Double(count)
        return max(0.0, (sumSq / Double(count)) - (mean * mean))
    }
}
