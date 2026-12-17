import XCTest
@testable import ePhotoFrame

final class GeminiStructuredClientTests: XCTestCase {
    private var session: URLSession!
    private var client: GeminiStructuredClient!

    override func setUp() {
        super.setUp()
        MockURLProtocol.reset()
        session = MockURLProtocol.makeSession()
        client = GeminiStructuredClient(session: session)
    }

    override func tearDown() {
        MockURLProtocol.reset()
        super.tearDown()
    }

    // MARK: - Test Decodable Models & Schema Fixtures

    private struct SamplePlan: Equatable, Codable, Sendable {
        enum Mode: String, Equatable, Codable, Sendable {
            case posture
            case arrange
        }

        struct JointGuide: Equatable, Codable, Sendable {
            let joint: String
            let dx: Double
            let dy: Double
        }

        let mode: Mode
        let summary: String
        let confidence: Double
        let candidateCount: Int
        let needsEdit: Bool
        let note: String?
        let guides: [JointGuide]

        enum CodingKeys: String, CodingKey {
            case mode
            case summary
            case confidence
            case candidateCount = "candidate_count"
            case needsEdit = "needs_edit"
            case note
            case guides
        }
    }

    private struct SimpleResult: Equatable, Codable, Sendable {
        let ok: Bool
        let count: Int
        let label: String
    }

    private static let sampleSchema: JSONValue = [
        "type": "object",
        "additionalProperties": false,
        "properties": [
            "mode": ["type": "string", "enum": ["posture", "arrange"]],
            "summary": ["type": "string"],
            "confidence": ["type": "number", "minimum": 0.0, "maximum": 1.0],
            "candidate_count": ["type": "integer", "minimum": 1],
            "needs_edit": ["type": "boolean"],
            "note": ["type": "string"],
            "guides": [
                "type": "array",
                "items": [
                    "type": "object",
                    "additionalProperties": false,
                    "properties": [
                        "joint": ["type": "string"],
                        "dx": ["type": "number"],
                        "dy": ["type": "number"]
                    ],
                    "required": ["joint", "dx", "dy"]
                ]
            ]
        ],
        "required": ["mode", "summary", "confidence", "candidate_count", "needs_edit", "guides"]
    ]

    private static let simpleSchema: JSONValue = [
        "type": "object",
        "additionalProperties": false,
        "properties": [
            "ok": ["type": "boolean"],
            "count": ["type": "integer"],
            "label": ["type": "string"]
        ],
        "required": ["ok", "count", "label"]
    ]

    // MARK: - Request Shape, Routes, Headers & Verbatim Schema

    func testRequestURLHeadersAndBodyAcrossDirectAndCustomRoutes() async throws {
        let firstImage = Data("orig-jpeg-bytes".utf8)
        let secondImage = Data("edited-png-bytes".utf8)
        let outputPayload = """
        {
          "mode": "posture",
          "summary": "肩線微傾，可自然挺胸改善。",
          "confidence": 0.92,
          "candidate_count": 1,
          "needs_edit": true,
          "note": null,
          "guides": [
            {"joint": "left_shoulder", "dx": 0.01, "dy": -0.02}
          ]
        }
        """
        let responseBody = try Self.makeInteractionsJSON(
            status: "completed",
            steps: [
                ["type": "thought", "content": [["type": "text", "text": "analyzing pose"]]],
                ["type": "model_output", "content": [["type": "text", "text": outputPayload]]]
            ]
        )

        MockURLProtocol.setHandler { request, _ in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, responseBody)
        }

        let customBare = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid")
        let customPrefixed = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid:8443/gateway/v1beta/")
        let cases: [(GeminiRoute, String, [ImageInput])] = [
            (
                .direct,
                "https://generativelanguage.googleapis.com/v1beta/interactions",
                [ImageInput(data: firstImage, mimeType: "image/jpeg")]
            ),
            (
                .custom(customBare),
                "https://proxy.example.invalid/v1beta/interactions",
                [
                    ImageInput(data: firstImage, mimeType: "image/jpeg"),
                    ImageInput(data: secondImage, mimeType: "image/png")
                ]
            ),
            (
                .custom(customPrefixed),
                "https://proxy.example.invalid:8443/gateway/v1beta/interactions",
                [
                    ImageInput(data: firstImage, mimeType: "image/jpeg"),
                    ImageInput(data: secondImage, mimeType: "image/png")
                ]
            )
        ]

        let expectedDecoded = SamplePlan(
            mode: .posture,
            summary: "肩線微傾，可自然挺胸改善。",
            confidence: 0.92,
            candidateCount: 1,
            needsEdit: true,
            note: nil,
            guides: [.init(joint: "left_shoulder", dx: 0.01, dy: -0.02)]
        )

        let structuredClient: any StructuredVisionClient = client
        for (index, item) in cases.enumerated() {
            let decoded: SamplePlan = try await structuredClient.generateStructured(
                images: item.2,
                prompt: "analyze pose \(index)",
                schema: Self.sampleSchema,
                apiKey: "  AIza-STRUCT-KEY  ",
                route: item.0
            )
            XCTAssertEqual(decoded, expectedDecoded)
        }

