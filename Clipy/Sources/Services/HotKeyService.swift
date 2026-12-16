//
//  HotKeyService.swift
//
//  Clipy
//  GitHub: https://github.com/clipy
//  HP: https://clipy-app.com
//
//  Created by Econa77 on 2016/11/19.
//
//  Copyright © 2015-2018 Clipy Project.
//

import Cocoa
import Dependencies
import Foundation
import KeyHolder
import Magnet
import OSLog
import Sharing

final class HotKeyService: NSObject {
    // MARK: - Properties
    @MainActor private lazy var screenshotCaptureService = ScreenshotCaptureService()
    @MainActor private var screenshotHotKeys: [ScreenshotCaptureMode: HotKey] = [:]
    private static let logger = Logger(subsystem: "com.clipy-app.Clipy", category: "HotKeyService")

    @Dependency(\.snippetRepository)
    private var snippetRepository
    @Dependency(\.firebase)
    private var firebase
    @Dependency(\.menuManager)
    private var menuManager
    @Dependency(\.clipService)
    private var clipService

    @Shared(.settingsKeyCombo)
    private var settingsKeyCombo
    @Shared(.mainKeyCombo)
    private var mainKeyCombo
    @Shared(.historyKeyCombo)
    private var historyKeyCombo
    @Shared(.snippetKeyCombo)
    private var snippetKeyCombo
    @Shared(.editSnippetsKeyCombo)
    private var editSnippetsKeyCombo
    @Shared(.clearHistoryKeyCombo)
    private var clearHistoryKeyCombo
    @Shared(.folderKeyCombos)
    private var folderKeyCombos
    @Shared(.screenshotKeyCombos)
    private var screenshotKeyCombos
}

// MARK: - Setup
extension HotKeyService {
    @MainActor
    func setupDefaultHotKeys() {
        // Snippet hotkey
        setupSnippetHotKeys()
        // Main menu
        change(with: .main, keyCombo: mainKeyCombo)
        // History menu
        change(with: .history, keyCombo: historyKeyCombo)
        // Snippet menu
        change(with: .snippet, keyCombo: snippetKeyCombo)
        // Edit Snippets
        changeEditSnippetsKeyCombo(editSnippetsKeyCombo)
        // Clear History
        changeClearHistoryKeyCombo(clearHistoryKeyCombo)
        // Settings
        changeSettingsKeyCombo(settingsKeyCombo)
        registerScreenshotHotKeys()
    }

    @MainActor
    @discardableResult
    func registerScreenshotHotKeys(
        captureService: ScreenshotCaptureService? = nil,
        register: (HotKey) -> Bool = { $0.register() }
    ) -> Set<ScreenshotCaptureMode> {
        for mode in ScreenshotCaptureMode.allCases where screenshotHotKeys[mode] == nil {
            guard let keyCombo = screenshotKeyCombos[mode.rawValue] else { continue }
            screenshotHotKeys[mode] = registerScreenshotHotKey(
                mode, keyCombo: keyCombo, captureService: captureService, register: register
            )
        }
        return Set(screenshotHotKeys.keys)
    }

    @MainActor
    func changeScreenshotKeyCombo(
        _ mode: ScreenshotCaptureMode,
        keyCombo: KeyCombo?,
        captureService: ScreenshotCaptureService? = nil,
        register: (HotKey) -> Bool = { $0.register() },
        unregister: (HotKey) -> Void = { $0.unregister() }
    ) -> Bool {
        let previous = screenshotHotKeys[mode]
        if let keyCombo, previous?.keyCombo != keyCombo {
            guard let replacement = registerScreenshotHotKey(
                mode, keyCombo: keyCombo, captureService: captureService, register: register
            ) else { return false }
            if let previous { unregister(previous) }
            screenshotHotKeys[mode] = replacement
        } else if keyCombo == nil, let previous {
            unregister(previous)
            screenshotHotKeys.removeValue(forKey: mode)
        }

        // A missing entry in a saved dictionary represents a cleared shortcut.
        $screenshotKeyCombos.withLock { $0[mode.rawValue] = keyCombo }
        return true
    }

