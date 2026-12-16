//
//  CPYSnippetsEditorWindowController.swift
//
//  Clipy
//  GitHub: https://github.com/clipy
//  HP: https://clipy-app.com
//
//  Created by Econa77 on 2016/05/18.
//
//  Copyright © 2015-2018 Clipy Project.
//

import Cocoa
import Dependencies
import KeyHolder
import Magnet
import AEXML

final class CPYSnippetsEditorWindowController: NSWindowController {

    private enum XML {
        static let rootElement = "folders"
        static let folderElement = "folder"
        static let snippetElement = "snippet"
        static let titleElement = "title"
        static let snippetsElement = "snippets"
        static let contentElement = "content"
    }

    // MARK: - Properties
    static let sharedController = CPYSnippetsEditorWindowController(windowNibName: "CPYSnippetsEditorWindowController")
    @IBOutlet private weak var splitView: CPYSplitView!
    @IBOutlet private weak var folderSettingView: NSView!
    @IBOutlet private weak var folderTitleTextField: NSTextField!
    @IBOutlet private weak var folderShortcutRecordView: RecordView! {
        didSet {
            folderShortcutRecordView.delegate = self
        }
    }
    @IBOutlet private var textView: CPYPlaceHolderTextView! {
        didSet {
            textView.font = NSFont.systemFont(ofSize: 14)
            textView.isAutomaticQuoteSubstitutionEnabled = false
            textView.enabledTextCheckingTypes = 0
            textView.isRichText = false
            textView.placeHolderText = String(localized: "Please fill in the contents of the snippet")
        }
    }
    @IBOutlet private weak var outlineView: NSOutlineView! {
        didSet {
            // Enable Drag and Drop
            outlineView.registerForDraggedTypes([DraggedData.pasteboardType])
        }
    }

    @Dependency(\.snippetRepository)
    private var snippetRepository
    @Dependency(\.hotKeyService)
    private var hotKeyService
    @Dependency(\.pasteService)
    private var pasteService
    private var folders = [EditorSnippetFolder]()
    private var writeFailed = false
    private var pendingText: String?
    private var needsReload = false
    private var writeError: (message: String, draft: String?)?
    private var isReloading = false
    private var selectedFolder: EditorSnippetFolder? {
        guard let item = outlineView.item(atRow: outlineView.selectedRow) else { return nil }
        return item as? EditorSnippetFolder ?? outlineView.parent(forItem: item) as? EditorSnippetFolder
    }

