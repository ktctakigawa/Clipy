import AppKit
import Dependencies
import DependenciesTestSupport
import SQLiteData
import Testing
@testable import Clipy

@MainActor
@Suite(.dependencies { try $0.bootstrapDatabase() })
struct RecentFilesTests {
    @Test
    func sortsAndLimitsReadableFilesAcrossFolders() throws {
        try withFolder { desktop in
            try withFolder { downloads in
                for index in 0..<18 {
                    let folder = index.isMultiple(of: 2) ? desktop : downloads
                    try write("file-\(index)", in: folder, modifiedAt: Double(index))
                }
                let later = Date(timeIntervalSince1970: 50)
                try write("B.txt", in: desktop, modifiedAt: later.timeIntervalSince1970)
                try write("A.txt", in: downloads, modifiedAt: later.timeIntervalSince1970)
                let hidden = try write(".hidden", in: desktop, modifiedAt: 60)
                try write("ongoing.crdownload", in: downloads, modifiedAt: 60)
                try write("no access", in: desktop, modifiedAt: 60, permissions: 0)
                try FileManager.default.createSymbolicLink(
                    at: desktop.appendingPathComponent("linked"), withDestinationURL: hidden
                )
                let nested = desktop.appendingPathComponent("nested", isDirectory: true)
                try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
                try write("nested.txt", in: nested, modifiedAt: 60)

                let result = RecentFiles.list(in: [desktop, downloads])
                #expect(!result.hasUnavailableFolders)
                #expect(result.files.map(\.url.lastPathComponent) == ["A.txt", "B.txt"] + (5...17).reversed().map { "file-\($0)" })
            }
        }
    }

    @Test
    func onlyIncludesScreenshotNamesInScreenshotMenu() throws {
        try withFolder { desktop in
            let names = [
                "スクリーンショット 2026-12-15 18.00.00.png",
                "スクリーンショット 2026-12-15 18.00.00 (2).png",
                "Screen Shot 2026-12-15 at 6.00.00 PM.png",
                "Screenshot 2026-12-15 at 6.00.00\u{202F}PM.png",
                "Screenshot 2026-12-15 at 18.00.00.png"
            ]
            for name in names {
                try imageData().write(to: desktop.appendingPathComponent(name))
            }
            try imageData().write(to: desktop.appendingPathComponent("別の画像.png"))
            try write("スクリーンショット.png", in: desktop, modifiedAt: 60)
            try write("スクリーンショット 2026-12-15 18.00.00.txt", in: desktop, modifiedAt: 60)

            let result = RecentFiles.list(in: [desktop], screenshotsOnly: true)
            #expect(Set(result.files.map(\.url.lastPathComponent)) == Set(names))
            #expect(result.files.allSatisfy { $0.actions == [.file, .path, .image] })
        }
    }

    @Test
    func writesFilePathAndImageToAnIsolatedPasteboard() throws {
        try withFolder { folder in
            let url = folder.appendingPathComponent("日本語 と空白.png")
            try imageData().write(to: url)
            let file = try #require(RecentFiles.file(at: url))
            let board = NSPasteboard.withUniqueName()
            defer { board.clearContents() }
            var pasteCount = 0

            #expect(RecentFileAction.file.perform(on: file, pasteboard: board) { pasteCount += 1 })
            let restored = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
            #expect(restored?.map(\.path) == [url.path])

            #expect(RecentFileAction.path.perform(on: file, pasteboard: board) { pasteCount += 1 })
            #expect(board.string(forType: .string) == url.path)
            #expect(board.data(forType: .fileURL) == nil)

            #expect(RecentFileAction.image.perform(on: file, pasteboard: board) { pasteCount += 1 })
            let image = try #require(NSImage(pasteboard: board))
            #expect(image.size == NSSize(width: 4, height: 4))
            #expect(board.data(forType: .fileURL) == nil)
            #expect(pasteCount == 3)
        }
    }

    @Test
    func invalidOrUnavailableSelectionDoesNotReplaceClipboardOrPaste() throws {
        try withFolder { folder in
            let url = try write("test.txt", in: folder, modifiedAt: 0)
            let invalidImage = try write("invalid.png", in: folder, modifiedAt: 0)
            let file = try #require(RecentFiles.file(at: url))
            let image = try #require(RecentFiles.file(at: invalidImage))
            let board = NSPasteboard.withUniqueName()
            defer { board.clearContents() }
            #expect(board.setString("original", forType: .string))

            #expect(!RecentFileAction.image.perform(on: image, pasteboard: board) { Issue.record("Invalid image was pasted") })
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
            #expect(!RecentFileAction.file.perform(on: file, pasteboard: board) { Issue.record("Unreadable file was pasted") })
            try FileManager.default.removeItem(at: url)
            #expect(!RecentFileAction.path.perform(on: file, pasteboard: board) { Issue.record("Missing file was pasted") })
            try FileManager.default.createSymbolicLink(at: url, withDestinationURL: invalidImage)
            #expect(!RecentFileAction.file.perform(on: file, pasteboard: board) { Issue.record("Symlink was pasted") })
            #expect(board.string(forType: .string) == "original")
            #expect(RecentFiles.list(in: [url]).hasUnavailableFolders)
        }
    }

