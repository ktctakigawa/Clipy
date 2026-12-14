import Foundation

struct RewriteModelID: RawRepresentable, Hashable, Sendable {
    let rawValue: String

    init?(rawValue: String) {
        guard rawValue.utf8.count <= 128,
              rawValue.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._-]*(?:\[1m\])?/) != nil,
              !rawValue.contains("..") else { return nil }
        self.rawValue = rawValue
    }

    func isSupported(by backend: RewriteBackend) -> Bool {
        backend != .apple && (backend == .claude || !rawValue.contains("["))
    }

    static let luna = Self(rawValue: "gpt-6-luna")!
    static let astra = Self(rawValue: "gpt-6-astra")!
    static let geminiDefault = Self(rawValue: "gemini-3.5-flash-lite")!
    static let claudeDefault = Self(rawValue: "default")!
}

enum RewriteEffort: String, CaseIterable, Sendable {
    case none, minimal, low, medium, high, xhigh, max, ultra, persistent, auto
}

struct RewriteModel: Equatable, Sendable {
    let id: RewriteModelID
    let efforts: [RewriteEffort]
    let defaultEffort: RewriteEffort?

    static let standardCodexEfforts: [RewriteEffort] = [.low, .medium, .high, .xhigh, .max]

    static func fallback(for backend: RewriteBackend) -> [Self] {
        switch backend {
        case .codex:
            [Self(id: .luna, efforts: standardCodexEfforts, defaultEffort: .low),
             Self(id: .astra, efforts: standardCodexEfforts, defaultEffort: .low)]
        case .claude:
            [Self(id: .claudeDefault, efforts: [], defaultEffort: nil)]
        case .gemini:
            [Self(id: .geminiDefault, efforts: [], defaultEffort: nil)]
        case .apple:
            []
        }
    }
}

enum RewriteModelCatalog {
    private static let cacheLimit = 4 * 1024 * 1024
    static let itemLimit = 512

    private struct CodexCache: Decodable {
        struct Entry: Decodable {
            struct Level: Decodable { let effort: String }
            let slug: String
            let visibility: String
            let supported_reasoning_levels: [Level]?
            let default_reasoning_level: String?
        }
        let models: [Entry]
    }

    static func codexModels(_ data: Data) throws -> [RewriteModel] {
        guard data.count <= cacheLimit, let cache = try? JSONDecoder().decode(CodexCache.self, from: data),
              cache.models.count <= itemLimit else { throw RewriteError.providerFailure }
        var seen = Set<RewriteModelID>()
        let models: [RewriteModel] = cache.models.compactMap { entry in
            guard entry.visibility == "list", let id = RewriteModelID(rawValue: entry.slug),
                  id.isSupported(by: .codex), seen.insert(id).inserted else { return nil }
            let configured = Set((entry.supported_reasoning_levels ?? []).compactMap { RewriteEffort(rawValue: $0.effort) })
            let levels = RewriteEffort.allCases.filter(configured.contains)
            let preferred = entry.default_reasoning_level.flatMap(RewriteEffort.init(rawValue:))
            return RewriteModel(id: id, efforts: levels, defaultEffort: preferred.flatMap { levels.contains($0) ? $0 : nil })
        }
        guard !models.isEmpty else { throw RewriteError.providerFailure }
        return models
    }

    static func localCodexModels() throws -> [RewriteModel] {
        let path = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/models_cache.json")
        let values = try path.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let size = values.fileSize, size <= cacheLimit else {
            throw RewriteError.providerFailure
        }
        let file = try FileHandle(forReadingFrom: path)
        defer { try? file.close() }
        return try codexModels(file.read(upToCount: cacheLimit + 1) ?? Data())
    }

    static func fetch(_ backend: RewriteBackend, deadline: TimeInterval) async throws -> [RewriteModel] {
        switch backend {
        case .codex: try localCodexModels()
        case .claude: try ExternalRewrite.listClaudeModels(deadline: deadline)
        case .gemini: try await GeminiRewrite.listModels(deadline: deadline)
        case .apple: []
        }
    }
}