    // MARK: - Window Life Cycle
    override func windowDidLoad() {
        super.windowDidLoad()
        // Temporarily disable Dark Mode until this window is migrated to SwiftUI.
        self.window?.appearance = NSAppearance(named: .aqua)
        self.window?.backgroundColor = NSColor(white: 0.99, alpha: 1)
        self.window?.titlebarAppearsTransparent = true
        folders = snippetRepository.fetchFolderDetails().map(EditorSnippetFolder.init)
        outlineView.reloadData()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(managedFileDidReload(_:)), name: .managedSnippetFileDidReload, object: snippetRepository as AnyObject)
        center.addObserver(self, selector: #selector(managedWriteFailed(_:)), name: .managedSnippetWriteFailed, object: snippetRepository as AnyObject)

        // Select first folder
        if let folder = folders.first {
            outlineView.selectRowIndexes(IndexSet(integer: outlineView.row(forItem: folder)), byExtendingSelection: false)
            changeItemFocus()
        }
    }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        window?.orderFrontRegardless()
        presentWriteError()
    }

    @objc private func managedFileDidReload(_ notification: Notification) {
        preserveDraftForReload(unfinishedText)
        scheduleReload()
    }

    @objc private func managedWriteFailed(_ notification: Notification) {
        writeFailed = true
        let message = notification.userInfo?["message"] as? String
            ?? String(localized: "Clipy could not save the snippet change.")
        writeError = (message, pendingText ?? unfinishedText ?? writeError?.draft)
        scheduleReload()
    }

    private func preserveDraftForReload(_ draft: String?) {
        guard let draft, writeError?.draft == nil else { return }
        let message = writeError?.message ?? String(localized: "The snippet file changed while you were editing.")
        writeError = (message, draft)
    }

    private var unfinishedText: String? {
        if window?.firstResponder === textView, textView.hasMarkedText(),
           let snippet = outlineView.item(atRow: outlineView.selectedRow) as? EditorSnippet,
           textView.string != snippet.content {
            return textView.string
        }
        guard let editor = window?.firstResponder as? NSTextView, editor.isFieldEditor,
              let item = outlineView.item(atRow: outlineView.selectedRow) else { return nil }
        let title = (item as? EditorSnippetFolder)?.title ?? (item as? EditorSnippet)?.title
        return editor.string == title ? nil : editor.string
    }

    private func scheduleReload() {
        guard !needsReload else { return }
        needsReload = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.preserveDraftForReload(self.unfinishedText)
            self.reloadEditor()
            self.needsReload = false
            self.presentWriteError()
        }
    }

    private func reloadEditor() {
        let item = outlineView.item(atRow: outlineView.selectedRow)
        let folderID = selectedFolder?.id
        let snippetID = (item as? EditorSnippet)?.id
        let expandedIDs = Set(folders.filter { outlineView.isItemExpanded($0) }.map(\.id))

        isReloading = true
        outlineView.abortEditing()
        outlineView.deselectAll(nil)
        folders = snippetRepository.fetchFolderDetails().map(EditorSnippetFolder.init)
        outlineView.reloadData()
        for folder in folders where expandedIDs.contains(folder.id) {
            outlineView.expandItem(folder)
        }

        var selectedItem: Any?
        if let snippetID, let folder = folders.first(where: { $0.snippets.contains { $0.id == snippetID } }) {
            outlineView.expandItem(folder)
            selectedItem = folder.snippets.first { $0.id == snippetID }
        } else if let folderID {
            selectedItem = folders.first { $0.id == folderID }
        }
        if let selectedItem {
            let row = outlineView.row(forItem: selectedItem)
            if row >= 0 {
                outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            }
        }
        isReloading = false
        changeItemFocus()
    }

    private func presentWriteError() {
        guard let window, window.isVisible, window.attachedSheet == nil, let error = writeError else { return }
        writeError = nil
        let alert = NSAlert()
        alert.messageText = String(localized: "Snippet changes were not saved")
        alert.informativeText = error.message
        if error.draft != nil {
            alert.addButton(withTitle: String(localized: "Copy Unsaved Text"))
        }
        alert.addButton(withTitle: String(localized: "OK"))
        alert.beginSheetModal(for: window) { [weak self] response in
            if response == .alertFirstButtonReturn, let draft = error.draft {
                self?.pasteService.copyToPasteboard(with: draft)
            }
            self?.presentWriteError()
        }
    }
}

// MARK: - IBActions
extension CPYSnippetsEditorWindowController {
    @IBAction private func addSnippetButtonTapped(_ sender: AnyObject) {
        guard !needsReload, let folder = selectedFolder, let snippet = snippetRepository.insertSnippet(to: folder.id) else {
            NSSound.beep()
            return
        }
        let editorSnippet = EditorSnippet(snippet: snippet)
        folder.snippets.append(editorSnippet)
        outlineView.reloadData()
        outlineView.expandItem(folder)
        outlineView.selectRowIndexes(IndexSet(integer: outlineView.row(forItem: editorSnippet)), byExtendingSelection: false)
        changeItemFocus()
    }

    @IBAction private func addFolderButtonTapped(_ sender: AnyObject) {
        guard !needsReload, let folder = snippetRepository.insertFolder() else {
            NSSound.beep()
            return
        }
        let editorFolder = EditorSnippetFolder(folder: folder)
        folders.append(editorFolder)
        outlineView.reloadData()
        outlineView.selectRowIndexes(IndexSet(integer: outlineView.row(forItem: editorFolder)), byExtendingSelection: false)
        changeItemFocus()
    }

