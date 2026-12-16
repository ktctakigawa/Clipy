//
//  SQLiteDataDatabase.swift
//
//  Clipy
//  GitHub: https://github.com/clipy
//  HP: https://clipy-app.com
//
//  Created by Shunsuke Furubayashi on 2026/05/22.
//
//  Copyright © 2015-2026 Clipy Project.
//

import CryptoKit
import Dependencies
import Foundation
import SQLiteData
import SwiftData

enum SQLiteDataDatabase {
    static func databaseURL() throws -> URL {
        var applicationSupportDirectory = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        if let bundleIdentifier = Bundle.main.bundleIdentifier {
            applicationSupportDirectory.append(path: bundleIdentifier)
            try? FileManager.default.createDirectory(
                at: applicationSupportDirectory,
                withIntermediateDirectories: true,
                attributes: nil
            )
        }
        return applicationSupportDirectory.appendingPathComponent("sqlite.db")
    }

    @available(macOS 14, *)
    static var isCloudKitEnabled: Bool {
        ModelConfiguration(groupContainer: .automatic).cloudKitContainerIdentifier != nil
    }
}

extension DependencyValues {
    mutating func bootstrapDatabase() throws {
        @Dependency(\.context) var context

        let fileURL = context == .live ? try SQLiteDataDatabase.databaseURL() : nil
        let existingSQLiteDatabase = fileURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        let database = try SQLiteData.defaultDatabase(
            path: fileURL?.absoluteString,
            configuration: Self.privateClipboardDatabaseConfiguration()
        )

        try DatabaseMigration.prepareRealmMigration(in: database, sqliteFileExisted: existingSQLiteDatabase)
        try Self.migrateBaseDatabase(database)
        defaultDatabase = database
        let key = context == .live ? PrivateClipboardKey.keychain : PrivateClipboardKey { _ in SymmetricKey(size: .bits256) }
        privateClipboardStore = PrivateClipboardStore.open(database: database, key: key)

        if #available(macOS 14, *), SQLiteDataDatabase.isCloudKitEnabled {
            defaultSyncEngine = try SyncEngine(
                for: database,
                tables: SnippetFolder.self, Snippet.self,
                startImmediately: false
            )
        }
    }

    static func privateClipboardDatabaseConfiguration() -> Configuration {
        var configuration = Configuration()
        configuration.prepareDatabase { database in
            try database.execute(sql: "PRAGMA secure_delete = ON")
        }
        return configuration
    }

    static func migrateBaseDatabase(_ database: any DatabaseWriter) throws {
        var migrator = DatabaseMigrator()
        migrator.registerMigration()
        try migrator.migrate(database)
    }
}
