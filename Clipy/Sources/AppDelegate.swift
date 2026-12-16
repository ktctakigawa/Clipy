//
//  AppDelegate.swift
//
//  Clipy
//  GitHub: https://github.com/clipy
//  HP: https://clipy-app.com
//
//  Created by Econa77 on 2015/06/21.
//
//  Copyright © 2015-2018 Clipy Project.
//

import Cocoa
import Combine
import Dependencies
import Magnet
import Screeen
import ServiceManagement
import Settings
import Sharing

class AppDelegate: NSObject, NSMenuItemValidation {

    // MARK: - Properties
    private let screenshotObserver = ScreenShotObserver()
    private var cancellables: Set<AnyCancellable> = []
    @MainActor private lazy var settingsWindowController: SettingsWindowController = {
        let panes = SettingsPane.allCases.filter { $0 != .updates || hasUpdateFeed }
        let controller = SettingsWindowController(
            panes: panes.map { $0.asPanelConvertible() },
            animated: false
        )
        controller.window?.delegate = self
        return controller
    }()

    private var hasUpdateFeed: Bool { Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil }

    @Dependency(\.context)
    var context
    @Dependency(\.mainQueue)
    private var mainQueue
    @Dependency(\.pasteboardHistoryRepository)
    private var pasteboardHistoryRepository
    private let privateClipboard = PrivateClipboardRepository()
    @Dependency(\.privateClipboardStore)
    private var privateClipboardStore
    @Dependency(\.snippetRepository)
    private var snippetRepository
    @Dependency(\.firebase)
    private var firebase
    @Dependency(\.clipService)
    private var clipService
    @Dependency(\.hotKeyService)
    private var hotKeyService
    @Dependency(\.pasteService)
    private var pasteService
    @Dependency(\.menuManager)
    private var menuManager
    @Dependency(\.sparkle)
    private var sparkle

    @Shared(.isLaunchAtLogin)
    private var isLaunchAtLogin
    @Shared(.suppressesLoginItemAlert)
    private var suppressesLoginItemAlert
    @Shared(.pastesAutomatically)
    private var pastesAutomatically
    @Shared(.observesScreenshots)
    private var observesScreenshots

    // MARK: - NSMenuItem Validation
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(AppDelegate.clearAllHistory) {
            return pasteboardHistoryRepository.hasHistories()
        }
        return true
    }

    // MARK: - Menu Actions
    @MainActor @objc func showSettingsWindow() {
        NSApp.activate(ignoringOtherApps: true)
        settingsWindowController.show()
        settingsWindowController.window?.orderFrontRegardless()
    }

    @objc func showSnippetEditorWindow() {
        NSApp.activate(ignoringOtherApps: true)
        CPYSnippetsEditorWindowController.sharedController.showWindow(self)
    }

    @objc func terminate() {
        terminateApplication()
    }

    @objc func clearAllHistory() {
        clipService.clearAllHistory()
    }

    @objc func selectClipMenuItem(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? PasteboardHistory.ID, let content = pasteboardHistoryRepository.fetchContent(id: id) else {
            NSSound.beep()
            return
        }

        pasteService.paste(id: id, content: content)
    }

    @objc func selectSnippetMenuItem(_ sender: AnyObject) {
        guard let id = sender.representedObject as? Snippet.ID, let snippet = snippetRepository.fetchSnippet(id: id) else {
            NSSound.beep()
            return
        }
        pasteService.copyToPasteboard(with: snippet.content)
        pasteService.paste()
    }

    func terminateApplication() {
        NSApplication.shared.terminate(nil)
    }

    // MARK: - Login Item Methods
    private func promptToAddLoginItems() {
        let alert = NSAlert()
        alert.messageText = String(localized: "Launch Clipy on system startup?")
        alert.informativeText = String(localized: "You can change this later in Settings.")
        alert.addButton(withTitle: String(localized: "Launch on system startup"))
        alert.addButton(withTitle: String(localized: "Don't Launch"))
        alert.showsSuppressionButton = true
        NSApp.activate(ignoringOtherApps: true)

        //  Launch on system startup
        if alert.runModal() == NSApplication.ModalResponse.alertFirstButtonReturn {
            $isLaunchAtLogin.withLock { $0 = true }
        }
        // Do not show this message again
        if alert.suppressionButton?.state == NSControl.StateValue.on {
            $suppressesLoginItemAlert.withLock { $0 = true }
        }
    }
}

// MARK: - Settings Window
extension AppDelegate: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, !window.makeFirstResponder(nil) else { return }
        window.endEditing(for: nil)
    }
}

// MARK: - NSApplication Delegate
extension AppDelegate: NSApplicationDelegate {

