import Foundation

public struct EnhancedImageResult: Equatable, Sendable {
    public let imageData: Data
    public let mimeType: String

    public init(imageData: Data, mimeType: String = "image/jpeg") {
        self.imageData = imageData
        self.mimeType = mimeType
    }
}

public protocol ImageEnhancingClient: Sendable {
    func enhanceImage(
        imageData: Data,
        mimeType: String,
        prompt: String,
        expandToFourByThree: Bool,
        apiKey: String
    ) async throws -> EnhancedImageResult
}

/// Google Gemini Nano Banana 3 REST 客戶端（Interactions API）。
public final class GeminiImageClient: ImageEnhancingClient, @unchecked Sendable {
    public static let endpointURL = URL(string: "https://generativelanguage.googleapis.com/v1beta/interactions")!
    public static let modelName = "gemini-nano-banana-3"
    public static let apiRevision = "2026-05-20"
    public static let outputMimeType = "image/jpeg"

    private let session: URLSession
    private let endpointURL: URL

    public init(
        session: URLSession = .shared,
        endpointURL: URL = GeminiImageClient.endpointURL
    ) {
        self.session = session
        self.endpointURL = endpointURL
    }

    public func enhanceImage(
        imageData: Data,
        mimeType: String,
        prompt: String,
        expandToFourByThree: Bool,
        apiKey: String
    ) async throws -> EnhancedImageResult {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw AIError.missingKey
        }

        try checkCancelled()

        let requestBody = GeminiInteractionRequest(
            model: Self.modelName,
            store: false,
            input: [
                .text(prompt),
                .image(data: imageData.base64EncodedString(), mimeType: mimeType)
            ],
            response_format: GeminiInteractionRequest.ResponseFormat(
                type: "image",
                mime_type: Self.outputMimeType,
                aspect_ratio: expandToFourByThree ? "4:3" : nil
            )
        )

        let bodyData: Data
        do {
            let encoder = JSONEncoder()
            bodyData = try encoder.encode(requestBody)
        } catch {
            throw AIError.invalidResponse
        }

        var request = URLRequest(url: endpointURL)
        request.httpMethod = "POST"
        request.setValue(trimmedKey, forHTTPHeaderField: "x-goog-api-key")
        request.setValue(Self.apiRevision, forHTTPHeaderField: "Api-Revision")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = bodyData

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch is CancellationError {
            throw AIError.cancelled
        } catch let urlError as URLError {
            throw mapURLError(urlError)
        } catch {
            throw AIError.offline
        }

        try checkCancelled()

        guard let httpResponse = response as? HTTPURLResponse else {
            throw AIError.invalidResponse
        }

        switch httpResponse.statusCode {
        case 200...299:
            return try Self.parseImageResponse(data)
        case 401:
            throw AIError.unauthorized
        case 429:
            throw AIError.rateLimited
        default:
            let rawMessage = Self.extractErrorMessage(from: data)
            let safeMessage = AIError.sanitizeServerMessage(rawMessage, redacting: trimmedKey)
            throw AIError.server(status: httpResponse.statusCode, message: safeMessage)
        }
    }

    private func checkCancelled() throws {
        if Task.isCancelled {
            throw AIError.cancelled
        }
    }

    private func mapURLError(_ error: URLError) -> AIError {
        switch error.code {
        case .cancelled:
            return .cancelled
        case .notConnectedToInternet,
             .networkConnectionLost,
             .dataNotAllowed,
             .internationalRoamingOff,
             .cannotFindHost,
             .cannotConnectToHost,
             .dnsLookupFailed,
             .timedOut:
            return .offline
        default:
            return .offline
        }
    }

    static func parseImageResponse(_ data: Data) throws -> EnhancedImageResult {
        let decoded: GeminiInteractionResponse
        do {
            decoded = try JSONDecoder().decode(GeminiInteractionResponse.self, from: data)
        } catch {
            throw AIError.invalidResponse
        }

        guard let steps = decoded.steps else {
            throw AIError.noImage
        }

        for step in steps where step.type == "model_output" {
            guard let contents = step.content else { continue }
            for item in contents where item.type == "image" {
                guard let rawBase64 = item.data?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                    !rawBase64.isEmpty else {
                    continue
                }

                let base64Payload: String
                if let range = rawBase64.range(of: "base64,") {
                    base64Payload = String(rawBase64[range.upperBound...])
                } else {
                    base64Payload = rawBase64
                }

                guard let imageBytes = Data(
                    base64Encoded: base64Payload,
                    options: [.ignoreUnknownCharacters]
                ) else {
                    throw AIError.invalidResponse
                }
                guard !imageBytes.isEmpty else {
                    throw AIError.noImage
                }

                return EnhancedImageResult(
                    imageData: imageBytes,
                    mimeType: item.mime_type ?? outputMimeType
                )
            }
        }

        throw AIError.noImage
    }

    private static func extractErrorMessage(from data: Data) -> String {
        if let envelope = try? JSONDecoder().decode(GeminiErrorEnvelope.self, from: data),
           let message = envelope.error?.message,
           !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return message
        }
        if let text = String(data: data, encoding: .utf8) {
            return text
        }
        return ""
    }
}

// MARK: - Request / Response DTOs

private struct GeminiInteractionRequest: Encodable {
    let model: String
    let store: Bool
    let input: [InputItem]
    let response_format: ResponseFormat

    enum InputItem: Encodable {
        case text(String)
        case image(data: String, mimeType: String)

        enum CodingKeys: String, CodingKey {
            case type
            case text
            case data
            case mime_type
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .text(let text):
                try container.encode("text", forKey: .type)
                try container.encode(text, forKey: .text)
            case .image(let data, let mimeType):
                try container.encode("image", forKey: .type)
                try container.encode(data, forKey: .data)
                try container.encode(mimeType, forKey: .mime_type)
            }
        }
    }

    struct ResponseFormat: Encodable {
        let type: String
        let mime_type: String
        let aspect_ratio: String?
    }
}

private struct GeminiInteractionResponse: Decodable {
    let steps: [Step]?

    struct Step: Decodable {
        let type: String?
        let content: [ContentItem]?
    }

    struct ContentItem: Decodable {
        let type: String?
        let data: String?
        let mime_type: String?
    }
}

private struct GeminiErrorEnvelope: Decodable {
    let error: ErrorBody?

    struct ErrorBody: Decodable {
        let message: String?
    }
}
