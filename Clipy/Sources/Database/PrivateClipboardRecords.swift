import AppKit
import GRDB
import SQLiteData

struct PrivateClipboardRecord {
    let kind: PrivateClipboardCipher.Kind
    let id: String
    let parentID: String

    init(_ kind: PrivateClipboardCipher.Kind, _ id: String, parentID: String = "") {
        self.kind = kind
        self.id = id
        self.parentID = parentID
    }

    func context(for field: PrivateClipboardCipher.Field) -> String {
        [kind.rawValue, id, parentID, field.rawValue].joined(separator: "|")
    }

    init(row: Row) throws {
        let rawKind: DatabaseValue = row["kind"]
        let rawID: DatabaseValue = row["id"]
        let rawParent: DatabaseValue = row["parentID"]
        guard case let .string(kindName) = rawKind.storage, let kind = PrivateClipboardCipher.Kind(rawValue: kindName),
              case let .string(id) = rawID.storage, case let .string(parentID) = rawParent.storage else {
            throw PrivateClipboardError.invalidRecord
        }
        self.init(kind, id, parentID: parentID)
    }

    func store<Display: Encodable, Original: Encodable, Thumbnail: Encodable>(
        _ connection: Database,
        cipher: PrivateClipboardCipher,
        display: Display,
        original: Original?,
        thumbnail: Thumbnail?
    ) throws {
        try connection.execute(
            sql: """
                INSERT INTO privateClipboardRecords (kind, id, parentID, display, original, thumbnail)
                VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT (kind, id) DO UPDATE SET
                    parentID = excluded.parentID, display = excluded.display,
                    original = excluded.original, thumbnail = excluded.thumbnail
                """,
            arguments: [
                kind.rawValue, id, parentID, try cipher.encode(display, at: self, field: .display),
                try original.map { try cipher.encode($0, at: self, field: .original) },
                try thumbnail.map { try cipher.encode($0, at: self, field: .thumbnail) }
            ]
        )
    }

    func storeDisplay<Display: Encodable>(_ connection: Database, cipher: PrivateClipboardCipher, display: Display) throws {
        try connection.execute(
            sql: "UPDATE privateClipboardRecords SET display = ? WHERE kind = ? AND id = ?",
            arguments: [try cipher.encode(display, at: self, field: .display), kind.rawValue, id]
        )
    }

    func delete(from connection: Database) throws {
        try connection.execute(sql: "DELETE FROM privateClipboardRecords WHERE kind = ? AND id = ?", arguments: [kind.rawValue, id])
    }
}

struct PrivateHistoryDisplay: Codable, Equatable {
    let id: String
    var title: String
    var ocrText: String?
    let pasteboardTypes: [NSPasteboard.PasteboardType]
    let createdAt: Int
    var updateAt: Int
    var deviceID: String?
    let hasThumbnail: Bool

    init(_ history: PasteboardHistory, hasThumbnail: Bool) {
        id = history.id.rawValue
        title = history.title
        ocrText = history.ocrText
        pasteboardTypes = history.pasteboardTypes
        createdAt = history.createdAt
        updateAt = history.updateAt
        deviceID = history.deviceID
        self.hasThumbnail = hasThumbnail
    }

    var history: PasteboardHistory {
        PasteboardHistory(
            id: .init(rawValue: id),
            title: title,
            ocrText: ocrText,
            pasteboardTypes: pasteboardTypes,
            createdAt: createdAt,
            updateAt: updateAt,
            deviceID: deviceID
        )
    }
}

struct PrivateClipboardThumbnail: Codable, Equatable {
    let kind: String
    let data: Data

    init(_ asset: PasteboardHistoryThumbnailAsset) {
        kind = asset.kind.rawValue
        data = asset.data
    }

    init?(content: PasteboardContent) {
        if let data = content.colorCodeImage?.tiffRepresentation {
            self.kind = PasteboardHistoryThumbnailAsset.Kind.colorCode.rawValue
            self.data = data
        } else if let data = content.thumbnailImage?.tiffRepresentation {
            self.kind = PasteboardHistoryThumbnailAsset.Kind.image.rawValue
            self.data = data
        } else {
            return nil
        }
    }

