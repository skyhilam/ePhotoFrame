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
        XCTAssertEqual(PoseStyle.posture.subtitle, "改善寒背、圓肩及站姿，只調整肩膊以下；未選修身時保持原有身形。")
        XCTAssertEqual(PoseStyle.sculpt.subtitle, "腰線更俐落、腿部修長、時尚人像比例，仍要自然可信。")
        XCTAssertEqual(PoseStyle.arrange.subtitle, "微調手腳位置及重心，保留原有視角和動作意圖。")
        XCTAssertFalse(PoseStyle.arrange.subtitle.contains("拍照角度"))
        XCTAssertTrue(PoseStyle.arrange.subtitle.contains("視角"))

        XCTAssertEqual(EnhancementOptionKind.allCases, [.quality, .expand, .pose])
        XCTAssertEqual(EnhancementOptionKind.visibleCases, [.pose])
        XCTAssertEqual(EnhancementOptionKind.pose.subtitle, "只調整肩膊以下姿勢，保留自然體態")

        for style in PoseStyle.allCases {
            XCTAssertEqual(style.id, style.rawValue)
            XCTAssertFalse(style.systemImageName.isEmpty)
        }
        XCTAssertFalse(PoseStyle.combinationNote.isEmpty)
    }

    func testDefaultsDoNotEnableSlimmingAndActivePoseStylesReflectToggle() {
        let def = EnhancementOptions.default
        XCTAssertFalse(def.quality)
        XCTAssertFalse(def.expand)
        XCTAssertTrue(def.pose)
        XCTAssertEqual(def.poseStyles, [.posture])
        XCTAssertEqual(def.activePoseStyles, [.posture])
        XCTAssertEqual(def.poseIntent, .posture)
        XCTAssertEqual(def.activePoseIntent, .posture)
        XCTAssertFalse(def.poseStyles.contains(.slim))
        XCTAssertFalse(def.poseStyles.contains(.sculpt))
        XCTAssertTrue(def.hasAnyEnabled)
        XCTAssertEqual(def.orderedSteps, [.pose([.posture])])

        let allOff = EnhancementOptions.allOff
        XCTAssertFalse(allOff.quality)
        XCTAssertFalse(allOff.expand)
        XCTAssertFalse(allOff.pose)
        XCTAssertEqual(allOff.poseStyles, [.posture])
        XCTAssertTrue(allOff.activePoseStyles.isEmpty)
        XCTAssertNil(allOff.activePoseIntent)
        XCTAssertFalse(allOff.hasAnyEnabled)

        let emptyStylesWithPoseOn = EnhancementOptions(
            quality: false,
            expand: false,
            pose: true,
            poseStyles: []
        )
        XCTAssertTrue(emptyStylesWithPoseOn.activePoseStyles.isEmpty)
        XCTAssertEqual(emptyStylesWithPoseOn.activePoseIntent, .posture)
        XCTAssertTrue(emptyStylesWithPoseOn.hasAnyEnabled)

        let hiddenStylesWithPoseOff = EnhancementOptions(
            quality: false,
            expand: false,
            pose: false,
            poseStyles: [.slim, .sculpt]
        )
        XCTAssertTrue(hiddenStylesWithPoseOff.activePoseStyles.isEmpty)
        XCTAssertNil(hiddenStylesWithPoseOff.activePoseIntent)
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

        // 舊 JSON 沒有 poseIntent 時一律映射最低檔 .posture，並同步正規化 poseStyles，不可自動升檔或保留舊樣式。
        let legacyMultiStyleData = Data(#"{"quality":true,"expand":true,"pose":true,"poseStyles":["arrange","slim","sculpt"]}"#.utf8)
        let decodedLegacyMulti = try JSONDecoder().decode(EnhancementOptions.self, from: legacyMultiStyleData)
        XCTAssertEqual(decodedLegacyMulti.poseIntent, .posture)
        XCTAssertEqual(decodedLegacyMulti.poseStyles, [.posture])
        XCTAssertEqual(decodedLegacyMulti.activePoseStyles, [.posture])
        XCTAssertEqual(decodedLegacyMulti.orderedSteps, [.pose([.posture])])

        // Encode 必定寫出 poseIntent 並如實保留尚未退役前的 poseStyles（依 rawValue 排序），且往返一致。
        let custom = EnhancementOptions(
            quality: true,
            expand: false,
            pose: true,
            poseStyles: [.slim, .arrange],
            poseIntent: .arrange
        )
        let encoded = try JSONEncoder().encode(custom)
        let jsonObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(jsonObj["poseStyles"] as? [String], ["arrange", "slim"])
        XCTAssertEqual(jsonObj["poseIntent"] as? String, "arrange")
        let roundTripped = try JSONDecoder().decode(EnhancementOptions.self, from: encoded)
        XCTAssertEqual(roundTripped, custom)
    }

    func testLegacyPoseStylesDecodeNormalizesToPostureWithConsistentReopenFingerprint() throws {
        let sampleImage = TestFixtures.makeImageData(width: 120, height: 90, color: .cyan)
        let legacyJSON = Data(#"{"quality":true,"expand":true,"pose":true,"poseStyles":["arrange","slim","sculpt"]}"#.utf8)

        let decoded = try JSONDecoder().decode(EnhancementOptions.self, from: legacyJSON)
        XCTAssertTrue(decoded.pose)
        XCTAssertEqual(decoded.poseStyles, [.posture])
        XCTAssertEqual(decoded.activePoseStyles, [.posture])
        XCTAssertEqual(decoded.orderedSteps, [.pose([.posture])])

        let initialFingerprint = EnhancementCoordinator.makeFingerprint(
            originalData: sampleImage,
            effectiveOptions: decoded
        )
        let initialComponent = decoded.fingerprintComponent

        let reEncoded = try JSONEncoder().encode(decoded)
        let reopened = try JSONDecoder().decode(EnhancementOptions.self, from: reEncoded)
        XCTAssertEqual(reopened.poseStyles, [.posture])
        XCTAssertEqual(reopened.activePoseStyles, [.posture])
        XCTAssertEqual(reopened.orderedSteps, [.pose([.posture])])
        XCTAssertEqual(
            EnhancementCoordinator.makeFingerprint(originalData: sampleImage, effectiveOptions: reopened),
            initialFingerprint
        )
        XCTAssertEqual(reopened.fingerprintComponent, initialComponent)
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
        XCTAssertNil(manifest.photos[0].processedOrigin)
    }

    func testPromptBuilderVersionAndSingleNonContradictoryPoseParagraphAcrossCombinations() {
        XCTAssertEqual(PromptBuilder.version, 4)

        func poseLine(for styles: Set<PoseStyle>, pose: Bool = true) -> String {
            if !pose || styles.isEmpty {
                let steps = EnhancementOptions(quality: true, expand: true, pose: pose, poseStyles: styles).orderedSteps
                XCTAssertFalse(steps.contains { $0.kind == .pose })
                return ""
            }
            let prompt = PromptBuilder.buildPrompt(for: .pose(styles))
            XCTAssertTrue(prompt.contains("原有光線") || prompt.contains("光線"))
            XCTAssertTrue(prompt.contains("構圖"))
            XCTAssertTrue(prompt.contains("視角"))
            XCTAssertTrue(prompt.contains("保留現有畫幅"))
            XCTAssertFalse(prompt.contains("前面步驟"))
            XCTAssertFalse(prompt.contains("頭前傾"))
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
            XCTAssertTrue(text.contains("肩膊以下"))
            XCTAssertTrue(text.contains("構圖"))
            XCTAssertTrue(text.contains("視角"))
            XCTAssertTrue(text.contains("畫幅"))
            XCTAssertTrue(text.contains("頭"))
            XCTAssertTrue(text.contains("臉"))
            XCTAssertTrue(text.contains("頸"))
            XCTAssertTrue(text.contains("五官"))
            XCTAssertTrue(text.contains("髮型"))
            XCTAssertTrue(text.contains("表情"))
            XCTAssertTrue(text.contains("人物身份"))
            XCTAssertTrue(text.contains("背景"))
            XCTAssertTrue(text.contains("衣著"))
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

        // 2 單獨選：要求保持原有身形，不可包含「頭前傾」
        let postureOnly = poseLine(for: [.posture])
        assertCommonConstraints(postureOnly)
        XCTAssertTrue(postureOnly.contains("矯正肩膊以下體姿"))
        XCTAssertTrue(postureOnly.contains("寒背"))
        XCTAssertTrue(postureOnly.contains("圓肩"))
        XCTAssertFalse(postureOnly.contains("頭前傾"))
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
        XCTAssertTrue(arrangeOnly.contains("原有視角"))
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
        XCTAssertTrue(postureAndSlim.contains("矯正肩膊以下體姿"))
        XCTAssertTrue(postureAndSlim.contains("寒背"))
        XCTAssertTrue(postureAndSlim.contains("自然顯瘦"))
        XCTAssertFalse(postureAndSlim.contains("保持原有身形"))
        XCTAssertFalse(postureAndSlim.contains("保持原體型"))

        // 2 + 3：仍然矯正姿勢，不要求保持原體型
        let postureAndSculpt = poseLine(for: [.posture, .sculpt])
        assertCommonConstraints(postureAndSculpt)
        XCTAssertTrue(postureAndSculpt.contains("矯正肩膊以下體姿"))
        XCTAssertTrue(postureAndSculpt.contains("明顯修身"))
        XCTAssertFalse(postureAndSculpt.contains("保持原有身形"))
        XCTAssertFalse(postureAndSculpt.contains("保持原體型"))

        // 2 + 4：未選修身，仍要求保持原有身形並加上擺姿
        let postureAndArrange = poseLine(for: [.posture, .arrange])
        assertCommonConstraints(postureAndArrange)
        XCTAssertTrue(postureAndArrange.contains("矯正肩膊以下體姿"))
        XCTAssertTrue(postureAndArrange.contains("保持原有身形"))
        XCTAssertTrue(postureAndArrange.contains("優化擺姿"))

        // 全選 1 + 2 + 3 + 4
        let allFour = poseLine(for: Set(PoseStyle.allCases))
        assertCommonConstraints(allFour)
        XCTAssertTrue(allFour.contains("矯正肩膊以下體姿"))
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

        let disabledCases = [
            EnhancementOptions(quality: true, expand: true, pose: false, poseStyles: [.slim, .sculpt, .arrange]),
            EnhancementOptions(quality: true, expand: false, pose: false, poseStyles: [.posture]),
            EnhancementOptions(quality: true, expand: true, pose: false, poseStyles: [.posture], poseIntent: .redesign)
        ]

        for options in disabledCases {
            XCTAssertTrue(options.orderedSteps.isEmpty)
            XCTAssertNil(options.activePoseIntent)
            XCTAssertFalse(options.hasAnyEnabled)
        }

        let emptyLegacyStyles = EnhancementOptions(quality: true, expand: true, pose: true, poseStyles: [])
        XCTAssertTrue(emptyLegacyStyles.orderedSteps.isEmpty)
        XCTAssertEqual(emptyLegacyStyles.activePoseIntent, .posture)
        XCTAssertTrue(emptyLegacyStyles.hasAnyEnabled)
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

        // 勾選次序無關，且反映有效意圖、自然修姿步驟及版本（忽略休眠的 quality/expand）
        let optA = EnhancementOptions(quality: true, expand: false, pose: true, poseStyles: [.slim, .posture])
        let optB = EnhancementOptions(quality: false, expand: true, pose: true, poseStyles: [.posture, .slim])
        XCTAssertEqual(optA.fingerprintComponent, "intent=posture;steps=pose:posture+slim;pv=4")
        XCTAssertEqual(optA.fingerprintComponent, optB.fingerprintComponent)
        XCTAssertEqual(
            EnhancementCoordinator.makeFingerprint(originalData: sampleImage, effectiveOptions: optA),
            EnhancementCoordinator.makeFingerprint(originalData: sampleImage, effectiveOptions: optB)
        )
        XCTAssertEqual(
            EnhancementCoordinator.makeFingerprint(originalData: sampleImage, steps: [.pose([.slim, .posture])]),
            EnhancementCoordinator.makeFingerprint(originalData: sampleImage, effectiveOptions: optA)
        )

        // 不同組合應有不同指紋，且不可等於舊版 v1/v2 合併請求或含 quality 的指紋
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

        let legacyPoseV2Raw = "\(imageDigest)|pipeline=v2|pose:posture|pv=3|\(GeminiImageClient.modelName)|\(GeminiImageClient.apiRevision)"
        let legacyPoseV2FP = SHA256.hash(data: Data(legacyPoseV2Raw.utf8)).map { String(format: "%02x", $0) }.joined()
        XCTAssertNotEqual(
            EnhancementCoordinator.makeFingerprint(originalData: sampleImage, effectiveOptions: postureOnly),
            legacyPoseV2FP
        )

        // 修姿關閉或只有休眠 quality/expand 時，意圖與步驟指紋均為 none；pose=true 但空樣式則保留有效意圖，步驟為 none
        let poseOffDefault = EnhancementOptions(quality: true, expand: true, pose: false, poseStyles: [.posture])
        let poseOffHidden = EnhancementOptions(quality: true, expand: true, pose: false, poseStyles: [.slim, .sculpt, .arrange])
        let poseOffRedesign = EnhancementOptions(quality: true, expand: true, pose: false, poseStyles: [.posture], poseIntent: .redesign)
        let poseEmpty = EnhancementOptions(quality: true, expand: true, pose: true, poseStyles: [])
        XCTAssertEqual(poseOffDefault.fingerprintComponent, "intent=none;steps=none;pv=4")
        XCTAssertEqual(poseOffHidden.fingerprintComponent, "intent=none;steps=none;pv=4")
        XCTAssertEqual(poseOffRedesign.fingerprintComponent, "intent=none;steps=none;pv=4")
        XCTAssertEqual(poseEmpty.fingerprintComponent, "intent=posture;steps=none;pv=4")
        XCTAssertEqual(poseOffDefault.fingerprintComponent, EnhancementOptions.allOff.fingerprintComponent)

        let legacyNonPoseRaw = "\(imageDigest)|q=1,e=1,p=0|\(GeminiImageClient.modelName)|\(GeminiImageClient.apiRevision)"
        let legacyNonPoseFP = SHA256.hash(data: Data(legacyNonPoseRaw.utf8)).map { String(format: "%02x", $0) }.joined()
        XCTAssertNotEqual(
            EnhancementCoordinator.makeFingerprint(originalData: sampleImage, effectiveOptions: poseOffHidden),
            legacyNonPoseFP
        )
    }

    func testPlannerTreatsEmptyPoseStylesAsPoseOffAndSkipsPersonCheck() async {
        let wide = TestFixtures.makeImageData(width: 400, height: 225, color: .green)
        let fourByThree = TestFixtures.makeImageData(width: 400, height: 300, color: .blue)
        let detector = ControllablePoseSubjectDetector.noPerson
        let planner = EnhancementPlanner(subjectDetector: detector)

        // 空集（即使 quality=true）：當作全部關閉，不需呼叫人像偵測
        let withDormantQuality = await planner.makePlan(
            for: EnhancementOptions(quality: true, expand: false, pose: true, poseStyles: []),
            masterEnabled: true,
            imageData: wide
        )
        XCTAssertFalse(withDormantQuality.shouldCallAPI)
        XCTAssertFalse(withDormantQuality.effectiveOptions.pose)
        XCTAssertFalse(withDormantQuality.effectiveOptions.quality)
        XCTAssertTrue(withDormantQuality.steps.isEmpty)
        XCTAssertEqual(withDormantQuality.effectiveOptions.fingerprintComponent, "intent=none;steps=none;pv=4")
        XCTAssertEqual(withDormantQuality.skippedReasons, [.allOptionsDisabled])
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

        // 有效 poseStyles 但無人像：不呼叫 API，回傳 .noPersonDetected
        let noPerson = await planner.makePlan(
            for: EnhancementOptions(quality: true, expand: false, pose: true, poseStyles: [.slim, .sculpt]),
            masterEnabled: true,
            imageData: wide
        )
        XCTAssertFalse(noPerson.shouldCallAPI)
        XCTAssertFalse(noPerson.effectiveOptions.pose)
        XCTAssertTrue(noPerson.steps.isEmpty)
        XCTAssertEqual(noPerson.effectiveOptions.fingerprintComponent, "intent=none;steps=none;pv=4")
        XCTAssertEqual(noPerson.skippedReasons, [.noPersonDetected])
        XCTAssertEqual(detector.callCount, 1)

        // 4:3 相片加上舊擴圖選項：不再產生 .alreadyFourByThree，只規劃單步 .pose
        detector.setDetection(.defaultSingleSubject)
        let plan43 = await planner.makePlan(
            for: EnhancementOptions(quality: true, expand: true, pose: true, poseStyles: [.posture]),
            masterEnabled: true,
            imageData: fourByThree
        )
        XCTAssertTrue(plan43.shouldCallAPI)
        XCTAssertEqual(plan43.steps, [.pose([.posture])])
        XCTAssertTrue(plan43.skippedReasons.isEmpty)
        XCTAssertNotNil(plan43.poseRegions)
    }

    func testDefaultProcessedFilenameTruthTableAndProtectedPoseSignature() {
        let sigA = ProtectedPoseSignature.make(styles: [.slim, .posture])
        let sigB = ProtectedPoseSignature.make(styles: [.posture, .slim])
        XCTAssertEqual(sigA, sigB)
        XCTAssertTrue(sigA.contains("pipeline=v\(EnhancementCoordinator.pipelineVersion)"))
        XCTAssertTrue(sigA.contains("pv=\(PromptBuilder.version)"))
        XCTAssertTrue(sigA.contains(GeminiImageClient.modelName))
        XCTAssertTrue(sigA.contains(GeminiImageClient.apiRevision))
        XCTAssertNotEqual(sigA, ProtectedPoseSignature.make(styles: [.posture]))
        XCTAssertNotEqual(sigA, ProtectedPoseSignature.make(styles: [.slim, .posture], pipelineVersion: 99))
        XCTAssertNotEqual(sigA, ProtectedPoseSignature.make(styles: [.slim, .posture], promptVersion: 99))
        XCTAssertNotEqual(sigA, ProtectedPoseSignature.make(styles: [.slim, .posture], model: "other-model"))
        XCTAssertNotEqual(sigA, ProtectedPoseSignature.make(styles: [.slim, .posture], revision: "other-rev"))

        let poseOptions = EnhancementOptions(pose: true, poseStyles: [.posture, .slim])
        let poseOffOptions = EnhancementOptions(pose: false, poseStyles: [.posture, .slim])
        let emptyPoseOptions = EnhancementOptions(pose: true, poseStyles: [])

        // 1. origin == nil -> 永遠 nil
        let nilOrigin = Photo(
            originalFilename: "o.jpg",
            processedFilename: "p.jpg",
            processedOrigin: nil,
            options: poseOptions
        )
        XCTAssertNil(nilOrigin.defaultProcessedFilename(masterEnabled: true))
        XCTAssertNil(nilOrigin.defaultProcessedFilename(masterEnabled: false))

        // 2. origin == .legacyLocal -> 永遠 nil
        let legacyOrigin = Photo(
            originalFilename: "o.jpg",
            processedFilename: "p.jpg",
            processedOrigin: .legacyLocal,
            options: poseOptions
        )
        XCTAssertNil(legacyOrigin.defaultProcessedFilename(masterEnabled: true))
        XCTAssertNil(legacyOrigin.defaultProcessedFilename(masterEnabled: false))

        // 3. origin == .received -> masterEnabled 為 true 即回傳（即使本機 pose 關閉），false 回傳 nil
        let received = Photo(
            originalFilename: "o.jpg",
            processedFilename: "p.jpg",
            processedOrigin: .received,
            options: poseOffOptions
        )
        XCTAssertEqual(received.defaultProcessedFilename(masterEnabled: true), "p.jpg")
        XCTAssertNil(received.defaultProcessedFilename(masterEnabled: false))

        // 4. origin == .protectedPose(sig) -> 須同時符合 masterEnabled、pose 有效且簽名一致
        let protectedMatch = Photo(
            originalFilename: "o.jpg",
            processedFilename: "p.jpg",
            processedOrigin: .protectedPose(signature: sigA),
            options: poseOptions
        )
        XCTAssertEqual(protectedMatch.defaultProcessedFilename(masterEnabled: true), "p.jpg")
        XCTAssertNil(protectedMatch.defaultProcessedFilename(masterEnabled: false))

        let protectedPoseOff = Photo(
            originalFilename: "o.jpg",
            processedFilename: "p.jpg",
            processedOrigin: .protectedPose(signature: sigA),
            options: poseOffOptions
        )
        XCTAssertNil(protectedPoseOff.defaultProcessedFilename(masterEnabled: true))

        let protectedEmptyStyles = Photo(
            originalFilename: "o.jpg",
            processedFilename: "p.jpg",
            processedOrigin: .protectedPose(signature: ProtectedPoseSignature.make(styles: [])),
            options: emptyPoseOptions
        )
        XCTAssertNil(protectedEmptyStyles.defaultProcessedFilename(masterEnabled: true))

        let protectedMismatch = Photo(
            originalFilename: "o.jpg",
            processedFilename: "p.jpg",
            processedOrigin: .protectedPose(signature: ProtectedPoseSignature.make(styles: [.sculpt])),
            options: poseOptions
        )
        XCTAssertNil(protectedMismatch.defaultProcessedFilename(masterEnabled: true))

        // 5. processedFilename 為 nil -> 永遠 nil
        let missingFilename = Photo(
            originalFilename: "o.jpg",
            processedFilename: nil,
            processedOrigin: .received,
            options: poseOptions
        )
        XCTAssertNil(missingFilename.defaultProcessedFilename(masterEnabled: true))
    }

    func testPoseOnlyConvergenceDefaultsCopyAndOrderedSteps() {
        let def = EnhancementOptions.default
        XCTAssertFalse(def.quality)
        XCTAssertFalse(def.expand)
        XCTAssertTrue(def.pose)
        XCTAssertEqual(def.poseStyles, [.posture])

        let legacyQEOnly = EnhancementOptions(quality: true, expand: true, pose: false, poseStyles: [.posture])
        XCTAssertTrue(legacyQEOnly.orderedSteps.isEmpty)
        XCTAssertFalse(legacyQEOnly.hasAnyEnabled)
        XCTAssertEqual(legacyQEOnly.fingerprintComponent, "intent=none;steps=none;pv=\(PromptBuilder.version)")

        let legacyMixed = EnhancementOptions(quality: true, expand: true, pose: true, poseStyles: [.slim, .posture])
        XCTAssertEqual(legacyMixed.orderedSteps, [.pose([.slim, .posture])])
        XCTAssertTrue(legacyMixed.hasAnyEnabled)
        XCTAssertEqual(legacyMixed.fingerprintComponent, "intent=posture;steps=pose:posture+slim;pv=\(PromptBuilder.version)")

        for copy in [PoseStyle.posture.subtitle, EnhancementOptionKind.pose.subtitle, PoseStyle.combinationNote] {
            XCTAssertFalse(copy.contains("頭前傾"), "Should not mention 頭前傾: \(copy)")
            XCTAssertFalse(copy.contains("肩頸"), "Should not mention 肩頸: \(copy)")
            XCTAssertTrue(copy.contains("只調整肩膊以下"), "Should specify 只調整肩膊以下: \(copy)")
        }
    }

    func testPosePromptExcludesHeadForwardAndRestrictsEditsBelowShoulders() {
        XCTAssertGreaterThanOrEqual(PromptBuilder.version, 4)

        let combinations: [Set<PoseStyle>] = [
            [.posture],
            [.slim],
            [.sculpt],
            [.arrange],
            [.posture, .slim],
            Set(PoseStyle.allCases)
        ]

        for styles in combinations {
            let prompt = PromptBuilder.buildPrompt(for: .pose(styles))
            XCTAssertFalse(prompt.contains("頭前傾"), "Should not contain 頭前傾: \(prompt)")
            XCTAssertFalse(prompt.contains("4:3"), "Should not contain 4:3: \(prompt)")
            XCTAssertTrue(prompt.contains("肩膊以下"), "Should restrict to below shoulders: \(prompt)")
            for preserved in ["構圖", "視角", "畫幅", "頭", "臉", "頸", "髮型", "表情", "背景", "衣著"] {
                XCTAssertTrue(prompt.contains(preserved), "Prompt should preserve \(preserved): \(prompt)")
            }
        }
    }
}
