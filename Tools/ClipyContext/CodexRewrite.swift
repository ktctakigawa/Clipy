import Foundation

enum RewriteError: String, LocalizedError {
    case invalidInput = "invalid_input"
    case invalidGlossary = "invalid_glossary"
    case glossaryTooLarge = "glossary_too_large"
    case invalidProvider = "invalid_provider"
    case providerUnavailable = "provider_unavailable"
    case providerFailure = "provider_failure"
    case missingGeminiKey = "missing_gemini_key"
    case geminiRejected = "gemini_rejected"
    case codexUnavailable = "codex_unavailable"
    case processFailure = "process_failure"
    case rateLimited = "rate_limited"
    case incompleteResponse = "incomplete_response"
    case unexpectedActivity = "unexpected_activity"
    case invalidResponse = "invalid_response"
    case emptyOrUnchanged = "empty_or_unchanged"
    case timedOut = "timeout"
    case confirmationTimedOut = "confirmation_timeout"
    case reviewTimedOut = "review_timeout"
    case canceled = "canceled"

    var errorDescription: String? {
        switch self {
        case .invalidInput: "空白以外の文章を3,000文字以内で選んでください。"
        case .invalidGlossary: "Clipyの用語集を読み込めません。管理ファイルの設定と内容を確認してください。"
        case .glossaryTooLarge: "Clipyの用語集が送信上限を超えています。"
        case .invalidProvider: "有効な書き換え先をメニューから選んでください。"
        case .providerUnavailable: "選んだ書き換え先を利用できません。"
        case .providerFailure: "選んだ書き換え先で文章の書き換えに失敗しました。"
        case .missingGeminiKey: "専用キー CLIPY_GEMINI_API_KEY を設定してClipy Contextを起動し直してください。"
        case .geminiRejected: "Geminiが送信を受け付けませんでした。専用キー・利用上限を確認してください。"
        case .codexUnavailable: "Codexを起動できません。ログインとインストール状況を確認してください。"
        case .processFailure: "選んだ書き換え先で文章の書き換えに失敗しました。"
        case .rateLimited: "Codexの利用が集中しています。少し待ってからやり直してください。"
        case .incompleteResponse, .unexpectedActivity, .invalidResponse: "書き換え結果を安全に読み取れませんでした。"
        case .emptyOrUnchanged: "書き換え結果に適用できる変更はありませんでした。"
        case .timedOut: "書き換えが時間内に完了しませんでした。"
        case .confirmationTimedOut: "確認の時間が切れました。書き換えは開始されていません。"
        case .reviewTimedOut: "確認・編集の時間が切れました。入力欄は変更されていません。"
        case .canceled: "書き換えを取り消しました。"
        }
    }
}

struct RewriteRequest: Sendable {
    private static let maxTerms = 500
    private static let maxPayloadBytes = 128 * 1024

    private struct WireTerm: Encodable {
        let name: String
        let definition: String

        init(_ term: GlossaryTerm) {
            name = term.name
            definition = term.definition
        }
    }

    private struct Payload: Encodable {
        let original: String
        let glossary: [WireTerm]
        let refinementDraft: String?
    }

    let original: String
    let refinementOriginal: String?
    let terms: [GlossaryTerm]
    let totalTermCount: Int
    private let payload: Data

    var glossaryScope: String {
        terms.count == totalTermCount
            ? "\(terms.count)件"
            : "有効全\(totalTermCount)件中の関連候補\(terms.count)件"
    }

    var confirmationTerms: [GlossaryTerm] {
        terms.map { GlossaryTerm(name: ClipyTextDisplay.visible($0.name), definition: ClipyTextDisplay.visible($0.definition)) }
    }

    static func loadTerms() throws -> [GlossaryTerm] {
        do { return try Glossary.load(allowEmpty: true) }
        catch { throw RewriteError.invalidGlossary }
    }

    static func load(_ original: String, refinementOriginal: String? = nil) throws -> Self {
        do { try ContextConversion.check(original) }
        catch { throw RewriteError.invalidInput }
        return try prepare(original: original, terms: loadTerms(), refinementOriginal: refinementOriginal)
    }

