import Carbon
import Dependencies
import DependenciesTestSupport
import Foundation
import KeyHolder
import Magnet
import Sharing
import Testing
@testable import Clipy

@Suite(.serialized, .dependencies)
final class HotKeyServiceTests {
    @Shared(.mainKeyCombo) var mainKeyCombo
    @Shared(.historyKeyCombo) var historyKeyCombo
    @Shared(.snippetKeyCombo) var snippetKeyCombo
    @Shared(.editSnippetsKeyCombo) var editSnippetsKeyCombo
    @Shared(.clearHistoryKeyCombo) var clearHistoryKeyCombo
    @Shared(.folderKeyCombos) var folderKeyCombos

    @Test
    func saveKeyCombos() throws {
        let service = HotKeyService()
        service.change(with: .main, keyCombo: KeyCombo(QWERTYKeyCode: 9, carbonModifiers: 768))
        service.change(with: .history, keyCombo: KeyCombo(doubledCocoaModifiers: .command))
        service.change(with: .snippet, keyCombo: KeyCombo(QWERTYKeyCode: 0, cocoaModifiers: .shift))

        #expect(mainKeyCombo?.QWERTYKeyCode == 9)
        #expect(mainKeyCombo?.modifiers == 768)
        #expect(mainKeyCombo?.doubledModifiers == false)
        #expect(mainKeyCombo?.keyEquivalent.uppercased() == "V")

        #expect(historyKeyCombo?.QWERTYKeyCode == 0)
        #expect(historyKeyCombo?.modifiers == cmdKey)
        #expect(historyKeyCombo?.doubledModifiers == true)
        #expect(historyKeyCombo?.keyEquivalent.uppercased() == "")

        #expect(snippetKeyCombo?.QWERTYKeyCode == 0)
        #expect(snippetKeyCombo?.modifiers == shiftKey)
        #expect(snippetKeyCombo?.doubledModifiers == false)
        #expect(snippetKeyCombo?.keyEquivalent.uppercased() == "A")

        service.change(with: .main, keyCombo: nil)
        #expect(mainKeyCombo == nil)
    }

    @Test
    func addAndRemoveClearHistoryHotkey() throws {
        let service = HotKeyService()

        #expect(clearHistoryKeyCombo == nil)

        service.changeClearHistoryKeyCombo(KeyCombo(QWERTYKeyCode: 0, carbonModifiers: cmdKey))

        #expect(clearHistoryKeyCombo?.QWERTYKeyCode == 0)
        #expect(clearHistoryKeyCombo?.modifiers == cmdKey)
        #expect(clearHistoryKeyCombo?.doubledModifiers == false)
        #expect(clearHistoryKeyCombo?.keyEquivalent.uppercased() == "A")

        service.changeClearHistoryKeyCombo(nil)
        #expect(clearHistoryKeyCombo == nil)
    }

    @Test
    func addAndRemoveEditSnippetsHotkey() throws {
        let service = HotKeyService()

        #expect(editSnippetsKeyCombo == nil)

        service.changeEditSnippetsKeyCombo(KeyCombo(QWERTYKeyCode: 14, carbonModifiers: cmdKey))

        #expect(editSnippetsKeyCombo?.QWERTYKeyCode == 14)
        #expect(editSnippetsKeyCombo?.modifiers == cmdKey)
        #expect(editSnippetsKeyCombo?.doubledModifiers == false)
        #expect(editSnippetsKeyCombo?.keyEquivalent.uppercased() == "E")

        service.changeEditSnippetsKeyCombo(nil)
        #expect(editSnippetsKeyCombo == nil)
    }

    @MainActor
    @Test
    func existingAndScreenshotShortcutsCannotShareAnAssignment() throws {
        @Shared(.screenshotKeyCombos) var screenshotKeyCombos
        let service = HotKeyService()
        let screenshot = try #require(KeyCombo(doubledCocoaModifiers: .command))
        let previous = mainKeyCombo
        #expect(service.changeScreenshotKeyCombo(.path, keyCombo: screenshot, register: { _ in true }))
        let recorder = ShortcutRecorder(
            keyCombo: previous,
            canRecord: { service.canAssignNonScreenshotShortcut($0) },
            didChange: { _ in Issue.record("A rejected shortcut changed the existing action") }
        )
        let coordinator = recorder.makeCoordinator()
        let recordView = RecordView()
        recordView.keyCombo = previous

        #expect(!coordinator.recordView(recordView, canRecordKeyCombo: screenshot))
        #expect(!service.canAssignNonScreenshotShortcut(KeyCombo(key: .seven, cocoaModifiers: [.command, .shift])))
        #expect(coordinator.recordView(recordView, canRecordKeyCombo: KeyCombo(key: .v, cocoaModifiers: .command)))
        #expect(recordView.keyCombo == previous)
        #expect(mainKeyCombo == previous)

        #expect(service.changeScreenshotKeyCombo(.path, keyCombo: nil, unregister: { _ in }))
        #expect(coordinator.recordView(recordView, canRecordKeyCombo: screenshot))

        $folderKeyCombos.withLock { $0["fixture-folder"] = screenshot }
        let assigned = service.changeScreenshotKeyCombo(.path, keyCombo: screenshot, register: { _ in
            Issue.record("A shortcut assigned to a folder was offered to the screenshot registrar")
            return true
        })
        #expect(!assigned)
        #expect(screenshotKeyCombos[ScreenshotCaptureMode.path.rawValue] == nil)
        #expect(folderKeyCombos["fixture-folder"] == screenshot)
    }