    @MainActor
    func canAssignNonScreenshotShortcut(_ keyCombo: KeyCombo) -> Bool {
        !screenshotKeyCombos.values.contains { Self.conflicts($0, keyCombo) }
            && !screenshotHotKeys.values.contains { Self.conflicts($0.keyCombo, keyCombo) }
    }

    private static func conflicts(_ first: KeyCombo, _ second: KeyCombo) -> Bool {
        first.modifiers == second.modifiers
            && first.doubledModifiers == second.doubledModifiers
            && (first == second || first.currentKeyCode == second.currentKeyCode)
    }

    @MainActor
    private func registerScreenshotHotKey(
        _ mode: ScreenshotCaptureMode,
        keyCombo: KeyCombo,
        captureService: ScreenshotCaptureService?,
        register: (HotKey) -> Bool
    ) -> HotKey? {
        let otherMode: ScreenshotCaptureMode = mode == .path ? .image : .path
        let otherCombos: [KeyCombo?] = [
            mainKeyCombo, historyKeyCombo, snippetKeyCombo, editSnippetsKeyCombo, clearHistoryKeyCombo,
            settingsKeyCombo, screenshotKeyCombos[otherMode.rawValue], screenshotHotKeys[otherMode]?.keyCombo
        ]
        guard !otherCombos.compactMap({ $0 }).contains(where: { Self.conflicts($0, keyCombo) }),
              !folderKeyCombos.values.contains(where: { Self.conflicts($0, keyCombo) }) else {
            Self.logger.error("Screenshot shortcut for \(mode.rawValue, privacy: .public) conflicts with a Clipy shortcut.")
            return nil
        }

        let identifier = "ScreenshotCapture.\(mode.rawValue)"
        // Register the replacement before removing the previous key.
        let registrationID = screenshotHotKeys[mode] == nil ? identifier : "\(identifier).\(UUID())"
        let captureService = captureService ?? screenshotCaptureService
        let hotKey = Self.makeHotKey(identifier: registrationID, keyCombo: keyCombo) { [weak captureService] in
            captureService?.start(mode)
        }
        guard register(hotKey) else {
            Self.logger.error("Could not register screenshot shortcut for \(mode.rawValue, privacy: .public).")
            return nil
        }
        Self.logger.info("Registered screenshot shortcut for \(mode.rawValue, privacy: .public).")
        return hotKey
    }

    static func makeHotKey(
        identifier: String,
        keyCombo: KeyCombo,
        isRecording: @escaping @MainActor () -> Bool = {
            (NSApp?.keyWindow?.firstResponder as? RecordView)?.isRecording == true
        },
        handler: @escaping @MainActor () -> Void
    ) -> HotKey {
        HotKey(identifier: identifier, keyCombo: keyCombo, actionQueue: .session) { hotKey in
            // Check while Magnet is handling the input, before the recorder can leave recording mode.
            guard !MainActor.assumeIsolated({ isRecording() }) else { return }
            HotKey.ActionQueue.main.execute { [weak hotKey] in
                guard let hotKey else { return }
                withExtendedLifetime(hotKey) {
                    MainActor.assumeIsolated { handler() }
                }
            }
        }
    }

    func change(with type: MenuType, keyCombo: KeyCombo?) {
        switch type {
        case .main:
            $mainKeyCombo.withLock { $0 = keyCombo }
        case .history:
            $historyKeyCombo.withLock { $0 = keyCombo }
        case .snippet:
            $snippetKeyCombo.withLock { $0 = keyCombo }
        }
        // Reset hotkey
        HotKeyCenter.shared.unregisterHotKey(with: type.rawValue)
        // Register new hotkey
        guard let keyCombo = keyCombo else { return }
        let hotKey = Self.makeHotKey(identifier: type.rawValue, keyCombo: keyCombo) { [weak self] in
            self?.menuManager.popUpMenu(type)
            self?.firebase.logEvent(event: .popUpMenu(type))
        }
        hotKey.register()
    }