    func asset(id: PasteboardHistory.ID) throws -> PasteboardHistoryThumbnailAsset {
        guard let kind = PasteboardHistoryThumbnailAsset.Kind(rawValue: kind) else {
            throw PrivateClipboardError.invalidRecord
        }
        return PasteboardHistoryThumbnailAsset(pasteboardHistoryID: id, kind: kind, data: data)
    }
}

struct PrivateClipboardTitle: Codable {
    let title: String
}

struct PrivateSavedTab: Identifiable, Equatable {
    let id: String
    let name: String
}

struct PrivateSavedItem: Identifiable, Equatable {
    let id: String
    let title: String
}

struct PrivateSnippetSummary: Identifiable, Equatable {
    let id: String
    let title: String
}

struct PrivateSnippetDisplay: Codable {
    let title: String
    let revision: UUID
}

struct PrivateSnippetText: Codable {
    let text: String
    let revision: UUID
}

struct PrivateSavedDisplay: Codable {
    let title: String
    let hasThumbnail: Bool
    let pasteboardTypes: [NSPasteboard.PasteboardType]
}

extension PrivateClipboardCipher {
    func historyDisplay(_ row: Row) throws -> PrivateHistoryDisplay {
        let record = try PrivateClipboardRecord(row: row)
        let display = try decode(PrivateHistoryDisplay.self, from: row, at: record, field: .display)
        guard record.kind == .history, historyStorageID(.init(rawValue: display.id)) == record.id else {
            throw PrivateClipboardError.invalidRecord
        }
        return display
    }

    func content(_ row: Row, expectedTypes: [NSPasteboard.PasteboardType]) throws -> PasteboardContent {
        let record = try PrivateClipboardRecord(row: row)
        let assets = try decode([PasteboardContent.Asset].self, from: row, at: record, field: .original)
        guard let content = PasteboardContent(assets: assets), content.types == expectedTypes else {
            throw PrivateClipboardError.invalidRecord
        }
        return content
    }

    func snippet(_ row: Row) throws -> (title: String, body: String) {
        let record = try PrivateClipboardRecord(row: row)
        let display = try decode(PrivateSnippetDisplay.self, from: row, at: record, field: .display)
        let original = try decode(PrivateSnippetText.self, from: row, at: record, field: .original)
        guard display.revision == original.revision else { throw PrivateClipboardError.invalidRecord }
        return (display.title, original.text)
    }

    func thumbnail(_ row: Row, expected: Bool) throws -> PrivateClipboardThumbnail? {
        let value: DatabaseValue = row["thumbnail"]
        guard value.isNull != expected else { throw PrivateClipboardError.invalidRecord }
        guard expected else { return nil }
        let record = try PrivateClipboardRecord(row: row)
        return try decode(PrivateClipboardThumbnail.self, from: row, at: record, field: .thumbnail)
    }
}

extension PrivateClipboardStore {
    static let displayColumns = "kind, id, parentID, display"

    static func historyRow(
        _ connection: Database,
        storageID: String,
        columns: String = displayColumns
    ) throws -> Row? {
        try Row.fetchOne(connection, sql: "SELECT \(columns) FROM privateClipboardRecords WHERE kind = 'history' AND id = ?", arguments: [storageID])
    }

    static func orderedHistories(_ connection: Database, cipher: PrivateClipboardCipher, sortsByCreatedAt: Bool) throws -> [PrivateHistoryDisplay] {
        try Row.fetchAll(connection, sql: "SELECT \(displayColumns) FROM privateClipboardRecords WHERE kind = 'history' ORDER BY rowid")
            .map(cipher.historyDisplay)
            .sorted { sortsByCreatedAt ? $0.createdAt > $1.createdAt : $0.updateAt > $1.updateAt }
    }

    static func saveHistory(
        _ history: PasteboardHistory,
        content: PasteboardContent,
        thumbnail: PrivateClipboardThumbnail?,
        connection: Database,
        cipher: PrivateClipboardCipher
    ) throws {
        let record = PrivateClipboardRecord(.history, cipher.historyStorageID(history.id))
        let display = PrivateHistoryDisplay(history, hasThumbnail: thumbnail != nil)
        try record.store(connection, cipher: cipher, display: display, original: content.assets, thumbnail: thumbnail)
    }