    @MainActor
    @Test
    func legacyShortcutTakesPriorityOverMatchingScreenshotDefault() {
        let legacy = KeyCombo(key: .six, cocoaModifiers: [.command, .shift])
        $mainKeyCombo.withLock { $0 = legacy }
        let service = HotKeyService()
        let registered = service.registerScreenshotHotKeys {
            #expect($0.keyCombo.key == .seven)
            return true
        }
        #expect(registered == [.image])
        #expect(mainKeyCombo == legacy)
    }

    @MainActor
    @Test(arguments: [false, true])
    func recorderInputNeverQueuesAHotKeyAction(doubledModifier: Bool) async throws {
        let combo = try #require(doubledModifier
            ? KeyCombo(doubledCocoaModifiers: .command)
            : KeyCombo(key: .six, cocoaModifiers: [.command, .shift]))
        var recording = true
        var actions = 0
        let hotKey = HotKeyService.makeHotKey(
            identifier: "RecorderInputTest",
            keyCombo: combo,
            isRecording: { recording },
            handler: { actions += 1 }
        )

        // The recorder ends or cancels before Magnet's normal main-queue action could run.
        hotKey.invoke()
        recording = false
        await drainMainQueue()
        #expect(actions == 0)

        hotKey.invoke()
        #expect(actions == 0)
        await drainMainQueue()
        #expect(actions == 1)
    }

    @MainActor
    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @MainActor
    @Test(arguments: ScreenshotCaptureMode.allCases)
    func changedAndClearedScreenshotShortcutsSurviveReloads(mode: ScreenshotCaptureMode) throws {
        @Dependency(\.defaultAppStorage) var defaults
        let storageKey = AppStorageKeys.screenshotKeyCombos.rawValue
        let combo = KeyCombo(key: .eight, cocoaModifiers: [.command, .shift])
        let otherMode: ScreenshotCaptureMode = mode == .path ? .image : .path
        let otherCombo = KeyCombo(key: mode == .path ? .seven : .six, cocoaModifiers: [.command, .shift])

        #expect(HotKeyService().changeScreenshotKeyCombo(mode, keyCombo: combo, register: { _ in true }))
        let changed = try #require(defaults.data(forKey: storageKey))
        let oneCleared = try reloadScreenshotShortcuts(from: changed) { service in
            var registered: [KeyCombo] = []
            let modes = service.registerScreenshotHotKeys {
                registered.append($0.keyCombo)
                return true
            }
            #expect(modes == [.path, .image])
            #expect(registered.contains(combo))
            #expect(registered.contains(otherCombo))

            var removed: [KeyCombo] = []
            #expect(service.changeScreenshotKeyCombo(mode, keyCombo: nil, unregister: { removed.append($0.keyCombo) }))
            #expect(removed == [combo])
        }
        let bothCleared = try reloadScreenshotShortcuts(from: oneCleared) { service in
            var registered: [KeyCombo] = []
            let modes = service.registerScreenshotHotKeys {
                registered.append($0.keyCombo)
                return true
            }
            #expect(modes == [otherMode])
            #expect(registered == [otherCombo])
            #expect(service.changeScreenshotKeyCombo(otherMode, keyCombo: nil, unregister: { _ in }))
        }
        _ = try reloadScreenshotShortcuts(from: bothCleared) { service in
            let modes = service.registerScreenshotHotKeys { _ in
                Issue.record("A cleared shortcut was registered after reload")
                return false
            }
            #expect(modes.isEmpty)
        }
    }

    @MainActor
    private func reloadScreenshotShortcuts(
        from preferences: Data, operation: (HotKeyService) -> Void
    ) throws -> Data {
        let storageKey = AppStorageKeys.screenshotKeyCombos.rawValue
        // Use a fresh suite to make the service read the persisted data without sharing a cached reference.
        let suiteName = "HotKeyServiceTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(preferences, forKey: storageKey)
        withDependencies {
            $0.defaultAppStorage = defaults
        } operation: {
            operation(HotKeyService())
        }
        return try #require(defaults.data(forKey: storageKey))
    }
}