    @IBAction private func deleteButtonTapped(_ sender: AnyObject) {
        guard let item = outlineView.item(atRow: outlineView.selectedRow) else {
            NSSound.beep()
            return
        }

        let alert = NSAlert()
        alert.messageText = String(localized: "Delete Item")
        alert.informativeText = String(localized: "Are you sure want to delete this item?")
        alert.addButton(withTitle: String(localized: "Delete Item"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        NSApp.activate(ignoringOtherApps: true)
        let result = alert.runModal()
        if result != NSApplication.ModalResponse.alertFirstButtonReturn { return }

        guard !needsReload else { return }
        writeFailed = false
        if let folder = item as? EditorSnippetFolder {
            snippetRepository.deleteFolder(folder.id)
            guard !writeFailed else { return }
            folders.removeAll(where: { $0.id == folder.id })
            if snippetRepository.managedFileURL == nil {
                hotKeyService.unregisterSnippetHotKey(with: folder.id.uuidString)
            }
        } else if let snippet = item as? EditorSnippet, let folder = outlineView.parent(forItem: item) as? EditorSnippetFolder {
            snippetRepository.deleteSnippet(snippet.id)
            guard !writeFailed else { return }
            folder.snippets.removeAll(where: { $0.id == snippet.id })
        }
        outlineView.reloadData()
        changeItemFocus()
    }

    @IBAction private func changeStatusButtonTapped(_ sender: AnyObject) {
        guard let item = outlineView.item(atRow: outlineView.selectedRow) else {
            NSSound.beep()
            return
        }
        guard !needsReload else { return }
        writeFailed = false
        if let folder = item as? EditorSnippetFolder {
            snippetRepository.updateFolderIsEnabled(folder.id, isEnabled: !folder.isEnabled)
            guard !writeFailed else { return }
            folder.isEnabled.toggle()
        } else if let snippet = item as? EditorSnippet {
            snippetRepository.updateSnippetIsEnabled(snippet.id, isEnabled: !snippet.isEnabled)
            guard !writeFailed else { return }
            snippet.isEnabled.toggle()
        }
        outlineView.reloadData()
        changeItemFocus()
    }

    @IBAction private func importSnippetButtonTapped(_ sender: AnyObject) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: NSHomeDirectory())
        panel.allowedContentTypes = [.xml]
        let returnCode = panel.runModal()

        if returnCode != NSApplication.ModalResponse.OK { return }

        let fileURLs = panel.urls
        guard let url = fileURLs.first else { return }
        guard let data = try? Data(contentsOf: url) else { return }

        do {
            var options = AEXMLOptions()
            options.parserSettings.shouldTrimWhitespace = false
            let xmlDocument = try AEXMLDocument(xml: data, options: options)
            let folders = xmlDocument[XML.rootElement]
                .children
                .map { folderElement in
                    let title = folderElement[XML.titleElement].value ?? "untitled folder"
                    let snippets = folderElement[XML.snippetsElement][XML.snippetElement]
                        .all?
                        .map { (title: $0[XML.titleElement].value ?? "untitled snippet", content: $0[XML.contentElement].value ?? "") } ?? []
                    return (title: title, snippets: snippets)
                }
            guard !needsReload, let folderDetails = snippetRepository.insertFolders(folders) else {
                NSSound.beep()
                return
            }
            self.folders.append(contentsOf: folderDetails.map(EditorSnippetFolder.init))
            outlineView.reloadData()
        } catch {
            NSSound.beep()
        }
    }

    @IBAction private func exportSnippetButtonTapped(_ sender: AnyObject) {
        let xmlDocument = AEXMLDocument()
        let rootElement = xmlDocument.addChild(name: XML.rootElement)

        folders.forEach { folder in
            let folderElement = rootElement.addChild(name: XML.folderElement)

            folderElement.addChild(name: XML.titleElement, value: folder.title)

            let snippetsElement = folderElement.addChild(name: XML.snippetsElement)
            folder.snippets
                .forEach { snippet in
                    let snippetElement = snippetsElement.addChild(name: XML.snippetElement)
                    snippetElement.addChild(name: XML.titleElement, value: snippet.title)
                    snippetElement.addChild(name: XML.contentElement, value: snippet.content)
                }
        }

        let panel = NSSavePanel()
        panel.accessoryView = nil
        panel.canSelectHiddenExtension = true
        panel.allowedContentTypes = [.xml]
        panel.allowsOtherFileTypes = false
        panel.directoryURL = URL(fileURLWithPath: NSHomeDirectory())
        panel.nameFieldStringValue = "snippets"
        let returnCode = panel.runModal()

        if returnCode != NSApplication.ModalResponse.OK { return }

        guard let data = xmlDocument.xml.data(using: String.Encoding.utf8) else { return }
        guard let url = panel.url else { return }

        do {
            try data.write(to: url, options: .atomic)
        } catch {
            NSSound.beep()
        }
    }
}

