import Foundation

enum ExternalRewrite {
    static func generate(_ backend: RewriteBackend, request: RewriteRequest, deadline: TimeInterval) throws -> RewriteResult {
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
        let output = try claude(input: input, deadline: deadline)
        return try CodexEvents.validated(output, request: request)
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

    private static func claude(input: Data, deadline: TimeInterval) throws -> Data {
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
        let output = try CodexProcess.capture(
            executable: executable,
            arguments: [
                "--print", "--restricted", "--safe-mode", "--setting-sources", "",
                "--tools", "", "--strict-mcp-config", "--no-chrome", "--no-session-persistence",
                "--permission-mode", "dontAsk", "--permission-prompts", "none",
                "--max-turns", "1", "--input-format", "text", "--output-format", "json"
            ],
            environment: environment,
            input: input,
            deadline: deadline
        )
        return try claudeResult(output)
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
    private static let endpoint = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/gemini-3.5-flash-lite:generateContent")!
    private static let responseLimit = 256 * 1024

    static func generate(_ request: RewriteRequest, deadline: TimeInterval) async throws -> RewriteResult {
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
        let urlRequest = try makeRequest(input: input, schema: schema, key: key, timeout: timeout)
        let data = try await receive(urlRequest, deadline: deadline)
        let text = try responseText(data)
        try checkDeadline(deadline)
        return try CodexEvents.validated(text, request: request)
    }

    static func makeRequest(input: Data, schema: Data, key: String, timeout: TimeInterval) throws -> URLRequest {
        guard !key.isEmpty, key.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw RewriteError.missingGeminiKey
        }
        guard timeout.isFinite, timeout > 0 else { throw RewriteError.timedOut }
        guard let inputText = String(data: input, encoding: .utf8),
              let schemaObject = (try? JSONSerialization.jsonObject(with: schema)) as? [String: Any] else {
            throw RewriteError.providerUnavailable
        }
        let body: [String: Any] = [
            "contents": [["role": "user", "parts": [["text": inputText]]]],
            "generationConfig": [
                "candidateCount": 1,
                "responseMimeType": "application/json",
                "responseJsonSchema": schemaObject
            ]
        ]
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        guard let encoded = try? JSONSerialization.data(withJSONObject: body) else {
            throw RewriteError.providerFailure
        }
        request.httpBody = encoded
        return request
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
              let parts = content["parts"] as? [[String: Any]],
              parts.count == 1,
              let part = parts.first, Set(part.keys).isSubset(of: ["text", "thoughtSignature"]),
              part["thoughtSignature"] == nil || part["thoughtSignature"] is String,
              let text = part["text"] as? String,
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
