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
        switch self {
        case .codex: RewriteSelection(backend: self).displayName
        case .gemini: "GoogleのGemini（gemini-3.5-flash-lite）"
        default: displayName
        }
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

struct CodexRewriteOptions: Equatable, Sendable {
    typealias Model = RewriteModelID
    typealias Effort = RewriteEffort

    let model: Model
    let effort: Effort?

    static let standard = Self(model: .luna, effort: .low)
}

struct RewriteSelection: Equatable, Sendable {
    let backend: RewriteBackend
    let codex: CodexRewriteOptions?

    let claude: ClaudeRewriteOptions?
    let gemini: RewriteModelID?

    init(backend: RewriteBackend, codex: CodexRewriteOptions = .standard,
         claude: ClaudeRewriteOptions = .standard, gemini: RewriteModelID = .geminiDefault) {
        self.backend = backend
        self.codex = backend == .codex ? codex : nil
        self.claude = backend == .claude ? claude : nil
        self.gemini = backend == .gemini ? gemini : nil
    }

    var model: RewriteModelID? { codex?.model ?? claude?.model ?? gemini }
    var effort: RewriteEffort? { codex?.effort ?? claude?.effort }

    var displayName: String {
        guard let model else { return backend.displayName }
        let specificity = effort.map { " / \($0.rawValue)" } ?? ""
        let speed = backend == .codex ? " / Fast指定" : ""
        return "\(backend.displayName)（\(model.rawValue)\(specificity)\(speed)）"
    }
}

struct ClaudeRewriteOptions: Equatable, Sendable {
    let model: RewriteModelID
    let effort: RewriteEffort?

    static let standard = Self(model: .claudeDefault, effort: nil)
}

struct RewriteSubmission: Sendable {
    let request: RewriteRequest
    let selection: RewriteSelection

    var refinementOriginal: String? { request.refinementOriginal }
    var isRefinement: Bool { refinementOriginal != nil }
    var canRefine: Bool { selection.codex != nil }
    var reviewOriginal: String { refinementOriginal ?? request.original }

    var previewTerms: [GlossaryTerm] {
        guard selection.backend.isOnDevice else { return request.confirmationTerms }
        return SnippetGlossarySelection.ranked(request.terms, for: request.original).prefix(1).map {
            GlossaryTerm(name: ClipyTextDisplay.visible($0.name), definition: ClipyTextDisplay.visible($0.definition))
        }
    }

    func matches(original: String, selection: RewriteSelection) -> Bool {
        original.utf8.elementsEqual(reviewOriginal.utf8) && self.selection == selection
    }

    func generate(deadline: TimeInterval) async throws -> RewriteResult {
        guard !isRefinement || (canRefine && selection.effort == .high) else { throw RewriteError.invalidProvider }
        if let codex = selection.codex {
            return try CodexRewrite.generate(request, deadline: deadline, options: codex)
        }
        if let claude = selection.claude {
            return try ExternalRewrite.generate(.claude, request: request, deadline: deadline, options: claude)
        }
        if let gemini = selection.gemini {
            return try await GeminiRewrite.generate(request, deadline: deadline, model: gemini)
        }
        return try await selection.backend.generate(request, deadline: deadline)
    }
}

struct RewriteSelectionState: Equatable {
    private(set) var selection: RewriteSelection
    private(set) var rememberedCodex: CodexRewriteOptions
    private(set) var rememberedClaude: ClaudeRewriteOptions
    private(set) var rememberedGemini: RewriteModelID
    var catalogs: [RewriteBackend: [RewriteModel]] = [:]

    init(selection: RewriteSelection, rememberedCodex: CodexRewriteOptions = .standard) {
        self.selection = selection
        self.rememberedCodex = selection.codex ?? rememberedCodex
        rememberedClaude = selection.claude ?? .standard
        rememberedGemini = selection.gemini ?? .geminiDefault
    }

    var forRefinement: Self? {
        guard let codex = selection.codex else { return nil }
        if codex.effort == .high { return self }
        let models = catalogs[.codex] ?? RewriteModel.fallback(for: .codex)
        guard models.first(where: { $0.id == codex.model })?.efforts.contains(.high) == true else { return nil }
        var state = self
        state.selectModel(codex.model, effort: .high)
        return state
    }

    mutating func select(_ backend: RewriteBackend, codex: CodexRewriteOptions? = nil) {
        if backend == .codex, let codex { rememberedCodex = codex }
        selection = RewriteSelection(backend: backend, codex: rememberedCodex,
                                     claude: rememberedClaude, gemini: rememberedGemini)
    }

    mutating func selectModel(_ id: RewriteModelID, effort: RewriteEffort?) {
        let backend = selection.backend
        guard id.isSupported(by: backend) else { return }
        switch backend {
        case .codex: rememberedCodex = CodexRewriteOptions(model: id, effort: effort)
        case .claude: rememberedClaude = ClaudeRewriteOptions(model: id, effort: effort)
        case .gemini: rememberedGemini = id
        case .apple: return
        }
        select(backend)
    }
}

struct RewriteReviewAssessment {
    let current: Bool
    let sourceIsValid: Bool
    let confirmedDraft: String?
    let notices: [String]

    init(submission: RewriteSubmission, source: String, draft: String, selection: RewriteSelection,
         replacementOriginal: String, isComposing: Bool, status: String?) {
        current = submission.matches(original: source, selection: selection)
        sourceIsValid = (try? ContextConversion.check(source)) != nil
        let numbers = RewriteResult.numbers(in: draft)
        let changedNumbers = RewriteResult.numbers(in: submission.reviewOriginal) != numbers
        let changedDraftNumbers = submission.isRefinement && RewriteResult.numbers(in: submission.request.original) != numbers
        let applicable = RewriteResult.isApplicable(draft, to: replacementOriginal)
        confirmedDraft = current && !isComposing && applicable ? draft : nil

        var messages = status.map { [$0] } ?? []
        if !sourceIsValid {
            messages.append("原文は空白以外の文章を3,000文字以内で入力してください。")
        } else if !current {
            messages.append("原文または設定が変わりました。置き換えるには再生成してください。")
        } else if !applicable {
            messages.append("書き換え案は空白以外の文章に編集し、元の入力欄と異なる内容にしてください。")
        }
        if changedDraftNumbers {
            messages.append("改善前の案と数値や時刻が異なります。内容を確認してください。")
        } else if changedNumbers {
            messages.append("数値や時刻に違いがあります。原文と照らし合わせてください。")
        }
        notices = messages
    }
}