// MARK: - Item Selected
private extension CPYSnippetsEditorWindowController {
    func changeItemFocus() {
        // Reset TextView Undo/Redo history
        textView.undoManager?.removeAllActions()
        guard let item = outlineView.item(atRow: outlineView.selectedRow) else {
            folderSettingView.isHidden = true
            textView.isHidden = true
            folderShortcutRecordView.keyCombo = nil
            folderTitleTextField.stringValue = ""
            return
        }
        if let folder = item as? EditorSnippetFolder {
            textView.string = ""
            folderTitleTextField.stringValue = folder.title
            folderShortcutRecordView.keyCombo = hotKeyService.snippetKeyCombo(forIdentifier: folder.id.uuidString)
            folderSettingView.isHidden = false
            textView.isHidden = true
        } else if let snippet = item as? EditorSnippet {
            textView.string = snippet.content
            folderTitleTextField.stringValue = ""
            folderShortcutRecordView.keyCombo = nil
            folderSettingView.isHidden = true
            textView.isHidden = false
        }
    }
}

// MARK: - NSSplitView Delegate
extension CPYSnippetsEditorWindowController: NSSplitViewDelegate {
    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        proposedMinimumPosition + 150
    }

    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        proposedMaximumPosition / 2
    }
}

// MARK: - NSOutlineView DataSource
extension CPYSnippetsEditorWindowController: NSOutlineViewDataSource {
    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        if item == nil {
            return folders.count
        } else if let folder = item as? EditorSnippetFolder {
            return folder.snippets.count
        }
        return 0
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? EditorSnippetFolder).map { !$0.snippets.isEmpty } ?? false
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        (item as? EditorSnippetFolder).map { $0.snippets[index] as Any } ?? folders[index] as Any
    }

    func outlineView(_ outlineView: NSOutlineView, objectValueFor tableColumn: NSTableColumn?, byItem item: Any?) -> Any? {
        (item as? EditorSnippetFolder).map { $0.title } ?? (item as? EditorSnippet).map { $0.title } ?? ""
    }

    // MARK: - Drag and Drop
    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        let pasteboardItem = NSPasteboardItem()
        if let folder = item as? EditorSnippetFolder, let index = folders.firstIndex(where: { $0.id == folder.id }) {
            let draggedData = DraggedData(type: .folder, folderID: folder.id, snippetID: nil, index: index)
            guard let data = try? NSKeyedArchiver.archivedData(withRootObject: draggedData, requiringSecureCoding: true) else { return nil }
            pasteboardItem.setData(data, forType: DraggedData.pasteboardType)
        } else if let snippet = item as? EditorSnippet, let folder = outlineView.parent(forItem: snippet) as? EditorSnippetFolder {
            guard let index = folder.snippets.firstIndex(where: { $0.id == snippet.id }) else { return nil }
            let draggedData = DraggedData(type: .snippet, folderID: folder.id, snippetID: snippet.id, index: index)
            guard let data = try? NSKeyedArchiver.archivedData(withRootObject: draggedData, requiringSecureCoding: true) else { return nil }
            pasteboardItem.setData(data, forType: DraggedData.pasteboardType)
        } else {
            return nil
        }
        return pasteboardItem
    }

    func outlineView(_ outlineView: NSOutlineView, validateDrop info: NSDraggingInfo, proposedItem item: Any?, proposedChildIndex index: Int) -> NSDragOperation {
        let pasteboard = info.draggingPasteboard
        guard let data = pasteboard.data(forType: DraggedData.pasteboardType) else { return NSDragOperation() }
        guard let draggedData = try? NSKeyedUnarchiver.unarchivedObject(ofClasses: [DraggedData.self, NSUUID.self], from: data) as? DraggedData else { return NSDragOperation() }

        switch draggedData.type {
        case .folder:
            if let targetFolder = item as? EditorSnippetFolder,
               let targetIndex = folders.firstIndex(where: { $0.id == targetFolder.id }) {
                // AppKit may propose dropping onto a root folder instead of between
                // root rows. Treat that as inserting immediately before the folder.
                outlineView.setDropItem(nil, dropChildIndex: targetIndex)
                return .move
            } else if item == nil {
                return .move
            } else {
                return NSDragOperation()
            }
        case .snippet where item is EditorSnippetFolder:
            return .move
        default:
            return NSDragOperation()
        }
    }

    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        guard !needsReload else { return false }
        writeFailed = false
        let pasteboard = info.draggingPasteboard
        guard let data = pasteboard.data(forType: DraggedData.pasteboardType) else { return false }
        guard let draggedData = try? NSKeyedUnarchiver.unarchivedObject(ofClasses: [DraggedData.self, NSUUID.self], from: data) as? DraggedData else { return false }

        switch draggedData.type {
        case .folder:
            guard (0...folders.count).contains(index),
                  let oldIndex = folders.firstIndex(where: { $0.id == draggedData.folderID }),
                  index != oldIndex else { return false }
            var reordered = folders
            let folder = reordered.remove(at: oldIndex)
            reordered.insert(folder, at: index > oldIndex ? index - 1 : index)
            snippetRepository.updateFolderIndexes(reordered.map(\.id))
            guard !writeFailed else { return false }
            folders = reordered
            outlineView.reloadData()
            outlineView.selectRowIndexes(IndexSet(integer: outlineView.row(forItem: folder)), byExtendingSelection: false)
            changeItemFocus()
            return true
        case .snippet:
            guard let fromFolder = folders.first(where: { $0.id == draggedData.folderID }) else { return false }
            guard let target = item as? EditorSnippetFolder,
                  let toFolder = folders.first(where: { $0.id == target.id }) else { return false }
            guard let oldIndex = fromFolder.snippets.firstIndex(where: { $0.id == draggedData.snippetID }) else { return false }
            let snippet = fromFolder.snippets[oldIndex]

            if draggedData.folderID == toFolder.id {
                guard index >= 0, index <= fromFolder.snippets.count, index != oldIndex else { return false }
                // Move to same folder
                var reordered = fromFolder.snippets
                reordered.remove(at: oldIndex)
                reordered.insert(snippet, at: index > oldIndex ? index - 1 : index)
                snippetRepository.updateSnippetIndexes(reordered.map(\.id))
                guard !writeFailed else { return false }
                fromFolder.snippets = reordered
                outlineView.reloadData()
                outlineView.selectRowIndexes(NSIndexSet(index: outlineView.row(forItem: snippet)) as IndexSet, byExtendingSelection: false)
                changeItemFocus()
                return true
            } else {
                // Move to other folder
                let index = max(0, index)
                guard index <= toFolder.snippets.count else { return false }
                var destination = toFolder.snippets
                destination.insert(snippet, at: index)
                snippetRepository.moveSnippet(snippet.id, to: toFolder.id, snippetIDs: destination.map(\.id))
                guard !writeFailed else { return false }
                fromFolder.snippets.remove(at: oldIndex)
                toFolder.snippets = destination
                outlineView.reloadData()
                outlineView.expandItem(toFolder)
                outlineView.selectRowIndexes(NSIndexSet(index: outlineView.row(forItem: snippet)) as IndexSet, byExtendingSelection: false)
                changeItemFocus()
                return true
            }
        default:
            return false
        }
    }
}

