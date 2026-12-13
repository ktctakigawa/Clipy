import Foundation

struct GlossaryTerm: Equatable, Sendable {
    let name: String
    let definition: String

    static func hasGuidance(_ text: String) -> Bool {
        text.contains(/【(?:適用|除外|区別)】/)
    }

    var meaning: String {
        guard let tag = definition.firstMatch(of: /【(?:適用|除外|区別)】/) else { return definition }
        return definition[..<tag.range.lowerBound].trimmingCharacters(in: .whitespaces)
    }

    var application: String? {
        guard let tag = definition.range(of: "【適用】") else { return nil }
        return String(definition[tag.upperBound...].prefix { $0 != "【" })
    }

    var matchingText: String {
        guard let application else { return meaning }
        return meaning + " " + application
    }
}

enum ClipyTextDisplay {
    static func visible(_ text: String) -> String {
        var safe = ""
        for scalar in text.unicodeScalars {
            if scalar == "\n" { safe.append("\n"); continue }
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator:
                safe.append("\\u{\(String(scalar.value, radix: 16, uppercase: true))}")
            default:
                safe.unicodeScalars.append(scalar)
            }
        }
        return safe
    }
}

enum ClipyContextError: LocalizedError {
    case missingConfiguration, invalidGlossary, invalidExamples, emptyGlossary, modelUnavailable, invalidSelection, timeout

    var errorDescription: String? {
        switch self {
        case .missingConfiguration: "Clipyで管理ファイルの場所を設定してください。"
        case .invalidGlossary: "Clipyの管理ファイルを読み込めませんでした。用語名の重複やファイルの形式を確認してください。"
        case .invalidExamples: "用語判定データが見つかりません。Clipy Contextのアプリを再ビルドしてください。"
        case .emptyGlossary: "有効な用語と説明がありません。"
        case .modelUnavailable: "このMacで文章の照合と判断に必要な端末内モデルを利用できません。"
        case .invalidSelection: "空白以外の文章を選択してください。最大3,000文字まで提案できます。"
        case .timeout: "用語の提案が時間内に完了しませんでした。"
        }
    }
}

struct Glossary {
    private struct Document: Decodable {
        let version: Int
        let folders: [Folder]
    }

    private struct Folder: Decodable {
        let enabled: Bool?
        let snippets: [Snippet]
    }

    private struct Snippet: Decodable {
        let title: String
        let content: String
        let enabled: Bool?
    }

    static func load(allowEmpty: Bool = false) throws -> [GlossaryTerm] {
        let path = UserDefaults.standard.persistentDomain(forName: "com.clipy-app.Clipy")?["managedSnippetFilePath"] as? String
        guard let path, (path as NSString).expandingTildeInPath.hasPrefix("/") else {
            throw ClipyContextError.missingConfiguration
        }
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        return try load(from: url, allowEmpty: allowEmpty)
    }

    static func load(from url: URL, allowEmpty: Bool = false) throws -> [GlossaryTerm] {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, size <= 16 * 1024 * 1024,
              let data = try? Data(contentsOf: url) else {
            throw ClipyContextError.invalidGlossary
        }
        return try decode(data, allowEmpty: allowEmpty)
    }

    static func decode(_ data: Data, allowEmpty: Bool = false) throws -> [GlossaryTerm] {
        let utf8BOM: [UInt8] = [0xEF, 0xBB, 0xBF]
        let json = data.starts(with: utf8BOM) ? Data(data.dropFirst(utf8BOM.count)) : data
        guard let document = try? JSONDecoder().decode(Document.self, from: json), document.version == 1 else {
            throw ClipyContextError.invalidGlossary
        }

        let titlePrefix = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "★"))
        var names = Set<String>()
        var terms: [GlossaryTerm] = []
        for folder in document.folders where folder.enabled != false {
            for snippet in folder.snippets where snippet.enabled != false {
                let name = snippet.title.trimmingCharacters(in: titlePrefix)
                let content = snippet.content.trimmingCharacters(in: .whitespacesAndNewlines)
                let prefix = name + "："
                guard !name.isEmpty, !name.contains(where: \.isNewline),
                      content.hasPrefix(prefix) else { continue }
                let definition = content.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !definition.isEmpty, !definition.contains(where: \.isNewline) else { continue }
                let term = GlossaryTerm(name: name, definition: definition)
                guard !term.meaning.isEmpty else { continue }
                guard names.insert(name).inserted else { throw ClipyContextError.invalidGlossary }
                terms.append(term)
            }
        }
        guard allowEmpty || !terms.isEmpty else { throw ClipyContextError.emptyGlossary }
        return terms
    }
}

struct Candidate: Equatable, Sendable {
    let term: GlossaryTerm
    let quote: String
}

enum ContextConversion {
    static func check(_ text: String) throws {
        guard text.utf8.count <= 12_000, text.count <= 3_000,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ClipyContextError.invalidSelection
        }
    }

    static func applying(_ candidates: [Candidate], to original: String) -> String {
        guard !candidates.isEmpty else { return original }
        let list = candidates.compactMap { candidate -> String? in
            let meaning = candidate.term.meaning
            return meaning.isEmpty ? nil : "- \(candidate.term.name)（\(meaning)）"
        }.joined(separator: "\n")
        guard !list.isEmpty else { return original }
        return original + "\n\n用語の補足（上の依頼の対象・条件・禁止事項を優先）\n" + list
    }
}
