//
//  SnippetRepositoryTests.swift
//
//  Clipy
//  GitHub: https://github.com/clipy
//  HP: https://clipy-app.com
//
//  Created by Shunsuke Furubayashi on 2026/05/26.
//
//  Copyright © 2015-2026 Clipy Project.
//

import Combine
import DependenciesTestSupport
import Foundation
import SQLiteData
import Testing
@testable import Clipy

@MainActor
@Suite(
    .dependencies {
        try $0.bootstrapDatabase()
    }
)
struct SnippetRepositoryTests {
    let repository: SnippetRepository

    init() {
        self.repository = SnippetRepository()
    }

    @Test(.timeLimit(.minutes(1)))
    func observeFolderDetails() async throws {
        var folderDetails = [[SnippetFolderDetail]]()
        let cancellable = repository.observeFolderDetails().sink { value in
            folderDetails.append(value)
        }
        defer { _ = cancellable }

        try await waitUntil { folderDetails.count >= 1 }

        let folder = try #require(repository.insertFolder())
        try await waitUntil { folderDetails.count >= 2 }

        let snippet = try #require(repository.insertSnippet(to: folder.id))
        try await waitUntil { folderDetails.count >= 3 }

        let snippet2 = try #require(repository.insertSnippet(to: folder.id))
        try await waitUntil { folderDetails.count >= 4 }

        let folder2 = try #require(repository.insertFolder())
        try await waitUntil { folderDetails.count >= 5 }

        #expect(
            folderDetails == [
                [],
                [SnippetFolderDetail(folder: folder, snippets: [])],
                [SnippetFolderDetail(folder: folder, snippets: [snippet])],
                [SnippetFolderDetail(folder: folder, snippets: [snippet, snippet2])],
                [SnippetFolderDetail(folder: folder, snippets: [snippet, snippet2]), SnippetFolderDetail(folder: folder2, snippets: [])]
            ]
        )
    }

    @Test
    func insertFoldersAndSnippetsMaintainsOrderedFolderDetails() throws {
        #expect(repository.fetchFolderDetails().isEmpty)

        let folder = try #require(repository.insertFolder())
        #expect(folder.title == "untitled folder")
        #expect(folder.index == 0)
        #expect(folder.isEnabled)

        #expect(repository.fetchFolderDetails() == [SnippetFolderDetail(folder: folder, snippets: [])])
        #expect(repository.fetchFolderDetail(id: folder.id) == SnippetFolderDetail(folder: folder, snippets: []))

        let snippet = try #require(repository.insertSnippet(to: folder.id))
        #expect(snippet.folderID == folder.id)
        #expect(snippet.title == "untitled snippet")
        #expect(snippet.content == "")
        #expect(snippet.index == 0)
        #expect(snippet.isEnabled)

        #expect(repository.fetchFolderDetails() == [SnippetFolderDetail(folder: folder, snippets: [snippet])])
        #expect(repository.fetchFolderDetail(id: folder.id) == SnippetFolderDetail(folder: folder, snippets: [snippet]))
        #expect(repository.fetchSnippet(id: snippet.id) == snippet)

        let snippet2 = try #require(repository.insertSnippet(to: folder.id))
        #expect(snippet2.folderID == folder.id)
        #expect(snippet2.title == "untitled snippet")
        #expect(snippet2.content == "")
        #expect(snippet2.index == 1)
        #expect(snippet2.isEnabled)

        #expect(repository.fetchFolderDetails() == [SnippetFolderDetail(folder: folder, snippets: [snippet, snippet2])])
        #expect(repository.fetchFolderDetail(id: folder.id) == SnippetFolderDetail(folder: folder, snippets: [snippet, snippet2]))
        #expect(repository.fetchSnippet(id: snippet2.id) == snippet2)

        let folder2 = try #require(repository.insertFolder())
        #expect(folder2.title == "untitled folder")
        #expect(folder2.index == 1)
        #expect(folder2.isEnabled)

        #expect(
            repository.fetchFolderDetails() == [
                SnippetFolderDetail(folder: folder, snippets: [snippet, snippet2]),
                SnippetFolderDetail(folder: folder2, snippets: [])
            ]
        )
        #expect(repository.fetchFolderDetail(id: folder2.id) == SnippetFolderDetail(folder: folder2, snippets: []))
    }

    @Test
    func insertFolders() throws {
        let inserted = try #require(
            repository.insertFolders([
                (title: "Empty", snippets: []),
                (
                    title: "Filled",
                    snippets: [
                        (title: "First", content: "one"),
                        (title: "Second", content: "two")
                    ]
                )
            ])
        )
        #expect(inserted.count == 2)
        #expect(inserted.map(\.folder.title) == ["Empty", "Filled"])
        #expect(inserted.map(\.folder.index) == [0, 1])
        #expect(inserted[0].snippets.isEmpty)
        #expect(inserted[1].snippets.map(\.title) == ["First", "Second"])
        #expect(inserted[1].snippets.map(\.content) == ["one", "two"])
        #expect(inserted[1].snippets.map(\.index) == [0, 1])
    }

    @Test
    func updateFolder() throws {
        let folder = try #require(repository.insertFolder())

        repository.updateFolderTitle(folder.id, title: "Updated")
        #expect(repository.fetchFolderDetail(id: folder.id)?.folder.title == "Updated")

        repository.updateFolderIsEnabled(folder.id, isEnabled: false)
        #expect(repository.fetchFolderDetail(id: folder.id)?.folder.isEnabled == false)

        let folder2 = try #require(repository.insertFolder())
        repository.updateFolderIndexes([folder2.id, folder.id])
        #expect(repository.fetchFolderDetail(id: folder2.id)?.folder.index == 0)
        #expect(repository.fetchFolderDetail(id: folder.id)?.folder.index == 1)
        #expect(repository.fetchFolderDetails().map(\.folder.id) == [folder2.id, folder.id])
    }

    @Test
    func deleteFolder() throws {
        let folder = try #require(repository.insertFolder())
        let snippet = try #require(repository.insertSnippet(to: folder.id))

        repository.deleteFolder(folder.id)
        #expect(repository.fetchFolderDetails().isEmpty)
        #expect(repository.fetchSnippet(id: snippet.id) == nil)
    }

    @Test
    func updateSnippet() throws {
        let folder = try #require(repository.insertFolder())
        let snippet = try #require(repository.insertSnippet(to: folder.id))

        repository.updateSnippetTitle(snippet.id, title: "Updated")
        #expect(repository.fetchSnippet(id: snippet.id)?.title == "Updated")

        repository.updateSnippetContent(snippet.id, content: "Updated Content")
        #expect(repository.fetchSnippet(id: snippet.id)?.content == "Updated Content")

        repository.updateSnippetIsEnabled(snippet.id, isEnabled: false)
        #expect(repository.fetchSnippet(id: snippet.id)?.isEnabled == false)

        let snippet2 = try #require(repository.insertSnippet(to: folder.id))
        repository.updateSnippetIndexes([snippet2.id, snippet.id])
        #expect(repository.fetchSnippet(id: snippet2.id)?.index == 0)
        #expect(repository.fetchSnippet(id: snippet.id)?.index == 1)
        #expect(repository.fetchFolderDetail(id: folder.id)?.snippets.map(\.id) == [snippet2.id, snippet.id])
    }

    @Test
    func moveSnippet() throws {
        let folder = try #require(repository.insertFolder())
        let snippet = try #require(repository.insertSnippet(to: folder.id))
        let snippet2 = try #require(repository.insertSnippet(to: folder.id))

        let folder2 = try #require(repository.insertFolder())
        let snippet3 = try #require(repository.insertSnippet(to: folder2.id))
        let snippet4 = try #require(repository.insertSnippet(to: folder2.id))
        let snippet5 = try #require(repository.insertSnippet(to: folder2.id))

        repository.moveSnippet(snippet4.id, to: folder.id, snippetIDs: [snippet.id, snippet4.id, snippet2.id])
        #expect(repository.fetchFolderDetail(id: folder.id)?.snippets.map(\.id) == [snippet.id, snippet4.id, snippet2.id])
        #expect(repository.fetchFolderDetail(id: folder.id)?.snippets.map(\.index) == [0, 1, 2])
        #expect(repository.fetchFolderDetail(id: folder2.id)?.snippets.map(\.id) == [snippet3.id, snippet5.id])
        #expect(repository.fetchFolderDetail(id: folder2.id)?.snippets.map(\.index) == [0, 2])
    }

    @Test
    func deleteSnippet() throws {
        let folder = try #require(repository.insertFolder())
        let snippet = try #require(repository.insertSnippet(to: folder.id))

        repository.deleteSnippet(snippet.id)
        #expect(repository.fetchFolderDetail(id: folder.id) == SnippetFolderDetail(folder: folder, snippets: []))
        #expect(repository.fetchSnippet(id: snippet.id) == nil)
    }
}

