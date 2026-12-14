import AppKit
import ApplicationServices
import Foundation
import Synchronization

@MainActor
private final class CandidateSelection: NSObject {
    let apply: NSButton
    var checks: [NSButton] = []

    init(apply: NSButton) {
        self.apply = apply
        super.init()
        apply.isEnabled = false
    }

    @objc func update(_ sender: NSButton) {
        apply.isEnabled = checks.contains { $0.state == .on }
    }
}

private final class CandidateDocumentView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
final class ClipyContextService: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var running = false
    let rewriteOperation: @Sendable (RewriteSubmission, TimeInterval) async throws -> RewriteResult
    var lastRewriteDiagnosis: RewriteDiagnosis?
    private var diagnosisMenuItem: NSMenuItem?
    private var backendMenuItem: NSMenuItem?

    var selectedRewriteBackend: RewriteBackend? {
        RewriteBackend.selected(UserDefaults.standard.object(forKey: RewriteBackend.preferenceKey))
    }
    private var statusItem: NSStatusItem?
    private var rewriteHotKey: RewriteHotKey?
    private var hotKeyStatusItem: NSMenuItem?
    private var hotKeyToggleItem: NSMenuItem?
    private var accessibilityStatusItem: NSMenuItem?
    private var accessibilitySettingsItem: NSMenuItem?
    private var accessibilityTimer: Timer?
    private var shortcutPermission = RewriteShortcutPermission()
    private var interruptionToken: UUID?

    override init() {
        rewriteOperation = { try await $0.generate(deadline: $1) }
        super.init()
    }

    init(rewriteOperation: @escaping @Sendable (RewriteRequest, TimeInterval) throws -> RewriteResult) {
        self.rewriteOperation = { submission, deadline in try rewriteOperation(submission.request, deadline) }
        super.init()
    }

    init(submissionOperation: @escaping @Sendable (RewriteSubmission, TimeInterval) async throws -> RewriteResult) {
        rewriteOperation = submissionOperation
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()

        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "Clipy"
        statusItem.button?.toolTip = "Clipyの文脈変換"
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        let shortcutStatus = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        shortcutStatus.isEnabled = false
        menu.addItem(shortcutStatus)
        hotKeyStatusItem = shortcutStatus

        let shortcutToggle = NSMenuItem(title: "", action: #selector(toggleRewriteHotKey), keyEquivalent: "")
        shortcutToggle.target = self
        menu.addItem(shortcutToggle)
        hotKeyToggleItem = shortcutToggle

        let accessStatus = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        accessStatus.isEnabled = false
        menu.addItem(accessStatus)
        accessibilityStatusItem = accessStatus

        let accessSettings = NSMenuItem(title: "アクセシビリティを許可…", action: #selector(showAccessibilitySettings), keyEquivalent: "")
        accessSettings.target = self
        menu.addItem(accessSettings)
        accessibilitySettingsItem = accessSettings
        menu.addItem(.separator())

        let backendItem = NSMenuItem(title: "書き換え先", action: nil, keyEquivalent: "")
        let backends = NSMenu()
        backends.autoenablesItems = false
        for backend in RewriteBackend.allCases {
            let item = NSMenuItem(title: backend.displayName, action: #selector(selectRewriteBackend(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = backend.rawValue
            backends.addItem(item)
        }
        backendItem.submenu = backends
        menu.addItem(backendItem)
        backendMenuItem = backendItem
        updateBackendMenu()

        let diagnosis = NSMenuItem(title: "前回の補足の判定…", action: #selector(showRewriteDiagnosis), keyEquivalent: "")
        diagnosis.target = self
        menu.addItem(diagnosis)
        diagnosisMenuItem = diagnosis

        let usage = NSMenuItem(title: "使い方と利用状況", action: #selector(showUsage), keyEquivalent: "")
        usage.target = self
        menu.addItem(usage)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Clipy Contextを終了", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        statusItem.menu = menu
        self.statusItem = statusItem

        let hotKey = RewriteHotKey { [weak self] in self?.rewriteFocusedField() }
        rewriteHotKey = hotKey
        refreshAccessibilityStatus()
        let timer = Timer(timeInterval: 1, target: self, selector: #selector(checkAccessibilityStatus(_:)), userInfo: nil, repeats: true)
        RunLoop.main.add(timer, forMode: .common)
        accessibilityTimer = timer
        if shortcutPermission.trusted == false, CommandLine.arguments.dropFirst().contains("--setup-hotkey") {
            showSystemAccessibilityPrompt()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        accessibilityTimer?.invalidate()
        rewriteHotKey?.pause()
    }

    @objc private func checkAccessibilityStatus(_ timer: Timer) {
        refreshAccessibilityStatus()
    }

    private func refreshAccessibilityStatus() {
        let trusted = AXIsProcessTrusted()
        guard shortcutPermission.trusted != trusted else { return }
        switch shortcutPermission.updateTrust(trusted) {
        case .pause: rewriteHotKey?.pause()
        case .resume: rewriteHotKey?.resume()
        case nil: break
        }
        updateRewriteMenu()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        refreshAccessibilityStatus()
        updateRewriteMenu()
    }

    private func updateRewriteMenu() {
        updateBackendMenu()
        diagnosisMenuItem?.isEnabled = !running
        let trusted = shortcutPermission.trusted == true
        if !trusted {
            hotKeyStatusItem?.title = "⌘⇧R　許可待ち"
            hotKeyToggleItem?.title = shortcutPermission.paused ? "ショートカットを再開" : "ショートカットを一時停止"
        } else {
            switch rewriteHotKey?.status ?? .unavailable {
            case .active:
                hotKeyStatusItem?.title = "⌘⇧R　有効"
                hotKeyToggleItem?.title = "ショートカットを一時停止"
            case .paused:
                hotKeyStatusItem?.title = "⌘⇧R　一時停止中"
                hotKeyToggleItem?.title = "ショートカットを再開"
            case .collision:
                hotKeyStatusItem?.title = "⌘⇧R　ほかのアプリと競合"
                hotKeyToggleItem?.title = "ショートカットの登録をやり直す"
            case .unavailable:
                hotKeyStatusItem?.title = "⌘⇧R　登録できませんでした"
                hotKeyToggleItem?.title = "ショートカットの登録をやり直す"
            }
        }
        hotKeyToggleItem?.isEnabled = !running && trusted
        accessibilityStatusItem?.title = trusted ? "アクセシビリティ　許可済み" : "アクセシビリティ　未許可"
        accessibilitySettingsItem?.isHidden = trusted
        accessibilitySettingsItem?.isEnabled = !running
    }

    private func updateBackendMenu() {
        let selected = selectedRewriteBackend
        backendMenuItem?.title = "書き換え先　\(selected?.displayName ?? "未選択")"
        for item in backendMenuItem?.submenu?.items ?? [] {
            item.state = (item.representedObject as? String) == selected?.rawValue ? .on : .off
            item.isEnabled = !running
        }
    }

    @objc private func selectRewriteBackend(_ item: NSMenuItem) {
        guard !running, let raw = item.representedObject as? String, let backend = RewriteBackend(rawValue: raw) else { return }
        UserDefaults.standard.set(backend.rawValue, forKey: RewriteBackend.preferenceKey)
        updateBackendMenu()
    }

    @objc private func toggleRewriteHotKey() {
        refreshAccessibilityStatus()
        guard !running, shortcutPermission.trusted == true, let hotKey = rewriteHotKey else { return }
        if hotKey.status == .active {
            shortcutPermission.paused = true
            hotKey.pause()
        } else {
            shortcutPermission.paused = false
            hotKey.resume()
        }
        updateRewriteMenu()
    }

    @objc private func showAccessibilitySettings() {
        guard !running, !AXIsProcessTrusted() else { return }
        running = true
        defer { running = false }
        requestAccessibility()
    }

    func indicateRewriteInterruption(message: String = "別のアプリに切り替わったため、書き換えを中止しました。") {
        guard let button = statusItem?.button else { return }
        let token = UUID()
        interruptionToken = token
        button.title = "Clipy　中止"
        button.toolTip = message
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard let self, interruptionToken == token else { return }
            interruptionToken = nil
            statusItem?.button?.title = "Clipy"
            statusItem?.button?.toolTip = "Clipyの文脈変換"
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !running && !flag { showUsage() }
        return false
    }

    @objc private func showRewriteDiagnosis() {
        guard !running else { return }
        running = true
        defer { running = false }
        guard let diagnosis = lastRewriteDiagnosis else {
            showMessage("補足の判定はまだありません", "入力欄で⌘⇧Rを押して書き換えを試してください。アプリを終了すると記録は消えます。")
            return
        }
        showMessage(diagnosis.outcome.title, diagnosis.details)
    }

    @objc private func showUsage() {
        guard !running else { return }
        do {
            let count = try Glossary.load().count
            let status = ContextModel.isAvailable ? "端末内モデルを利用できます。" : "端末内モデルを利用できません。"
            showMessage(
                "Clipyの文脈変換",
                "入力欄にカーソルを置いて⌘⇧Rを押すと、全文の書き換えを始められます。Clipyメニューの「書き換え先」でモデルを選べます。開始前に書き換え先と原文を確認でき、書き換え案を確定した場合だけ入力欄が置き換わります。初回はアクセシビリティの許可が必要です。許可後はClipy Contextが他のアプリより先に⌘⇧Rを受け取ります。元のショートカットを使うときは、Clipyのメニューから一時停止してください。\n\nChatGPTの入力欄を検出できない場合は、ChatGPTの支援機能を有効にします。取り消した後も、そのアプリを終了するまで支援機能が有効な場合があります。\n\n用語だけを提案する場合は、文章を選んでサービスメニューから「Clipyで文脈から用語を提案」を実行してください。\(status) 登録済みの用語は\(count)件です。"
            )
        } catch {
            showMessage("Clipyの設定を確認してください", friendlyMessage(for: error))
        }
    }

    @objc(suggest:userData:error:)
    func suggest(_ pasteboard: NSPasteboard, userData: String?, error errorOut: AutoreleasingUnsafeMutablePointer<NSString?>?) {
        // Services callbacks may arrive before the status menu opens.
        guard !running else {
            errorOut?.pointee = "ほかの用語候補を確認中です。"
            return
        }
        guard let original = pasteboard.string(forType: .string) else {
            errorOut?.pointee = "入力欄で文章を選択してから実行してください。"
            return
        }

        running = true
        var didReturnText = false
        defer {
            // Returning the unchanged exchange data could still replace the
            // selection in the caller. Send no replacement on cancel or error.
            if !didReturnText { pasteboard.clearContents() }
            running = false
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 95
        do {
            try ContextConversion.check(original)
            guard let candidates = try propose(original: original, deadline: deadline) else { return }
            guard !candidates.isEmpty else {
                showMessage("該当する用語は見つかりませんでした", "選択した文章はそのままです。")
                return
            }
            let selected = choose(candidates, deadline: deadline)
            guard !selected.isEmpty, ProcessInfo.processInfo.systemUptime < deadline else { return }

            // This is the Services exchange pasteboard, never the general clipboard.
            pasteboard.declareTypes([.string], owner: nil)
            didReturnText = pasteboard.setString(ContextConversion.applying(selected, to: original), forType: .string)
            if !didReturnText {
                errorOut?.pointee = "変換結果を入力欄に返せませんでした。"
            }
        } catch {
            errorOut?.pointee = friendlyMessage(for: error) as NSString
        }
    }

    private func propose(original: String, deadline: TimeInterval) throws -> [Candidate]? {
        let completion = Mutex<Result<[Candidate], any Error>?>(nil)
        let task = Task.detached(priority: .userInitiated) {
            let result: Result<[Candidate], any Error>
            do { result = .success(try await ContextModel.suggest(for: original)) }
            catch { result = .failure(error) }
            completion.withLock { $0 = result }
        }
        defer { task.cancel() }

        let alert = NSAlert()
        alert.messageText = "Clipyの用語集から候補を探しています"
        alert.informativeText = "選択した文章をこのMacで解析しています。"
        alert.addButton(withTitle: "キャンセル").keyEquivalent = "\u{1b}"
        var result: Result<[Candidate], any Error>?
        let response = present(alert, deadline: min(deadline, ProcessInfo.processInfo.systemUptime + 40)) {
            result = completion.withLock { $0 }
            return result != nil
        }
        if let result { return try result.get() }
        if response == .abort { throw ClipyContextError.timeout }
        return nil
    }

    private func choose(_ candidates: [Candidate], deadline: TimeInterval) -> [Candidate] {
        let alert = NSAlert()
        alert.messageText = "文脈に合う用語"
        alert.informativeText = "用語を選ぶと、原文の末尾に用語と説明を追加します。"
        let apply = alert.addButton(withTitle: "用語を追加")
        apply.keyEquivalent = ""
        alert.addButton(withTitle: "キャンセル").keyEquivalent = "\u{1b}"

        let selection = CandidateSelection(apply: apply)
        let contentWidth: CGFloat = 400
        let rows = NSStackView()
        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = 14
        selection.checks = candidates.map { candidate in
            let check = NSButton(checkboxWithTitle: candidate.term.name, target: selection, action: #selector(CandidateSelection.update(_:)))
            check.state = .off
            check.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
            let definition = NSTextField(wrappingLabelWithString: candidate.term.definition)
            let excerpt = String(candidate.quote.prefix(120))
            let quoteText = candidate.quote.count > 120 ? "原文の抜粋「\(excerpt)…」" : "原文「\(excerpt)」"
            let quote = NSTextField(wrappingLabelWithString: quoteText)
            quote.textColor = .secondaryLabelColor
            for label in [definition, quote] {
                label.isSelectable = true
                label.preferredMaxLayoutWidth = contentWidth
                label.widthAnchor.constraint(equalToConstant: contentWidth).isActive = true
            }
            let row = NSStackView(views: [check, definition, quote])
            row.orientation = .vertical
            row.alignment = .leading
            row.spacing = 5
            rows.addArrangedSubview(row)
            return check
        }
        let rowsHeight = rows.fittingSize.height
        let document = CandidateDocumentView(frame: NSRect(x: 0, y: 0, width: contentWidth, height: rowsHeight))
        rows.frame = document.bounds
        document.addSubview(rows)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: contentWidth + 20, height: min(rowsHeight, 250)))
        scroll.hasVerticalScroller = rowsHeight > 250
        scroll.drawsBackground = false
        scroll.documentView = document
        alert.accessoryView = scroll

        let response = withExtendedLifetime(selection) { present(alert, deadline: deadline) }
        guard response == .alertFirstButtonReturn, apply.isEnabled else { return [] }
        return zip(candidates, selection.checks).compactMap { $1.state == .on ? $0 : nil }
    }

    private func showMessage(_ title: String, _ body: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = body
        alert.addButton(withTitle: "閉じる")
        present(alert, deadline: ProcessInfo.processInfo.systemUptime + 15)
    }

    @objc private func dismissAlert(_ button: NSButton) {
        NSApp.stopModal(withCode: NSApplication.ModalResponse(rawValue: button.tag))
    }

    @discardableResult
    func present(
        _ alert: NSAlert,
        deadline: TimeInterval,
        allowsDefaultButton: Bool = true,
        initialFirstResponder: NSView? = nil,
        restoreOriginalApp: Bool = true,
        ready: () -> Bool = { false }
    ) -> NSApplication.ModalResponse {
        alert.layout()
        return present(
            window: alert.window, buttons: alert.buttons, deadline: deadline,
            allowsDefaultButton: allowsDefaultButton, initialFirstResponder: initialFirstResponder,
            restoreOriginalApp: restoreOriginalApp, ready: ready
        )
    }

    @discardableResult
    func present(
        window: NSWindow,
        buttons: [NSButton],
        deadline: TimeInterval,
        allowsDefaultButton: Bool = false,
        initialFirstResponder: NSView? = nil,
        restoreOriginalApp: Bool = true,
        ready: () -> Bool = { false }
    ) -> NSApplication.ModalResponse {
        for (index, button) in buttons.enumerated() {
            button.tag = NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + index
            button.target = self
            button.action = #selector(dismissAlert(_:))
        }
        if !allowsDefaultButton { window.defaultButtonCell = nil }
        if let initialFirstResponder { window.initialFirstResponder = initialFirstResponder }
        let originalApp = NSWorkspace.shared.frontmostApplication
        NSApp.activate()
        window.center()
        let modal = NSApp.beginModalSession(for: window)
        defer {
            NSApp.endModalSession(modal)
            window.orderOut(nil)
            if restoreOriginalApp, let originalApp, originalApp.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                _ = originalApp.activate(options: [])
            }
        }
        while ProcessInfo.processInfo.systemUptime < deadline {
            let response = NSApp.runModalSession(modal)
            if response != .continue { return response }
            if ready() { return .stop }
            // Keep the native service's synchronous callback alive while the
            // model runs on another executor and the panel processes events.
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.035))
        }
        NSApp.stopModal(withCode: .abort)
        return .abort
    }

    private func friendlyMessage(for error: any Error) -> String {
        if let error = error as? ClipyContextError, let description = error.errorDescription { return description }
        return "端末内モデルが用語を提案できませんでした。文章を短くして、もう一度お試しください。"
    }
}
