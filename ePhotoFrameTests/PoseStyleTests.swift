import CryptoKit
import XCTest
@testable import ePhotoFrame

@MainActor
final class PoseStyleTests: XCTestCase {
    func testPoseStyleCasesOrderMetadataAndCombinationNote() {
        XCTAssertEqual(PoseStyle.allCases, [.slim, .posture, .sculpt, .arrange])
        XCTAssertEqual(PoseStyle.slim.title, "自然顯瘦")
        XCTAssertEqual(PoseStyle.posture.title, "矯正體姿")
        XCTAssertEqual(PoseStyle.sculpt.title, "明顯修身")
        XCTAssertEqual(PoseStyle.arrange.title, "優化擺姿")

        XCTAssertEqual(PoseStyle.slim.subtitle, "自然挺身、適度收腰腹，修飾手臂及腿部線條。")
        XCTAssertEqual(PoseStyle.posture.subtitle, "改善寒背、圓肩、頭前傾及站姿；未選修身時保持原有身形。")
        XCTAssertEqual(PoseStyle.sculpt.subtitle, "腰線更俐落、腿部修長、時尚人像比例，仍要自然可信。")
        XCTAssertEqual(PoseStyle.arrange.subtitle, "改善手腳位置、重心及拍照角度，保留場景構圖和動作意圖。")

        for style in PoseStyle.allCases {
            XCTAssertEqual(style.id, style.rawValue)
            XCTAssertFalse(style.systemImageName.isEmpty)
        }
        XCTAssertFalse(PoseStyle.combinationNote.isEmpty)
    }

    func testDefaultsDoNotEnableSlimmingAndActivePoseStylesReflectToggle() {
        let def = EnhancementOptions.default
        XCTAssertTrue(def.quality)
        XCTAssertTrue(def.expand)
        XCTAssertTrue(def.pose)
        XCTAssertEqual(def.poseStyles, [.posture])
        XCTAssertEqual(def.activePoseStyles, [.posture])
        XCTAssertFalse(def.poseStyles.contains(.slim))
        XCTAssertFalse(def.poseStyles.contains(.sculpt))
        XCTAssertTrue(def.hasAnyEnabled)

        let allOff = EnhancementOptions.allOff
        XCTAssertFalse(allOff.quality)
        XCTAssertFalse(allOff.expand)
        XCTAssertFalse(allOff.pose)
        XCTAssertEqual(allOff.poseStyles, [.posture])
        XCTAssertTrue(allOff.activePoseStyles.isEmpty)
        XCTAssertFalse(allOff.hasAnyEnabled)

        let emptyStylesWithPoseOn = EnhancementOptions(
            quality: false,
            expand: false,
            pose: true,
            poseStyles: []
        )
        XCTAssertTrue(emptyStylesWithPoseOn.activePoseStyles.isEmpty)
        XCTAssertFalse(emptyStylesWithPoseOn.hasAnyEnabled)

        let hiddenStylesWithPoseOff = EnhancementOptions(
            quality: false,
            expand: false,
            pose: false,
            poseStyles: [.slim, .sculpt]
        )
        XCTAssertTrue(hiddenStylesWithPoseOff.activePoseStyles.isEmpty)
        XCTAssertFalse(hiddenStylesWithPoseOff.hasAnyEnabled)
    }