    func applicationDidFinishLaunching(_ aNotification: Notification) {
        guard !isTesting else { return }

        AppMigrator().run()
        snippetRepository.prepareDefaultSnippetFile()

        // SDKs
        firebase.configure()
        // Check Accessibility Permission
        if pastesAutomatically {
            Accessibility.isAccessibilityEnabled(isPrompt: true)
        }

        // Show Login Item
        if !isLaunchAtLogin && !suppressesLoginItemAlert {
            promptToAddLoginItems()
        }

        // Sparkle
        if hasUpdateFeed { sparkle.configure() }

        // Binding Events
        bind()

        // Services
        clipService.startMonitoring()
        hotKeyService.setupDefaultHotKeys()

        // Managers
        menuManager.setup()
        // Screenshot
        screenshotObserver.delegate = self
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard !isTesting else { return }
        clipService.applicationWillTerminate()
    }
}

// MARK: - Bind
private extension AppDelegate {
    func bind() {
        // Accessibility Permission
        $pastesAutomatically.changes()
            .filter { $0 }
            .receive(on: mainQueue)
            .sink { _ in
                Accessibility.isAccessibilityEnabled(isPrompt: true)
            }
            .store(in: &cancellables)
        // Login Item
        $isLaunchAtLogin.changes(includingInitialValue: true)
            .receive(on: mainQueue)
            .sink { isEnabled in
                if isEnabled {
                    guard SMAppService.mainApp.status != .enabled else { return }
                    try? SMAppService.mainApp.register()
                } else {
                    guard SMAppService.mainApp.status != .notRegistered else { return }
                    try? SMAppService.mainApp.unregister()
                }
            }
            .store(in: &cancellables)
        // Observe Screenshot
        $observesScreenshots.changes(includingInitialValue: true)
            .receive(on: mainQueue)
            .sink { [weak self] enabled in
                self?.screenshotObserver.isEnabled = enabled
            }
            .store(in: &cancellables)
        $observesScreenshots.changes(includingInitialValue: true)
            .filter { $0 }
            .first()
            .receive(on: mainQueue)
            .sink { [weak self] _ in
                self?.screenshotObserver.start()
            }
            .store(in: &cancellables)
    }
}

// MARK: - ScreenShotObserver Delegate
extension AppDelegate: ScreenShotObserverDelegate {
    func screenShotObserver(_ observer: ScreenShotObserver, addedItem item: NSMetadataItem) {
        guard let path = item.value(forAttribute: NSMetadataItemPathKey) as? String else { return }
        guard let image = NSImage(contentsOfFile: path) else { return }
        clipService.create(with: image)
    }
}

@MainActor
extension AppDelegate {
    @objc func createPrivateTab() {
        let name = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        name.placeholderString = String(localized: "Tab name")
        guard privateClipboardPrompt(String(localized: "Name the Tab"), accessory: name, firstResponder: name) else { return }
        performPrivateAction { try privateClipboard.createTab(name: name.stringValue) }
    }

    @objc func saveHistoryToPrivateTab() {
        performPrivateAction {
            let histories = pasteboardHistoryRepository.fetchHistoryDetails(
                sortsByCreatedAt: false, includesThumbnailAsset: false, limit: -1
            )
            let tabs = try privateClipboard.tabs()
            guard !histories.isEmpty, !tabs.isEmpty else {
                let alert = NSAlert()
                alert.messageText = String(localized: "A history item and a saved tab are required.")
                NSApp.activate(ignoringOtherApps: true)
                alert.runModal()
                return
            }
            let historyPicker = NSPopUpButton(frame: .zero, pullsDown: false)
            for (index, detail) in histories.enumerated() {
                historyPicker.addItem(withTitle: "\(index + 1). \(detail.history.typedTitle)")
            }
            let selector = try SavedTabSelector(tabs: tabs, repository: privateClipboard)
            let box = privateClipboardFields([
                NSTextField(labelWithString: String(localized: "History")), historyPicker,
                NSTextField(labelWithString: String(localized: "Saved Tabs"))
            ] + selector.views, height: tabs.count > 3 ? 295 : 265)
            guard privateClipboardPrompt(String(localized: "Choose History and Tab"), accessory: box, firstResponder: historyPicker),
                  let tabID = selector.selectedTabID else { return }
            try privateClipboard.saveHistory(histories[historyPicker.indexOfSelectedItem].history.id, to: tabID)
        }
    }

    @objc func pasteSavedItem(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        performPrivateAction { pasteService.pastePrivate(try privateClipboard.savedContent(id: id)) }
    }

    @objc func deleteSavedItem(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        performPrivateAction { try privateClipboard.deleteSavedItem(id: id) }
    }

