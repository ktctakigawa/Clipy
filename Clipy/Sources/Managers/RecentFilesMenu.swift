import AppKit
import Dependencies

final class RecentFilesMenu: NSMenu, NSMenuDelegate {
    private let folders: [URL]
    private let screenshotsOnly: Bool
    private var openRequest: UUID?

    @Dependency(\.pasteService) private var pasteService

    private static var defaultFolders: [URL] {
        let manager = FileManager.default
        return manager.urls(for: .desktopDirectory, in: .userDomainMask)
            + manager.urls(for: .downloadsDirectory, in: .userDomainMask)
    }

    static func addItems(to menu: NSMenu, folders: [URL] = defaultFolders) {
        for submenu in [
            RecentFilesMenu(folders: folders),
            RecentFilesMenu(folders: folders, screenshotsOnly: true)
        ] {
            let item = NSMenuItem(title: submenu.title, action: nil, keyEquivalent: "")
            item.submenu = submenu
            menu.addItem(item)
        }
    }

    init(folders: [URL], screenshotsOnly: Bool = false) {
        self.folders = folders
        self.screenshotsOnly = screenshotsOnly
        super.init(title: screenshotsOnly ? "スクリーンショット" : "最近のファイル")
        delegate = self
        addStatus("読み込み中…")
    }

    required init(coder: NSCoder) {
        fatalError("RecentFilesMenu requires source folders")
    }

    func menuHasKeyEquivalent(
        _ menu: NSMenu,
        for event: NSEvent,
        target: AutoreleasingUnsafeMutablePointer<AnyObject?>,
        action: UnsafeMutablePointer<Selector?>
    ) -> Bool {
        false
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard openRequest == nil else { return }
        removeAllItems()
        addStatus("読み込み中…")
        let request = UUID()
        openRequest = request
        DispatchQueue.global(qos: .userInitiated).async { [weak self, folders, screenshotsOnly] in
            let listing = RecentFiles.list(in: folders, screenshotsOnly: screenshotsOnly)
            RunLoop.main.perform(inModes: [.default, .eventTracking]) { [weak self] in
                guard let self, self.openRequest == request else { return }
                self.display(listing)
            }
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        openRequest = nil
    }

    private func display(_ listing: RecentFiles.Listing) {
        removeAllItems()
        let filesByName = Dictionary(grouping: listing.files) { $0.url.lastPathComponent }
        for file in listing.files {
            let name = file.url.lastPathComponent
            let parent = file.url.deletingLastPathComponent().lastPathComponent
            let title = filesByName[name, default: []].count > 1 ? "\(name)（\(parent)）" : name
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.toolTip = file.url.path
            let submenu = NSMenu(title: title)
            for action in file.actions {
                let option = NSMenuItem(title: action.rawValue, action: #selector(selectFile(_:)), keyEquivalent: "")
                option.target = self
                option.representedObject = Selection(file: file, action: action)
                submenu.addItem(option)
            }
            item.submenu = submenu
            addItem(item)
        }

        if listing.hasUnavailableFolders {
            addStatus("フォルダにアクセスできません")
        } else if listing.files.isEmpty {
            addStatus(screenshotsOnly ? "スクリーンショットはありません" : "ファイルはありません")
        }
    }

    private func addStatus(_ title: String) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        addItem(item)
    }

    private struct Selection {
        let file: RecentFile
        let action: RecentFileAction
    }

    @objc private func selectFile(_ item: NSMenuItem) {
        guard let selection = item.representedObject as? Selection,
              selection.action.perform(on: selection.file, pasteboard: .general, paste: { pasteService.paste() })
        else {
            NSSound.beep()
            return
        }
    }
}