    static func prepare(original: String, terms: [GlossaryTerm], refinementOriginal: String? = nil) throws -> Self {
        do {
            try ContextConversion.check(original)
            if let refinementOriginal { try ContextConversion.check(refinementOriginal) }
        } catch { throw RewriteError.invalidInput }
        func makePayload(_ glossary: [WireTerm]) -> Payload {
            Payload(original: refinementOriginal ?? original, glossary: glossary,
                    refinementDraft: refinementOriginal == nil ? nil : original)
        }
        guard terms.allSatisfy(fitsSingleTerm) else { throw RewriteError.glossaryTooLarge }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let envelope = try encoder.encode(makePayload([])).count
        var fullSize = envelope
        if terms.count <= maxTerms {
            for (index, term) in terms.enumerated() {
                fullSize += try encoder.encode(WireTerm(term)).count + (index == 0 ? 0 : 1)
                if fullSize > maxPayloadBytes { break }
            }
            if fullSize <= maxPayloadBytes {
                let payload = try encoder.encode(makePayload(terms.map(WireTerm.init)))
                guard payload.count <= maxPayloadBytes else { throw RewriteError.glossaryTooLarge }
                return Self(original: original, refinementOriginal: refinementOriginal, terms: terms, totalTermCount: terms.count, payload: payload)
            }
        }

        let candidates = SnippetGlossarySelection.ranked(terms, for: original)
        var selected: [GlossaryTerm] = []
        var used = envelope
        for term in candidates {
            if selected.count == maxTerms { break }
            let cost = try encoder.encode(WireTerm(term)).count + (selected.isEmpty ? 0 : 1)
            guard cost <= maxPayloadBytes - used else { continue }
            selected.append(term)
            used += cost
        }

        let payload = try encoder.encode(makePayload(selected.map(WireTerm.init)))
        guard payload.count <= maxPayloadBytes else { throw RewriteError.glossaryTooLarge }
        return Self(original: original, refinementOriginal: refinementOriginal, terms: selected, totalTermCount: terms.count, payload: payload)
    }

    func encoded() throws -> Data { payload }

    private static func fitsSingleTerm(_ term: GlossaryTerm) -> Bool {
        term.name.utf8.count <= 512 && term.definition.utf8.count <= 4_000
    }
}

struct RewriteSupplement: Codable, Equatable, Sendable {
    let quote: String
    let replacement: String
    let reason: String

    func range(in draft: String) -> Range<String.Index>? {
        guard !quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              quote != replacement,
              quote.count <= 180, quote.utf8.count <= 720,
              replacement.count <= 680, replacement.utf8.count <= 2_800,
              reason.count <= 240, reason.utf8.count <= 1_000,
              draft.utf8.count - quote.utf8.count + replacement.utf8.count <= 24_000,
              RewriteResult.numbers(in: quote) == RewriteResult.numbers(in: replacement) else {
            return nil
        }

        guard let range = Self.uniqueRange(of: quote, in: draft),
              !Self.crossesProtectedText(range, in: draft), !Self.splitsQuotationContinuation(range, in: draft) else { return nil }
        return range
    }

    private static func crossesProtectedText(_ range: Range<String.Index>, in draft: String) -> Bool {
        var openFence: (marker: Character, count: Int)?
        let quotationPairs: [Character: Character] = ["「": "」", "『": "』", "“": "”", "\"": "\""]
        var quotationEnds: [Character] = []
        var start = draft.startIndex
        while start < range.upperBound {
            let end = draft[start...].firstIndex(where: \.isNewline) ?? draft.endIndex
            let line = draft[start..<end]
            let trimmed = line.drop { $0 == " " || $0 == "\t" || $0 == ">" }
            var isDelimiter = false
            if let marker = trimmed.first, marker == "`" || marker == "~" {
                let count = trimmed.prefix { $0 == marker }.count
                if count >= 3 {
                    let rest = trimmed.dropFirst(count)
                    if let fence = openFence {
                        if marker == fence.marker && count >= fence.count && rest.allSatisfy(\.isWhitespace) {
                            isDelimiter = true
                            openFence = nil
                        }
                    } else if marker == "~" || !rest.contains("`") {
                        isDelimiter = true
                        openFence = (marker, count)
                    }
                }
            }
            if isDelimiter || openFence != nil {
                if range.lowerBound < end { return true }
            } else {
                var escaped = false
                for index in draft[start..<min(end, range.upperBound)].indices {
                    if index == range.lowerBound, !quotationEnds.isEmpty { return true }
                    let character = draft[index]
                    if character == "\\" {
                        escaped.toggle()
                        continue
                    }
                    if !escaped || character != "\"" {
                        if character == quotationEnds.last {
                            quotationEnds.removeLast()
                        } else if let close = quotationPairs[character] {
                            quotationEnds.append(close)
                        }
                    }
                    escaped = false
                }
            }
            if end == draft.endIndex { break }
            start = draft.index(after: end)
        }
        return !quotationEnds.isEmpty
    }

    private static func splitsQuotationContinuation(_ range: Range<String.Index>, in draft: String) -> Bool {
        let suffix = draft[range.upperBound...].drop { $0.isWhitespace && !$0.isNewline }
        let quotationEnds: Set<Character> = ["」", "』", "”", "\""]
        guard let first = suffix.first else { return false }
        if quotationEnds.contains(first) { return true }
        guard let last = draft[range].last, quotationEnds.contains(last) else { return false }
        let continuation = suffix.drop(while: \.isWhitespace)
        return continuation.prefixMatch(of: /(?:と|を|が|は|も|に|へ|の|で|や|って|なら|から|、|，|。)/) != nil
    }

