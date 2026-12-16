//
//  DatabaseMigration.swift
//
//  Clipy
//  GitHub: https://github.com/clipy
//  HP: https://clipy-app.com
//
//  Created by Shunsuke Furubayashi on 2026/05/22.
//
//  Copyright © 2015-2026 Clipy Project.
//

import AppKit
import Dependencies
import RealmSwift
import SQLiteData

struct DatabaseMigration {
    @Dependency(\.defaultDatabase)
    private var database
    @Dependency(\.realmConfiguration)
    private var realmConfiguration
    @Dependency(\.deviceIdentifier)
    private var deviceIdentifier

    @Dependency(\.privateClipboardStore)
    private var store

    static func prepareRealmMigration(in database: any DatabaseWriter, sqliteFileExisted: Bool) throws {
        try database.write { connection in
            guard try !connection.tableExists("clipyRealmMigration") else { return }
            let existingSQLiteDatabase = try sqliteFileExisted || connection.tableExists("grdb_migrations")
            try connection.execute(sql: """
                CREATE TABLE clipyRealmMigration (
                    id INTEGER PRIMARY KEY CHECK (id = 1),
                    snippetsPending INTEGER NOT NULL,
                    historiesPending INTEGER NOT NULL,
                    historiesSkipped INTEGER NOT NULL DEFAULT 0
                ) STRICT
                """)
            try connection.execute(
                sql: "INSERT INTO clipyRealmMigration (id, snippetsPending, historiesPending) VALUES (1, ?, ?)",
                arguments: [!existingSQLiteDatabase, !existingSQLiteDatabase]
            )
        }
    }

    func migrateRealmIfNeeded() {
        do {
            let pending = try database.read { connection in
                try Bool.fetchOne(connection, sql: "SELECT snippetsPending OR historiesPending FROM clipyRealmMigration WHERE id = 1")
            }
            if pending == true {
                migrateFromRealmToSQLiteData()
            }
        } catch {
            store.failProtection()
        }
    }

    func skippedRealmHistories() throws -> Int {
        try database.read { connection in
            try Int.fetchOne(connection, sql: "SELECT historiesSkipped FROM clipyRealmMigration WHERE id = 1") ?? 0
        }
    }

    func migrateFromRealmToSQLiteData() {
        do {
            let realm = try realm()?.freeze()
            try database.write { connection in
                guard try Bool.fetchOne(connection, sql: "SELECT snippetsPending FROM clipyRealmMigration WHERE id = 1") == true else { return }
                if let realm {
                    let snippets = migrateSnippets(from: realm)
                    try SnippetFolder.upsert { snippets.0 }.execute(connection)
                    try Snippet.upsert { snippets.1 }.execute(connection)
                }
                try connection.execute(sql: "UPDATE clipyRealmMigration SET snippetsPending = 0 WHERE id = 1")
            }
            try store.write { connection, cipher in
                guard try Bool.fetchOne(connection, sql: "SELECT historiesPending FROM clipyRealmMigration WHERE id = 1") == true else { return }
                let skipped = try realm.map { try migratePasteboardHistories(from: $0, to: connection, cipher: cipher) } ?? 0
                try connection.execute(
                    sql: "UPDATE clipyRealmMigration SET historiesPending = 0, historiesSkipped = ? WHERE id = 1",
                    arguments: [skipped]
                )
            }
        } catch PrivateClipboardError.unavailable {
            // Keep the Realm import pending until the protected store can be opened.
        } catch {
            store.failProtection()
        }
    }

    private func migratePasteboardHistories(from realm: Realm, to connection: Database, cipher: PrivateClipboardCipher) throws -> Int {
        var skipped = 0
        for clip in realm.objects(CPYClip.self) {
            guard let content = archivedContent(at: URL(fileURLWithPath: clip.dataPath)) else {
                skipped += 1
                continue
            }
            let id = PasteboardHistory.ID(rawValue: content.hash)
            let storageID = cipher.historyStorageID(id)
            if let existing = try PrivateClipboardStore.historyRow(connection, storageID: storageID),
               try cipher.historyDisplay(existing).updateAt >= clip.updateTime {
                continue
            }
            let history = PasteboardHistory(
                id: id,
                title: clip.title,
                ocrText: nil,
                pasteboardTypes: content.types,
                createdAt: clip.updateTime,
                updateAt: clip.updateTime,
                deviceID: deviceIdentifier
            )
            let thumbnail = PrivateClipboardThumbnail(content: content)
            try PrivateClipboardStore.saveHistory(history, content: content, thumbnail: thumbnail, connection: connection, cipher: cipher)
            guard let row = try PrivateClipboardStore.historyRow(connection, storageID: storageID, columns: "*"),
                  try cipher.historyDisplay(row).history == history,
                  try cipher.content(row, expectedTypes: history.pasteboardTypes) == content,
                  try cipher.thumbnail(row, expected: thumbnail != nil) == thumbnail else {
                throw PrivateClipboardError.invalidRecord
            }
        }
        return skipped
    }

    private func archivedContent(at url: URL) -> PasteboardContent? {
        // Unreadable files and invalid archives count as skipped legacy clips.
        guard let archive = try? Data(contentsOf: url),
              let reader = try? NSKeyedUnarchiver(forReadingFrom: archive) else { return nil }
        reader.requiresSecureCoding = false
        reader.decodingFailurePolicy = .setErrorAndReturn
        let object = reader.decodeObject(forKey: NSKeyedArchiveRootObjectKey) as? CPYClipData
        reader.finishDecoding()
        guard reader.error == nil else { return nil }
        return object?.toPasteboardContent()
    }

    private func migrateSnippets(from realm: Realm) -> ([SnippetFolder], [Snippet]) {
        var folders = [SnippetFolder]()
        var snippets = [Snippet]()

        for folder in realm.objects(CPYFolder.self) {
            let id = SnippetFolder.ID(rawValue: UUID(uuidString: folder.identifier) ?? UUID())
            folders.append(
                SnippetFolder(
                    id: id,
                    title: folder.title,
                    index: folder.index,
                    isEnabled: folder.enable
                )
            )
            for snippet in folder.snippets {
                snippets.append(
                    Snippet(
                        id: Snippet.ID(rawValue: UUID(uuidString: snippet.identifier) ?? UUID()),
                        folderID: id,
                        title: snippet.title,
                        content: snippet.content,
                        index: snippet.index,
                        isEnabled: snippet.enable
                    )
                )
            }
        }

        return (folders, snippets)
    }
}

private extension DatabaseMigration {
    func realm() throws -> Realm? {
        if let url = realmConfiguration.fileURL {
            do {
                guard try url.checkResourceIsReachable() else { return nil }
            } catch CocoaError.fileReadNoSuchFile {
                return nil
            } catch CocoaError.fileNoSuchFile {
                return nil
            }
        }
        return try Realm(configuration: realmConfiguration)
    }
}