// MARK: - NSOutlineView Delegate
extension CPYSnippetsEditorWindowController: NSOutlineViewDelegate {
    func outlineView(_ outlineView: NSOutlineView, willDisplayCell cell: Any, for tableColumn: NSTableColumn?, item: Any) {
        guard let cell = cell as? CPYSnippetsEditorCell else { return }
        if let folder = item as? EditorSnippetFolder {
            cell.iconType = .folder
            cell.isItemEnabled = folder.isEnabled
        } else if let snippet = item as? EditorSnippet {
            cell.iconType = .none
            cell.isItemEnabled = snippet.isEnabled
        }
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !isReloading else { return }
        changeItemFocus()
    }

    func control(_ control: NSControl, textShouldEndEditing fieldEditor: NSText) -> Bool {
        guard !isReloading else { return true }
        let text = fieldEditor.string
        if needsReload {
            preserveDraftForReload(unfinishedText)
            return false
        }
        guard !text.isEmpty else { return false }
        guard let outlineView = control as? NSOutlineView else { return false }
        guard let item = outlineView.item(atRow: outlineView.selectedRow) else { return false }
        writeFailed = false
        pendingText = text
        defer { pendingText = nil }
        if let folder = item as? EditorSnippetFolder {
            snippetRepository.updateFolderTitle(folder.id, title: text)
            guard !writeFailed else { return false }
            folder.title = text
        } else if let snippet = item as? EditorSnippet {
            snippetRepository.updateSnippetTitle(snippet.id, title: text)
            guard !writeFailed else { return false }
            snippet.title = text
        }
        changeItemFocus()
        return true
    }
}

