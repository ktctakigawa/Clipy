import AppKit
import Dependencies
import DependenciesTestSupport
import Foundation
import Sharing
import Testing
@testable import Clipy

@Suite(.dependencies { try $0.bootstrapDatabase() })
@MainActor
struct ManagedSnippetFileTests {
    final class Fixture {
        let directory: URL
        let suite = "ClipyTests.snippets.\(UUID().uuidString)"
        let defaults: UserDefaults
        var file: URL { directory.appendingPathComponent("snippets.json") }
        var defaultFolder: URL { directory.appendingPathComponent(".clipy", isDirectory: true) }
        var defaultFile: URL { defaultFolder.appendingPathComponent("snippets.json") }

        init() throws {
            directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
            defaults = try #require(UserDefaults(suiteName: suite))
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        deinit {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suite)
        }

        func write(_ text: String, atomic: Bool = true) throws {
            try Data(text.utf8).write(to: file, options: atomic ? .atomic : [])
        }

        func read() throws -> String { try String(contentsOf: file, encoding: .utf8) }

        @discardableResult
        func git(_ arguments: String...) throws -> String {
            try run("/usr/bin/git", ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                                      "-c", "commit.gpgSign=false", "-c", "core.hooksPath=/dev/null"] + arguments)
        }

        @discardableResult
        func run(_ tool: String, _ arguments: [String]) throws -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool)
            process.currentDirectoryURL = directory
            process.arguments = arguments
            process.environment = ["PATH": "/usr/bin:/bin", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"]
            let output = Pipe()
            process.standardOutput = output
            process.standardError = output
            try process.run()
            let bytes = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let result = try #require(String(data: bytes, encoding: .utf8))
            try #require(process.terminationStatus == 0, "\(tool) failed: \(result)")
            return result
        }
    }

    static let original = #"""
    {"version":1,"folders":[{"title":"仕事","snippets":[{"title":"挨拶","content":"こんにちは\n世界","enabled":false}]},{"title":"空","snippets":[],"enabled":false}]}
    """#
    static let replacement = #"{"version":1,"folders":[{"title":"家庭","snippets":[{"title":"予定","content":"明日"}]}]}"#
    static let empty = #"{"version":1,"folders":[]}"#

    @Test
    func handWrittenFileIsReadVerbatimAndEditsRoundTrip() throws {
        let fixture = try Fixture()
        try fixture.write(Self.original)
        let repo = SnippetRepository(defaults: fixture.defaults, monitorsFile: false)
        try repo.openManagedFile(at: fixture.file)
        #expect(try fixture.read() == Self.original)
        let folders = repo.fetchFolderDetails()
        #expect(folders.map(\.folder.title) == ["仕事", "空"])
        #expect(folders.map(\.folder.isEnabled) == [true, false])
        let first = try #require(folders.first?.snippets.first)
        #expect(first.content == "こんにちは\n世界")
        #expect(!first.isEnabled)
        repo.updateSnippetContent(first.id, content: "編集\n完了")
        let saved = try Data(contentsOf: fixture.file)
        let second = SnippetRepository(defaults: fixture.defaults, monitorsFile: false)
        #expect(second.fetchFolderDetails().first?.snippets.first?.content == "編集\n完了")
        #expect(second.managedFileURL?.path == fixture.file.path)
        #expect(try Data(contentsOf: fixture.file) == saved)
        let document = try #require(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        let arrays = try #require(document["folders"] as? [[String: Any]])
        #expect(arrays[1]["id"] == nil)
        #expect(Set(document.keys) == ["version", "folders"])
    }

    @Test
    func creatingFilePreservesRegisteredDataAndProtectsExistingFiles() throws {
        let fixture = try Fixture()
        let repo = SnippetRepository(defaults: fixture.defaults, monitorsFile: false)
        let items = try #require(repo.insertFolders([
            ("A", [("一", "line\n2"), ("二", "")]), ("B", [])
        ]))
        let filled = items[0]
        let empty = items[1]
        repo.updateFolderIndexes([empty.folder.id, filled.folder.id])
        repo.updateFolderIsEnabled(empty.folder.id, isEnabled: false)
        repo.updateSnippetIndexes(filled.snippets.reversed().map(\.id))
        repo.updateSnippetIsEnabled(filled.snippets[0].id, isEnabled: false)
        try fixture.write("unrelated")
        #expect(throws: (any Error).self) { try repo.createManagedFile(at: fixture.file) }
        #expect(try fixture.read() == "unrelated")
        #expect(repo.managedFileURL == nil)
        try FileManager.default.removeItem(at: fixture.file)
        try repo.createManagedFile(at: fixture.file)
        let other = SnippetRepository(defaults: fixture.defaults, monitorsFile: false).fetchFolderDetails()
        #expect(other.map(\.folder.id) == [empty.folder.id, filled.folder.id])
        #expect(other.map(\.folder.isEnabled) == [false, true])
        #expect(other[1].snippets.map(\.title) == ["二", "一"])
        #expect(other[1].snippets.map(\.isEnabled) == [true, false])
        #expect(other[1].snippets.map(\.content) == ["", "line\n2"])
    }

    @Test
    func fileIncludesChangesFromAllEditorOperations() throws {
        let fixture = try Fixture()
        let repo = SnippetRepository(defaults: fixture.defaults, monitorsFile: false)
        try repo.createManagedFile(at: fixture.file)
        let first = try #require(repo.insertFolder())
        let second = try #require(repo.insertFolder())
        repo.updateFolderTitle(first.id, title: "Work")
        repo.updateFolderTitle(second.id, title: "Home")
        let item = try #require(repo.insertSnippet(to: first.id))
        repo.updateSnippetTitle(item.id, title: "First")
        repo.updateSnippetContent(item.id, content: "Body")
        let another = try #require(repo.insertSnippet(to: second.id))
        repo.moveSnippet(item.id, to: second.id, snippetIDs: [item.id, another.id])
        repo.updateSnippetIndexes([another.id, item.id])
        repo.updateSnippetIsEnabled(item.id, isEnabled: false)
        repo.updateFolderIsEnabled(first.id, isEnabled: false)
        repo.updateFolderIndexes([second.id, first.id])
        let imported = try #require(repo.insertFolders([("Imported", [("Third", "3")])]))
        repo.deleteSnippet(another.id)
        repo.deleteFolder(try #require(imported.first?.folder.id))
        let other = SnippetRepository(defaults: fixture.defaults, monitorsFile: false)
        let reloaded = other.fetchFolderDetails()
        #expect(reloaded.map(\.folder.title) == ["Home", "Work"])
        #expect(reloaded.map(\.folder.isEnabled) == [true, false])
        #expect(reloaded.flatMap(\.snippets).map(\.title) == ["First"])
        #expect(reloaded.first?.snippets.first?.content == "Body")
        #expect(reloaded.first?.snippets.first?.isEnabled == false)
        #expect(reloaded.last?.snippets.isEmpty == true)
    }

    @Test
    func brokenMissingAndStaleFilesNeverEraseOrOverwriteGoodData() throws {
        let fixture = try Fixture()
        let repo = SnippetRepository(defaults: fixture.defaults, monitorsFile: false)
        try fixture.write(Self.original)
        try repo.openManagedFile(at: fixture.file)
        let before = repo.fetchFolderDetails()
        let folder = try #require(before.first?.folder)
        for broken in ["<<<<<<< ours", #"{"version":2,"folders":[]}"#, #"{"version":1}"#] {
            try fixture.write(broken)
            repo.reloadManagedFileIfNeeded()
            #expect(repo.managedFileError != nil)
            repo.deleteFolder(folder.id)
            #expect(try fixture.read() == broken)
            #expect(repo.fetchFolderDetails() == before)
        }
        try FileManager.default.removeItem(at: fixture.file)
        repo.reloadManagedFileIfNeeded()
        #expect(repo.fetchFolderDetails() == before)
        #expect(repo.insertFolder() == nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.file.path))
        try fixture.write(Self.replacement)
        repo.updateFolderTitle(folder.id, title: "stale")
        #expect(try fixture.read() == Self.replacement)
        repo.reloadManagedFileIfNeeded()
        #expect(repo.fetchFolderDetails().map(\.folder.title) == ["家庭"])
        try fixture.write(Self.empty)
        repo.reloadManagedFileIfNeeded()
        #expect(repo.fetchFolderDetails().isEmpty)
        #expect(repo.managedFileError == nil)
    }

    @Test
    func stableFolderIdentitySurvivesRenamingWithoutSharingShortcuts() throws {
        let fixture = try Fixture()
        let repo = SnippetRepository(defaults: fixture.defaults, monitorsFile: false)
        try fixture.write(Self.original)
        try repo.openManagedFile(at: fixture.file)
        let folder = try #require(repo.fetchFolderDetails().first?.folder)
        try repo.ensureManagedFolderID(folder.id)
        let text = try fixture.read()
        #expect(text.lowercased().contains(folder.id.rawValue.uuidString.lowercased()))
        #expect(!text.lowercased().contains("shortcut"))
        try fixture.write(text.replacingOccurrences(of: "仕事", with: "新しい名前"))
        repo.reloadManagedFileIfNeeded()
        #expect(repo.fetchFolderDetail(id: folder.id)?.folder.title == "新しい名前")
        try fixture.write(Self.empty)
        repo.reloadManagedFileIfNeeded()
        try fixture.write(text)
        repo.reloadManagedFileIfNeeded()
        #expect(repo.fetchFolderDetail(id: folder.id)?.folder.title == "仕事")
    }

    @Test
    func protectedFileKeepsItsAccessRulesAfterWriteback() throws {
        let fixture = try Fixture()
        try fixture.write(Self.replacement)
        try fixture.run("/bin/chmod", ["0640", fixture.file.path])
        try fixture.run("/bin/chmod", ["+a", "everyone deny execute", fixture.file.path])
        func permissions() throws -> [String] {
            let listed = try fixture.run("/bin/ls", ["-le", fixture.file.path])
            let accessList = listed.split(separator: "\n").dropFirst().map(String.init)
            let stat = try fixture.run("/usr/bin/stat", ["-f", "%u:%g:%Lp", fixture.file.path])
            return [stat] + accessList
        }
        let before = try permissions()
        #expect(before.contains { $0.contains("deny execute") })
        let repo = SnippetRepository(defaults: fixture.defaults, monitorsFile: false)
        try repo.openManagedFile(at: fixture.file)
        let snippet = try #require(repo.fetchFolderDetails().first?.snippets.first)
        repo.updateSnippetContent(snippet.id, content: "updated")
        #expect(try fixture.read().contains("updated"))
        #expect(try permissions() == before)
    }

    @Test
    func oversizedDocumentKeepsLastLibraryAndRecovers() throws {
        let fixture = try Fixture()
        let repo = SnippetRepository(defaults: fixture.defaults, monitorsFile: false)
        try fixture.write(Self.replacement)
        try repo.openManagedFile(at: fixture.file)
        let before = repo.fetchFolderDetails()
        var bytes = Data(Self.empty.utf8)
        bytes.append(Data(repeating: 0x20, count: 16 * 1024 * 1024))
        try bytes.write(to: fixture.file, options: .atomic)
        repo.reloadManagedFileIfNeeded()
        #expect(repo.managedFileError == ManagedSnippetFileError.tooLarge.localizedDescription)
        #expect(repo.fetchFolderDetails() == before)
        repo.reloadManagedFileIfNeeded()
        #expect(repo.fetchFolderDetails() == before)
        try fixture.write(Self.empty)
        repo.reloadManagedFileIfNeeded()
        #expect(repo.managedFileError == nil)
        #expect(repo.fetchFolderDetails().isEmpty)
    }

    @Test
    func duplicateTitlesCanMoveAroundAnIdentifiedFolder() throws {
        let fixture = try Fixture()
        let repo = SnippetRepository(defaults: fixture.defaults, monitorsFile: false)
        try fixture.write(#"{"version":1,"folders":[{"title":"同名","snippets":[{"title":"甲","content":"a"}]},{"title":"同名","snippets":[{"title":"乙","content":"b"}]}]}"#)
        try repo.openManagedFile(at: fixture.file)
        let folders = repo.fetchFolderDetails()
        let assigned = try #require(folders.first?.folder)
        try repo.ensureManagedFolderID(assigned.id)
        repo.updateFolderIndexes(folders.reversed().map(\.folder.id))
        try repo.openManagedFile(at: fixture.file)
        #expect(repo.fetchFolderDetails().flatMap(\.snippets).map(\.title) == ["乙", "甲"])
        #expect(repo.fetchFolderDetail(id: assigned.id)?.snippets.first?.title == "甲")
        let determined = fixture.directory.appendingPathComponent("duplicate.json")
        try Data(#"{"version":1,"folders":[{"id":"00000000-0000-4000-8000-000000000001","title":"A","snippets":[]},{"id":"00000000-0000-4000-8000-000000000001","title":"B","snippets":[]}]}"#.utf8).write(to: determined)
        #expect(throws: (any Error).self) { try repo.openManagedFile(at: determined) }
        #expect(repo.managedFileURL == fixture.file)
    }

    @Test
    func preservesExactUnicodeCodeUnitsInBothDirections() throws {
        let fixture = try Fixture()
        let repo = SnippetRepository(defaults: fixture.defaults, monitorsFile: false)
        let composed = "\u{304C}"
        let decomposed = "\u{304B}\u{3099}"
        func document(_ value: String) -> String {
            #"{"version":1,"folders":[{"title":"Work","snippets":[{"title":"Sample","content":"\#(value)"}]}]}"#
        }
        try fixture.write(document(composed))
        try repo.openManagedFile(at: fixture.file)
        try fixture.write(document(decomposed))
        repo.reloadManagedFileIfNeeded()
        let snippet = try #require(repo.fetchFolderDetails().first?.snippets.first)
        #expect(snippet.content.utf8.elementsEqual(decomposed.utf8))
        repo.updateSnippetContent(snippet.id, content: composed)
        let otherMac = SnippetRepository(defaults: fixture.defaults, monitorsFile: false)
        let saved = try #require(otherMac.fetchFolderDetails().first?.snippets.first)
        #expect(saved.content.utf8.elementsEqual(composed.utf8))
    }

    @Test
    func linkingOnAnotherMacReproducesOnlyTheSnippetLibrary() throws {
        let firstMac = try Fixture()
        let secondMac = try Fixture()
        try firstMac.write(Self.original)
        let source = SnippetRepository(defaults: firstMac.defaults, monitorsFile: false)
        try source.openManagedFile(at: firstMac.file)
        let folder = try #require(source.fetchFolderDetails().first?.folder)
        try source.ensureManagedFolderID(folder.id)
        let snapshot = source.fetchFolderDetails()
        try FileManager.default.copyItem(at: firstMac.file, to: secondMac.file)
        try withDependencies {
            try $0.bootstrapDatabase()
        } operation: {
            let destination = SnippetRepository(defaults: secondMac.defaults, monitorsFile: false)
            #expect(destination.fetchFolderDetails().isEmpty)
            try destination.openManagedFile(at: secondMac.file)
            #expect(destination.fetchFolderDetails() == snapshot)
            #expect(destination.managedFileURL?.path == secondMac.file.path)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func openEditorReloadsAndSavesThroughTheTextView() async throws {
        let fixture = try Fixture()
        let repo = SnippetRepository(defaults: fixture.defaults, monitorsFile: false)
        try fixture.write(Self.original)
        try repo.openManagedFile(at: fixture.file)
        let testPasteboard = NSPasteboard.withUniqueName()
        defer { testPasteboard.releaseGlobally() }
        let pasteService = withDependencies {
            $0.defaultAppStorage = fixture.defaults
        } operation: {
            @Shared(.pastesAutomatically) var pastesAutomatically
            $pastesAutomatically.withLock { $0 = false }
            return PasteService(pasteboard: testPasteboard)
        }
        try await withDependencies {
            $0.snippetRepository = repo
            $0.hotKeyService = HotKeyService()
            $0.pasteboardHistoryRepository = PasteboardHistoryRepository()
            $0.defaultAppStorage = fixture.defaults
            $0.pasteService = pasteService
        } operation: {
            let editor = CPYSnippetsEditorWindowController(windowNibName: "CPYSnippetsEditorWindowController")
            let window = try #require(editor.window)
            defer { window.close() }
            let outline = try #require(editor.value(forKey: "outlineView") as? NSOutlineView)
            let body = try #require(editor.value(forKey: "textView") as? NSTextView)
            func firstFolderTitle() -> String? {
                guard outline.numberOfRows > 0 else { return nil }
                return editor.outlineView(outline, objectValueFor: nil, byItem: outline.item(atRow: 0)) as? String
            }
            #expect(firstFolderTitle() == "仕事")
            try fixture.write(Self.replacement)
            repo.reloadManagedFileIfNeeded()
            try await waitUntil { firstFolderTitle() == "家庭" }
            outline.expandItem(outline.item(atRow: 0))
            outline.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
            #expect(body.string == "明日")
            body.insertText("明後日", replacementRange: NSRange(location: 0, length: (body.string as NSString).length))
            #expect(try fixture.read().contains("明後日"))
            let menu = MenuManager().makeMainMenu(details: repo.fetchFolderDetails())
            let item = try #require(menu.item(withTitle: "家庭")?.submenu?.items.first)
            #expect(item.action == #selector(AppDelegate.selectSnippetMenuItem(_:)))
            AppDelegate().selectSnippetMenuItem(item)
            #expect(testPasteboard.string(forType: .string) == "明後日")

            // Let a Git change win just before the user finishes an edit.
            window.orderBack(nil)
            try fixture.write(Self.replacement)
            body.insertText("回収する下書き", replacementRange: NSRange(location: 0, length: (body.string as NSString).length))
            try await waitUntil { window.attachedSheet != nil }
            let sheet = try #require(window.attachedSheet)
            window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
            try await waitUntil { testPasteboard.string(forType: .string) == "回収する下書き" }
            #expect(try fixture.read() == Self.replacement)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func liveFileFollowsGitSwitchAndInPlaceEditing() async throws {
        let fixture = try Fixture()
        try fixture.git("init", "-b", "work")
        try fixture.write(Self.original)
        try fixture.git("add", "--", "snippets.json")
        try fixture.git("commit", "-m", "work")
        try fixture.git("switch", "-c", "home")
        try fixture.write(Self.replacement)
        try fixture.git("commit", "-am", "home")
        let repo = SnippetRepository(defaults: fixture.defaults)
        try repo.openManagedFile(at: fixture.file)
        try fixture.git("switch", "work")
        try await waitUntil { repo.fetchFolderDetails().first?.folder.title == "仕事" }
        try fixture.git("switch", "home")
        try await waitUntil { repo.fetchFolderDetails().first?.folder.title == "家庭" }
        #expect(try fixture.git("status", "--porcelain").isEmpty)
        let snippet = try #require(repo.fetchFolderDetails().first?.snippets.first)
        repo.updateSnippetContent(snippet.id, content: "CHANGED")
        #expect(try fixture.git("diff", "--", "snippets.json").contains("CHANGED"))
        try fixture.write(Self.empty, atomic: false)
        try await waitUntil { repo.fetchFolderDetails().isEmpty }
    }
}
