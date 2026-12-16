import AppKit
import Dependencies
import GRDB
import SQLiteData

struct PrivateClipboardRepository {
    @Dependency(\.privateClipboardStore)
    private var store

    func tabs() throws -> [PrivateSavedTab] {
        try store.read { connection, cipher in
            try Self.labels(.savedTab, connection: connection, cipher: cipher)
                .map { PrivateSavedTab(id: $0.id, name: $0.title) }
        }
    }

    func savedItems(tabID: String) throws -> [PrivateSavedItem] {
        try store.read { connection, cipher in
            try Row.fetchAll(
                connection,
                sql: """
                    SELECT \(PrivateClipboardStore.displayColumns) FROM privateClipboardRecords
                    WHERE kind = 'savedItem' AND parentID = ? ORDER BY rowid DESC
                    """,
                arguments: [tabID]
            ).map { row in
                let record = try PrivateClipboardRecord(row: row)
                let display = try cipher.decode(PrivateSavedDisplay.self, from: row, at: record, field: .display)
                return PrivateSavedItem(id: record.id, title: display.title)
            }
        }
    }

    func createTab(name: String) throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw PrivateClipboardError.invalidInput }
        try store.write { connection, cipher in
            try PrivateClipboardRecord(.savedTab, UUID().uuidString)
                .store(connection, cipher: cipher, display: PrivateClipboardTitle(title: name), original: nil as Data?, thumbnail: nil as Data?)
        }
    }

    func saveHistory(_ historyID: PasteboardHistory.ID, to tabID: String) throws {
        try store.write { connection, cipher in
            _ = try Self.title(id: tabID, kind: .savedTab, connection: connection, cipher: cipher)
            let storageID = cipher.historyStorageID(historyID)
            guard let row = try PrivateClipboardStore.historyRow(connection, storageID: storageID, columns: "*") else {
                throw PrivateClipboardError.notFound
            }
            let history = try cipher.historyDisplay(row)
            let content = try cipher.content(row, expectedTypes: history.pasteboardTypes)
            let thumbnail = try cipher.thumbnail(row, expected: history.hasThumbnail)
            let title = history.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let display = PrivateSavedDisplay(
                title: title.isEmpty ? history.history.typedTitle : title,
                hasThumbnail: history.hasThumbnail,
                pasteboardTypes: history.pasteboardTypes
            )
            let record = PrivateClipboardRecord(.savedItem, UUID().uuidString, parentID: tabID)
            try record.store(connection, cipher: cipher, display: display, original: content.assets, thumbnail: thumbnail)
        }
    }

    func savedContent(id: String) throws -> PasteboardContent {
        try store.read { connection, cipher in
            let row = try Self.requiredRow(id: id, kind: .savedItem, connection: connection)
            let record = try PrivateClipboardRecord(row: row)
            let display = try cipher.decode(PrivateSavedDisplay.self, from: row, at: record, field: .display)
            return try cipher.content(row, expectedTypes: display.pasteboardTypes)
        }
    }

    func deleteSavedItem(id: String) throws {
        try store.write { connection, cipher in
            let row = try Self.requiredRow(id: id, kind: .savedItem, connection: connection)
            try Self.deleteSavedItem(row, connection: connection, cipher: cipher)
        }
    }

    func deleteTab(id: String) throws {
        try store.write { connection, cipher in
            _ = try Self.title(id: id, kind: .savedTab, connection: connection, cipher: cipher)
            let items = try Row.fetchCursor(
                connection, sql: "SELECT * FROM privateClipboardRecords WHERE kind = 'savedItem' AND parentID = ?", arguments: [id]
            )
            // Verify each encrypted record before removing the entire group.
            var records = [PrivateClipboardRecord]()
            while let row = try items.next() {
                records.append(try Self.verifiedSavedItem(row, cipher: cipher))
            }
            for record in records {
                try record.delete(from: connection)
            }
            try PrivateClipboardRecord(.savedTab, id).delete(from: connection)
        }
    }

    func snippets() throws -> [PrivateSnippetSummary] {
        try store.read { connection, cipher in
            try Row.fetchAll(
                connection,
                sql: "SELECT \(PrivateClipboardStore.displayColumns) FROM privateClipboardRecords WHERE kind = 'privateSnippet' ORDER BY rowid"
            ).map { row in
                let record = try PrivateClipboardRecord(row: row)
                let display = try cipher.decode(PrivateSnippetDisplay.self, from: row, at: record, field: .display)
                return PrivateSnippetSummary(id: record.id, title: display.title)
            }
        }
    }

    func snippet(id: String) throws -> (title: String, body: String) {
        try store.read { connection, cipher in
            try Self.snippet(id: id, connection: connection, cipher: cipher)
        }
    }

    func saveSnippet(id: String? = nil, title: String, body: String) throws {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, !body.isEmpty else { throw PrivateClipboardError.invalidInput }
        try store.write { connection, cipher in
            if let id {
                _ = try Self.snippet(id: id, connection: connection, cipher: cipher)
            }
            let revision = UUID()
            try PrivateClipboardRecord(.privateSnippet, id ?? UUID().uuidString).store(
                connection, cipher: cipher, display: PrivateSnippetDisplay(title: title, revision: revision),
                original: PrivateSnippetText(text: body, revision: revision), thumbnail: nil as Data?
            )
        }
    }

    func deleteSnippet(id: String) throws {
        try store.write { connection, cipher in
            _ = try Self.snippet(id: id, connection: connection, cipher: cipher)
            try PrivateClipboardRecord(.privateSnippet, id).delete(from: connection)
        }
    }

    private static func labels(
        _ kind: PrivateClipboardCipher.Kind, connection: Database, cipher: PrivateClipboardCipher
    ) throws -> [(id: String, title: String)] {
        try Row.fetchAll(
            connection, sql: "SELECT \(PrivateClipboardStore.displayColumns) FROM privateClipboardRecords WHERE kind = ? ORDER BY rowid",
            arguments: [kind.rawValue]
        ).map { row in
            let record = try PrivateClipboardRecord(row: row)
            let display = try cipher.decode(PrivateClipboardTitle.self, from: row, at: record, field: .display)
            return (record.id, display.title)
        }
    }

    private static func requiredRow(id: String, kind: PrivateClipboardCipher.Kind, connection: Database) throws -> Row {
        guard let row = try PrivateClipboardStore.namedRow(connection, kind: kind, id: id) else {
            throw PrivateClipboardError.notFound
        }
        return row
    }

    private static func title(
        id: String, kind: PrivateClipboardCipher.Kind, connection: Database, cipher: PrivateClipboardCipher
    ) throws -> String {
        guard let row = try Row.fetchOne(
            connection, sql: "SELECT \(PrivateClipboardStore.displayColumns) FROM privateClipboardRecords WHERE kind = ? AND id = ?",
            arguments: [kind.rawValue, id]
        ) else { throw PrivateClipboardError.notFound }
        let record = try PrivateClipboardRecord(row: row)
        return try cipher.decode(PrivateClipboardTitle.self, from: row, at: record, field: .display).title
    }

    private static func snippet(
        id: String, connection: Database, cipher: PrivateClipboardCipher
    ) throws -> (title: String, body: String) {
        let row = try requiredRow(id: id, kind: .privateSnippet, connection: connection)
        return try cipher.snippet(row)
    }

    private static func deleteSavedItem(_ row: Row, connection: Database, cipher: PrivateClipboardCipher) throws {
        try verifiedSavedItem(row, cipher: cipher).delete(from: connection)
    }

    private static func verifiedSavedItem(_ row: Row, cipher: PrivateClipboardCipher) throws -> PrivateClipboardRecord {
        let record = try PrivateClipboardRecord(row: row)
        let display = try cipher.decode(PrivateSavedDisplay.self, from: row, at: record, field: .display)
        _ = try cipher.content(row, expectedTypes: display.pasteboardTypes)
        _ = try cipher.thumbnail(row, expected: display.hasThumbnail)
        return record
    }
}
