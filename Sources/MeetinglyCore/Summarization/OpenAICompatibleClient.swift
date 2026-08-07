import Foundation

/// The single adapter that covers every provider (PRD 10.4): Ollama, LM Studio,
/// llama.cpp, vLLM locally; OpenAI, OpenRouter, Groq remotely. Three fields configure it.
public struct ProviderProfile: Sendable, Equatable {
    public var baseURL: String
    public var model: String
    public var apiKey: String?
    public var contextTokens: Int

    public init(baseURL: String, model: String, apiKey: String? = nil, contextTokens: Int = 4096) {
        self.baseURL = baseURL
        self.model = model
        self.apiKey = apiKey
        self.contextTokens = contextTokens
    }

    /// Normalizes user input: strips a trailing slash and appends `/v1` when the user
    /// pasted a bare host, which is the single most common setup mistake.
    public var normalizedBaseURL: String {
        var trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        return trimmed
    }

    public func endpoint(_ path: String) -> URL? {
        URL(string: normalizedBaseURL + path)
    }

    public var host: String? {
        URL(string: normalizedBaseURL)?.host
    }

    /// Where a provider actually lives, which decides both whether consent is needed
    /// (FR-32) and what the consent sheet can honestly claim.
    public enum Reachability: Sendable, Equatable {
        /// This Mac. Nothing leaves the machine.
        case loopback
        /// Another machine on the user's own network - a home server or a second Mac
        /// running Ollama. Content leaves this Mac but not the user's network.
        case privateNetwork
        /// A host on the internet, under someone else's terms.
        case internet
    }

    public var reachability: Reachability {
        guard let host = host?.lowercased() else { return .internet }
        if host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "0.0.0.0" {
            return .loopback
        }
        if host.hasPrefix("127.") { return .loopback }
        if Self.isPrivateAddress(host) || host.hasSuffix(".local") { return .privateNetwork }
        return .internet
    }

    /// RFC 1918 and link-local ranges - the addresses a LAN model server lives at.
    static func isPrivateAddress(_ host: String) -> Bool {
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ (0...255).contains($0) }) else { return false }
        switch (parts[0], parts[1]) {
        case (10, _): return true
        case (192, 168): return true
        case (169, 254): return true
        case (172, let second) where (16...31).contains(second): return true
        default: return false
        }
    }

    /// True only when the provider runs on this Mac.
    public var isLocal: Bool { reachability == .loopback }

    /// FR-32: anything that is not this Mac needs explicit consent before meeting
    /// content is sent, because content genuinely leaves the machine either way.
    public var requiresConsent: Bool { reachability != .loopback }
}

public enum ProviderPreset: String, CaseIterable, Sendable {
    case ollama
    case lmStudio
    case llamaCPP
    case openAI
    case openRouter
    case groq
    case custom

    public var displayName: String {
        switch self {
        case .ollama: return "Ollama"
        case .lmStudio: return "LM Studio"
        case .llamaCPP: return "llama.cpp server"
        case .openAI: return "OpenAI"
        case .openRouter: return "OpenRouter"
        case .groq: return "Groq"
        case .custom: return "Custom endpoint"
        }
    }

    public var baseURL: String {
        switch self {
        case .ollama: return "http://localhost:11434/v1"
        case .lmStudio: return "http://localhost:1234/v1"
        case .llamaCPP: return "http://localhost:8080/v1"
        case .openAI: return "https://api.openai.com/v1"
        case .openRouter: return "https://openrouter.ai/api/v1"
        case .groq: return "https://api.groq.com/openai/v1"
        case .custom: return ""
        }
    }

    public var requiresAPIKey: Bool {
        switch self {
        case .openAI, .openRouter, .groq: return true
        default: return false
        }
    }

    /// PRD 10.4: the recommended local model class for one-click setup.
    public static let recommendedLocalModel = "llama3.1:8b"
    public static let recommendedLocalModelDescription =
        "An 8B-class instruct model at Q4 quantization - handles meeting summarization well and fits a 16 GB Mac alongside the meeting app."
}

public enum LLMError: LocalizedError, Equatable {
    case notConfigured
    case invalidURL(String)
    case http(Int, String)
    case transport(String)
    case emptyResponse
    case decoding(String)
    case consentRequired(String)
    case contextTooSmall(needed: Int, available: Int)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "No summarization provider is configured."
        case .invalidURL(let url):
            return "'\(url)' is not a valid endpoint URL. It should look like http://localhost:11434/v1"
        case .http(let code, let body):
            switch code {
            case 401, 403:
                return "The provider rejected the API key (HTTP \(code)). Check the key in Settings > Summarization."
            case 404:
                return "The endpoint returned 404. Check the base URL - most providers need the /v1 suffix."
            case 429:
                return "The provider is rate limiting requests (HTTP 429). Meetingly will retry."
            default:
                let detail = body.isEmpty ? "" : " \(body.prefix(200))"
                return "The provider returned HTTP \(code).\(detail)"
            }
        case .transport(let message):
            return "Could not reach the provider: \(message)"
        case .emptyResponse:
            return "The provider returned an empty response."
        case .decoding(let detail):
            return "The provider's response could not be parsed: \(detail)"
        case .consentRequired(let host):
            return "Sending meeting content to \(host) needs your explicit consent."
        case .contextTooSmall(let needed, let available):
            return "This request needs about \(needed) tokens but the configured context is \(available). Raise the context length in Settings > Summarization."
        case .cancelled:
            return "Summarization was cancelled."
        }
    }

    /// Whether retrying with backoff could plausibly succeed (FR-34).
    public var isRetryable: Bool {
        switch self {
        case .transport, .emptyResponse:
            return true
        case .http(let code, _):
            return code == 429 || (500...599).contains(code)
        default:
            return false
        }
    }
}