// MARK: - NSTextView Delegate
extension CPYSnippetsEditorWindowController: NSTextViewDelegate {
    func textView(_ textView: NSTextView, shouldChangeTextIn affectedCharRange: NSRange, replacementString: String?) -> Bool {
        guard let replacementString = replacementString else { return false }
        guard let snippet = outlineView.item(atRow: outlineView.selectedRow) as? EditorSnippet else { return false }

        let string = (textView.string as NSString).replacingCharacters(in: affectedCharRange, with: replacementString)
        if needsReload {
            preserveDraftForReload(string)
            return false
        }
        writeFailed = false
        pendingText = string
        defer { pendingText = nil }
        snippetRepository.updateSnippetContent(snippet.id, content: string)
        guard !writeFailed else { return false }
        snippet.content = string

        return true
    }
}

// MARK: - RecordView Delegate
extension CPYSnippetsEditorWindowController: RecordViewDelegate {
    func recordViewShouldBeginRecording(_ recordView: RecordView) -> Bool {
        guard selectedFolder != nil else { return false }
        return true
    }

    func recordView(_ recordView: RecordView, canRecordKeyCombo keyCombo: KeyCombo) -> Bool {
        selectedFolder != nil && hotKeyService.canAssignNonScreenshotShortcut(keyCombo)
    }

    func recordView(_ recordView: RecordView, didChangeKeyCombo keyCombo: KeyCombo?) {
        guard !isReloading, !needsReload, let selectedFolder = selectedFolder else { return }
        guard let keyCombo = keyCombo else {
            hotKeyService.unregisterSnippetHotKey(with: selectedFolder.id.uuidString)
            return
        }
        do {
            try snippetRepository.ensureManagedFolderID(selectedFolder.id)
            hotKeyService.registerSnippetHotKey(with: selectedFolder.id.uuidString, keyCombo: keyCombo)
        } catch {
            writeError = (error.localizedDescription, nil)
            scheduleReload()
        }
    }

    func recordViewDidEndRecording(_ recordView: RecordView) {}
}

// MARK: - Objects
/// Snippet editor objects used only by the snippets editor outline view.
///
/// `NSOutlineView` infers visual state such as expansion and selection from item object
/// identity, so using SQLiteData table values directly can cause visual updates to be
/// treated as different items after reloads. Keep dedicated `NSObject` wrappers for this
/// screen so the outline view can maintain its UI state while the database remains table-based.
private final class EditorSnippetFolder: NSObject {
    let id: SnippetFolder.ID
    var title: String
    var index: Int
    var isEnabled: Bool
    var snippets: [EditorSnippet]

    init(folderDetail: SnippetFolderDetail) {
        self.id = folderDetail.folder.id
        self.title = folderDetail.folder.title
        self.index = folderDetail.folder.index
        self.isEnabled = folderDetail.folder.isEnabled
        self.snippets = folderDetail.snippets.map(EditorSnippet.init)
        super.init()
    }

    init(folder: SnippetFolder) {
        self.id = folder.id
        self.title = folder.title
        self.index = folder.index
        self.isEnabled = folder.isEnabled
        self.snippets = []
        super.init()
    }
}

private final class EditorSnippet: NSObject {
    let id: Snippet.ID
    var folderID: SnippetFolder.ID
    var title: String
    var content: String
    var index: Int
    var isEnabled: Bool

    init(snippet: Snippet) {
        self.id = snippet.id
        self.folderID = snippet.folderID
        self.title = snippet.title
        self.content = snippet.content
        self.index = snippet.index
        self.isEnabled = snippet.isEnabled
        super.init()
    }
}