extension SnippetRepositoryTests {
    @Test
    func installsBundledDevelopmentGlossaryOnlyOnce() throws {
        try withGlossaryDefaults { defaults in
            try BundledDevelopmentGlossary().install(defaults: defaults)
            let folders = repository.fetchFolderDetails()
            let url = try #require(Bundle.main.url(forResource: "DevelopmentGlossary", withExtension: "json"))
            let json = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
            let document = try #require(json as? [String: Any])
            let source = try #require(document["folders"] as? [[String: Any]])
            try #require(!source.isEmpty && folders.count == source.count)
            for (detail, expected) in zip(folders, source) {
                #expect(detail.folder.title == expected["title"] as? String)
                #expect(detail.folder.isEnabled == (expected["enabled"] as? Bool ?? true))
                let entries = try #require(expected["snippets"] as? [[String: Any]])
                try #require(detail.snippets.count == entries.count)
                for (snippet, entry) in zip(detail.snippets, entries) {
                    #expect(snippet.title == entry["title"] as? String)
                    #expect(snippet.content == entry["content"] as? String)
                    #expect(snippet.isEnabled == (entry["enabled"] as? Bool ?? true))
                }
            }
            #expect(defaults.bool(forKey: BundledDevelopmentGlossary.installedKey))

            for folder in folders {
                repository.deleteFolder(folder.folder.id)
            }
            try BundledDevelopmentGlossary().install(defaults: defaults) {
                Issue.record("The bundled glossary must not be loaded after it was installed.")
                return Data()
            }
            #expect(repository.fetchFolderDetails().isEmpty)
        }
    }