    func testLegacyJSONDecodingAndRoundTripEncoding() throws {
        XCTAssertEqual(LibraryManifest.currentSchemaVersion, 1)

        // 舊 JSON 沒有 poseStyles 欄位時，解碼為 [.posture]，並保留原有布林開關。
        let legacyEnabledData = Data(#"{"quality":true,"expand":false,"pose":true}"#.utf8)
        let decodedEnabled = try JSONDecoder().decode(EnhancementOptions.self, from: legacyEnabledData)
        XCTAssertEqual(
            decodedEnabled,
            EnhancementOptions(quality: true, expand: false, pose: true, poseStyles: [.posture])
        )

        let legacyDisabledData = Data(#"{"quality":false,"expand":true,"pose":false}"#.utf8)
        let decodedDisabled = try JSONDecoder().decode(EnhancementOptions.self, from: legacyDisabledData)
        XCTAssertEqual(
            decodedDisabled,
            EnhancementOptions(quality: false, expand: true, pose: false, poseStyles: [.posture])
        )

        // poseStyles 解碼為空集時同樣回落為 [.posture]，並保留原本 pose 布林。
        let emptyArrayData = Data(#"{"quality":true,"expand":true,"pose":false,"poseStyles":[]}"#.utf8)
        let decodedEmpty = try JSONDecoder().decode(EnhancementOptions.self, from: emptyArrayData)
        XCTAssertEqual(
            decodedEmpty,
            EnhancementOptions(quality: true, expand: true, pose: false, poseStyles: [.posture])
        )

        // Encode 必定寫出 poseStyles，且往返一致。
        let custom = EnhancementOptions(
            quality: true,
            expand: false,
            pose: true,
            poseStyles: [.slim, .arrange]
        )
        let encoded = try JSONEncoder().encode(custom)
        let jsonObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNotNil(jsonObj["poseStyles"])
        let roundTripped = try JSONDecoder().decode(EnhancementOptions.self, from: encoded)
        XCTAssertEqual(roundTripped, custom)
    }

    func testLegacyLibraryManifestJSONDecodesCleanlyWithDefaultPosture() throws {
        let photoID = UUID()
        let legacyManifestJSON = """
        {
          "schemaVersion": 1,
          "aiSettings": {
            "masterEnabled": true,
            "batchOptions": {
              "quality": true,
              "expand": true,
              "pose": true
            }
          },
          "photos": [
            {
              "id": "\(photoID.uuidString)",
              "createdAt": "2026-01-01T00:00:00Z",
              "originalFilename": "\(photoID.uuidString).jpg",
              "options": {
                "quality": true,
                "expand": false,
                "pose": false
              },
              "isCustomized": true
            }
          ]
        }
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest = try decoder.decode(LibraryManifest.self, from: Data(legacyManifestJSON.utf8))
        XCTAssertEqual(manifest.schemaVersion, 1)
        XCTAssertEqual(manifest.aiSettings.batchOptions.poseStyles, [.posture])
        XCTAssertEqual(manifest.photos.count, 1)
        XCTAssertEqual(manifest.photos[0].options.pose, false)
        XCTAssertEqual(manifest.photos[0].options.poseStyles, [.posture])
    }

    func testPromptBuilderVersionAndSingleNonContradictoryPoseParagraphAcrossCombinations() {
        XCTAssertEqual(PromptBuilder.version, 3)

        func poseLine(for styles: Set<PoseStyle>, pose: Bool = true) -> String {
            if !pose || styles.isEmpty {
                let steps = EnhancementOptions(quality: true, expand: true, pose: pose, poseStyles: styles).orderedSteps
                XCTAssertFalse(steps.contains { $0.kind == .pose })
                return ""
            }
            let prompt = PromptBuilder.buildPrompt(for: .pose(styles))
            XCTAssertTrue(prompt.contains("原有光線"))
            XCTAssertTrue(prompt.contains("保留現有畫幅"))
            XCTAssertTrue(prompt.contains("前面步驟"))
            XCTAssertFalse(prompt.contains("畫質修復"))
            XCTAssertFalse(prompt.contains("智能擴圖"))
            XCTAssertFalse(prompt.contains("擴圖"))
            XCTAssertFalse(prompt.contains("4:3"))
            let poseLines = prompt
                .components(separatedBy: "\n")
                .filter { $0.contains("自然修姿") }
            XCTAssertEqual(poseLines.count, 1, "只應有一段自然修姿指令: \(prompt)")
            return poseLines[0]
        }

        func assertCommonConstraints(_ text: String) {
            XCTAssertTrue(text.contains("畫面可見部位"))
            XCTAssertTrue(text.contains("身份"))
            XCTAssertTrue(text.contains("五官"))
            XCTAssertTrue(text.contains("衣物"))
            XCTAssertTrue(text.contains("手指"))
            XCTAssertTrue(text.contains("背景不得扭曲"))
        }

        // 1 單獨選
        let slimOnly = poseLine(for: [.slim])
        assertCommonConstraints(slimOnly)
        XCTAssertTrue(slimOnly.contains("自然顯瘦"))
        XCTAssertTrue(slimOnly.contains("腰腹"))
        XCTAssertTrue(slimOnly.contains("手臂"))
        XCTAssertTrue(slimOnly.contains("腿部線條"))
        XCTAssertFalse(slimOnly.contains("矯正體姿"))
        XCTAssertFalse(slimOnly.contains("明顯修身"))
        XCTAssertFalse(slimOnly.contains("優化擺姿"))
        XCTAssertFalse(slimOnly.contains("保持原有身形"))

        // 2 單獨選：要求保持原有身形
        let postureOnly = poseLine(for: [.posture])
        assertCommonConstraints(postureOnly)
        XCTAssertTrue(postureOnly.contains("矯正體姿"))
        XCTAssertTrue(postureOnly.contains("寒背"))
        XCTAssertTrue(postureOnly.contains("圓肩"))
        XCTAssertTrue(postureOnly.contains("頭前傾"))
        XCTAssertTrue(postureOnly.contains("站姿"))
        XCTAssertTrue(postureOnly.contains("保持原有身形"))
        XCTAssertFalse(postureOnly.contains("明顯修身"))
        XCTAssertFalse(postureOnly.contains("自然顯瘦"))
        XCTAssertFalse(postureOnly.contains("優化擺姿"))

        // 3 單獨選
        let sculptOnly = poseLine(for: [.sculpt])
        assertCommonConstraints(sculptOnly)
        XCTAssertTrue(sculptOnly.contains("明顯修身"))
        XCTAssertTrue(sculptOnly.contains("腰線更俐落"))
        XCTAssertTrue(sculptOnly.contains("腿部更修長"))
        XCTAssertTrue(sculptOnly.contains("時尚人像比例"))
        XCTAssertTrue(sculptOnly.contains("自然可信"))
        XCTAssertFalse(sculptOnly.contains("保持原有身形"))
        XCTAssertFalse(sculptOnly.contains("適度"))

        // 4 單獨選
        let arrangeOnly = poseLine(for: [.arrange])
        assertCommonConstraints(arrangeOnly)
        XCTAssertTrue(arrangeOnly.contains("優化擺姿"))
        XCTAssertTrue(arrangeOnly.contains("手腳位置"))
        XCTAssertTrue(arrangeOnly.contains("重心"))
        XCTAssertTrue(arrangeOnly.contains("拍照角度"))
        XCTAssertTrue(arrangeOnly.contains("場景構圖"))
        XCTAssertTrue(arrangeOnly.contains("動作意圖"))
        XCTAssertFalse(arrangeOnly.contains("保持原有身形"))

        // 1 + 3：用 3 強度並涵蓋 1 部位，不疊加過度、無「適度」矛盾
        let slimAndSculpt = poseLine(for: [.slim, .sculpt])
        assertCommonConstraints(slimAndSculpt)
        XCTAssertTrue(slimAndSculpt.contains("明顯修身"))
        XCTAssertTrue(slimAndSculpt.contains("疊加過度"))
        XCTAssertTrue(slimAndSculpt.contains("腰腹"))
        XCTAssertTrue(slimAndSculpt.contains("手臂"))
        XCTAssertTrue(slimAndSculpt.contains("腿部線條"))
        XCTAssertTrue(slimAndSculpt.contains("腰線更俐落"))
        XCTAssertTrue(slimAndSculpt.contains("腿部更修長"))
        XCTAssertTrue(slimAndSculpt.contains("時尚人像比例"))
        XCTAssertFalse(slimAndSculpt.contains("適度"))
        XCTAssertFalse(slimAndSculpt.contains("保持原有身形"))

        // 2 + 1：仍然矯正姿勢，不要求保持原體型
        let postureAndSlim = poseLine(for: [.posture, .slim])
        assertCommonConstraints(postureAndSlim)
        XCTAssertTrue(postureAndSlim.contains("矯正體姿"))
        XCTAssertTrue(postureAndSlim.contains("寒背"))
        XCTAssertTrue(postureAndSlim.contains("自然顯瘦"))
        XCTAssertFalse(postureAndSlim.contains("保持原有身形"))
        XCTAssertFalse(postureAndSlim.contains("保持原體型"))

        // 2 + 3：仍然矯正姿勢，不要求保持原體型
        let postureAndSculpt = poseLine(for: [.posture, .sculpt])
        assertCommonConstraints(postureAndSculpt)
        XCTAssertTrue(postureAndSculpt.contains("矯正體姿"))
        XCTAssertTrue(postureAndSculpt.contains("明顯修身"))
        XCTAssertFalse(postureAndSculpt.contains("保持原有身形"))
        XCTAssertFalse(postureAndSculpt.contains("保持原體型"))

        // 2 + 4：未選修身，仍要求保持原有身形並加上擺姿
        let postureAndArrange = poseLine(for: [.posture, .arrange])
        assertCommonConstraints(postureAndArrange)
        XCTAssertTrue(postureAndArrange.contains("矯正體姿"))
        XCTAssertTrue(postureAndArrange.contains("保持原有身形"))
        XCTAssertTrue(postureAndArrange.contains("優化擺姿"))

        // 全選 1 + 2 + 3 + 4
        let allFour = poseLine(for: Set(PoseStyle.allCases))
        assertCommonConstraints(allFour)
        XCTAssertTrue(allFour.contains("矯正體姿"))
        XCTAssertTrue(allFour.contains("明顯修身"))
        XCTAssertTrue(allFour.contains("疊加過度"))
        XCTAssertTrue(allFour.contains("手臂"))
        XCTAssertTrue(allFour.contains("優化擺姿"))
        XCTAssertFalse(allFour.contains("適度"))
        XCTAssertFalse(allFour.contains("保持原有身形"))
    }

    func testPromptBuilderOmitsAllPoseWordsWhenDisabledOrEmpty() {
        let forbiddenWords = [
            "自然修姿", "修姿", "顯瘦", "體姿", "修身", "擺姿",
            "肩頸", "寒背", "圓肩", "頭前傾", "腰腹", "腰線", "手腳", "體型", "身形"
        ]

        let singleStepPrompts = [
            PromptBuilder.buildPrompt(for: .quality),
            PromptBuilder.buildPrompt(for: .expand)
        ]
        for prompt in singleStepPrompts {
            XCTAssertTrue(prompt.contains("原有光線"))
            for word in forbiddenWords {
                XCTAssertFalse(prompt.contains(word), "單步 Prompt 不應含修姿字眼「\(word)」: \(prompt)")
            }
        }
        XCTAssertTrue(singleStepPrompts[0].contains("畫質修復"))
        XCTAssertFalse(singleStepPrompts[0].contains("擴圖"))
        XCTAssertFalse(singleStepPrompts[0].contains("4:3"))
        XCTAssertTrue(singleStepPrompts[1].contains("智能擴圖"))
        XCTAssertTrue(singleStepPrompts[1].contains("4:3"))
        XCTAssertFalse(singleStepPrompts[1].contains("畫質"))

        let cases = [
            EnhancementOptions(quality: true, expand: true, pose: false, poseStyles: [.slim, .sculpt, .arrange]),
            EnhancementOptions(quality: true, expand: true, pose: true, poseStyles: []),
            EnhancementOptions(quality: true, expand: false, pose: false, poseStyles: [.posture])
        ]

        for options in cases {
            XCTAssertFalse(options.orderedSteps.contains { $0.kind == .pose })
            let prompts = options.orderedSteps.map { step in
                PromptBuilder.buildPrompt(for: step)
            }
            for prompt in prompts {
                XCTAssertTrue(prompt.contains("原有光線"))
                for word in forbiddenWords {
                    XCTAssertFalse(prompt.contains(word), "Prompt 不應含修姿字眼「\(word)」: \(prompt)")
                }
            }
            XCTAssertTrue(prompts.contains { $0.contains("畫質修復") })
        }
    }

    func testPromptBuilderProducesSingleFeatureLabelAndBulletLinePerStep() {
        let steps: [EnhancementStep] = [
            .quality,
            .expand,
            .pose([.posture]),
            .pose(Set(PoseStyle.allCases))
        ]
        let featureLabels = ["畫質修復", "智能擴圖", "自然修姿"]

        for step in steps {
            let prompt = PromptBuilder.buildPrompt(for: step)
            let totalLabelCount = featureLabels.reduce(0) { count, label in
                count + prompt.components(separatedBy: label).count - 1
            }
            XCTAssertEqual(totalLabelCount, 1, "單步 Prompt 只能含一個功能標籤: \(prompt)")

            let bulletLines = prompt
                .components(separatedBy: "\n")
                .filter { $0.hasPrefix("• ") }
            XCTAssertEqual(bulletLines.count, 1, "單步 Prompt 只能有一行以「• 」開頭的指令: \(prompt)")
        }
    }

    func testFingerprintOrderIndependenceCombinationSeparationAndLegacyCompatibility() {
        let sampleImage = TestFixtures.makeImageData(width: 200, height: 150, color: .cyan)

        // 勾選次序無關，且反映有序步驟及版本
        let optA = EnhancementOptions(quality: true, expand: false, pose: true, poseStyles: [.slim, .posture])
        let optB = EnhancementOptions(quality: true, expand: false, pose: true, poseStyles: [.posture, .slim])
        XCTAssertEqual(optA.fingerprintComponent, "steps=quality>pose:posture+slim;pv=3")
        XCTAssertEqual(optA.fingerprintComponent, optB.fingerprintComponent)
        XCTAssertEqual(
            EnhancementCoordinator.makeFingerprint(originalData: sampleImage, effectiveOptions: optA),
            EnhancementCoordinator.makeFingerprint(originalData: sampleImage, effectiveOptions: optB)
        )
        XCTAssertEqual(
            EnhancementCoordinator.makeFingerprint(originalData: sampleImage, steps: [.quality, .pose([.slim, .posture])]),
            EnhancementCoordinator.makeFingerprint(originalData: sampleImage, effectiveOptions: optA)
        )

        // 不同組合應有不同指紋，且不可等於舊版 v1/v2 合併請求指紋
        let postureOnly = EnhancementOptions(quality: true, expand: false, pose: true, poseStyles: [.posture])
        let sculptOnly = EnhancementOptions(quality: true, expand: false, pose: true, poseStyles: [.sculpt])
        let allFour = EnhancementOptions(quality: true, expand: false, pose: true, poseStyles: Set(PoseStyle.allCases))
        XCTAssertNotEqual(postureOnly.fingerprintComponent, "q=1,e=0,p=1")
        XCTAssertNotEqual(postureOnly.fingerprintComponent, optA.fingerprintComponent)
        XCTAssertNotEqual(postureOnly.fingerprintComponent, sculptOnly.fingerprintComponent)
        XCTAssertNotEqual(sculptOnly.fingerprintComponent, allFour.fingerprintComponent)

        let imageDigest = SHA256.hash(data: sampleImage).map { String(format: "%02x", $0) }.joined()
        let legacyPoseV1Raw = "\(imageDigest)|q=1,e=0,p=1|\(GeminiImageClient.modelName)|\(GeminiImageClient.apiRevision)"
        let legacyPoseV1FP = SHA256.hash(data: Data(legacyPoseV1Raw.utf8)).map { String(format: "%02x", $0) }.joined()
        XCTAssertNotEqual(
            EnhancementCoordinator.makeFingerprint(originalData: sampleImage, effectiveOptions: postureOnly),
            legacyPoseV1FP
        )

        let legacyPoseV2Raw = "\(imageDigest)|q=1,e=0,p=1;ps=posture;pv=2|\(GeminiImageClient.modelName)|\(GeminiImageClient.apiRevision)"
        let legacyPoseV2FP = SHA256.hash(data: Data(legacyPoseV2Raw.utf8)).map { String(format: "%02x", $0) }.joined()
        XCTAssertNotEqual(
            EnhancementCoordinator.makeFingerprint(originalData: sampleImage, effectiveOptions: postureOnly),
            legacyPoseV2FP
        )

        // 修姿關閉、空選或隱藏選項時，指紋仍彼此一致，且絕不等於舊合併請求格式
        let poseOffDefault = EnhancementOptions(quality: true, expand: true, pose: false, poseStyles: [.posture])
        let poseOffHidden = EnhancementOptions(quality: true, expand: true, pose: false, poseStyles: [.slim, .sculpt, .arrange])
        let poseEmpty = EnhancementOptions(quality: true, expand: true, pose: true, poseStyles: [])
        XCTAssertEqual(poseOffDefault.fingerprintComponent, "steps=quality>expand;pv=3")
        XCTAssertEqual(poseOffHidden.fingerprintComponent, "steps=quality>expand;pv=3")
        XCTAssertEqual(poseEmpty.fingerprintComponent, "steps=quality>expand;pv=3")

        let legacyNonPoseRaw = "\(imageDigest)|q=1,e=1,p=0|\(GeminiImageClient.modelName)|\(GeminiImageClient.apiRevision)"
        let legacyNonPoseFP = SHA256.hash(data: Data(legacyNonPoseRaw.utf8)).map { String(format: "%02x", $0) }.joined()
        XCTAssertNotEqual(
            EnhancementCoordinator.makeFingerprint(originalData: sampleImage, effectiveOptions: poseOffHidden),
            legacyNonPoseFP
        )
    }

    func testPlannerTreatsEmptyPoseStylesAsPoseOffAndSkipsPersonCheck() async {
        let wide = TestFixtures.makeImageData(width: 400, height: 225, color: .green)
        let detector = StubPersonDetector(containsPerson: false)
        let planner = EnhancementPlanner(personDetector: detector)

        // 空集 + 畫質開啟：當作修姿關閉，不需呼叫人像偵測
        let withQuality = await planner.makePlan(
            for: EnhancementOptions(quality: true, expand: false, pose: true, poseStyles: []),
            masterEnabled: true,
            imageData: wide
        )
        XCTAssertTrue(withQuality.shouldCallAPI)
        XCTAssertFalse(withQuality.effectiveOptions.pose)
        XCTAssertEqual(withQuality.steps, [.quality])
        XCTAssertEqual(withQuality.effectiveOptions.fingerprintComponent, "steps=quality;pv=3")
        XCTAssertTrue(withQuality.skippedReasons.isEmpty)
        XCTAssertEqual(detector.callCount, 0)

        // 僅有 pose=true 但 poseStyles 為空集：不呼叫 API 且視為全部關閉
        let emptyOnly = await planner.makePlan(
            for: EnhancementOptions(quality: false, expand: false, pose: true, poseStyles: []),
            masterEnabled: true,
            imageData: wide
        )
        XCTAssertFalse(emptyOnly.shouldCallAPI)
        XCTAssertFalse(emptyOnly.effectiveOptions.pose)
        XCTAssertTrue(emptyOnly.steps.isEmpty)
        XCTAssertEqual(emptyOnly.skippedReasons, [.allOptionsDisabled])
        XCTAssertEqual(detector.callCount, 0)

        // 有效 poseStyles 但無人像：沿用 .noPersonDetected 並將 effective.pose 設為 false
        let noPerson = await planner.makePlan(
            for: EnhancementOptions(quality: true, expand: false, pose: true, poseStyles: [.slim, .sculpt]),
            masterEnabled: true,
            imageData: wide
        )
        XCTAssertTrue(noPerson.shouldCallAPI)
        XCTAssertFalse(noPerson.effectiveOptions.pose)
        XCTAssertEqual(noPerson.steps, [.quality])
        XCTAssertEqual(noPerson.effectiveOptions.fingerprintComponent, "steps=quality;pv=3")
        XCTAssertEqual(noPerson.skippedReasons, [.noPersonDetected])
        XCTAssertEqual(detector.callCount, 1)
    }
}