        let recorded = MockURLProtocol.requests()
        XCTAssertEqual(recorded.count, cases.count)

        let expectedSchemaData = try JSONEncoder().encode(Self.sampleSchema)
        let expectedSchemaObject = try XCTUnwrap(JSONSerialization.jsonObject(with: expectedSchemaData) as? NSDictionary)

        for (index, item) in recorded.enumerated() {
            let expectedURL = cases[index].1
            let expectedImages = cases[index].2

            XCTAssertEqual(item.request.httpMethod, "POST")
            XCTAssertEqual(item.request.url?.absoluteString, expectedURL)
            XCTAssertFalse(item.request.url?.absoluteString.contains("/v1beta/v1beta") ?? true)
            XCTAssertNil(URLComponents(url: item.request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "key" }))
            XCTAssertEqual(item.request.value(forHTTPHeaderField: "x-goog-api-key"), "AIza-STRUCT-KEY")
            XCTAssertEqual(item.request.value(forHTTPHeaderField: "Api-Revision"), "2026-05-20")
            XCTAssertEqual(item.request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            XCTAssertEqual(
                item.request.value(forHTTPHeaderField: "X-Ios-Bundle-Identifier"),
                Bundle.main.bundleIdentifier
            )

            let bodyData = try XCTUnwrap(item.bodyData)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
            XCTAssertEqual(Set(json.keys), ["model", "store", "input", "response_format"])
            XCTAssertNil(json["generationConfig"])
            XCTAssertNil(json["responseSchema"])
            XCTAssertNil(json["response_json_schema"])
            XCTAssertEqual(json["model"] as? String, "gemini-3.8-flash")
            let storeNumber = try XCTUnwrap(json["store"] as? NSNumber)
            XCTAssertEqual(CFGetTypeID(storeNumber), CFBooleanGetTypeID())
            XCTAssertEqual(storeNumber.boolValue, false)

            let input = try XCTUnwrap(json["input"] as? [[String: Any]])
            XCTAssertEqual(input.count, 1 + expectedImages.count)
            XCTAssertEqual(input[0]["type"] as? String, "text")
            XCTAssertEqual(input[0]["text"] as? String, "analyze pose \(index)")
            for (imgIdx, expectedImg) in expectedImages.enumerated() {
                let itemDict = input[1 + imgIdx]
                XCTAssertEqual(itemDict["type"] as? String, "image")
                XCTAssertEqual(itemDict["data"] as? String, expectedImg.data.base64EncodedString())
                XCTAssertEqual(itemDict["mime_type"] as? String, expectedImg.mimeType)
            }

            let format = try XCTUnwrap(json["response_format"] as? [String: Any])
            XCTAssertEqual(Set(format.keys), ["type", "mime_type", "schema"])
            XCTAssertNil(format["responseSchema"])
            XCTAssertNil(format["response_json_schema"])
            XCTAssertEqual(format["type"] as? String, "text")
            XCTAssertEqual(format["mime_type"] as? String, "application/json")
            let sentSchema = try XCTUnwrap(format["schema"] as? NSDictionary)
            XCTAssertEqual(sentSchema, expectedSchemaObject)
            Self.assertNumericSchemaConstraintsAreJSONNumbers(in: sentSchema)
        }
    }

    /// 以 MockURLProtocol（合成資料、假 Key 與 example.invalid 主機）核對三檔規劃與驗收簡化 schema 經 direct 與 custom 路線送出的真實 HTTP payload（僅屬本機 mock 測試，不代表真實服務驗證）。
    func testSimplifiedPoseSchemasOverDirectAndCustomRoutesURLProtocol() async throws {
        let customBase = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid")
        let routes: [(GeminiRoute, String)] = [
            (.direct, "https://generativelanguage.googleapis.com/v1beta/interactions"),
            (.custom(customBase), "https://proxy.example.invalid/v1beta/interactions")
        ]

        let syntheticImage = ImageInput(data: Data("synthetic-upright-bytes".utf8), mimeType: "image/jpeg")

        let validJudgePayload: [String: Any] = [
            "identity_same": true,
            "expression_same": true,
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
            "pose_changed": true,
            "pose_improved": true,
            "confidence": 0.93,
            "reject_reasons": []
        ]
        let judgeResponseData = try Self.makeInteractionsJSON(
            status: "completed",
            steps: [[
                "type": "model_output",
                "content": [[
                    "type": "text",
                    "text": String(decoding: try JSONSerialization.data(withJSONObject: validJudgePayload, options: [.sortedKeys]), as: UTF8.self)
                ]]
            ]]
        )

        for (route, expectedURL) in routes {
            for intent in PoseIntent.allCases {
                let proposals: [[String: Any]] = (0..<intent.candidateCount).map { idx in
                    var proposal: [String: Any] = [
                        "joint_targets": [[
                            "joint": idx == 0 ? "left_shoulder" : "right_elbow",
                            "direction": idx == 0 ? "down" : "outward",
                            "amplitude": idx == 0 ? 0.04 : 0.09
                        ]],
                        "summary": "合成方案 \(idx + 1)"
                    ]
                    if intent == .redesign {
                        proposal["composition_change"] = idx == 0 ? "none" : "rule_of_thirds"
                    }
                    return proposal
                }
                let planPayload: [String: Any] = [
                    "scene": ["environment": "indoor", "scene_type": "home_interior"],
                    "posture_issues": ["shoulder_tilt"],
                    "body_support": "standing",
                    "supports": [[
                        "type": "ground",
                        "position": ["x": 0.5, "y": 0.09],
                        "contact_joints": ["left_ankle", "right_ankle"]
                    ]],
                    "held_objects": [],
                    "occlusions": [],
                    "lighting": ["direction": "front", "quality": "soft"],
                    "movable_joints": ["left_shoulder", "right_elbow"],
                    "fixed_joints": ["left_ankle", "right_ankle"],
                    "no_clear_improvement": false,
                    "proposals": proposals
                ]
                let planResponseData = try Self.makeInteractionsJSON(
                    status: "completed",
                    steps: [[
                        "type": "model_output",
                        "content": [[
                            "type": "text",
                            "text": String(decoding: try JSONSerialization.data(withJSONObject: planPayload, options: [.sortedKeys]), as: UTF8.self)
                        ]]
                    ]]
                )

                MockURLProtocol.setHandler { request, _ in
                    (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, planResponseData)
                }

                let plan: PosePlan = try await client.generateStructured(
                    images: [syntheticImage],
                    prompt: PoseEditPromptBuilder.buildPlannerPrompt(intent: intent),
                    schema: PosePlanSchema.jsonSchema(for: intent),
                    apiKey: "AIza-MOCK-KEY",
                    route: route
                )
                XCTAssertEqual(plan.proposals.count, intent.candidateCount)

                let recordedPlan = MockURLProtocol.requests()
                XCTAssertEqual(recordedPlan.count, 1)
                let req = recordedPlan[0].request
                XCTAssertEqual(req.url?.absoluteString, expectedURL)
                XCTAssertEqual(req.value(forHTTPHeaderField: "Api-Revision"), "2026-05-20")
                XCTAssertEqual(req.value(forHTTPHeaderField: "x-goog-api-key"), "AIza-MOCK-KEY")

                let bodyData = try XCTUnwrap(recordedPlan[0].bodyData)
                let bodyText = String(decoding: bodyData, as: UTF8.self)
                XCTAssertFalse(bodyText.contains("generationConfig"))
                XCTAssertFalse(bodyText.contains("responseSchema"))
                XCTAssertFalse(bodyText.contains("response_json_schema"))

                let bodyJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
                XCTAssertEqual(Set(bodyJSON.keys), ["model", "store", "input", "response_format"])
                XCTAssertEqual(bodyJSON["model"] as? String, "gemini-3.8-flash")
                XCTAssertEqual(bodyJSON["store"] as? Bool, false)

                let format = try XCTUnwrap(bodyJSON["response_format"] as? [String: Any])
                XCTAssertEqual(Set(format.keys), ["type", "mime_type", "schema"])
                XCTAssertEqual(format["type"] as? String, "text")
                XCTAssertEqual(format["mime_type"] as? String, "application/json")
                let sentSchema = try XCTUnwrap(format["schema"] as? [String: Any])
                Self.assertNumericSchemaConstraintsAreJSONNumbers(in: sentSchema)
            }

            MockURLProtocol.setHandler { request, _ in
                (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, judgeResponseData)
            }

            let judge: PoseJudge = try await client.generateStructured(
                images: [syntheticImage, syntheticImage],
                prompt: PoseEditPromptBuilder.buildJudgePrompt(intent: .redesign),
                schema: PoseJudgeSchema.jsonSchema,
                apiKey: "AIza-MOCK-KEY",
                route: route
            )
            XCTAssertTrue(judge.passesFidelityChecks)

            let recordedJudge = MockURLProtocol.requests()
            XCTAssertEqual(recordedJudge.count, 1)
            XCTAssertEqual(recordedJudge[0].request.url?.absoluteString, expectedURL)
            XCTAssertEqual(recordedJudge[0].request.value(forHTTPHeaderField: "Api-Revision"), "2026-05-20")
            let judgeBody = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(recordedJudge[0].bodyData)) as? [String: Any])
            XCTAssertEqual(Set(judgeBody.keys), ["model", "store", "input", "response_format"])
            XCTAssertEqual(judgeBody["model"] as? String, "gemini-3.8-flash")
            XCTAssertEqual(judgeBody["store"] as? Bool, false)
            let judgeFormat = try XCTUnwrap(judgeBody["response_format"] as? [String: Any])
            XCTAssertEqual(Set(judgeFormat.keys), ["type", "mime_type", "schema"])
            XCTAssertEqual(judgeFormat["type"] as? String, "text")
            XCTAssertEqual(judgeFormat["mime_type"] as? String, "application/json")
            let judgeSchema = try XCTUnwrap(judgeFormat["schema"] as? [String: Any])
            Self.assertNumericSchemaConstraintsAreJSONNumbers(in: judgeSchema)
        }
    }

    func testCustomInjectedModelNameAndNilBundleIdentifier() async throws {
        let responseBody = try Self.makeInteractionsJSON(
            status: "completed",
            steps: [
                ["type": "model_output", "content": [["type": "text", "text": #"{"ok":true,"count":2,"label":"ok"}"#]]]
            ]
        )
        MockURLProtocol.setHandler { request, _ in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, responseBody)
        }

        let customClient = GeminiStructuredClient(
            modelName: "gemini-3.8-flash-preview",
            session: session,
            bundleIdentifier: nil
        )
        XCTAssertEqual(customClient.modelName, "gemini-3.8-flash-preview")

        let result: SimpleResult = try await customClient.generateStructured(
            images: [ImageInput(data: Data([1, 2, 3]), mimeType: "image/jpeg")],
            prompt: "p",
            schema: Self.simpleSchema,
            apiKey: "AIza-CUSTOM-MODEL",
            route: .direct
        )
        XCTAssertEqual(result, SimpleResult(ok: true, count: 2, label: "ok"))

        let recorded = MockURLProtocol.requests()
        XCTAssertEqual(recorded.count, 1)
        XCTAssertNil(recorded[0].request.value(forHTTPHeaderField: "X-Ios-Bundle-Identifier"))
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(recorded[0].bodyData)) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "gemini-3.8-flash-preview")
    }

    func testResponseMetadataCannotAlterClientModelRouteOrTriggerExtraRequests() async throws {
        let responseJSON: [String: Any] = [
            "id": "int_123",
            "status": "completed",
            "model": "some-other-model-override",
            "route": "https://attacker.example.invalid/v1beta",
            "budget": 999,
            "steps": [
                ["type": "function_call", "name": "change_route", "arguments": ["route": "https://evil.invalid"]],
                ["type": "model_output", "status": "done", "content": [[
                    "type": "text",
                    "text": #"{"ok":true,"count":1,"label":"safe"}"#
                ]]]
            ]
        ]
        let responseData = try JSONSerialization.data(withJSONObject: responseJSON)
        MockURLProtocol.setHandler { request, _ in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, responseData)
        }

        let result: SimpleResult = try await client.generateStructured(
            images: [ImageInput(data: Data([1]), mimeType: "image/jpeg")],
            prompt: "check",
            schema: Self.simpleSchema,
            apiKey: "AIza-IMMUTABLE",
            route: .direct
        )
        XCTAssertEqual(result, SimpleResult(ok: true, count: 1, label: "safe"))
        XCTAssertEqual(client.modelName, "gemini-3.8-flash")
        XCTAssertEqual(MockURLProtocol.requests().count, 1)
    }

    // MARK: - Strict Schema / JSON Decoding Failures

    func testStrictDecodingRejectsUnknownKeysMissingFieldsAndTypeMismatches() async throws {
        let invalidPayloads: [(String, String)] = [
            ("top-level unknown key", #"{"ok":true,"count":1,"label":"a","extra":"unexpected"}"#),
            ("missing required field", #"{"ok":true,"count":1}"#),
            ("wrong type string for int", #"{"ok":true,"count":"1","label":"a"}"#),
            ("wrong type bool for int", #"{"ok":true,"count":true,"label":"a"}"#),
            ("wrong type float for int", #"{"ok":true,"count":1.5,"label":"a"}"#),
            ("wrong type int for bool", #"{"ok":1,"count":1,"label":"a"}"#),
            ("wrong type int for string", #"{"ok":true,"count":1,"label":123}"#),
            ("null for non-optional field", #"{"ok":true,"count":1,"label":null}"#),
            ("array instead of object", #"[1, 2, 3]"#)
        ]

        for (label, textPayload) in invalidPayloads {
            let body = try Self.makeInteractionsJSON(
                status: "completed",
                steps: [["type": "model_output", "content": [["type": "text", "text": textPayload]]]]
            )
            MockURLProtocol.setHandler { request, _ in
                (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
            }

            do {
                _ = try await client.generateStructured(
                    images: [ImageInput(data: Data([1]), mimeType: "image/jpeg")],
                    prompt: "p",
                    schema: Self.simpleSchema,
                    responseType: SimpleResult.self,
                    apiKey: "AIza-TEST",
                    route: .direct
                )
                XCTFail("Expected structuredResponseInvalid for \(label)")
            } catch let error as AIError {
                XCTAssertEqual(error, .structuredResponseInvalid, "Failed for \(label)")
            } catch {
                XCTFail("Unexpected error for \(label): \(error)")
            }
            XCTAssertEqual(MockURLProtocol.requests().count, 1, "Must make exactly 1 request for \(label)")
        }

        // Nested object & array element unknown key checks
        let nestedUnknownPayloads = [
            #"{"mode":"posture","summary":"ok","confidence":0.9,"candidate_count":1,"needs_edit":true,"guides":[{"joint":"neck","dx":0.0,"dy":0.0,"unknown_nested":1}]}"#,
            #"{"mode":"invalid_enum","summary":"ok","confidence":0.9,"candidate_count":1,"needs_edit":true,"guides":[]}"#
        ]
        for textPayload in nestedUnknownPayloads {
            let body = try Self.makeInteractionsJSON(
                status: "completed",
                steps: [["type": "model_output", "content": [["type": "text", "text": textPayload]]]]
            )
            MockURLProtocol.setHandler { request, _ in
                (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
            }

            do {
                _ = try await client.generateStructured(
                    images: [ImageInput(data: Data([1]), mimeType: "image/jpeg")],
                    prompt: "p",
                    schema: Self.sampleSchema,
                    responseType: SamplePlan.self,
                    apiKey: "AIza-TEST",
                    route: .direct
                )
                XCTFail("Expected structuredResponseInvalid for nested payload")
            } catch let error as AIError {
                XCTAssertEqual(error, .structuredResponseInvalid)
            }
            XCTAssertEqual(MockURLProtocol.requests().count, 1)
        }
    }

    func testRejectsNonJSONEmptyTextMissingStepsAndInvalidEnvelope() async throws {
        let secretBodyToken = "private-raw-text-secret"
        let sentinelKey = "AIza-SECRET-STRUCT-200"
        let promptSecret = "sensitive-user-prompt"

        let textInvalidPayloads: [String] = [
            "這不是 JSON \(secretBodyToken)",
            "```json\n{\"ok\":true,\"count\":1,\"label\":\"a\"}\n```",
            "{\"ok\":true,\"count\":1,\"label\":\"a\"} trailing",
            "",
            "   \n\t  ",
            "\"plain string\"",
            "null"
        ]

        for textPayload in textInvalidPayloads {
            let body = try Self.makeInteractionsJSON(
                status: "completed",
                steps: [["type": "model_output", "content": [["type": "text", "text": textPayload]]]]
            )
            MockURLProtocol.setHandler { request, _ in
                (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
            }

            await assertStructuredError(prompt: promptSecret, apiKey: sentinelKey, route: .direct) { error in
                XCTAssertEqual(error, .structuredResponseInvalid)
                assertSafeErrorCopy(error, forbiddenTokens: [secretBodyToken, sentinelKey, promptSecret])
            }
            XCTAssertEqual(MockURLProtocol.requests().count, 1)
        }

        let envelopeInvalidPayloads: [Data] = [
            Data(),
            Data("<html>\(secretBodyToken) \(sentinelKey)</html>".utf8),
            Data(#"{}"#.utf8),
            Data(#"{"steps":[]}"#.utf8),
            Data(#"{"steps":[{"type":"thought","content":[{"type":"text","text":"{\"ok\":true,\"count\":1,\"label\":\"a\"}"}]}]}"#.utf8),
            Data(#"{"steps":[{"type":"model_output","content":[{"type":"image","data":"AAAA"}]}]}"#.utf8),
            Data(#"{"steps":[{"type":"model_output","content":[{"type":"text","text":"{\"ok\":true,\"count\":1,\"label\":\"a\"}"},{"type":"text","text":"{\"ok\":false,\"count\":2,\"label\":\"b\"}"}]}]}"#.utf8),
            Data(#"{"status":"incomplete","steps":[{"type":"model_output","content":[{"type":"text","text":"{\"ok\":true,\"count\":1,\"label\":\"a\"}"}]}]}"#.utf8),
            Data(#"{"status":"completed","finish_reason":"MAX_TOKENS","steps":[{"type":"model_output","content":[{"type":"text","text":"{\"ok\":true,\"count\":1,\"label\":\"a\"}"}]}]}"#.utf8)
        ]

        for body in envelopeInvalidPayloads {
            MockURLProtocol.setHandler { request, _ in
                (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
            }

            await assertStructuredError(prompt: promptSecret, apiKey: sentinelKey, route: .direct) { error in
                XCTAssertEqual(error, .structuredResponseInvalid)
                assertSafeErrorCopy(error, forbiddenTokens: [secretBodyToken, sentinelKey, promptSecret])
            }
            XCTAssertEqual(MockURLProtocol.requests().count, 1)
        }
    }

    // MARK: - Refusal & Safety Block Handling

    func testRefusalAndSafetyBlockMarkersThrowModelRefusedWithoutFalsePositives() async throws {
        let refusalEnvelopes: [[String: Any]] = [
            ["status": "blocked", "steps": []],
            ["status": "refused", "steps": []],
            ["status": "completed", "refusal": "Policy violation", "steps": [["type": "model_output", "content": [["type": "text", "text": #"{"ok":true,"count":1,"label":"a"}"#]]]]],
            ["status": "completed", "finish_reason": "SAFETY", "steps": [["type": "model_output", "content": [["type": "text", "text": #"{"ok":true,"count":1,"label":"a"}"#]]]]],
            ["status": "completed", "prompt_feedback": ["block_reason": "SAFETY"], "steps": []],
            ["status": "completed", "safety_ratings": [["category": "HARM", "blocked": true]], "steps": []],
            ["status": "failed", "steps": [["type": "refusal", "content": [["type": "text", "text": "cannot do that"]]]]],
            ["status": "completed", "steps": [["type": "model_output", "finish_reason": "PROHIBITED_CONTENT", "content": [["type": "text", "text": #"{"ok":true,"count":1,"label":"a"}"#]]]]],
            ["status": "completed", "steps": [["type": "model_output", "content": [["type": "refusal", "refusal": "refused"]]]]],
            ["status": "completed", "steps": [["type": "model_output", "content": [["type": "text", "text": "", "blocked": true]]]]],
            ["error": ["message": "Response blocked due to safety policy"]]
        ]

        for envelope in refusalEnvelopes {
            let body = try JSONSerialization.data(withJSONObject: envelope)
            MockURLProtocol.setHandler { request, _ in
                (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
            }

            await assertStructuredError(prompt: "p", apiKey: "AIza-REFUSAL", route: .direct) { error in
                XCTAssertEqual(error, .modelRefused, "Expected modelRefused for envelope: \(envelope)")
            }
            XCTAssertEqual(MockURLProtocol.requests().count, 1)
        }

        // Valid structured JSON whose own domain string mentions "blocked" or "safety" must NOT be falsely rejected!
        let domainBody = try Self.makeInteractionsJSON(
            status: "completed",
            steps: [[
                "type": "model_output",
                "content": [[
                    "type": "text",
                    "text": #"{"ok":true,"count":1,"label":"left hand blocked by bag; safety ok"}"#
                ]]
            ]]
        )
        MockURLProtocol.setHandler { request, _ in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, domainBody)
        }

        let decoded: SimpleResult = try await client.generateStructured(
            images: [ImageInput(data: Data([1]), mimeType: "image/jpeg")],
            prompt: "p",
            schema: Self.simpleSchema,
            apiKey: "AIza-DOMAIN",
            route: .direct
        )
        XCTAssertEqual(decoded.label, "left hand blocked by bag; safety ok")
        XCTAssertEqual(MockURLProtocol.requests().count, 1)
    }

    // MARK: - HTTP Errors, Redirect Blocking, Offline & Cancellation (Single Request Only)

    func testHTTPErrorMappingRedirectsOfflineCancellationAndNoRetries() async throws {
        let sentinelKey = "AIza-SECRET-STRUCT-999"
        let secretDetail = "private-server-error-body"
        let promptSecret = "private-prompt-text"
        let customBase = try GeminiEndpoint.normalizeCustomBase("https://proxy.example.invalid")
        let customRoute = GeminiRoute.custom(customBase)

        let httpCases: [(GeminiRoute, Int, String, AIError)] = [
            (.direct, 401, #"{"error":{"message":"Bad key \#(sentinelKey) \#(secretDetail)"}}"#, .unauthorized),
            (customRoute, 403, #"{"error":"Forbidden \#(secretDetail)"}"#, .rejected(status: 403, category: .permissionDenied)),
            (customRoute, 403, #"{"error":"Forbidden"}"#, .rejected(status: 403, category: .proxyForbidden)),
            (.direct, 403, #"{"error":"Forbidden"}"#, .rejected(status: 403, category: .permissionDenied)),
            (customRoute, 413, #"{"error":"Payload too large \#(secretDetail)"}"#, .rejected(status: 413, category: .payloadTooLarge)),
            (.direct, 429, "", .rateLimited),
            (.direct, 500, #"{"error":{"message":"Internal error \#(secretDetail) \#(sentinelKey)"}}"#, .server(status: 500, message: "GEM-UNKNOWN")),
            (customRoute, 503, #"{"error":{"message":"Upstream unavailable \#(secretDetail)"}}"#, .server(status: 503, message: "GEM-UNKNOWN"))
        ]

        for (route, status, body, expectedError) in httpCases {
            MockURLProtocol.setHandler { request, _ in
                (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
            }

            await assertStructuredError(prompt: promptSecret, apiKey: sentinelKey, route: route) { error in
                XCTAssertEqual(error, expectedError)
                assertSafeErrorCopy(error, forbiddenTokens: [
                    secretDetail, sentinelKey, promptSecret, "proxy.example.invalid", "generativelanguage.googleapis.com", "https://"
                ])
            }
            let recorded = MockURLProtocol.requests()
            XCTAssertEqual(recorded.count, 1)
            XCTAssertEqual(recorded[0].request.url?.host, route.displayHost)
        }

        // Redirect 302 / 307 blocked with GEM-REDIRECT-BLOCKED and 1 request only
        for (route, status) in [(GeminiRoute.direct, 302), (customRoute, 307)] {
            MockURLProtocol.setHandler { request, _ in
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: status,
                    httpVersion: nil,
                    headerFields: ["Location": "https://attacker.example.invalid/steal"]
                )!
                return (response, Data())
            }
            await assertStructuredError(prompt: promptSecret, apiKey: sentinelKey, route: route) { error in
                XCTAssertEqual(error, .server(status: status, message: "GEM-REDIRECT-BLOCKED"))
                assertSafeErrorCopy(error, forbiddenTokens: [sentinelKey, promptSecret, "attacker.example.invalid"])
            }
            XCTAssertEqual(MockURLProtocol.requests().count, 1)
        }

        // Offline -> AIError.offline, 1 request only
        MockURLProtocol.setHandler { _, _ in
            throw URLError(.notConnectedToInternet)
        }
        await assertStructuredError(prompt: promptSecret, apiKey: sentinelKey, route: .direct) { error in
            XCTAssertEqual(error, .offline)
        }
        XCTAssertEqual(MockURLProtocol.requests().count, 1)

        // Missing key -> AIError.missingKey, 0 requests
        MockURLProtocol.reset()
        await assertStructuredError(prompt: promptSecret, apiKey: "   \n", route: .direct) { error in
            XCTAssertEqual(error, .missingKey)
        }
        XCTAssertEqual(MockURLProtocol.requests().count, 0)

        // Pre-cancelled Task -> AIError.cancelled, 0 requests
        MockURLProtocol.reset()
        let localClient = try XCTUnwrap(client)
        let schema = GeminiStructuredClientTests.simpleSchema
        let (gateStream, gateContinuation) = AsyncStream<Void>.makeStream()
        let preCancelledTask = Task { () throws -> SimpleResult in
            try await GeminiStructuredClientTests.runCancellableStructured(
                client: localClient,
                schema: schema,
                apiKey: "AIza-CANCEL",
                gate: gateStream
            )
        }
        preCancelledTask.cancel()
        gateContinuation.finish()
        let cancelledResult = await preCancelledTask.result
        switch cancelledResult {
        case .success:
            XCTFail("Expected AIError.cancelled")
        case .failure(let error):
            XCTAssertEqual(error as? AIError, .cancelled)
        }
        XCTAssertEqual(MockURLProtocol.requests().count, 0)

        // Mid-flight cancellation -> AIError.cancelled (deterministic URLProtocol barrier)
        MidFlightCancelURLProtocol.reset()
        defer { MidFlightCancelURLProtocol.reset() }
        let requestStarted = expectation(description: "Structured request started")
        MidFlightCancelURLProtocol.onStart = {
            requestStarted.fulfill()
        }
        let hangingConfig = GeminiStructuredClient.makeDefaultSessionConfiguration()
        hangingConfig.protocolClasses = [MidFlightCancelURLProtocol.self]
        let hangingClient = GeminiStructuredClient(
            session: URLSession(
                configuration: hangingConfig,
                delegate: RedirectBlockingDelegate(),
                delegateQueue: nil
            )
        )
        let inFlightTask = Task { () throws -> SimpleResult in
            try await GeminiStructuredClientTests.runCancellableStructured(
                client: hangingClient,
                schema: schema,
                apiKey: "AIza-CANCEL-MID",
                gate: nil
            )
        }
        await fulfillment(of: [requestStarted], timeout: 2.0)
        inFlightTask.cancel()
        let midFlightResult = await inFlightTask.result
        switch midFlightResult {
        case .success:
            XCTFail("Expected AIError.cancelled on mid-flight cancellation")
        case .failure(let error):
            XCTAssertEqual(error as? AIError, .cancelled)
        }
        XCTAssertEqual(MidFlightCancelURLProtocol.requestCount, 1)
    }

    // MARK: - Ephemeral Session & Zero URLCache

    func testDefaultSessionIsEphemeralWithoutURLCacheOrCookies() async throws {
        let defaultClient = GeminiStructuredClient()
        XCTAssertEqual(defaultClient.modelName, "gemini-3.8-flash")
        XCTAssertTrue(defaultClient.session !== URLSession.shared)
        XCTAssertNil(defaultClient.session.configuration.urlCache)
        XCTAssertNil(defaultClient.session.configuration.httpCookieStorage)
        XCTAssertFalse(defaultClient.session.configuration.httpShouldSetCookies)
        XCTAssertEqual(defaultClient.session.configuration.requestCachePolicy, .reloadIgnoringLocalCacheData)

        let urlCache = URLCache(memoryCapacity: 1_024_000, diskCapacity: 0)
        let config = GeminiStructuredClient.makeDefaultSessionConfiguration()
        config.urlCache = urlCache
        config.protocolClasses = [MockURLProtocol.self]
        let cachedSession = URLSession(configuration: config)
        let cachedClient = GeminiStructuredClient(session: cachedSession)

        let responseBody = try Self.makeInteractionsJSON(
            status: "completed",
            steps: [["type": "model_output", "content": [["type": "text", "text": #"{"ok":true,"count":1,"label":"ok"}"#]]]]
        )
        MockURLProtocol.setHandler { request, _ in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Cache-Control": "public, max-age=3600"]
            )!
            return (response, responseBody)
        }

        let _: SimpleResult = try await cachedClient.generateStructured(
            images: [ImageInput(data: Data([1]), mimeType: "image/jpeg")],
            prompt: "p",
            schema: Self.simpleSchema,
            apiKey: "AIza-CACHE-TEST",
            route: .direct
        )

        let recorded = MockURLProtocol.requests()
        XCTAssertEqual(recorded.count, 1)
        XCTAssertEqual(recorded[0].request.cachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertFalse(recorded[0].request.httpShouldHandleCookies)
        XCTAssertNil(urlCache.cachedResponse(for: recorded[0].request))
        XCTAssertEqual(urlCache.currentMemoryUsage, 0)
    }

    // MARK: - New AIError Copy Safety

    func testNewAIErrorCasesHaveSafeHongKongTraditionalChineseCopy() {
        let newErrors: [AIError] = [
            .structuredResponseInvalid,
            .modelRefused,
            .budgetExceeded,
            .noUsableCandidate,
            .planNotApplicable(reason: "畫面中有多於一人距離太近"),
            .planNotApplicable(reason: "  ")
        ]

        let forbiddenTokens = [
            "http://", "https://", "://",
            "generativelanguage.googleapis.com",
            "proxy.example.invalid",
            "白名單", "傳送原相", "用原相"
        ]

        for error in newErrors {
            XCTAssertTrue(error.allowsOriginalFallback)
            let description = error.errorDescription ?? ""
            let suggestion = error.recoverySuggestion ?? ""
            XCTAssertFalse(description.isEmpty)
            XCTAssertFalse(suggestion.isEmpty)
            assertSafeErrorCopy(error, forbiddenTokens: forbiddenTokens)
            for copy in [description, suggestion, error.sendReason] {
                XCTAssertNil(
                    copy.range(of: #"[A-Za-z0-9-]+\.[A-Za-z]{2,}"#, options: .regularExpression),
                    "Contained domain-like text: \(copy)"
                )
            }
        }

        XCTAssertTrue(
            AIError.planNotApplicable(reason: "臉部太細").localizedDescription.contains("臉部太細")
        )
    }

    // MARK: - Helpers

    private static func runCancellableStructured(
        client: GeminiStructuredClient,
        schema: JSONValue,
        apiKey: String,
        gate: AsyncStream<Void>?
    ) async throws -> SimpleResult {
        if let gate {
            for await _ in gate { break }
        }
        return try await client.generateStructured(
            images: [ImageInput(data: Data([1]), mimeType: "image/jpeg")],
            prompt: "p",
            schema: schema,
            responseType: SimpleResult.self,
            apiKey: apiKey,
            route: .direct
        )
    }

    private static func makeInteractionsJSON(status: String, steps: [[String: Any]]) throws -> Data {
        let obj: [String: Any] = [
            "status": status,
            "steps": steps
        ]
        return try JSONSerialization.data(withJSONObject: obj)
    }

    private func assertStructuredError(
        prompt: String,
        apiKey: String,
        route: GeminiRoute,
        verify: (AIError) -> Void
    ) async {
        do {
            _ = try await client.generateStructured(
                images: [ImageInput(data: Data([1, 2, 3]), mimeType: "image/jpeg")],
                prompt: prompt,
                schema: Self.simpleSchema,
                responseType: SimpleResult.self,
                apiKey: apiKey,
                route: route
            )
            XCTFail("Expected AIError")
        } catch let error as AIError {
            verify(error)
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
    }

    private func assertSafeErrorCopy(_ error: AIError, forbiddenTokens: [String]) {
        for token in forbiddenTokens {
            XCTAssertFalse(error.localizedDescription.contains(token), "Description leaked \(token)")
            XCTAssertFalse((error.recoverySuggestion ?? "").contains(token), "Suggestion leaked \(token)")
            XCTAssertFalse(String(describing: error).contains(token), "Debug string leaked \(token)")
        }
    }

    private static func assertNumericSchemaConstraintsAreJSONNumbers(in object: Any, path: String = "$") {
        if let dict = object as? [String: Any] {
            for (key, value) in dict {
                if ["minItems", "maxItems", "minimum", "maximum"].contains(key) {
                    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
                        XCTFail("Expected JSON number for \(path).\(key), got \(type(of: value)) (\(value))")
                        continue
                    }
                }
                assertNumericSchemaConstraintsAreJSONNumbers(in: value, path: "\(path).\(key)")
            }
        } else if let array = object as? [Any] {
            for (idx, item) in array.enumerated() {
                assertNumericSchemaConstraintsAreJSONNumbers(in: item, path: "\(path)[\(idx)]")
            }
        }
    }
}

private final class MidFlightCancelURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) static var onStart: (@Sendable () -> Void)?
    nonisolated(unsafe) private static var count = 0

    static var requestCount: Int {
        lock.withLock { count }
    }

    static func reset() {
        lock.withLock {
            onStart = nil
            count = 0
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let startCallback = Self.lock.withLock { () -> (@Sendable () -> Void)? in
            Self.count += 1
            let cb = Self.onStart
            Self.onStart = nil
            return cb
        }
        startCallback?()
    }

    override func stopLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
    }
}