    @Test
    func keepsAnEmptyManagedLibraryEmptyAfterDisconnecting() throws {
        try withGlossaryDefaults { defaults in
            defaults.set("/path/to/missing/snippets.json", forKey: "managedSnippetFilePath")
            try BundledDevelopmentGlossary().install(defaults: defaults) {
                Issue.record("The bundled glossary must not be loaded in file-managed mode.")
                return Data()
            }
            #expect(repository.fetchFolderDetails().isEmpty)
            #expect(defaults.bool(forKey: BundledDevelopmentGlossary.installedKey))

            defaults.removeObject(forKey: "managedSnippetFilePath")
            try BundledDevelopmentGlossary().install(defaults: defaults)
            #expect(repository.fetchFolderDetails().isEmpty)
        }
    }

    @Test
    func preservesExistingSnippets() throws {
        try withGlossaryDefaults { defaults in
            let folder = try #require(repository.insertFolder())
            let snippet = try #require(repository.insertSnippet(to: folder.id))
            try BundledDevelopmentGlossary().install(defaults: defaults) {
                Issue.record("The bundled glossary must not be loaded when snippets already exist.")
                return Data()
            }
            #expect(repository.fetchFolderDetails() == [SnippetFolderDetail(folder: folder, snippets: [snippet])])
            #expect(defaults.bool(forKey: BundledDevelopmentGlossary.installedKey))
        }
    }

    @Test
    func rollsBackGlossaryAndRetriesAfterDatabaseFailure() throws {
        @Dependency(\.defaultDatabase) var database
        try withGlossaryDefaults { defaults in
            try database.write { database in
                try database.execute(sql: """
                    CREATE TRIGGER fail_glossary_insert
                    BEFORE INSERT ON snippets
                    WHEN NEW."index" = 1
                    BEGIN SELECT RAISE(ABORT, 'forced glossary failure'); END
                    """)
            }
            #expect(throws: DatabaseError.self) {
                try BundledDevelopmentGlossary().install(defaults: defaults)
            }
            #expect(repository.fetchFolderDetails().isEmpty)
            #expect(!defaults.bool(forKey: BundledDevelopmentGlossary.installedKey))
            try database.write { database in
                try database.execute(sql: "DROP TRIGGER fail_glossary_insert")
            }
            try BundledDevelopmentGlossary().install(defaults: defaults)
            #expect(!repository.fetchFolderDetails().isEmpty)
        }
    }

    @Test
    func preservesDisabledGlossaryEntries() throws {
        try withGlossaryDefaults { defaults in
            let data = Data(#"""
                {"version":1,"folders":[{"title":"Folder","enabled":false,"snippets":[
                  {"title":"First","content":"One","enabled":false},{"title":"Second","content":"Two"}]}]}
                """#.utf8)
            try BundledDevelopmentGlossary().install(defaults: defaults) { data }
            let detail = try #require(repository.fetchFolderDetails().first)
            #expect(!detail.folder.isEnabled)
            #expect(detail.snippets.map(\.isEnabled) == [false, true])
        }
    }

    @Test
    func retriesAfterInvalidGlossaryResource() throws {
        try withGlossaryDefaults { defaults in
            #expect(throws: ManagedSnippetFileError.self) {
                try BundledDevelopmentGlossary().install(defaults: defaults) { Data("bad JSON".utf8) }
            }
            #expect(repository.fetchFolderDetails().isEmpty)
            #expect(!defaults.bool(forKey: BundledDevelopmentGlossary.installedKey))
            try BundledDevelopmentGlossary().install(defaults: defaults)
            #expect(!repository.fetchFolderDetails().isEmpty)
        }
    }

    private func withGlossaryDefaults(_ perform: (UserDefaults) throws -> Void) throws {
        let suiteName = "Clipy.BundledDevelopmentGlossaryTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        try perform(defaults)
    }
}
