import Foundation

enum ExternalRewrite {
    static func generate(_ backend: RewriteBackend, request: RewriteRequest, deadline: TimeInterval,
                         options: ClaudeRewriteOptions = .standard) throws -> RewriteResult {
        guard backend == .claude,
              let schema = Bundle.main.url(forResource: "RewriteSchema", withExtension: "json"),
              let schemaData = try? Data(contentsOf: schema) else {
            throw RewriteError.providerUnavailable
        }

        let responseFormat = """

        返答は次のJSON Schemaに従うJSONオブジェクトを1つだけ出力してください。
        コードブロック、説明文、ツール呼び出しは出力しません。

        """
        let input = try CodexRewrite.input(request) + Data(responseFormat.utf8) + schemaData
        let output = try claude(input: input, arguments: claudeArguments(options), deadline: deadline)
        return try CodexEvents.validated(claudeResult(output), request: request)
    }

    private static var baseEnvironment: [String: String] {
        [
            "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
            "PATH": "/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin",
            "LANG": "en_US.UTF-8"
        ]
    }

    private struct ClaudeResponse: Decodable {
        let type: String
        let subtype: String
        let is_error: Bool
        let num_turns: Int
        let result: String
    }

    private static let claudeBaseArguments = [
        "--print", "--restricted", "--safe-mode", "--setting-sources", "",
        "--tools", "", "--strict-mcp-config", "--no-chrome", "--no-session-persistence",
        "--permission-mode", "dontAsk", "--permission-prompts", "none", "--max-turns", "1"
    ]

    static func claudeArguments(_ options: ClaudeRewriteOptions) throws -> [String] {
        guard options.model.isSupported(by: .claude) else { throw RewriteError.invalidProvider }
        let model = options.model == .claudeDefault ? [] : ["--model", options.model.rawValue]
        let effort = options.effort.map { ["--effort", $0.rawValue] } ?? []
        return claudeBaseArguments + ["--input-format", "text", "--output-format", "json"] + model + effort
    }

