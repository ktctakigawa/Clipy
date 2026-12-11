import AppKit
import Dependencies
import Settings
import Sharing
import SwiftUI
import UniformTypeIdentifiers

struct GeneralSettingsView: View {
    @Shared(.isLaunchAtLogin)
    private var isLaunchAtLogin
    @Shared(.pastesAutomatically)
    private var pastesAutomatically
    @Shared(.maximumHistoryCount)
    private var maximumHistoryCount
    @Shared(.reordersClipsAfterPasting)
    private var reordersClipsAfterPasting
    @Shared(.clearsHistoryOnQuit)
    private var clearsHistoryOnQuit
    @Shared(.clearsHistoryPeriodically)
    private var clearsHistoryPeriodically
    @Shared(.historyClearInterval)
    private var historyClearInterval
    @Shared(.statusItemDisplayMode)
    private var statusItemDisplayMode
    @Shared(.collectsCrashReports)
    private var collectsCrashReports

    @Dependency(\.snippetRepository)
    private var snippetRepository
    @State private var managedFileURL: URL?
    @State private var managedFileError: String?

    var body: some View {
        SettingsGrid {
            SettingsSection(title: .Settings.behavior, bottomDivider: true) {
                Toggle(
                    .Settings.launchOnLogin,
                    isOn: Binding($isLaunchAtLogin)
                )
                Toggle(
                    .Settings.pasteAutomaticallyAfterSelection,
                    isOn: Binding($pastesAutomatically)
                )
            }

            SettingsSection(title: .Settings.snippetFile, bottomDivider: true) {
                Button(.Settings.createFromCurrentSnippets) { chooseManagedFile(create: true) }
                Button(.Settings.useExistingFile) { chooseManagedFile(create: false) }
                if let managedFileURL {
                    Text(verbatim: managedFileURL.path)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(managedFileURL.path)
                        .settingDescription()
                }
                if let managedFileError {
                    Text(verbatim: managedFileError)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            SettingsSection(title: .Settings.historyLimit) {
                SettingsNumberField(
                    value: Binding($maximumHistoryCount),
                    in: 1...1000
                )
            }

            SettingsSection(title: .Settings.sortHistoryBy, bottomDivider: true) {
                Picker(
                    .Settings.sortHistoryBy,
                    selection: Binding($reordersClipsAfterPasting)
                ) {
                    Text(.Settings.dateCreated)
                        .tag(false)
                    Text(.Settings.lastUsed)
                        .tag(true)
                }
                .labelsHidden()
                .fixedSize(horizontal: true, vertical: false)
            }

            SettingsSection(title: .Settings.automaticHistoryDeletion, bottomDivider: true) {
                Toggle(
                    .Settings.clearHistoryWhenClipyQuits,
                    isOn: Binding($clearsHistoryOnQuit)
                )
                Toggle(
                    .Settings.clearHistoryPeriodically,
                    isOn: Binding($clearsHistoryPeriodically)
                )
                Picker(
                    .Settings.clearHistoryPeriodically,
                    selection: Binding($historyClearInterval)
                ) {
                    ForEach(HistoryClearInterval.allCases, id: \.self) { interval in
                        Text(interval.title).tag(interval)
                    }
                }
                .labelsHidden()
                .fixedSize(horizontal: true, vertical: false)
                .padding(.leading, 20)
                .disabled(!clearsHistoryPeriodically)
                Text(.Settings.historyClearIntervalDescription)
                    .settingDescription()
            }

            SettingsSection(title: .Settings.menuBarIcon, bottomDivider: true) {
                Picker(
                    .Settings.menuBarIcon,
                    selection: Binding($statusItemDisplayMode)
                ) {
                    Image(.statusbarMenuBlack)
                        .accessibilityLabel(Text(.Settings.standard))
                        .tag(1)
                    Image(.statusbarMenuWhite)
                        .accessibilityLabel(Text(.Settings.reversed))
                        .tag(2)
                    Text(.Settings.hidden)
                        .tag(0)
                }
                .labelsHidden()
                .fixedSize(horizontal: true, vertical: false)
            }

            SettingsSection(title: .Settings.diagnostics) {
                Toggle(
                    .Settings.sendCrashReportsAndUsageLogs,
                    isOn: Binding($collectsCrashReports)
                )
                Text(.Settings.changesTakeEffectTheNextTimeClipyLaunchesUsageLogsDoNotIncludePersonalInformationOrCopiedContent)
                    .settingDescription()
            }
        }
        .onAppear(perform: refreshManagedFileStatus)
        .onReceive(NotificationCenter.default.publisher(for: .managedSnippetFileStatusChanged)) { _ in
            refreshManagedFileStatus()
        }
    }

    private func refreshManagedFileStatus() {
        managedFileURL = snippetRepository.managedFileURL
        managedFileError = snippetRepository.managedFileError
    }

    private func chooseManagedFile(create: Bool) {
        let panel: NSSavePanel
        if create {
            let savePanel = NSSavePanel()
            savePanel.nameFieldStringValue = "snippets.json"
            savePanel.canCreateDirectories = true
            panel = savePanel
        } else {
            let openPanel = NSOpenPanel()
            openPanel.allowsMultipleSelection = false
            openPanel.canChooseDirectories = false
            panel = openPanel
        }
        panel.allowedContentTypes = [.json]
        panel.directoryURL = managedFileURL?.deletingLastPathComponent()

        guard panel.runModal() == .OK, let url = panel.url else { return }
        if !create {
            let alert = NSAlert()
            alert.messageText = String(localized: "Use this snippet file?")
            alert.informativeText = String(localized: "The file will replace all snippets currently in Clipy.")
            alert.addButton(withTitle: String(localized: "Use File"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        do {
            if create {
                try snippetRepository.createManagedFile(at: url)
            } else {
                try snippetRepository.openManagedFile(at: url)
            }
            refreshManagedFileStatus()
        } catch {
            let alert = NSAlert(error: error)
            alert.runModal()
        }
    }
}
