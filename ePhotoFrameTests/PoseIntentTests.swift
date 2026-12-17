import XCTest
@testable import ePhotoFrame

@MainActor
final class PoseIntentTests: XCTestCase {
    func testPoseIntentCasesOrderingMetadataAndBudgetConstants() {
        XCTAssertEqual(PoseIntent.allCases, [.posture, .arrange, .redesign])
        XCTAssertLessThan(PoseIntent.posture, .arrange)
        XCTAssertLessThan(PoseIntent.arrange, .redesign)
        XCTAssertLessThan(PoseIntent.posture, .redesign)
        XCTAssertFalse(PoseIntent.redesign < .arrange)
        XCTAssertFalse(PoseIntent.arrange < .posture)

        XCTAssertEqual(PoseIntent.posture.title, "矯正體態")
        XCTAssertEqual(PoseIntent.arrange.title, "優化擺姿")
        XCTAssertEqual(PoseIntent.redesign.title, "智能美姿")

        XCTAssertEqual(PoseIntent.planningRequestsPerPhoto, 1)
        XCTAssertEqual(PoseIntent.postureCandidateCount, 1)
        XCTAssertEqual(PoseIntent.arrangeCandidateCount, 1)
        XCTAssertEqual(PoseIntent.redesignCandidateCount, 2)
        XCTAssertEqual(PoseIntent.postureMaxRequestsPerPhoto, 3)
        XCTAssertEqual(PoseIntent.arrangeMaxRequestsPerPhoto, 3)
        XCTAssertEqual(PoseIntent.redesignMaxRequestsPerPhoto, 5)

        XCTAssertEqual(PoseIntent.posture.candidateCount, 1)
        XCTAssertEqual(PoseIntent.arrange.candidateCount, 1)
        XCTAssertEqual(PoseIntent.redesign.candidateCount, 2)
        XCTAssertEqual(PoseIntent.posture.maxRequestsPerPhoto, 3)
        XCTAssertEqual(PoseIntent.arrange.maxRequestsPerPhoto, 3)
        XCTAssertEqual(PoseIntent.redesign.maxRequestsPerPhoto, 5)
        XCTAssertEqual(PoseIntent.candidateCountByIntent, [.posture: 1, .arrange: 1, .redesign: 2])
        XCTAssertEqual(PoseIntent.maxRequestsPerPhotoByIntent, [.posture: 3, .arrange: 3, .redesign: 5])

        let forbiddenTerms = [
            "AI", "VLM", "JSON", "Schema", "Prompt", "ControlNet",
            "Vision", "API", "肩膊以下", "瘦身", "美顏"
        ]
        for intent in PoseIntent.allCases {
            XCTAssertEqual(intent.id, intent.rawValue)
            XCTAssertFalse(intent.systemImageName.isEmpty)
            XCTAssertFalse(intent.subtitle.isEmpty)
            XCTAssertEqual(
                intent.maxRequestsPerPhoto,
                PoseIntent.planningRequestsPerPhoto + intent.candidateCount * 2
            )
            for term in forbiddenTerms {
                XCTAssertFalse(
                    intent.subtitle.localizedCaseInsensitiveContains(term),
                    "\(intent.rawValue) 短說明不應出現「\(term)」：\(intent.subtitle)"
                )
            }
        }
    }

    func testDefaultsActivePoseIntentHasAnyEnabledAndFingerprintComponent() {
        let def = EnhancementOptions.default
        XCTAssertFalse(def.quality)
        XCTAssertFalse(def.expand)
        XCTAssertTrue(def.pose)
        XCTAssertEqual(def.poseIntent, .posture)
        XCTAssertEqual(def.activePoseIntent, .posture)
        XCTAssertTrue(def.hasAnyEnabled)

        let allOff = EnhancementOptions.allOff
        XCTAssertFalse(allOff.quality)
        XCTAssertFalse(allOff.expand)
        XCTAssertFalse(allOff.pose)
        XCTAssertEqual(allOff.poseIntent, .posture)
        XCTAssertNil(allOff.activePoseIntent)
        XCTAssertFalse(allOff.hasAnyEnabled)

        let arrange = EnhancementOptions(quality: true, expand: false, pose: true, poseIntent: .arrange)
        let redesign = EnhancementOptions(quality: false, expand: true, pose: true, poseIntent: .redesign)
        let disabledRedesign = EnhancementOptions(quality: true, expand: true, pose: false, poseIntent: .redesign)

        XCTAssertEqual(arrange.activePoseIntent, .arrange)
        XCTAssertTrue(arrange.hasAnyEnabled)
        XCTAssertEqual(redesign.activePoseIntent, .redesign)
        XCTAssertTrue(redesign.hasAnyEnabled)
        XCTAssertNil(disabledRedesign.activePoseIntent)
        XCTAssertFalse(disabledRedesign.hasAnyEnabled)
        XCTAssertEqual(disabledRedesign.poseIntent, .redesign)

        // fingerprintComponent 反映意圖（關閉時一律為 none），並忽略休眠中的 quality/expand
        XCTAssertTrue(def.fingerprintComponent.contains("intent=posture"))
        XCTAssertTrue(arrange.fingerprintComponent.contains("intent=arrange"))
        XCTAssertTrue(redesign.fingerprintComponent.contains("intent=redesign"))
        XCTAssertTrue(disabledRedesign.fingerprintComponent.contains("intent=none"))
        XCTAssertEqual(disabledRedesign.fingerprintComponent, allOff.fingerprintComponent)
        XCTAssertNotEqual(def.fingerprintComponent, arrange.fingerprintComponent)
        XCTAssertNotEqual(arrange.fingerprintComponent, redesign.fingerprintComponent)
        XCTAssertNotEqual(def.fingerprintComponent, disabledRedesign.fingerprintComponent)
    }