    static func uniqueRange(of quote: String, in draft: String) -> Range<String.Index>? {
        guard !quote.isEmpty else { return nil }
        let source = draft as NSString
        let match = source.range(of: quote, options: .literal)
        guard match.location != NSNotFound, let range = Range(match, in: draft),
              draft[range].utf8.elementsEqual(quote.utf8) else { return nil }
        let overlapSearchStart = match.location + 1
        guard source.range(of: quote, options: .literal, range: NSRange(location: overlapSearchStart, length: source.length - overlapSearchStart)).location == NSNotFound else {
            return nil
        }
        return range
    }
}

struct RewriteScope: Codable, Equatable, Sendable {
    let focus: String
    let success: String
    private let confirmationName: String?

    init(focus: String, success: String, terms: [GlossaryTerm] = []) {
        self.focus = focus
        self.success = success
        // Pick by the saved meaning, never by a bundled name or the text of a contrasting definition.
        let matches = terms.filter {
            $0.meaning.contains(/修正前|再現手順/) && $0.meaning.contains(/手順/) &&
                $0.meaning.contains(/解消|直った/) && $0.meaning.contains(/確認|確かめ/) &&
                $0.name.wholeMatch(of: /[\p{L}][\p{L} \-]{0,59}/) != nil && !Self.requestsChange($0.name)
        }
        confirmationName = matches.count == 1 ? matches[0].name : nil
    }

    static func localReport(_ original: String, terms: [GlossaryTerm]) -> Self? {
        let report = original.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let match = report.wholeMatch(of: /([^。！？!?、，,「」\n]{1,100})(できなくなりました|できません|されなくなりました|されません)。?/),
              match.1.contains(/表示|起動|読み込|接続|入力|保存|反応|実行|開く|再生|操作/),
              !match.1.contains(/ない|なし|まで|だけ|のみ|ように|ほしく|なくて|以外|期待|わざと|あえて|仕様|エラー画面/) else { return nil }
        let ending = match.2.hasPrefix("でき") ? "できること" : "されること"
        return Self(focus: "同じ操作をしたときに正常時と最初に差が出る箇所",
                    success: String(match.1) + ending, terms: terms)
    }

    // Only observation targets come from the provider. The user chooses which
    // request to append, including the limit on what may be changed.
    static let noChange = "変更は行わないでください。"
    static let conditionalFix = "原因を特定できた場合に限り修正し、"
    private var investigation: String {
        "現象を再現し、\(focus)を手がかりに原因を切り分けてください。"
    }
    var investigate: String {
        "\(investigation)調査結果を根拠とともに報告し、未確認の点を明記してください。\(Self.noChange)"
    }
    var fix: String {
        let verification = confirmationName.map { "\($0)（修正前と同じ手順での検証）で" } ?? "修正前と同じ手順で"
        return "\(investigation)\(Self.conditionalFix)\(verification)\(success)を確認してください。原因、修正内容、検証結果を報告してください。原因を特定できなければ、試した条件と未確認の点を報告してください。"
    }

    enum Choice: Sendable {
        case investigate, fix

        init?(draft: String) {
            if draft.contains(RewriteScope.noChange) { self = .investigate }
            else if draft.contains(RewriteScope.conditionalFix) { self = .fix }
            else { return nil }
        }

        func accepts(_ text: String) -> Bool {
            switch self {
            case .investigate:
                let body = text.replacing(RewriteScope.noChange, with: "")
                return text.contains(RewriteScope.noChange) && !RewriteScope.requestsChange(body)
                    && body.contains(/原因|調査|切り分け|調べ/)
            case .fix:
                guard let limit = text.range(of: RewriteScope.conditionalFix),
                      !RewriteScope.requestsChange(String(text[..<limit.lowerBound])),
                      !RewriteScope.requestsChange(String(text[limit.upperBound...])) else { return false }
                return text[limit.upperBound...].contains(/同じ|同一/) &&
                    text[limit.upperBound...].contains(/確認|検証|テスト/)
            }
        }
    }

    private static func requestsChange(_ text: String) -> Bool {
        text.contains(/(?:修正|変更|追加|更新|置換|適用|実装|改修|修復|停止|再起動|初期化|コマンドを実行)(?:を(?:行|実施|お願)|し(?!ました|た|ていた|ています|ている)|す|せ|でき)|書き換え|置き換え|直して|直す|戻し|戻す|消して|削除|デプロイ|送信/)
    }