    static func migrateLegacyHistories(_ connection: Database, cipher: PrivateClipboardCipher) throws {
        let invalidReferences = try Bool.fetchOne(connection, sql: """
            SELECT EXISTS (
                SELECT 1 FROM pasteboardHistoryAssets AS assets
                LEFT JOIN pasteboardHistories AS history ON assets.pasteboardHistoryID = history.id
                WHERE history.id IS NULL
                UNION ALL
                SELECT 1 FROM pasteboardHistoryThumbnailAssets AS thumbnails
                LEFT JOIN pasteboardHistories AS history ON thumbnails.pasteboardHistoryID = history.id
                WHERE history.id IS NULL
            )
            """)
        guard invalidReferences == false else { throw PrivateClipboardError.invalidRecord }
        let histories = try PasteboardHistory.all.fetchCursor(connection)
        var count = 0
        while let history = try histories.next() {
            let assets = try PasteboardHistoryAsset.where { $0.pasteboardHistoryID.eq(history.id) }.order(by: \.index).fetchAll(connection)
            let thumbnail = try PasteboardHistoryThumbnailAsset.find(history.id).fetchOne(connection).map(PrivateClipboardThumbnail.init)
            guard assets.map(\.index).elementsEqual(assets.indices),
                  let content = PasteboardContent(assets: assets.map({ .init(type: $0.pasteboardType, data: $0.data) })),
                  content.types == history.pasteboardTypes else {
                throw PrivateClipboardError.invalidRecord
            }
            try saveHistory(history, content: content, thumbnail: thumbnail, connection: connection, cipher: cipher)
            guard let row = try historyRow(connection, storageID: cipher.historyStorageID(history.id), columns: "*"),
                  try cipher.historyDisplay(row).history == history,
                  try cipher.content(row, expectedTypes: history.pasteboardTypes) == content,
                  try cipher.thumbnail(row, expected: thumbnail != nil) == thumbnail else {
                throw PrivateClipboardError.invalidRecord
            }
            count += 1
        }
        guard try Int.fetchOne(connection, sql: "SELECT count(*) FROM privateClipboardRecords") == count else {
            throw PrivateClipboardError.invalidRecord
        }
    }

    static func verifyRecords(_ connection: Database, cipher: PrivateClipboardCipher) throws {
        let records = try Row.fetchCursor(connection, sql: "SELECT * FROM privateClipboardRecords")
        while let row = try records.next() {
            let record = try PrivateClipboardRecord(row: row)
            switch record.kind {
            case .history:
                let display = try cipher.historyDisplay(row)
                _ = try cipher.content(row, expectedTypes: display.pasteboardTypes)
                _ = try cipher.thumbnail(row, expected: display.hasThumbnail)?.asset(id: display.history.id)
            case .savedTab:
                _ = try cipher.decode(PrivateClipboardTitle.self, from: row, at: record, field: .display)
            case .savedItem:
                let display = try cipher.decode(PrivateSavedDisplay.self, from: row, at: record, field: .display)
                _ = try cipher.content(row, expectedTypes: display.pasteboardTypes)
                _ = try cipher.thumbnail(row, expected: display.hasThumbnail)
                guard try namedRow(connection, kind: .savedTab, id: record.parentID) != nil else {
                    throw PrivateClipboardError.invalidRecord
                }
            case .privateSnippet:
                _ = try cipher.snippet(row)
            }
        }
    }

    static func namedRow(_ connection: Database, kind: PrivateClipboardCipher.Kind, id: String) throws -> Row? {
        try Row.fetchOne(connection, sql: "SELECT * FROM privateClipboardRecords WHERE kind = ? AND id = ?", arguments: [kind.rawValue, id])
    }

    static func deleteHistory(_ connection: Database, cipher: PrivateClipboardCipher, id: PasteboardHistory.ID) throws {
        let storageID = cipher.historyStorageID(id)
        guard let row = try historyRow(connection, storageID: storageID, columns: "*") else { return }
        let display = try cipher.historyDisplay(row)
        _ = try cipher.content(row, expectedTypes: display.pasteboardTypes)
        _ = try cipher.thumbnail(row, expected: display.hasThumbnail)
        try PrivateClipboardRecord(.history, storageID).delete(from: connection)
    }
}
