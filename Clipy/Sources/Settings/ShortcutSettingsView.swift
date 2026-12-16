import Dependencies
import KeyHolder
import Magnet
import Sharing
import SwiftUI

struct ShortcutSettingsView: View {
    @Dependency(\.hotKeyService)
    private var hotKeyService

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
    @Shared(.settingsKeyCombo)
    private var settingsKeyCombo
    @Shared(.screenshotKeyCombos)
    private var screenshotKeyCombos

    var body: some View {
        SettingsGrid(minimumTitleWidth: 150) {
            SettingsSection(title: .Settings.mainMenu, verticalAlignment: .center) {
                existingShortcutRecorder(keyCombo: mainKeyCombo) {
                    hotKeyService.change(with: .main, keyCombo: $0)
                }
            }

            SettingsSection(title: .Settings.history, verticalAlignment: .center) {
                existingShortcutRecorder(keyCombo: historyKeyCombo) {
                    hotKeyService.change(with: .history, keyCombo: $0)
                }
            }

            SettingsSection(title: .Settings.snippets, bottomDivider: true, verticalAlignment: .center) {
                existingShortcutRecorder(keyCombo: snippetKeyCombo) {
                    hotKeyService.change(with: .snippet, keyCombo: $0)
                }
            }

            SettingsSection(title: .Settings.clearHistory, verticalAlignment: .center) {
                existingShortcutRecorder(keyCombo: clearHistoryKeyCombo) {
                    hotKeyService.changeClearHistoryKeyCombo($0)
                }
            }

            SettingsSection(title: .Settings.editSnippets, bottomDivider: true, verticalAlignment: .center) {
                existingShortcutRecorder(keyCombo: editSnippetsKeyCombo) {
                    hotKeyService.changeEditSnippetsKeyCombo($0)
                }
            }

            SettingsSection(title: .Settings.captureAndCopyPath, verticalAlignment: .center) {
                screenshotRecorder(for: .path)
            }

            SettingsSection(title: .Settings.captureAndCopyImage, bottomDivider: true, verticalAlignment: .center) {
                screenshotRecorder(for: .image)
            }

            SettingsSection(title: .Settings.openSettings, verticalAlignment: .center) {
                existingShortcutRecorder(keyCombo: settingsKeyCombo, clearButtonMode: .never) {
                    hotKeyService.changeSettingsKeyCombo($0)
                }
            }
            SettingsSection {
                Text(.Settings.toKeepSettingsAccessibleEvenIfYouCannotOpenTheMenuThisShortcutCanBeChangedButCannotBeRemoved)
                    .settingDescription()
            }
        }
    }

    private func existingShortcutRecorder(
        keyCombo: KeyCombo?,
        clearButtonMode: RecordView.ClearButtonMode = .whenRecorded,
        didChange: @escaping (KeyCombo?) -> Void
    ) -> some View {
        ShortcutRecorder(
            keyCombo: keyCombo,
            clearButtonMode: clearButtonMode,
            canRecord: { hotKeyService.canAssignNonScreenshotShortcut($0) },
            didChange: didChange
        )
        .frame(width: 240, height: 32)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func screenshotRecorder(for mode: ScreenshotCaptureMode) -> some View {
        ShortcutRecorder(
            keyCombo: screenshotKeyCombos[mode.rawValue],
            attemptChange: { hotKeyService.changeScreenshotKeyCombo(mode, keyCombo: $0) }
        )
        .frame(width: 240, height: 32)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