    @objc func deletePrivateTab(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Delete this tab and its saved items?")
        alert.addButton(withTitle: String(localized: "Delete"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        performPrivateAction { try privateClipboard.deleteTab(id: id) }
    }

    @objc func createPrivateSnippet() {
        performPrivateAction { try editPrivateSnippet(id: nil) }
    }

    @objc func editPrivateSnippet(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        performPrivateAction { try editPrivateSnippet(id: id) }
    }

    @objc func pastePrivateSnippet(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        performPrivateAction {
            let snippet = try privateClipboard.snippet(id: id)
            guard let content = PasteboardContent(string: snippet.body) else { throw PrivateClipboardError.invalidRecord }
            pasteService.pastePrivate(content)
        }
    }

    @objc func deletePrivateSnippet(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        performPrivateAction { try privateClipboard.deleteSnippet(id: id) }
    }

    private func editPrivateSnippet(id: String?) throws {
        let current = try id.map { try privateClipboard.snippet(id: $0) }
        let title = NSTextField(string: current?.title ?? "")
        title.placeholderString = String(localized: "Snippet title")
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let body = NSTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 125))
        body.isRichText = false
        body.allowsUndo = true
        body.autoresizingMask = [.width]
        body.string = current?.body ?? ""
        scroll.documentView = body
        scroll.heightAnchor.constraint(equalToConstant: 130).isActive = true
        let box = privateClipboardFields([title, NSTextField(labelWithString: String(localized: "Snippet text")), scroll], height: 185)
        let heading = id == nil ? String(localized: "Create Private Snippet") : String(localized: "Edit Private Snippet")
        guard privateClipboardPrompt(heading, accessory: box, firstResponder: title) else { return }
        try privateClipboard.saveSnippet(id: id, title: title.stringValue, body: body.string)
    }

    private func privateClipboardFields(_ controls: [NSView], height: CGFloat) -> NSStackView {
        let stack = NSStackView(views: controls)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.distribution = .fill
        stack.frame = NSRect(x: 0, y: 0, width: 320, height: height)
        for control in controls {
            control.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        return stack
    }

    private func privateClipboardPrompt(_ heading: String, accessory: NSView, firstResponder: NSView) -> Bool {
        let alert = NSAlert()
        alert.messageText = heading
        alert.accessoryView = accessory
        alert.addButton(withTitle: String(localized: "Save"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.window.initialFirstResponder = firstResponder
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func performPrivateAction(_ action: () throws -> Void) {
        do {
            try action()
        } catch {
            let alert = NSAlert()
            alert.messageText = privateClipboardStore.status.message ?? String(localized: "The private clipboard action could not be completed.")
            if case PrivateClipboardError.invalidInput = error {
                alert.informativeText = String(localized: "Enter a name or title and any required text.")
            }
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
    }
}

@MainActor
private final class SavedTabSelector: NSObject, NSTabViewDelegate {
    private let tabView = NSTabView()
    private let overflowPicker = NSPopUpButton(frame: .zero, pullsDown: false)

    var selectedTabID: String? { tabView.selectedTabViewItem?.identifier as? String }

    var views: [NSView] {
        tabView.numberOfTabViewItems > 3 ? [overflowPicker, tabView] : [tabView]
    }

    init(tabs: [PrivateSavedTab], repository: PrivateClipboardRepository) throws {
        super.init()
        tabView.heightAnchor.constraint(equalToConstant: 176).isActive = true
        tabView.allowsTruncatedLabels = true
        tabView.delegate = self

        for (index, tab) in tabs.enumerated() {
            let item = NSTabViewItem(identifier: tab.id)
            item.label = tab.name
            item.toolTip = tab.name
            item.view = Self.savedItemsView(try repository.savedItems(tabID: tab.id))
            tabView.addTabViewItem(item)
            overflowPicker.addItem(withTitle: "\(index + 1). \(tab.name)")
            overflowPicker.lastItem?.toolTip = tab.name
        }

        overflowPicker.target = self
        overflowPicker.action = #selector(selectFromPicker)
    }

    @objc private func selectFromPicker() {
        tabView.selectTabViewItem(at: overflowPicker.indexOfSelectedItem)
    }

    func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        guard let tabViewItem else { return }
        overflowPicker.selectItem(at: tabView.indexOfTabViewItem(tabViewItem))
    }

    private static func savedItemsView(_ items: [PrivateSavedItem]) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 290, height: 130))
        text.isEditable = false
        text.isRichText = false
        text.autoresizingMask = [.width]
        text.string = items.isEmpty
            ? String(localized: "No items saved in this tab.")
            : items.map(\.title).joined(separator: "\n\n")
        scroll.documentView = text
        return scroll
    }
}