    static func listClaudeModels(deadline: TimeInterval) throws -> [RewriteModel] {
        let arguments = claudeBaseArguments + ["--input-format", "stream-json", "--output-format", "stream-json", "--verbose"]
        let input = Data((#"{"type":"control_request","request_id":"clipy-models","request":{"subtype":"initialize"}}"# + "\n").utf8)
        return try claudeModels(claude(input: input, arguments: arguments, deadline: deadline))
    }

    static func claudeModels(_ data: Data) throws -> [RewriteModel] {
        guard data.count <= CodexProcess.outputLimit else { throw RewriteError.providerFailure }
        var responses: [[String: Any]] = []
        for line in data.split(separator: 10) {
            guard let event = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
                  event["type"] as? String == "control_response",
                  let response = event["response"] as? [String: Any],
                  response["request_id"] as? String == "clipy-models" else { continue }
            responses.append(response)
        }
        guard responses.count == 1, let response = responses.first, response["subtype"] as? String == "success",
              let body = response["response"] as? [String: Any],
              let entries = body["models"] as? [[String: Any]], entries.count <= RewriteModelCatalog.itemLimit else {
            throw RewriteError.providerFailure
        }
        var seen = Set<RewriteModelID>()
        let models: [RewriteModel] = entries.compactMap { entry in
            guard let raw = entry["value"] as? String, let id = RewriteModelID(rawValue: raw),
                  id.isSupported(by: .claude), seen.insert(id).inserted else { return nil }
            let efforts = (entry["supportedEffortLevels"] as? [String] ?? []).compactMap(RewriteEffort.init(rawValue:))
            return RewriteModel(id: id, efforts: RewriteEffort.allCases.filter(efforts.contains), defaultEffort: nil)
        }
        guard !models.isEmpty else { throw RewriteError.providerFailure }
        return models
    }

    private static func claude(input: Data, arguments: [String], deadline: TimeInterval) throws -> Data {
        let executable = URL(fileURLWithPath: "/opt/homebrew/bin/claude")
        let files = FileManager.default
        // Safe mode deliberately honors managed policy. Stop if local policy can amend the launch.
        let managedPaths = [
            "/Library/Application Support/ClaudeCode/managed-settings.json",
            "/Library/Application Support/ClaudeCode/managed-settings.d",
            "/Library/Application Support/ClaudeCode/managed-mcp.json",
            "/Library/Managed Preferences/com.anthropic.claudecode.plist",
            "/Library/Managed Preferences/\(NSUserName())/com.anthropic.claudecode.plist"
        ]
        guard files.isExecutableFile(atPath: executable.path),
              !managedPaths.contains(where: { files.fileExists(atPath: $0) }) else {
            throw RewriteError.providerUnavailable
        }
        var environment = baseEnvironment
        environment["ANTHROPIC_BASE_URL"] = "https://api.anthropic.com"
        environment["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"] = "1"
        environment["CLAUDE_CODE_MAX_RETRIES"] = "0"
        environment["CLAUDE_CODE_NONSTREAMING_TIMEOUT_RETRIES"] = "0"
        environment["CLAUDE_CODE_DISABLE_REFUSAL_RETRY"] = "1"
        environment["CLAUDE_CODE_DISABLE_REFUSAL_FALLBACK"] = "1"
        return try CodexProcess.capture(
            executable: executable, arguments: arguments, environment: environment,
            input: input, deadline: deadline
        )
    }

    static func claudeResult(_ output: Data) throws -> Data {
        guard let response = try? JSONDecoder().decode(ClaudeResponse.self, from: output),
              response.type == "result", response.subtype == "success",
              !response.is_error, response.num_turns == 1 else {
            throw RewriteError.providerFailure
        }
        return Data(response.result.utf8)
    }
}

enum GeminiRewrite {
    private static let modelsURL = URL(string: "https://generativelanguage.googleapis.com/v1beta/models")!
    private static let responseLimit = 256 * 1024

    static func generate(_ request: RewriteRequest, deadline: TimeInterval, model: RewriteModelID = .geminiDefault) async throws -> RewriteResult {
        try checkDeadline(deadline)
        guard let key = ProcessInfo.processInfo.environment["CLIPY_GEMINI_API_KEY"],
              !key.isEmpty else {
            throw RewriteError.missingGeminiKey
        }
        guard let schemaURL = Bundle.main.url(forResource: "RewriteSchema", withExtension: "json"),
              let schema = try? Data(contentsOf: schemaURL) else {
            throw RewriteError.providerUnavailable
        }

        let input = try CodexRewrite.input(request)
        try checkDeadline(deadline)
        let timeout = deadline - ProcessInfo.processInfo.systemUptime
        let urlRequest = try makeRequest(input: input, schema: schema, key: key, timeout: timeout, model: model)
        let data = try await receive(urlRequest, deadline: deadline)
        let text = try responseText(data)
        try checkDeadline(deadline)
        return try CodexEvents.validated(text, request: request)
    }

    static func makeRequest(input: Data, schema: Data, key: String, timeout: TimeInterval,
                            model: RewriteModelID = .geminiDefault) throws -> URLRequest {
        guard model.isSupported(by: .gemini) else { throw RewriteError.invalidProvider }
        guard let inputText = String(data: input, encoding: .utf8),
              let schemaText = String(data: schema, encoding: .utf8),
              let schemaObject = (try? JSONSerialization.jsonObject(with: schema)) as? [String: Any] else {
            throw RewriteError.providerUnavailable
        }
        var config: [String: Any] = ["candidateCount": 1]
        let prompt: String
        if model == .geminiDefault {
            config["responseMimeType"] = "application/json"
            config["responseJsonSchema"] = schemaObject
            prompt = inputText
        } else {
            // The model list does not advertise structured output support. Send other
            // models a plain text schema instruction so there is no retry or second send.
            prompt = inputText + "\nJSON Schemaに従うJSONオブジェクトを1つ出力してください。コードブロックや説明は不要です。\n" + schemaText
        }
        let body: [String: Any] = [
            "contents": [["role": "user", "parts": [["text": prompt]]]],
            "generationConfig": config
        ]
        let endpoint = modelsURL.appendingPathComponent(model.rawValue + ":generateContent")
        var request = try authenticatedRequest(endpoint, key: key, timeout: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    private static func authenticatedRequest(_ url: URL, key: String, timeout: TimeInterval) throws -> URLRequest {
        guard !key.isEmpty, key.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw RewriteError.missingGeminiKey
        }
        guard timeout.isFinite, timeout > 0 else { throw RewriteError.timedOut }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpShouldHandleCookies = false
        request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        return request
    }

    static func modelListRequest(key: String, timeout: TimeInterval, page: String?) throws -> URLRequest {
        var components = URLComponents(url: modelsURL, resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "pageSize", value: "100")]
        if let page {
            guard !page.isEmpty, page.utf8.count <= 1024,
                  page.utf8.allSatisfy({ (33...126).contains($0) }) else { throw RewriteError.geminiRejected }
            components.queryItems?.append(URLQueryItem(name: "pageToken", value: page))
        }
        guard let url = components.url else { throw RewriteError.geminiRejected }
        return try authenticatedRequest(url, key: key, timeout: timeout)
    }

    static func modelPage(_ data: Data) throws -> (models: [RewriteModel], next: String?) {
        guard data.count <= responseLimit,
              let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let entries = body["models"] as? [[String: Any]], entries.count <= 100,
              body["nextPageToken"] == nil || body["nextPageToken"] is String else {
            throw RewriteError.geminiRejected
        }
        let models: [RewriteModel] = entries.compactMap { entry in
            guard let methods = entry["supportedGenerationMethods"] as? [String], methods.contains("generateContent"),
                  let name = entry["name"] as? String, name.hasPrefix("models/"),
                  let id = RewriteModelID(rawValue: String(name.dropFirst("models/".count))),
                  id.isSupported(by: .gemini), supportsTextOutput(entry, model: id) else { return nil }
            return RewriteModel(id: id, efforts: [], defaultEffort: nil)
        }
        return (models, body["nextPageToken"] as? String)
    }

    private static func supportsTextOutput(_ model: [String: Any], model id: RewriteModelID) -> Bool {
        let modalityFields = ["supportedOutputModalities", "outputModalities"].compactMap { model[$0] }
        if !modalityFields.isEmpty {
            return modalityFields.allSatisfy { ($0 as? [String])?.contains("TEXT") == true }
        }

        // Older model metadata lacks output modalities. Exclude known media-only
        // families without requiring a known model name for general generation.
        let name = id.rawValue.lowercased()
        return !name.contains(/(?:^|-)(?:tts|native-audio)(?:-|$)/) &&
            !["imagen-", "veo-", "lyria-"].contains(where: name.hasPrefix)
    }

    static func listModels(deadline: TimeInterval) async throws -> [RewriteModel] {
        guard let key = ProcessInfo.processInfo.environment["CLIPY_GEMINI_API_KEY"] else { throw RewriteError.missingGeminiKey }
        var page: String?
        var seenPages = Set<String>()
        var seenModels = Set<RewriteModelID>()
        var models: [RewriteModel] = []
        for _ in 0..<10 {
            try checkDeadline(deadline)
            let request = try modelListRequest(key: key, timeout: deadline - ProcessInfo.processInfo.systemUptime, page: page)
            let decoded = try modelPage(await receive(request, deadline: deadline))
            models += decoded.models.filter { seenModels.insert($0.id).inserted }
            guard models.count <= RewriteModelCatalog.itemLimit else { throw RewriteError.geminiRejected }
            guard let next = decoded.next, !next.isEmpty else {
                guard !models.isEmpty else { throw RewriteError.geminiRejected }
                return models
            }
            guard seenPages.insert(next).inserted else { throw RewriteError.geminiRejected }
            page = next
        }
        throw RewriteError.geminiRejected
    }

    static func responseText(_ response: Data) throws -> Data {
        guard response.count <= responseLimit,
              let envelope = (try? JSONSerialization.jsonObject(with: response)) as? [String: Any],
              envelope["error"] == nil,
              let candidates = envelope["candidates"] as? [[String: Any]],
              candidates.count == 1,
              let candidate = candidates.first,
              candidate["finishReason"] as? String == "STOP",
              let content = candidate["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]], !parts.isEmpty else {
            throw RewriteError.geminiRejected
        }
        var text = ""
        for part in parts {
            guard Set(part.keys).isSubset(of: ["text", "thoughtSignature"]),
                  part["thoughtSignature"] == nil || part["thoughtSignature"] is String,
                  let fragment = part["text"] as? String else {
                throw RewriteError.geminiRejected
            }
            text += fragment
        }
        guard text.utf8.count <= responseLimit,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw RewriteError.geminiRejected
        }
        return Data(text.utf8)
    }

    static func redirectRequest(_ proposedRequest: URLRequest) -> URLRequest? {
        nil
    }

    private final class RedirectPolicy: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(GeminiRewrite.redirectRequest(request))
        }
    }

    private static func receive(_ request: URLRequest, deadline: TimeInterval) async throws -> Data {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = request.timeoutInterval
        configuration.timeoutIntervalForResource = request.timeoutInterval
        let session = URLSession(configuration: configuration, delegate: RedirectPolicy(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            try checkDeadline(deadline)
            let (bytes, response) = try await session.bytes(for: request)
            guard let response = response as? HTTPURLResponse,
                  response.statusCode == 200,
                  response.expectedContentLength <= Int64(responseLimit) else {
                throw RewriteError.geminiRejected
            }
            var data = Data()
            for try await byte in bytes {
                guard data.count < responseLimit else { throw RewriteError.geminiRejected }
                data.append(byte)
            }
            try checkDeadline(deadline)
            return data
        } catch let error as RewriteError {
            throw error
        } catch {
            try checkDeadline(deadline)
            if let urlError = error as? URLError {
                switch urlError.code {
                case .cancelled: throw RewriteError.canceled
                case .timedOut: throw RewriteError.timedOut
                default: break
                }
            }
            throw RewriteError.providerFailure
        }
    }

    private static func checkDeadline(_ deadline: TimeInterval) throws {
        if Task.isCancelled { throw RewriteError.canceled }
        if ProcessInfo.processInfo.systemUptime >= deadline { throw RewriteError.timedOut }
    }
}
