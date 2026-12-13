import Foundation
import Testing
@testable import Clipy

extension ManagedSnippetFileTests {
    @Test
    func freshHomeSeedsAndSynchronizesTheDefaultFile() throws {
        let fixture = try Fixture()
        let repo = SnippetRepository(defaults: fixture.defaults, monitorsFile: false)

        repo.prepareDefaultSnippetFile(in: fixture.directory)

        #expect(repo.managedFileURL?.path == fixture.defaultFile.path)
        #expect(fixture.defaults.string(forKey: "managedSnippetFilePath") == fixture.defaultFile.path)
        let directoryMode = try FileManager.default.attributesOfItem(atPath: fixture.defaultFolder.path)[.posixPermissions] as? NSNumber
        let fileMode = try FileManager.default.attributesOfItem(atPath: fixture.defaultFile.path)[.posixPermissions] as? NSNumber
        #expect(directoryMode?.intValue == 0o700)
        #expect(fileMode?.intValue == 0o600)
        let seeded = repo.fetchFolderDetails()
        #expect(seeded.count == 10)
        #expect(seeded.flatMap(\.snippets).count == 150)
        let file = try JSONDecoder().decode(ManagedSnippetFile.self, from: Data(contentsOf: fixture.defaultFile))
        #expect(file.folders.map(\.title) == seeded.map(\.folder.title))
        let entries = file.folders.flatMap(\.snippets)
        #expect(entries.count == 150)
        let guidance = try #require(entries.first { $0.title == "★ Regression testing" })
        #expect(guidance.content.hasPrefix("Regression testing："))
        #expect(guidance.content.contains("【適用】") && guidance.content.contains("【除外】"))
        #expect(entries.contains { $0.title == "Audio ducking" })
        let snippet = try #require(seeded.flatMap(\.snippets).first)
        repo.updateSnippetContent(snippet.id, content: "アプリで編集\n")
        let saved = try JSONDecoder().decode(ManagedSnippetFile.self, from: Data(contentsOf: fixture.defaultFile))
        #expect(saved.folders.flatMap(\.snippets).first?.content == "アプリで編集\n")

        try Data(Self.replacement.utf8).write(to: fixture.defaultFile, options: .atomic)
        repo.reloadManagedFileIfNeeded()
        #expect(repo.fetchFolderDetails().map(\.folder.title) == ["家庭"])
        #expect(repo.fetchFolderDetails().first?.snippets.first?.content == "明日")
        let restarted = SnippetRepository(defaults: fixture.defaults, monitorsFile: false)
        #expect(restarted.managedFileURL?.path == fixture.defaultFile.path)
        #expect(restarted.fetchFolderDetails() == repo.fetchFolderDetails())
    }

    @Test
    func existingDefaultFileIsAdoptedWithoutRewritingAndStaysEmptyAcrossRestart() throws {
        let fixture = try Fixture()
        try FileManager.default.createDirectory(at: fixture.defaultFolder, withIntermediateDirectories: true)
        let original = Data(Self.original.utf8)
        try original.write(to: fixture.defaultFile)
        let repo = SnippetRepository(defaults: fixture.defaults, monitorsFile: false)
        repo.prepareDefaultSnippetFile(in: fixture.directory)
        #expect(repo.managedFileURL?.path == fixture.defaultFile.path)
        #expect(try Data(contentsOf: fixture.defaultFile) == original)
        #expect(repo.fetchFolderDetails().map(\.folder.title) == ["仕事", "空"])

        let empty = Data(Self.empty.utf8)
        try empty.write(to: fixture.defaultFile, options: .atomic)
        repo.reloadManagedFileIfNeeded()
        #expect(repo.fetchFolderDetails().isEmpty)
        let restarted = SnippetRepository(defaults: fixture.defaults, monitorsFile: false)
        restarted.prepareDefaultSnippetFile(in: fixture.directory)
        #expect(restarted.fetchFolderDetails().isEmpty)
        #expect(try Data(contentsOf: fixture.defaultFile) == empty)

        try FileManager.default.removeItem(at: fixture.defaultFile)
        let missing = SnippetRepository(defaults: fixture.defaults, monitorsFile: false)
        missing.prepareDefaultSnippetFile(in: fixture.directory)
        #expect(missing.managedFileURL?.path == fixture.defaultFile.path)
        #expect(missing.fetchFolderDetails().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: fixture.defaultFile.path))
    }

