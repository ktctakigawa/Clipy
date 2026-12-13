import Foundation

struct SnippetGeneration: Sendable {
    let offered: [GlossaryTerm]
    let result: RewriteResult?

    init(offered: [GlossaryTerm], isolation: isolated (any Actor)? = #isolation, generate: () async throws -> RewriteResult) async throws {
        self.offered = offered
        do { result = try await generate() }
        catch RewriteError.emptyOrUnchanged { result = nil }
    }
}

enum RewriteBackend: String, CaseIterable, Sendable {
    case codex, apple, claude, gemini

    var displayName: String {
        switch self {
        case .codex: "Codex"
        case .apple: "Apple（端末内）"
        case .claude: "Claude"
        case .gemini: "Gemini"
        }
    }

    var isOnDevice: Bool { self == .apple }

    static func selected(_ preference: Any?) -> Self? {
        guard let preference else { return .codex }
        return (preference as? String).flatMap(Self.init(rawValue:))
    }

    static let preferenceKey = "rewriteBackend"

    static func commandLine(_ arguments: [String], preference: Any? = nil) throws -> Self {
        if arguments.isEmpty {
            guard let backend = selected(preference) else { throw RewriteError.invalidProvider }
            return backend
        }
        guard arguments.count == 2, arguments[0] == "--provider", let backend = Self(rawValue: arguments[1]) else {
            throw RewriteError.invalidProvider
        }
        return backend
    }

    var submissionName: String {
        self == .gemini ? "GoogleのGemini（gemini-3.5-flash-lite）" : displayName
    }

    func generate(_ request: RewriteRequest, deadline: TimeInterval) async throws -> RewriteResult {
        switch self {
        case .codex:
            try CodexRewrite.generate(request, deadline: deadline)
        case .apple:
            try await AppleRewrite.generate(request, deadline: deadline)
        case .claude:
            try ExternalRewrite.generate(self, request: request, deadline: deadline)
        case .gemini:
            try await GeminiRewrite.generate(request, deadline: deadline)
        }
    }
}
