import Foundation

enum SnippetTestOutcome: Equatable {
    case inserted, supplementOnly, missing, notOffered, alreadyPresent

    static func evaluate(expected: String, request: RewriteRequest, result: RewriteResult?, offered: [GlossaryTerm]? = nil) -> Self {
        if SnippetNameMatcher(request.original).contains(expected) { return .alreadyPresent }
        if !(offered ?? request.terms).contains(where: { $0.name.utf8.elementsEqual(expected.utf8) }) { return .notOffered }
        if SnippetNameMatcher(result?.rewrite ?? request.original).contains(expected) { return .inserted }
        if let supplement = result?.supplement, SnippetNameMatcher(supplement.replacement).contains(expected) {
            return .supplementOnly
        }
        return .missing
    }

    var description: String {
        switch self {
        case .inserted: "基本案に正式登録名が新しく入りました。"
        case .supplementOnly: "基本案には入らず、任意の補足だけに出現しました。"
        case .missing: "基本案にも補足にも正式登録名が出現しませんでした。"
        case .notOffered: "この登録語は今回の候補に含まれず、用語集による置き換えは判定できません。"
        case .alreadyPresent: "原文に正式登録名があるため、新しい置き換えとしては判定しません。"
        }
    }
}

enum SnippetRewriteTest {
    @MainActor
    static func run(
        backend: RewriteBackend = .codex,
        read: () -> String? = { readLine() },
        write: (String) -> Void = { FileHandle.standardOutput.write(Data(($0 + "\n").utf8)) },
        loadTerms: () throws -> [GlossaryTerm] = RewriteRequest.loadTerms,
        generate: (RewriteBackend, RewriteRequest, TimeInterval) async throws -> SnippetGeneration = { backend, request, deadline in
            if backend.isOnDevice { return try await AppleRewrite.evaluate(request, deadline: deadline) }
            return try await SnippetGeneration(offered: request.terms) {
                try await backend.generate(request, deadline: deadline)
            }
        }
    ) async {
        let local = backend.isOnDevice
        let actionTitle = local ? "処理する" : "送信する"
        let canceled = local ? "処理せずに中止しました。" : "送信せずに中止しました。"
        write("""
            Clipy スニペットテスト
            原文を1行入力し、期待する登録名・一覧の番号・対照用の0を指定してください。
            例　着地直前に押したジャンプ操作を着地時に実行してください。 → Input buffering
            対照例　ジャンプの操作説明にある誤字だけ直してください。操作は変更しないでください。 → 0
            原文の入力欄で空行を送ると終了します。
            """)
        var issuedNumbers: Set<Int> = []
        while true {
            write("")
            write("原文を入力してください（空行で終了）。")
            guard let original = read(), !original.isEmpty else { return }
            do {
                let terms = try loadTerms()
                let request = try RewriteRequest.prepare(original: original, terms: terms)
                write("期待する正式登録名か番号を入力してください。? で一覧、0 で対照、空行で中止。")
                var answer = read()
                while answer?.trimmingCharacters(in: .whitespacesAndNewlines) == "?" {
                    if terms.isEmpty { write("有効な登録語はありません。") }
                    for (index, term) in terms.enumerated() {
                        write("\(index + 1)　\(ClipyTextDisplay.visible(term.name))")
                    }
                    write("期待する正式登録名か番号を入力してください。0 で対照、空行で中止。")
                    answer = read()
                }
                guard let answer else { return }
                let choice = answer.trimmingCharacters(in: .whitespacesAndNewlines)
                if choice.isEmpty {
                    write(canceled)
                    continue
                }
                let expected: GlossaryTerm?
                if choice == "0" {
                    expected = nil
                } else if let named = terms.first(where: { $0.name.utf8.elementsEqual(choice.utf8) }) {
                    expected = named
                } else if let index = Int(choice), index > 0 && index <= terms.count {
                    expected = terms[index - 1]
                } else {
                    write("その名前・番号の有効な登録語が見つかりません。\(canceled)")
                    continue
                }

                if let expected {
                    write("期待する登録名（手元の判定にのみ使用）　\(ClipyTextDisplay.visible(expected.name))")
                    if SnippetNameMatcher(original).contains(expected.name) {
                        write("原文に期待語があるため、新しい置き換えとしては判定しません。")
                    }
                } else {
                    write("対照　どの登録語も新規に入らないことを確認")
                }

                write(local ? "処理先　Apple（このMacの端末内）" : "送信先　\(backend.submissionName)")
                write("\(actionTitle)原文　\n\(ClipyTextDisplay.visible(original))")
                write("\(actionTitle)範囲　Clipy用語の名前と定義（\(request.glossaryScope)）")
                if local {
                    write("外部には送信せず、このMacで処理します。用語集から関連候補を絞り、端末内モデルには原文と最大1件の定義を渡します。")
                } else if backend == .gemini {
                    write("専用キーで送信します。利用枠を消費し、料金が発生する場合があります。残量はこの画面では取得しません。")
                } else {
                    write("テスト1回で\(backend.displayName)を1回利用します。アカウントの利用枠や料金が適用される場合があります。残量はこの画面では取得しません。")
                }
                guard issuedNumbers.count < 900_000 else {
                    write("確認番号を発行できません。テストを起動し直してください。")
                    return
                }
                var number: Int
                repeat { number = Int.random(in: 100_000...999_999) }
                while !issuedNumbers.insert(number).inserted
                write("\(actionTitle)には確認番号 \(number) を入力してください。? で用語の名前と定義を確認できます。")
                var confirmation = read()
                while confirmation?.trimmingCharacters(in: .whitespacesAndNewlines) == "?" {
                    write("\(actionTitle)Clipy用語の名前と定義（\(request.glossaryScope)）")
                    if request.terms.isEmpty { write("対象となる登録語はありません。") }
                    for term in request.terms {
                        write("・\(ClipyTextDisplay.visible(term.name))　\(ClipyTextDisplay.visible(term.definition))")
                    }
                    write("\(actionTitle)には確認番号 \(number) を入力してください。")
                    confirmation = read()
                }
                guard let consent = confirmation else { return }
                guard consent.trimmingCharacters(in: .whitespacesAndNewlines) == String(number) else {
                    write(canceled)
                    continue
                }

                let deadline = ProcessInfo.processInfo.systemUptime + 55
                let generation = try await generate(backend, request, deadline)
                let result = generation.result
                if local {
                    let name = generation.offered.first.map { ClipyTextDisplay.visible($0.name) } ?? "なし"
                    write("端末内モデルに渡した定義　\(name)")
                }
                write("原文\n\(ClipyTextDisplay.visible(original))")
                write("基本案\n\(ClipyTextDisplay.visible(result?.rewrite ?? original))")
                if result == nil { write("書き換え結果は原文のままです。") }
                if result?.warnings.contains("numeric_tokens_changed") == true {
                    write("注意　数値や時刻に違いがあります。原文と基本案を照らし合わせてください。")
                }
                if let supplement = result?.supplement {
                    write("任意の補足\n\(ClipyTextDisplay.visible(supplement.replacement))\n理由　\(ClipyTextDisplay.visible(supplement.reason))")
                }
                if let expected {
                    let outcome = SnippetTestOutcome.evaluate(expected: expected.name, request: request, result: result, offered: generation.offered)
                    write("判定　\(outcome.description)")
                }
                reportNewNames(excluding: expected?.name, terms: terms, request: request, result: result, write: write)
                write("登録名の出現を確認するテストです。文脈に合うかは原文と基本案を見比べてください。")
            } catch {
                let failure = error as? RewriteError ?? .processFailure
                write("エラー　\(failure.errorDescription ?? "テストを完了できませんでした。")")
            }
        }
    }

    private static func reportNewNames(
        excluding expected: String?, terms: [GlossaryTerm], request: RewriteRequest,
        result: RewriteResult?, write: (String) -> Void
    ) {
        let original = SnippetNameMatcher(request.original)
        let base = SnippetNameMatcher(result?.rewrite ?? request.original)
        let supplemental = result?.supplement.map { SnippetNameMatcher($0.replacement) }
        var baseNames: [String] = []
        var supplementalNames: [String] = []
        for term in terms where term.name != expected && !original.contains(term.name) {
            if base.contains(term.name) {
                baseNames.append(ClipyTextDisplay.visible(term.name))
            } else if supplemental?.contains(term.name) == true {
                supplementalNames.append(ClipyTextDisplay.visible(term.name))
            }
        }
        if baseNames.isEmpty && supplementalNames.isEmpty {
            if expected == nil { write("判定　新規の正式登録名はありません。") }
        } else {
            let label = expected == nil ? "新規の正式登録名" : "期待語以外の新規登録名"
            if !baseNames.isEmpty { write("基本案の\(label)　\(baseNames.joined(separator: "、"))") }
            if !supplementalNames.isEmpty { write("任意の補足だけに入った\(label)　\(supplementalNames.joined(separator: "、"))") }
        }
    }
}