    @Test
    func explicitlyManagedFileTakesPrecedenceOverTheDefaultHome() throws {
        let fixture = try Fixture()
        let repo = SnippetRepository(defaults: fixture.defaults, monitorsFile: false)
        try fixture.write(Self.replacement)
        try repo.openManagedFile(at: fixture.file)
        try FileManager.default.createDirectory(at: fixture.defaultFolder, withIntermediateDirectories: true)
        let ignored = Data(Self.original.utf8)
        try ignored.write(to: fixture.defaultFile)

        let restarted = SnippetRepository(defaults: fixture.defaults, monitorsFile: false)
        restarted.prepareDefaultSnippetFile(in: fixture.directory)
        #expect(restarted.managedFileURL?.path == fixture.file.path)
        #expect(restarted.fetchFolderDetails().map(\.folder.title) == ["家庭"])
        #expect(try fixture.read() == Self.replacement)
        #expect(try Data(contentsOf: fixture.defaultFile) == ignored)
    }

    @Test
    func existingDatabaseIsCopiedInsteadOfSeeded() throws {
        let fixture = try Fixture()
        let repo = SnippetRepository(defaults: fixture.defaults, monitorsFile: false)
        let folder = try #require(repo.insertFolder())
        repo.updateFolderTitle(folder.id, title: "登録済み")
        repo.updateFolderIsEnabled(folder.id, isEnabled: false)
        let snippet = try #require(repo.insertSnippet(to: folder.id))
        repo.updateSnippetContent(snippet.id, content: "手持ちの定型文")
        let existing = repo.fetchFolderDetails()

        repo.prepareDefaultSnippetFile(in: fixture.directory)
        #expect(repo.managedFileURL?.path == fixture.defaultFile.path)
        #expect(repo.fetchFolderDetails() == existing)
        let file = try JSONDecoder().decode(ManagedSnippetFile.self, from: Data(contentsOf: fixture.defaultFile))
        #expect(file.folders.map(\.title) == ["登録済み"])
        #expect(file.folders.first?.enabled == false)
        #expect(file.folders.first?.snippets.first?.content == "手持ちの定型文")
    }

    @Test
    func brokenDefaultFileKeepsLocalDataUntilItIsFixed() throws {
        let fixture = try Fixture()
        let repo = SnippetRepository(defaults: fixture.defaults, monitorsFile: false)
        _ = try #require(repo.insertFolder())
        let existing = repo.fetchFolderDetails()
        try FileManager.default.createDirectory(at: fixture.defaultFolder, withIntermediateDirectories: true)
        let broken = Data("<<<<<<< HEAD".utf8)
        try broken.write(to: fixture.defaultFile)

        repo.prepareDefaultSnippetFile(in: fixture.directory)
        #expect(repo.fetchFolderDetails() == existing)
        #expect(repo.managedFileError != nil)
        #expect(try Data(contentsOf: fixture.defaultFile) == broken)

        let fixed = Data(Self.replacement.utf8)
        try fixed.write(to: fixture.defaultFile, options: .atomic)
        repo.reloadManagedFileIfNeeded()
        #expect(repo.managedFileURL?.path == fixture.defaultFile.path)
        #expect(repo.managedFileError == nil)
        #expect(repo.fetchFolderDetails().map(\.folder.title) == ["家庭"])
        #expect(try Data(contentsOf: fixture.defaultFile) == fixed)
    }