    @Test
    func sameNameReplacementDoesNotChangePasteboardOrPaste() throws {
        try withFolder { folder in
            let url = folder.appendingPathComponent("screenshot.png")
            let bytes = try imageData()
            let attributes: [FileAttributeKey: Any] = [.modificationDate: Date(timeIntervalSince1970: 50.5)]
            try bytes.write(to: url)
            try FileManager.default.setAttributes(attributes, ofItemAtPath: url.path)
            let file = try #require(RecentFiles.file(at: url))

            let original = folder.appendingPathComponent("original.png")
            try FileManager.default.moveItem(at: url, to: original)
            try bytes.write(to: url)
            try FileManager.default.setAttributes(attributes, ofItemAtPath: url.path)

            let board = NSPasteboard.withUniqueName()
            defer { board.clearContents() }
            #expect(board.setString("original", forType: .string))
            for action in file.actions {
                let result = action.perform(on: file, pasteboard: board) { Issue.record("Replacement file was pasted") }
                #expect(!result)
                #expect(board.string(forType: .string) == "original")
            }
        }
    }

    @Test
    func sameSizeUpdateWithinTheSameSecondDoesNotChangePasteboardOrPaste() throws {
        try withFolder { folder in
            let url = try write("file.txt", in: folder, modifiedAt: 50.25)
            let file = try #require(RecentFiles.file(at: url))
            let handle = try FileHandle(forUpdating: url)
            try handle.write(contentsOf: Data("edit".utf8))
            try handle.close()
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: 50.5)], ofItemAtPath: url.path
            )

            let board = NSPasteboard.withUniqueName()
            defer { board.clearContents() }
            #expect(board.setString("original", forType: .string))
            for action in file.actions {
                let result = action.perform(on: file, pasteboard: board) { Issue.record("Changed file was pasted") }
                #expect(!result)
                #expect(board.string(forType: .string) == "original")
            }
        }
    }

    @Test
    func mainMenuHasBothLazyEntriesBeforeItsSettingsSection() throws {
        let menu = withDependencies {
            $0.pasteboardHistoryRepository = PasteboardHistoryRepository()
        } operation: {
            MenuManager().makeMainMenu(details: [])
        }
        let index = try #require(menu.items.firstIndex { $0.title == "最近のファイル" })
        let screenshots = try #require(menu.item(at: index + 1))
        #expect(screenshots.title == "スクリーンショット")
        #expect(menu.item(at: index + 2)?.isSeparatorItem == true)
        #expect(menu.item(at: index)?.submenu?.items.map(\.title) == ["読み込み中…"])
        #expect(screenshots.submenu?.items.map(\.title) == ["読み込み中…"])
    }

    @Test
    func submenuLoadsCandidatesAndActionsWhenOpened() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let desktop = folder.appendingPathComponent("Desktop", isDirectory: true)
        let downloads = folder.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: desktop, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: false)
        let menu = RecentFilesMenu(folders: [desktop, downloads])
        #expect(menu.items.map(\.title) == ["読み込み中…"])
        try write("日本語 と空白.txt", in: desktop, modifiedAt: 2)
        try write("日本語 と空白.txt", in: downloads, modifiedAt: 1)
        try write("一意の名前.txt", in: downloads, modifiedAt: 0)
        try await update(menu)
        #expect(menu.items.map(\.title) == ["日本語 と空白.txt（Desktop）", "日本語 と空白.txt（Downloads）", "一意の名前.txt"])
        #expect(menu.items.first?.submenu?.items.map(\.title) == [RecentFileAction.file.rawValue, RecentFileAction.path.rawValue])
    }

    @Test
    func screenshotMenuIncludesImagesFromBothFolders() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let desktop = folder.appendingPathComponent("Desktop", isDirectory: true)
        let downloads = folder.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: desktop, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: false)

        let japaneseName = "スクリーンショット 2026-12-15 18.00.00.png"
        let englishName = "Screenshot 2026-12-15 at 18.00.00.png"
        let bytes = try imageData()
        try bytes.write(to: desktop.appendingPathComponent(japaneseName))
        try bytes.write(to: downloads.appendingPathComponent(englishName))
        try bytes.write(to: downloads.appendingPathComponent("別の画像.png"))

        let main = NSMenu()
        RecentFilesMenu.addItems(to: main, folders: [desktop, downloads])
        let menu = try #require(main.items.first { $0.title == "スクリーンショット" }?.submenu)
        try await update(menu)
        #expect(Set(menu.items.map(\.title)) == [japaneseName, englishName])
    }

    private func update(_ menu: NSMenu) async throws {
        menu.delegate?.menuNeedsUpdate?(menu)
        for _ in 0..<100 {
            if menu.items.first?.title != "読み込み中…" { return }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func imageData() throws -> Data {
        let image = NSImage.create(with: .blue, size: NSSize(width: 4, height: 4))
        let tiff = try #require(image.tiffRepresentation)
        let bitmap = try #require(NSBitmapImageRep(data: tiff))
        return try #require(bitmap.representation(using: .png, properties: [:]))
    }

    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("RecentFilesTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    private func withFolder(_ run: (URL) throws -> Void) throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try run(folder)
    }

    @discardableResult
    private func write(_ name: String, in folder: URL, modifiedAt: TimeInterval, permissions: Int = 0o600) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try Data("file".utf8).write(to: url)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: modifiedAt), .posixPermissions: permissions],
            ofItemAtPath: url.path
        )
        return url
    }
}
