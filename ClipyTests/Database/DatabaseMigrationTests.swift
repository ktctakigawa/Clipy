//
//  DatabaseMigrationTests.swift
//
//  Clipy
//  GitHub: https://github.com/clipy
//  HP: https://clipy-app.com
//
//  Created by Shunsuke Furubayashi on 2026/06/04.
//
//  Copyright © 2015-2026 Clipy Project.
//

import AppKit
import CryptoKit
import Dependencies
import DependenciesTestSupport
import GRDB
import RealmSwift
import SQLiteData
import Testing
@testable import Clipy

@MainActor
@Suite(
    .serialized,
    .dependencies {
        $0.realmConfiguration = Realm.Configuration(inMemoryIdentifier: UUID().uuidString)
        try $0.bootstrapDatabase()
    }
)
final class DatabaseMigrationTests {
    @Dependency(\.defaultDatabase)
    var database
    @Dependency(\.realmConfiguration)
    var realmConfiguration
    @Dependency(\.deviceIdentifier)
    var deviceIdentifier

    let histories = PasteboardHistoryRepository()

    let migration: DatabaseMigration
    let temporaryDirectoryURL: URL

    init() throws {
        self.migration = DatabaseMigration()
        self.temporaryDirectoryURL = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: temporaryDirectoryURL, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: temporaryDirectoryURL)
    }

    @Test
    func migrateHistoriesKeepsLatestHistoryForSameData() throws {
        let realm = try Realm(configuration: realmConfiguration)

        let data = CPYClipData()
        data.types = [.deprecatedString, .deprecatedFilenames, .deprecatedURL, .deprecatedRTF, .deprecatedPDF, .deprecatedTIFF]
        data.fileNames = ["/tmp/file.txt", "/tmp/file2.txt"]
        data.URLs = ["https://clipy-app.com"]
        data.stringValue = "String"
        data.RTFData = Data("rtf".utf8)
        data.PDF = Data("pdf".utf8)
        data.image = NSImage.create(with: .red, size: NSSize(width: 10, height: 10))

        let firstURL = temporaryDirectoryURL.appending(path: UUID().uuidString)
        let secondURL = temporaryDirectoryURL.appending(path: UUID().uuidString)
        NSKeyedArchiver.archiveRootObject(data, toFile: firstURL.path())
        NSKeyedArchiver.archiveRootObject(data, toFile: secondURL.path())

        let firstClip = CPYClip()
        firstClip.dataPath = firstURL.path()
        firstClip.title = "String"
        firstClip.dataHash = "first"
        firstClip.updateTime = 1

        let secondClip = CPYClip()
        secondClip.dataPath = secondURL.path()
        secondClip.title = "String"
        secondClip.dataHash = "second"
        secondClip.updateTime = 2

        try realm.write {
            realm.add(firstClip)
            realm.add(secondClip)
        }

        migration.migrateFromRealmToSQLiteData()

        let content = try #require(data.toPasteboardContent())
        let id = PasteboardHistory.ID(rawValue: content.hash)
        let history = try #require(histories.fetchHistory(id: id))
        let restored = try #require(histories.fetchContent(id: id))
        #expect(histories.fetchHistoryDetails(sortsByCreatedAt: false, includesThumbnailAsset: true, limit: 10).count == 1)
        #expect(history.title == "String")
        #expect(history.pasteboardTypes == [.string, .deprecatedFilenames, .URL, .rtf, .pdf, .tiff])
        #expect(history.createdAt == 2)
        #expect(history.updateAt == 2)
        #expect(history.deviceID == deviceIdentifier)
        #expect(restored == content)
        #expect(restored.assets.count == 6)
        #expect(FileManager.default.fileExists(atPath: firstURL.path()))
        #expect(FileManager.default.fileExists(atPath: secondURL.path()))
    }

    @Test
    func migrateSnippetsPreservesFolderAndSnippetData() throws {
        let realm = try Realm(configuration: realmConfiguration)

        let folderID = UUID()
        let snippetID = UUID()

        let folder = CPYFolder()
        folder.identifier = folderID.uuidString
        folder.title = "Folder"
        folder.index = 2
        folder.enable = false

        let snippet = CPYSnippet()
        snippet.identifier = snippetID.uuidString
        snippet.title = "Snippet"
        snippet.content = "Content"
        snippet.index = 1
        snippet.enable = false
        folder.snippets.append(snippet)

        try realm.write {
            realm.add(folder)
        }

        migration.migrateFromRealmToSQLiteData()

        try database.read { database in
            let folders = try SnippetFolder.all.fetchAll(database)
            let snippets = try Snippet.all.fetchAll(database)
            #expect(
                folders == [
                    SnippetFolder(
                        id: SnippetFolder.ID(rawValue: folderID),
                        title: "Folder",
                        index: 2,
                        isEnabled: false
                    )
                ]
            )
            #expect(
                snippets == [
                    Snippet(
                        id: Snippet.ID(rawValue: snippetID),
                        folderID: SnippetFolder.ID(rawValue: folderID),
                        title: "Snippet",
                        content: "Content",
                        index: 1,
                        isEnabled: false
                    )
                ]
            )
        }
    }
    @Test
    func unreadableRealmArchivesLeaveOtherHistoriesAvailableAfterReopen() throws {
        let realm = try Realm(configuration: realmConfiguration)
        let valid = CPYClipData()
        valid.types = [.deprecatedString]
        valid.stringValue = "Restorable old clipboard"
        let validURL = temporaryDirectoryURL.appendingPathComponent("valid.data")
        try NSKeyedArchiver.archivedData(withRootObject: valid, requiringSecureCoding: false).write(to: validURL)

        let invalid = CPYClipData()
        let invalidURL = temporaryDirectoryURL.appendingPathComponent("unconvertible.data")
        let invalidBytes = try NSKeyedArchiver.archivedData(withRootObject: invalid, requiringSecureCoding: false)
        try invalidBytes.write(to: invalidURL)
        let missingURL = temporaryDirectoryURL.appendingPathComponent("missing.data")
        let unreadableURL = temporaryDirectoryURL.appendingPathComponent("permission-denied.data")
        try invalidBytes.write(to: unreadableURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadableURL.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: unreadableURL.path)
        }
        #expect(throws: (any Error).self) { try Data(contentsOf: unreadableURL) }
        let directoryURL = temporaryDirectoryURL.appendingPathComponent("directory.data")
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: false)
        #expect(throws: (any Error).self) { try Data(contentsOf: directoryURL) }

        try realm.write {
            for (index, url) in [validURL, invalidURL, missingURL, unreadableURL, directoryURL].enumerated() {
                realm.add(Self.legacyClip(url, index: index))
            }
        }

        let url = temporaryDirectoryURL.appendingPathComponent("realm-import.sqlite")
        let key = SymmetricKey(size: .bits256)
        let provider = PrivateClipboardKey { _ in key }
        let initialDB = try DatabasePool(path: url.path)
        try DatabaseMigration.prepareRealmMigration(in: initialDB, sqliteFileExisted: false)
        try DependencyValues.migrateBaseDatabase(initialDB)
        let initialStore = PrivateClipboardStore.open(database: initialDB, key: provider)
        try withDependencies {
            $0.defaultDatabase = initialDB
            $0.privateClipboardStore = initialStore
        } operation: {
            let migration = DatabaseMigration()
            migration.migrateRealmIfNeeded()
            let skipped = try migration.skippedRealmHistories()
            #expect(skipped == 4)
            #expect(PasteboardHistoryRepository().fetchHistoryDetails(sortsByCreatedAt: true, includesThumbnailAsset: false, limit: 20).count == 1)
        }
        #expect(initialStore.status == .ready)
        #expect(try Data(contentsOf: invalidURL) == invalidBytes)
        #expect(FileManager.default.fileExists(atPath: validURL.path))
        #expect(!FileManager.default.fileExists(atPath: missingURL.path))
        let deniedAttributes = try FileManager.default.attributesOfItem(atPath: unreadableURL.path)
        #expect(deniedAttributes[.posixPermissions] as? Int == 0)
        let directoryAttributes = try FileManager.default.attributesOfItem(atPath: directoryURL.path)
        #expect(directoryAttributes[.type] as? FileAttributeType == .typeDirectory)
        try initialDB.close()

        let reopenedDB = try DatabasePool(path: url.path)
        try DatabaseMigration.prepareRealmMigration(in: reopenedDB, sqliteFileExisted: true)
        let reopenedStore = PrivateClipboardStore.open(database: reopenedDB, key: provider)
        try withDependencies {
            $0.defaultDatabase = reopenedDB
            $0.privateClipboardStore = reopenedStore
        } operation: {
            let migration = DatabaseMigration()
            migration.migrateRealmIfNeeded()
            let skipped = try migration.skippedRealmHistories()
            #expect(skipped == 4)
            let restored = try #require(valid.toPasteboardContent())
            #expect(PasteboardHistoryRepository().fetchContent(id: .init(rawValue: restored.hash)) == restored)
        }
    }

    @Test
    func realmHistoriesAreRetriedAfterAnUnavailableKeyAndNormalSnippetsImportImmediately() throws {
        let realm = try Realm(configuration: realmConfiguration)
        let clip = CPYClipData()
        clip.types = [.deprecatedString]
        clip.stringValue = "History retained until the key is available"
        let url = temporaryDirectoryURL.appendingPathComponent("pending.data")
        try NSKeyedArchiver.archivedData(withRootObject: clip, requiringSecureCoding: false).write(to: url)

        let folder = CPYFolder()
        folder.identifier = UUID().uuidString
        folder.title = "Migrated regular snippets"
        try realm.write {
            realm.add(Self.legacyClip(url, index: 1))
            realm.add(folder)
        }
        let locked = PrivateClipboardStore.open(database: database, key: .init { mayCreate in
            #expect(!mayCreate)
            throw PrivateClipboardError.keyUnavailable
        })
        try withDependencies {
            $0.privateClipboardStore = locked
        } operation: {
            let migration = DatabaseMigration()
            migration.migrateRealmIfNeeded()
            let skipped = try migration.skippedRealmHistories()
            #expect(skipped == 0)
        }
        let restored = try #require(clip.toPasteboardContent())
        let id = PasteboardHistory.ID(rawValue: restored.hash)
        #expect(histories.fetchContent(id: id) == nil)
        #expect(SnippetRepository().fetchFolderDetails().first?.folder.title == folder.title)
        #expect(FileManager.default.fileExists(atPath: url.path))

        migration.migrateRealmIfNeeded()
        #expect(histories.fetchContent(id: id) == restored)
        #expect(try migration.skippedRealmHistories() == 0)
    }

    @Test
    func existingSQLiteSkipsTheOldRealmImport() throws {
        let existingDB = try DatabaseQueue()
        try DatabaseMigration.prepareRealmMigration(in: existingDB, sqliteFileExisted: true)
        try DependencyValues.migrateBaseDatabase(existingDB)
        let store = PrivateClipboardStore.open(database: existingDB, key: .init { _ in SymmetricKey(size: .bits256) })

        let realm = try Realm(configuration: realmConfiguration)
        let folder = CPYFolder()
        folder.title = "Stale regular snippet folder"
        try realm.write { realm.add(folder) }
        try withDependencies {
            $0.defaultDatabase = existingDB
            $0.privateClipboardStore = store
        } operation: {
            let migration = DatabaseMigration()
            migration.migrateRealmIfNeeded()
            let skipped = try migration.skippedRealmHistories()
            #expect(skipped == 0)
            #expect(SnippetRepository().fetchFolderDetails().isEmpty)
        }
        #expect(store.status == .ready)
    }

    private static func legacyClip(_ url: URL, index: Int) -> CPYClip {
        let clip = CPYClip()
        clip.dataPath = url.path
        clip.title = "Legacy item \(index)"
        clip.dataHash = "synthetic-\(index)"
        clip.updateTime = index
        return clip
    }

}
