import AppKit
import Combine
import CryptoKit
import Dependencies
import GRDB
import SQLiteData
import Testing
@testable import Clipy

@MainActor
struct PrivateClipboardStoreTests {
    @Test
    func migratesLegacyHistoryAndRemovesPlaintextAndSearchIndex() throws {
        let fixture = try Fixture()
        let database = try fixture.openDatabase()
        let secret = "ClipySyntheticUndeleted\(UUID().uuidString)"
        let deleted = "ClipySyntheticAlreadyDeleted\(UUID().uuidString)"
        let ocr = "ClipySyntheticOCR\(UUID().uuidString)"
        let content = try #require(PasteboardContent(assets: [
            .init(type: .string, data: Data(secret.utf8)),
            .init(type: .rtf, data: Data("multiple formats".utf8))
        ]))
        let id = PasteboardHistory.ID(rawValue: content.hash)
        let previous = try #require(PasteboardContent(string: deleted))
        let thumbnailBytes = Data("ClipySyntheticThumbnail\(UUID().uuidString)".utf8)
        try insertLegacyHistory(previous, database: database)
        try insertLegacyHistory(content, ocr: ocr, thumbnail: thumbnailBytes, database: database)
        let deletedID = PasteboardHistory.ID(rawValue: previous.hash)
        try database.write { connection in
            try PasteboardHistory.delete().where { $0.id.eq(deletedID) }.execute(connection)
        }
        #expect(try fixture.databaseFiles().contains { $0.range(of: Data(secret.utf8)) != nil })

        let store = PrivateClipboardStore.open(database: database, key: fixture.key)
        #expect(store.status == .ready)
        let history = repository(store)
        #expect(history.fetchContent(id: id) == content)
        #expect(history.fetchHistory(id: id)?.ocrText == ocr)
        #expect(history.fetchHistory(id: id)?.createdAt == 7)
        #expect(history.fetchHistory(id: id)?.updateAt == 8)
        #expect(history.fetchHistoryDetails(sortsByCreatedAt: true, includesThumbnailAsset: true, limit: 1)
            .first?.thumbnailAsset?.data == thumbnailBytes)
        try database.read { (connection: Database) throws in
            let oldSchema = try String.fetchAll(connection, sql: "SELECT name FROM sqlite_schema WHERE name LIKE '%pasteboardhistor%'")
            #expect(oldSchema.isEmpty)
            #expect(try connection.tableExists("snippetSearches"))
        }
        for file in try fixture.databaseFiles() {
            for value in [secret, deleted, ocr, id.rawValue] {
                #expect(file.range(of: Data(value.utf8)) == nil)
            }
            #expect(file.range(of: thumbnailBytes) == nil)
        }
        try database.close()
        let reopened = try fixture.openDatabase()
        let reopenedStore = PrivateClipboardStore.open(database: reopened, key: fixture.key)
        #expect(repository(reopenedStore).fetchContent(id: id) == content)
    }

    @Test
    func rollsBackMigrationWhenAnyLegacyRecordCannotBeRestored() throws {
        let fixture = try Fixture()
        let database = try fixture.openDatabase()
        let content = try #require(PasteboardContent(string: "Should survive a rolled back migration"))
        try insertLegacyHistory(content, database: database)
        let incompleteID = PasteboardHistory.ID(rawValue: "incomplete-record")
        try database.write { connection in
            try PasteboardHistory.insert {
                PasteboardHistory(
                    id: incompleteID, title: "Partially missing assets", ocrText: nil,
                    pasteboardTypes: [.string, .rtf], createdAt: 1, updateAt: 1, deviceID: nil
                )
            }.execute(connection)
            try PasteboardHistoryAsset.insert {
                PasteboardHistoryAsset.Draft(
                    pasteboardHistoryID: incompleteID, index: 0, pasteboardType: .string, data: Data("Recovered".utf8)
                )
            }.execute(connection)
        }

        let failed = PrivateClipboardStore.open(database: database, key: fixture.key)
        #expect(failed.status == .protectionFailed)
        repository(failed).deleteAll()
        try database.read { (connection: Database) throws in
            #expect(try PasteboardHistory.all.fetchAll(connection).count == 2)
            #expect(try connection.tableExists("pasteboardHistorySearches"))
            #expect(try !connection.tableExists("privateClipboardRecords"))
        }

        let malformedAssetID = PasteboardHistoryAsset.ID(rawValue: UUID())
        try database.write { connection in
            try PasteboardHistoryAsset.insert {
                PasteboardHistoryAsset(
                    id: malformedAssetID, pasteboardHistoryID: incompleteID, index: 2, pasteboardType: .rtf, data: Data("Recovered rich text".utf8)
                )
            }.execute(connection)
        }
        #expect(PrivateClipboardStore.open(database: database, key: fixture.key).status == .protectionFailed)

        try database.write { connection in
            try PasteboardHistoryAsset.find(malformedAssetID).update { $0.index = 1 }.execute(connection)
        }
        let retry = PrivateClipboardStore.open(database: database, key: fixture.key)
        #expect(repository(retry).fetchContent(id: incompleteID)?.stringValue == "Recovered")
        #expect(repository(retry).fetchContent(id: .init(rawValue: content.hash)) == content)
    }

    @Test
    func orphanedAssetPreventsRemovalOfTheLegacyTables() throws {
        let fixture = try Fixture()
        let database = try fixture.openDatabase()
        let orphanID = PasteboardHistoryAsset.ID(rawValue: UUID())
        try database.writeWithoutTransaction { connection in
            try connection.execute(sql: "PRAGMA foreign_keys = OFF")
            try PasteboardHistoryAsset.insert {
                PasteboardHistoryAsset(
                    id: orphanID, pasteboardHistoryID: .init(rawValue: "missing-history"),
                    index: 0, pasteboardType: .string, data: Data("Orphaned legacy data".utf8)
                )
            }.execute(connection)
            try connection.execute(sql: "PRAGMA foreign_keys = ON")
        }

        #expect(PrivateClipboardStore.open(database: database, key: fixture.key).status == .protectionFailed)
        try database.read { (connection: Database) throws in
            #expect(try PasteboardHistoryAsset.find(orphanID).fetchOne(connection)?.data == Data("Orphaned legacy data".utf8))
            #expect(try connection.tableExists("pasteboardHistories"))
            #expect(try !connection.tableExists("privateClipboardRecords"))
        }
    }

    @Test
    func resumesLegacyPageCleanupAfterAnOlderReadTransactionCloses() throws {
        let fixture = try Fixture()
        let database = try fixture.openDatabase()
        let secret = "CheckpointRequiredSyntheticLegacyData"
        let content = try #require(PasteboardContent(string: secret))
        try insertLegacyHistory(content, database: database)

        var configuration = Configuration()
        configuration.allowsUnsafeTransactions = true
        let reader = try DatabaseQueue(path: database.path, configuration: configuration)
        try reader.inDatabase { connection in
            try connection.execute(sql: "BEGIN DEFERRED TRANSACTION")
            _ = try PasteboardHistory.all.fetchAll(connection)
        }
        let blocked = PrivateClipboardStore.open(database: database, key: fixture.key)
        #expect(blocked.status == .cleanupPending)
        #expect(!repository(blocked).hasHistories())

        try reader.inDatabase { connection in
            try connection.execute(sql: "ROLLBACK")
        }
        let retried = PrivateClipboardStore.open(database: database, key: fixture.key)
        #expect(retried.status == .ready)
        #expect(repository(retried).fetchContent(id: .init(rawValue: content.hash)) == content)
        #expect(try !fixture.databaseFiles().contains { $0.range(of: Data(secret.utf8)) != nil })
    }

    @Test
    func tabsAndPrivateSnippetsSurviveHistoryDeletionAndReopen() throws {
        let fixture = try Fixture()
        let database = try fixture.openDatabase()
        let store = PrivateClipboardStore.open(database: database, key: fixture.key)
        let history = repository(store)
        let items = privateRepository(store)
        let content = try #require(PasteboardContent(assets: [
            .init(type: .string, data: Data("Independent tab payload".utf8)),
            .init(type: .rtf, data: Data("independent rich-text payload".utf8))
        ]))
        let id = PasteboardHistory.ID(rawValue: content.hash)
        history.save(id: id, content: content, updateAt: 1)
        try items.createTab(name: "Saved clips")
        let tab = try #require(items.tabs().first)
        try items.saveHistory(id, to: tab.id)
        let saved = try #require(items.savedItems(tabID: tab.id).first)
        try items.createTab(name: "Another tab")
        let secondTab = try #require(items.tabs().last)
        #expect(try items.savedItems(tabID: secondTab.id).isEmpty)
        try items.saveSnippet(title: "Private synthetic title", body: "Private synthetic body")
        let snippet = try #require(items.snippets().first)

        history.deleteAll()
        #expect(!history.hasHistories())
        try database.close()
        let reopened = try fixture.openDatabase()
        let reopenedStore = PrivateClipboardStore.open(database: reopened, key: fixture.key)
        let reopenedItems = privateRepository(reopenedStore)
        #expect(try reopenedItems.tabs() == [tab, secondTab])
        #expect(try reopenedItems.savedItems(tabID: secondTab.id).isEmpty)
        #expect(try reopenedItems.savedItems(tabID: tab.id) == [saved])
        #expect(try reopenedItems.savedContent(id: saved.id) == content)
        #expect(try reopenedItems.snippet(id: snippet.id).body == "Private synthetic body")
        for file in try fixture.databaseFiles() {
            for value in ["Saved clips", "Independent tab payload", "Private synthetic title", "Private synthetic body"] {
                #expect(file.range(of: Data(value.utf8)) == nil)
            }
        }

        try reopenedItems.saveSnippet(id: snippet.id, title: "Updated private title", body: "Updated private body")
        #expect(try reopenedItems.snippet(id: snippet.id).title == "Updated private title")
        #expect(try reopenedItems.snippet(id: snippet.id).body == "Updated private body")
        try reopenedItems.deleteSnippet(id: snippet.id)
        try reopenedItems.deleteSavedItem(id: saved.id)
        #expect(try reopenedItems.snippets().isEmpty)
        #expect(try reopenedItems.savedItems(tabID: tab.id).isEmpty)
        try reopenedItems.deleteTab(id: tab.id)
        #expect(try reopenedItems.tabs() == [secondTab])
    }

    @Test
    func unavailableOrIncorrectKeysPreserveDataAndNormalSnippetFile() throws {
        let fixture = try Fixture()
        let database = try fixture.openDatabase()
        let store = PrivateClipboardStore.open(database: database, key: fixture.key)
        let items = privateRepository(store)
        try items.saveSnippet(title: "Protected title", body: "Protected body")
        let privateID = try #require(items.snippets().first?.id)

        let missing = PrivateClipboardStore.open(database: database, key: .init { mayCreate in
            #expect(!mayCreate)
            throw PrivateClipboardError.keyUnavailable
        })
        #expect(missing.status == .keyUnavailable)
        let wrong = PrivateClipboardStore.open(database: database, key: .init { mayCreate in
            #expect(!mayCreate)
            return SymmetricKey(size: .bits256)
        })
        #expect(wrong.status == .protectionFailed)
        #expect(throws: PrivateClipboardError.self) { try privateRepository(wrong).deleteSnippet(id: privateID) }
        #expect(throws: PrivateClipboardError.self) {
            try privateRepository(missing).saveSnippet(title: "Unexpected", body: "Unexpected")
        }
        #expect(try items.snippet(id: privateID).body == "Protected body")

        try withDependencies { $0.defaultDatabase = database } operation: {
            let regular = SnippetRepository()
            let folder = try #require(regular.insertFolder())
            let snippet = try #require(regular.insertSnippet(to: folder.id))
            regular.updateSnippetContent(snippet.id, content: "Public synthetic body")
            let url = fixture.directory.appendingPathComponent("snippets.json")
            try regular.createManagedFile(at: url)
            let file = try Data(contentsOf: url)
            #expect(file.range(of: Data("Public synthetic body".utf8)) != nil)
            #expect(file.range(of: Data("Protected title".utf8)) == nil)
            #expect(file.range(of: Data("Protected body".utf8)) == nil)
            #expect(regular.fetchFolderDetails().flatMap(\.snippets).map(\.content) == ["Public synthetic body"])
        }
    }

    @Test
    func swappingCiphertextLocksWritesAndPreservesTheAffectedRows() throws {
        let fixture = try Fixture()
        let database = try fixture.openDatabase()
        let store = PrivateClipboardStore.open(database: database, key: fixture.key)
        let items = privateRepository(store)
        try items.saveSnippet(title: "First", body: "First body")
        try items.saveSnippet(title: "Second", body: "Second body")
        let snippets = try items.snippets()
        let originallyEncrypted = try database.write { (connection: Database) throws -> Data in
            let stored = try Data.fetchOne(
                connection, sql: "SELECT original FROM privateClipboardRecords WHERE id = ?", arguments: [snippets[0].id]
            )
            let ciphertext = try #require(stored)
            try connection.execute(sql: "UPDATE privateClipboardRecords SET original = ? WHERE id = ?", arguments: [ciphertext, snippets[1].id])
            return ciphertext
        }

        #expect(throws: (any Error).self) { try items.snippet(id: snippets[1].id) }
        #expect(store.status == .protectionFailed)
        #expect(throws: PrivateClipboardError.self) { try items.deleteSnippet(id: snippets[0].id) }
        #expect(PrivateClipboardStore.open(database: database, key: fixture.key).status == .protectionFailed)
        try database.read { (connection: Database) throws in
            #expect(try Int.fetchOne(connection, sql: "SELECT count(*) FROM privateClipboardRecords") == 2)
            #expect(try Data.fetchOne(connection, sql: "SELECT original FROM privateClipboardRecords WHERE id = ?", arguments: [snippets[1].id])
                == originallyEncrypted)
        }
    }

    @Test
    func rejectsReplayingOnlyTheOldBodyOfAnEditedSnippet() throws {
        let fixture = try Fixture()
        let database = try fixture.openDatabase()
        let store = PrivateClipboardStore.open(database: database, key: fixture.key)
        let items = privateRepository(store)
        try items.saveSnippet(title: "First title", body: "First body")
        let id = try #require(items.snippets().first?.id)
        let original = try database.read { connection in
            try Data.fetchOne(connection, sql: "SELECT original FROM privateClipboardRecords WHERE id = ?", arguments: [id])
        }
        let ciphertext = try #require(original)
        try items.saveSnippet(id: id, title: "Updated title", body: "Updated body")
        #expect(try items.snippet(id: id).body == "Updated body")

        try database.write { connection in
            try connection.execute(sql: "UPDATE privateClipboardRecords SET original = ? WHERE id = ?", arguments: [ciphertext, id])
        }

        #expect(try items.snippets().first?.title == "Updated title")
        #expect(throws: PrivateClipboardError.self) { try items.snippet(id: id) }
        #expect(store.status == .protectionFailed)
        #expect(PrivateClipboardStore.open(database: database, key: fixture.key).status == .protectionFailed)
    }

    @Test
    func noOpHistoryTrimDoesNotPublishAChange() throws {
        let fixture = try Fixture()
        let database = try fixture.openDatabase()
        let store = PrivateClipboardStore.open(database: database, key: fixture.key)
        let history = repository(store)
        var notifications = 0
        let subscription = store.changes.dropFirst().sink { notifications += 1 }
        history.deleteOverflowingHistories(sortsByCreatedAt: false, maxHistorySize: 100)
        #expect(notifications == 0)

        let content = try #require(PasteboardContent(string: "New history for observation"))
        history.save(id: .init(rawValue: content.hash), content: content, updateAt: 1)
        history.deleteOverflowingHistories(sortsByCreatedAt: true, maxHistorySize: 100)
        #expect(notifications == 1)
        withExtendedLifetime(subscription) {}
    }

    @Test
    func privatePasteboardMarksContentWithoutChangingMultipleFileItems() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let content = try #require(PasteboardContent(assets: [
            .init(type: .fileURL, data: Data("file:///tmp/clipy-one.txt".utf8)),
            .init(type: .fileURL, data: Data("file:///tmp/clipy-two.txt".utf8))
        ]))
        content.writeObjects(to: pasteboard, isPrivate: true)
        #expect(pasteboard.containsClipyPrivatePaste)
        #expect(pasteboard.types?.contains(.concealed) == true)
        #expect(pasteboard.pasteboardItems?.count == 2)
        #expect(PasteboardContent(pasteboard: pasteboard, types: [.fileURL]) == content)
        content.writeObjects(to: pasteboard)
        #expect(!pasteboard.containsClipyPrivatePaste)
    }

    private func repository(_ store: PrivateClipboardStore) -> PasteboardHistoryRepository {
        withDependencies { $0.privateClipboardStore = store } operation: { PasteboardHistoryRepository() }
    }

    private func privateRepository(_ store: PrivateClipboardStore) -> PrivateClipboardRepository {
        withDependencies { $0.privateClipboardStore = store } operation: { PrivateClipboardRepository() }
    }

    private func insertLegacyHistory(
        _ content: PasteboardContent, ocr: String? = nil, thumbnail: Data? = nil, database: DatabasePool
    ) throws {
        let id = PasteboardHistory.ID(rawValue: content.hash)
        try database.write { connection in
            try PasteboardHistory.insert {
                PasteboardHistory(
                    id: id, title: content.stringValue ?? "", ocrText: ocr, pasteboardTypes: content.types,
                    createdAt: 7, updateAt: 8, deviceID: "synthetic-device"
                )
            }.execute(connection)
            let assets = content.assets.enumerated().map { index, asset in
                PasteboardHistoryAsset.Draft(pasteboardHistoryID: id, index: index, pasteboardType: asset.type, data: asset.data)
            }
            try PasteboardHistoryAsset.insert { assets }.execute(connection)
            if let thumbnail {
                try PasteboardHistoryThumbnailAsset.insert {
                    PasteboardHistoryThumbnailAsset(pasteboardHistoryID: id, kind: .image, data: thumbnail)
                }.execute(connection)
            }
        }
    }

    private final class Fixture {
        let directory: URL
        let key: PrivateClipboardKey

        init() throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("ClipyPrivateTests-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            let testKey = SymmetricKey(size: .bits256)
            key = .init { _ in testKey }
        }

        deinit {
            try? FileManager.default.removeItem(at: directory)
        }

        func openDatabase() throws -> DatabasePool {
            let url = directory.appendingPathComponent("sqlite.db")
            let database = try DatabasePool(path: url.path, configuration: DependencyValues.privateClipboardDatabaseConfiguration())
            try DependencyValues.migrateBaseDatabase(database)
            return database
        }

        func databaseFiles() throws -> [Data] {
            try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix("sqlite.db") }
                .map { try Data(contentsOf: $0) }
        }
    }
}