public struct ChatMessage: Codable, Sendable, Equatable {
    public var role: String
    public var content: String
    public init(role: String, content: String) {
        self.role = role
        self.content = content
    }
}

/// Injectable so the whole summarization pipeline is testable without a live server.
public protocol ChatCompleting: Sendable {
    func complete(
        messages: [ChatMessage],
        profile: ProviderProfile,
        requestJSON: Bool
    ) async throws -> String

    func listModels(profile: ProviderProfile) async throws -> [String]
}

public struct OpenAICompatibleClient: ChatCompleting {
    private let session: URLSession
    public var temperature: Double
    public var maxRetries: Int

    public init(session: URLSession = .shared, temperature: Double = 0.2, maxRetries: Int = 2) {
        self.session = session
        self.temperature = temperature
        self.maxRetries = maxRetries
    }

    public func complete(
        messages: [ChatMessage],
        profile: ProviderProfile,
        requestJSON: Bool
    ) async throws -> String {
        guard let url = profile.endpoint("/chat/completions") else {
            throw LLMError.invalidURL(profile.baseURL)
        }

        var body: [String: Any] = [
            "model": profile.model,
            "messages": messages.map { ["role": $0.role, "content": $0.content] },
            "temperature": temperature,
            "stream": false,
        ]
        if requestJSON {
            body["response_format"] = ["type": "json_object"]
        }

        var lastError: LLMError = .emptyResponse
        // A server that rejects response_format still gets a prompt-enforced attempt
        // (PRD 10.4: "prompt-enforced with a parse-and-retry fallback otherwise").
        var attemptJSONMode = requestJSON

        for attempt in 0...maxRetries {
            if attempt > 0 {
                try await Task.sleep(nanoseconds: UInt64(pow(2.0, Double(attempt)) * 400_000_000))
            }
            try Task.checkCancellation()

            var payload = body
            if !attemptJSONMode { payload.removeValue(forKey: "response_format") }

            do {
                return try await send(url: url, payload: payload, profile: profile)
            } catch let error as LLMError {
                lastError = error
                if case .http(let code, let text) = error,
                    code == 400 || code == 422,
                    attemptJSONMode,
                    text.lowercased().contains("response_format")
                        || text.lowercased().contains("json")
                        || text.lowercased().contains("format")
                {
                    attemptJSONMode = false
                    continue
                }
                if !error.isRetryable { throw error }
            }
        }
        throw lastError
    }

    private func send(url: URL, payload: [String: Any], profile: ProviderProfile) async throws -> String {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let key = profile.apiKey, !key.isEmpty {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        request.timeoutInterval = 300
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch is CancellationError {
            throw LLMError.cancelled
        } catch {
            throw LLMError.transport(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw LLMError.transport("No HTTP response")
        }
        guard (200...299).contains(http.statusCode) else {
            throw LLMError.http(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }
        return try Self.extractContent(from: data)
    }

    /// Parses the OpenAI chat-completions shape, tolerating providers that put the
    /// text in `message.content` as an array of parts (some llama.cpp builds do).
    public static func extractContent(from data: Data) throws -> String {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LLMError.decoding("response was not a JSON object")
        }
        if let error = root["error"] {
            let message = (error as? [String: Any])?["message"] as? String ?? String(describing: error)
            throw LLMError.decoding(message)
        }
        guard let choices = root["choices"] as? [[String: Any]], let first = choices.first else {
            throw LLMError.decoding("response had no choices")
        }
        if let message = first["message"] as? [String: Any] {
            if let content = message["content"] as? String, !content.isEmpty { return content }
            if let parts = message["content"] as? [[String: Any]] {
                let joined = parts.compactMap { $0["text"] as? String }.joined()
                if !joined.isEmpty { return joined }
            }
        }
        if let text = first["text"] as? String, !text.isEmpty { return text }
        throw LLMError.emptyResponse
    }

    public func listModels(profile: ProviderProfile) async throws -> [String] {
        guard let url = profile.endpoint("/models") else {
            throw LLMError.invalidURL(profile.baseURL)
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        if let key = profile.apiKey, !key.isEmpty {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw LLMError.transport(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else { throw LLMError.transport("No HTTP response") }
        guard (200...299).contains(http.statusCode) else {
            throw LLMError.http(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let models = root["data"] as? [[String: Any]]
        else { throw LLMError.decoding("unexpected /models response") }
        return models.compactMap { $0["id"] as? String }.sorted()
    }
}