    fileprivate func validated(original: String, rewrite: String) -> Self? {
        let resolvedScope = /[?？]|ください|下さい|お願い|欲しい|ほしい|できますか|でしょうか|どうすれば|調べて|調べる|調査|切り分け|確認して|修正|対応して|直して|変更しない|実装|不要|禁止/
        let externalEffects = /外部|本番|公開|送信|送付|デプロイ|配信|削除|消去|消し|支払|決済|購入|プッシュ|(?i:push|deploy)|権限|無効化/
        guard !original.contains(resolvedScope), !rewrite.contains(resolvedScope),
              !original.contains(externalEffects), !rewrite.contains(externalEffects),
              !Self.requestsChange(original), !Self.requestsChange(rewrite),
              RewriteResult.numbers(in: original) == RewriteResult.numbers(in: rewrite) else {
            SupplementDiagnostic.report?(.restricted)
            return nil
        }

        func usable(_ phrase: String) -> Bool {
            !phrase.isEmpty && phrase.count <= 160 &&
                phrase == phrase.trimmingCharacters(in: .whitespacesAndNewlines) &&
                !phrase.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) &&
                !phrase.contains(/https?:\/\/|~~~|[\x60<>。！？!?]|ください|下さい|お願い|せよ|すべき|を確認$/) &&
                !phrase.contains(externalEffects) && !Self.requestsChange(phrase) &&
                !GlossaryTerm.hasGuidance(phrase) && RewriteResult.numbers(in: phrase).isEmpty
        }
        guard focus != success, usable(focus), usable(success), success.hasSuffix("こと"),
              rewrite.utf8.count + max(investigate.utf8.count, fix.utf8.count) + 2 <= 24_000 else {
            SupplementDiagnostic.report?(.invalidPhrase)
            return nil
        }
        return self
    }
}

struct RewriteResult: Codable, Sendable {
    let rewrite: String
    let warnings: [String]
    let supplement: RewriteSupplement?
    let scope: RewriteScope?

    init(original: String, rewrite: String, supplement: RewriteSupplement? = nil, scope: RewriteScope? = nil) throws {
        guard rewrite.utf8.count <= 24_000,
              !rewrite.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw RewriteError.invalidResponse
        }
        let validSupplement = supplement.flatMap { $0.range(in: rewrite) == nil ? nil : $0 }
        let validScope = scope.flatMap { $0.validated(original: original, rewrite: rewrite) }
        guard Self.isApplicable(rewrite, to: original) || validSupplement != nil || validScope != nil else {
            throw RewriteError.emptyOrUnchanged
        }
        let before = Self.numbers(in: original)
        let after = Self.numbers(in: rewrite)
        self.rewrite = rewrite
        self.warnings = before == after ? [] : ["numeric_tokens_changed"]
        self.supplement = validScope == nil ? validSupplement : nil
        self.scope = validScope
    }

    func respectingScope(of request: RewriteRequest) throws -> Self {
        guard request.refinementOriginal != nil, let choice = RewriteScope.Choice(draft: request.original) else { return self }
        guard scope == nil, choice.accepts(rewrite) else {
            SupplementDiagnostic.report?(.restricted)
            throw RewriteError.invalidResponse
        }
        if let supplement, let range = supplement.range(in: rewrite),
           !choice.accepts(rewrite.replacingCharacters(in: range, with: supplement.replacement)) {
            SupplementDiagnostic.report?(.restricted)
            return try Self(original: request.original, rewrite: rewrite)
        }
        return self
    }

    static func isApplicable(_ draft: String, to original: String) -> Bool {
        let body = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        return draft.utf8.count <= 24_000 && !body.isEmpty && body != original.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func numbers(in text: String) -> [String] {
        let pattern = /[+＋−－-]?(?:\p{Nd}+(?:[.,:\/．：／]\p{Nd}+)*|[〇零一二三四五六七八九十百千万億兆壱弐参]+(?=回|度|件|個|人|本|枚|台|円|名|日|週間|分|秒|時間|時|年|月|つ|歳|倍|階|段|番|行|ページ|割|パーセント|ミリ秒|バイト|要素|項目))/
        return text.matches(of: pattern).compactMap { match in
            let suffix = text[match.range.upperBound...]
            if match.output == "十",
               !text[..<match.range.lowerBound].contains(/(?:\p{Nd}|[〇零一二三四五六七八九十百千万億兆壱弐参])[\p{Zs}\t]*時[\p{Zs}\t]*$/),
               suffix.prefixMatch(of: /分(?:に(?:検証|確認|調査|検討|説明|理解)|な(?:検証|確認|調査|説明|テスト|情報|証拠|余裕|根拠))/) != nil {
                return nil
            }
            if match.output == "一", suffix.hasPrefix("時的") { return nil }
            return String(match.output)
                .folding(options: .widthInsensitive, locale: nil)
                .replacingOccurrences(of: "−", with: "-")
        }
    }
}