    func changeClearHistoryKeyCombo(_ keyCombo: KeyCombo?) {
        $clearHistoryKeyCombo.withLock { $0 = keyCombo }
        // Reset hotkey
        HotKeyCenter.shared.unregisterHotKey(with: "ClearHistory")
        // Register new hotkey
        guard let keyCombo = keyCombo else { return }
        let hotkey = Self.makeHotKey(identifier: "ClearHistory", keyCombo: keyCombo) { [weak self] in
            self?.clipService.clearAllHistory()
        }
        hotkey.register()
    }

    func changeEditSnippetsKeyCombo(_ keyCombo: KeyCombo?) {
        $editSnippetsKeyCombo.withLock { $0 = keyCombo }
        // Reset hotkey
        HotKeyCenter.shared.unregisterHotKey(with: "EditSnippets")
        // Register new hotkey
        guard let keyCombo = keyCombo else { return }
        let hotkey = Self.makeHotKey(identifier: "EditSnippets", keyCombo: keyCombo) {
            NSApp.activate(ignoringOtherApps: true)
            CPYSnippetsEditorWindowController.sharedController.showWindow(nil)
        }
        hotkey.register()
    }

    func changeSettingsKeyCombo(_ keyCombo: KeyCombo?) {
        guard let keyCombo = keyCombo else { return }
        $settingsKeyCombo.withLock { $0 = keyCombo }
        HotKeyCenter.shared.unregisterHotKey(with: "Settings")
        let hotKey = Self.makeHotKey(identifier: "Settings", keyCombo: keyCombo) {
            NSApp.sendAction(#selector(AppDelegate.showSettingsWindow), to: NSApp.delegate, from: nil)
        }
        hotKey.register()
    }
}

// MARK: - Snippet HotKey
extension HotKeyService {
    func snippetKeyCombo(forIdentifier identifier: String) -> KeyCombo? {
        folderKeyCombos[identifier]
    }

    func registerSnippetHotKey(with identifier: String, keyCombo: KeyCombo) {
        // Reset hotkey
        HotKeyCenter.shared.unregisterHotKey(with: identifier)
        // Register new hotkey
        let hotKey = Self.makeHotKey(identifier: identifier, keyCombo: keyCombo) { [weak self] in
            guard let self else { return }
            guard let folderID = UUID(uuidString: identifier) else { return }
            guard let folderDetail = snippetRepository.fetchFolderDetail(id: SnippetFolder.ID(rawValue: folderID)) else {
                // A managed folder can reappear when the user switches Git branches.
                if snippetRepository.managedFileURL == nil {
                    unregisterSnippetHotKey(with: identifier)
                }
                return
            }
            guard folderDetail.folder.isEnabled else { return }
            menuManager.popUpSnippetFolder(folderDetail)
            firebase.logEvent(event: .popUpSnippetFolderMenu)
        }
        hotKey.register()
        // Save key combos
        $folderKeyCombos.withLock { $0[identifier] = keyCombo }
    }

    func unregisterSnippetHotKey(with identifier: String) {
        // Unregister
        HotKeyCenter.shared.unregisterHotKey(with: identifier)
        // Save key combos
        _ = $folderKeyCombos.withLock { $0.removeValue(forKey: identifier) }
    }

    private func setupSnippetHotKeys() {
        folderKeyCombos.forEach { identifier, keyCombo in
            registerSnippetHotKey(with: identifier, keyCombo: keyCombo)
        }
    }
}

extension DependencyValues {
    var hotKeyService: HotKeyService {
        get { self[HotKeyServiceKey.self] }
        set { self[HotKeyServiceKey.self] = newValue }
    }

    private enum HotKeyServiceKey: DependencyKey {
        static let liveValue = HotKeyService()
    }
}