    @Test
    func defaultFileCreationCanBeRetriedAfterBlockingPathIsRemoved() throws {
        let fixture = try Fixture()
        let blocker = Data("not a directory".utf8)
        try blocker.write(to: fixture.defaultFolder)
        let repo = SnippetRepository(defaults: fixture.defaults, monitorsFile: false)

        repo.prepareDefaultSnippetFile(in: fixture.directory)
        #expect(repo.fetchFolderDetails().isEmpty)
        #expect(try Data(contentsOf: fixture.defaultFolder) == blocker)

        try FileManager.default.removeItem(at: fixture.defaultFolder)
        let restarted = SnippetRepository(defaults: fixture.defaults, monitorsFile: false)
        restarted.prepareDefaultSnippetFile(in: fixture.directory)
        #expect(restarted.managedFileURL?.path == fixture.defaultFile.path)
        #expect(restarted.managedFileError == nil)
        #expect(restarted.fetchFolderDetails().flatMap(\.snippets).count == 150)
        #expect(FileManager.default.fileExists(atPath: fixture.defaultFile.path))
    }

    @Test
    func defaultFileKeepsOriginalBytesUntilAnEditMakesItPrivate() throws {
        let fixture = try Fixture()
        try FileManager.default.createDirectory(at: fixture.defaultFolder, withIntermediateDirectories: false)
        try fixture.run("/bin/chmod", ["0755", fixture.defaultFolder.path])
        let original = Data(Self.replacement.utf8)
        try original.write(to: fixture.defaultFile)
        try fixture.run("/bin/chmod", ["0644", fixture.defaultFile.path])

        let repo = SnippetRepository(defaults: fixture.defaults, monitorsFile: false)
        repo.prepareDefaultSnippetFile(in: fixture.directory)
        #expect(repo.managedFileURL?.path == fixture.defaultFile.path)
        #expect(try Data(contentsOf: fixture.defaultFile) == original)
        #expect(try fixture.run("/usr/bin/stat", ["-f", "%Lp", fixture.defaultFile.path]).trimmingCharacters(in: .whitespacesAndNewlines) == "644")

        let snippet = try #require(repo.fetchFolderDetails().first?.snippets.first)
        repo.updateSnippetContent(snippet.id, content: "private edit")
        let edited = try JSONDecoder().decode(ManagedSnippetFile.self, from: Data(contentsOf: fixture.defaultFile))
        #expect(edited.folders.first?.snippets.first?.content == "private edit")
        #expect(try fixture.run("/usr/bin/stat", ["-f", "%Lp", fixture.defaultFile.path]).trimmingCharacters(in: .whitespacesAndNewlines) == "600")
    }

    @Test
    func writableAccessListOnDefaultDirectoryKeepsExistingLocalSnippets() throws {
        let fixture = try Fixture()
        try FileManager.default.createDirectory(at: fixture.defaultFolder, withIntermediateDirectories: false)
        try fixture.run("/bin/chmod", ["0700", fixture.defaultFolder.path])
        let original = Data(Self.replacement.utf8)
        try original.write(to: fixture.defaultFile)
        try fixture.run("/bin/chmod", ["+a", "everyone allow add_file", fixture.defaultFolder.path])

        let repo = SnippetRepository(defaults: fixture.defaults, monitorsFile: false)
        _ = try #require(repo.insertFolder())
        let existing = repo.fetchFolderDetails()
        repo.prepareDefaultSnippetFile(in: fixture.directory)

        #expect(repo.managedFileError != nil)
        #expect(repo.managedFileURL == nil)
        #expect(repo.fetchFolderDetails() == existing)
        #expect(try Data(contentsOf: fixture.defaultFile) == original)
    }

    @Test
    func symbolicLinkAtDefaultDirectoryDoesNotPublishSnippets() throws {
        let fixture = try Fixture()
        let other = try Fixture()
        try FileManager.default.createSymbolicLink(at: fixture.defaultFolder, withDestinationURL: other.directory)
        let repo = SnippetRepository(defaults: fixture.defaults, monitorsFile: false)
        let folder = try #require(repo.insertFolder())
        repo.prepareDefaultSnippetFile(in: fixture.directory)
        #expect(repo.managedFileError != nil)
        #expect(repo.managedFileURL == nil)
        #expect(repo.fetchFolderDetails().first?.folder.id == folder.id)
        #expect(!FileManager.default.fileExists(atPath: other.file.path))
    }
}