    func testLegacyJSONDecodingMapsAllPoseStyleCombinationsToPostureAndPreservesDisabledState() throws {
        let legacyEnabledCombinations = [
            #"{"quality":false,"expand":false,"pose":true,"poseStyles":["posture"]}"#,
            #"{"quality":false,"expand":false,"pose":true,"poseStyles":["arrange"]}"#,
            #"{"quality":false,"expand":false,"pose":true,"poseStyles":["slim"]}"#,
            #"{"quality":false,"expand":false,"pose":true,"poseStyles":["sculpt"]}"#,
            #"{"quality":true,"expand":true,"pose":true,"poseStyles":["slim","sculpt","arrange","posture"]}"#,
            #"{"quality":false,"expand":false,"pose":true,"poseStyles":[]}"#,
            #"{"quality":false,"expand":false,"pose":true}"#
        ]

        for json in legacyEnabledCombinations {
            let decoded = try JSONDecoder().decode(EnhancementOptions.self, from: Data(json.utf8))
            XCTAssertTrue(decoded.pose, "應保留 pose=true：\(json)")
            XCTAssertEqual(decoded.poseIntent, .posture, "舊版設定絕不可升級至較高檔位：\(json)")
            XCTAssertEqual(decoded.activePoseIntent, .posture, "啟用中應回傳 .posture：\(json)")
            XCTAssertEqual(decoded.poseStyles, [.posture], "舊版設定解碼應正規化為 [.posture]：\(json)")
            XCTAssertEqual(decoded.activePoseStyles, [.posture], "舊版設定有效樣式應為 [.posture]：\(json)")
            XCTAssertEqual(decoded.orderedSteps, [.pose([.posture])], "舊版設定展開步驟應為 [.pose([.posture])]：\(json)")
            XCTAssertTrue(decoded.hasAnyEnabled)

            let reEncoded = try JSONEncoder().encode(decoded)
            let reopened = try JSONDecoder().decode(EnhancementOptions.self, from: reEncoded)
            XCTAssertEqual(reopened.orderedSteps, [.pose([.posture])])
            XCTAssertEqual(reopened.fingerprintComponent, decoded.fingerprintComponent)
        }

        let legacyDisabledCases = [
            #"{"quality":true,"expand":false,"pose":false,"poseStyles":["arrange","sculpt"]}"#,
            #"{"quality":false,"expand":true,"pose":false,"poseStyles":["slim"]}"#,
            #"{"quality":true,"expand":true,"pose":false,"poseStyles":[]}"#,
            #"{"quality":true,"expand":true,"pose":false}"#,
            #"{"quality":false,"expand":false,"pose":false}"#
        ]

        for json in legacyDisabledCases {
            let decoded = try JSONDecoder().decode(EnhancementOptions.self, from: Data(json.utf8))
            XCTAssertFalse(decoded.pose, "舊關閉或只開高清／擴圖不可復活：\(json)")
            XCTAssertEqual(decoded.poseIntent, .posture)
            XCTAssertNil(decoded.activePoseIntent)
            XCTAssertEqual(decoded.poseStyles, [.posture])
            XCTAssertTrue(decoded.activePoseStyles.isEmpty)
            XCTAssertTrue(decoded.orderedSteps.isEmpty)
            XCTAssertFalse(decoded.hasAnyEnabled)
        }

        // 明確指定各合法 poseIntent 字串（即使省略舊鍵 quality/expand/poseStyles）皆正確解碼，且 pose=false 不可復活
        for intent in PoseIntent.allCases {
            let explicitJSON = Data(#"{"pose":true,"poseIntent":"\#(intent.rawValue)"}"#.utf8)
            let decodedExplicit = try JSONDecoder().decode(EnhancementOptions.self, from: explicitJSON)
            XCTAssertTrue(decodedExplicit.pose)
            XCTAssertEqual(decodedExplicit.poseIntent, intent)
            XCTAssertEqual(decodedExplicit.activePoseIntent, intent)

            let disabledExplicitJSON = Data(#"{"quality":true,"expand":true,"pose":false,"poseIntent":"\#(intent.rawValue)"}"#.utf8)
            let decodedDisabledExplicit = try JSONDecoder().decode(EnhancementOptions.self, from: disabledExplicitJSON)
            XCTAssertFalse(decodedDisabledExplicit.pose)
            XCTAssertEqual(decodedDisabledExplicit.poseIntent, intent)
            XCTAssertNil(decodedDisabledExplicit.activePoseIntent)
            XCTAssertFalse(decodedDisabledExplicit.hasAnyEnabled)
        }

        // 不明、空字串或空值的 poseIntent 必須回落 .posture 並正規化 poseStyles，且不可拋出錯誤
        for invalidIntent in ["ultra_future_mode", ""] {
            let unknownIntentJSON = Data(
                #"{"quality":false,"expand":false,"pose":true,"poseStyles":["arrange"],"poseIntent":"\#(invalidIntent)"}"#.utf8
            )
            let decodedUnknown = try JSONDecoder().decode(EnhancementOptions.self, from: unknownIntentJSON)
            XCTAssertTrue(decodedUnknown.pose)
            XCTAssertEqual(decodedUnknown.poseIntent, .posture)
            XCTAssertEqual(decodedUnknown.poseStyles, [.posture])
            XCTAssertEqual(decodedUnknown.orderedSteps, [.pose([.posture])])
        }

        let nullIntentJSON = Data(
            #"{"quality":false,"expand":false,"pose":false,"poseIntent":null}"#.utf8
        )
        let decodedNull = try JSONDecoder().decode(EnhancementOptions.self, from: nullIntentJSON)
        XCTAssertFalse(decodedNull.pose)
        XCTAssertEqual(decodedNull.poseIntent, .posture)
        XCTAssertEqual(decodedNull.poseStyles, [.posture])
        XCTAssertTrue(decodedNull.orderedSteps.isEmpty)
    }

    func testEncodingWritesPoseIntentAndLegacyCompatibleKeysWithPostureStylesAndRoundTrips() throws {
        struct LegacyAppOptions: Decodable, Equatable {
            let quality: Bool
            let expand: Bool
            let pose: Bool
            let poseStyles: [String]
        }

        let styleCases: [(styles: Set<PoseStyle>, expectedJSON: [String])] = [
            ([.posture], ["posture"]),
            ([.slim, .arrange], ["arrange", "slim"])
        ]

        for intent in PoseIntent.allCases {
            for poseEnabled in [true, false] {
                for styleCase in styleCases {
                    let original = EnhancementOptions(
                        quality: true,
                        expand: false,
                        pose: poseEnabled,
                        poseStyles: styleCase.styles,
                        poseIntent: intent
                    )
                    let encoded = try JSONEncoder().encode(original)
                    let rawObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])

                    XCTAssertEqual(rawObj["quality"] as? Bool, true)
                    XCTAssertEqual(rawObj["expand"] as? Bool, false)
                    XCTAssertEqual(rawObj["pose"] as? Bool, poseEnabled)
                    XCTAssertEqual(rawObj["poseIntent"] as? String, intent.rawValue)
                    XCTAssertEqual(rawObj["poseStyles"] as? [String], styleCase.expectedJSON)

                    // 舊版 App（只讀 quality/expand/pose/poseStyles）可正常解碼
                    let legacyDecoded = try JSONDecoder().decode(LegacyAppOptions.self, from: encoded)
                    XCTAssertEqual(
                        legacyDecoded,
                        LegacyAppOptions(
                            quality: true,
                            expand: false,
                            pose: poseEnabled,
                            poseStyles: styleCase.expectedJSON
                        )
                    )

                    // 新版 App 解碼保留 poseIntent、開關狀態與目前尚未退役前的 poseStyles，且往返完全一致
                    let decoded = try JSONDecoder().decode(EnhancementOptions.self, from: encoded)
                    XCTAssertEqual(decoded, original)

                    let reEncoded = try JSONEncoder().encode(decoded)
                    let roundTripped = try JSONDecoder().decode(EnhancementOptions.self, from: reEncoded)
                    XCTAssertEqual(roundTripped, original)
                }
            }
        }
    }
}
