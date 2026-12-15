import AppKit
import Foundation

@MainActor
private final class RewriteWindow: NSPanel {
    private let edits = UndoManager()
    override var undoManager: UndoManager? { edits }

    override func cancelOperation(_ sender: Any?) {
        NSApp.stopModal(withCode: .alertSecondButtonReturn)
    }

    override func sendEvent(_ event: NSEvent) {
        if handleEditorShortcut(event) { return }
        super.sendEvent(event)
    }

    private func handleEditorShortcut(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, let editor = firstResponder as? NSTextView,
              editor.window === self, editor.isSelectable, !editor.hasMarkedText(),
              let key = event.charactersIgnoringModifiers?.lowercased() else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .shift, .control, .option, .function])
        switch (key, modifiers) {
        case ("a", .command): editor.selectAll(nil)
        case ("c", .command): editor.copy(nil)
        case ("x", .command):
            if editor.isEditable { editor.cut(nil) }
        case ("v", .command):
            if editor.isEditable { editor.paste(nil) }
        case ("z", .command):
            if editor.isEditable, let history = editor.undoManager, history.canUndo { history.undo() }
        case ("z", [.command, .shift]):
            if editor.isEditable, let history = editor.undoManager, history.canRedo { history.redo() }
        default: return false
        }
        return true
    }
}

private final class RewriteDocumentView: NSView {
    override var isFlipped: Bool { true }
}

private final class RewriteSurface: NSView {
    let tint: NSColor?
    let strength: CGFloat

    init(tint: NSColor? = nil, strength: CGFloat = 0) {
        self.tint = tint
        self.strength = strength
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        let base = NSColor.controlBackgroundColor
        let outline = NSColor.separatorColor
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 12, yRadius: 12)
        (tint.flatMap { base.blended(withFraction: strength, of: $0) } ?? base).setFill()
        shape.fill()
        outline.setStroke()
        shape.stroke()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

@MainActor
final class RewritePanel: NSObject, NSTextViewDelegate, NSTextFieldDelegate, @preconcurrency NSTextStorageDelegate {
    enum Stage {
        case confirmation(submission: RewriteSubmission, targetName: String?, isRegeneration: Bool = false, rememberedCodex: CodexRewriteOptions = .standard)
        case generation(selection: RewriteSelection)
        case review(submission: RewriteSubmission, result: RewriteResult, replacementOriginal: String? = nil,
                    rememberedCodex: CodexRewriteOptions = .standard)
    }

    let window: NSPanel
    private(set) var modalButtons: [NSButton] = []
    private(set) var firstResponder: NSView?
    private var primary: NSButton?
    private let bodyWidth: CGFloat
    private let maximumHeight: CGFloat
    private var generated: RewriteSubmission?
    private var replacementOriginal: String?
    private var confirmationRequest: RewriteRequest?
    private var refinementConfirmation: RewriteSubmission?
    private var regenerate: NSButton?
    private var refine: NSButton?
    private var regenerationMessage: String?
    private var scopeLabel: NSTextField?
    private var regenerationDestination: NSTextField?
    private var confirmationToggle: NSButton?
    private var previewTerms: [GlossaryTerm] = []
    private var scope = ""
    private var editorHasMarkedText = false
    private let backendPicker = NSPopUpButton()
    private let modelPicker = NSPopUpButton()
    private let effortPicker = NSPopUpButton()
    private let customModel = NSTextField()
    private let applyModelButton = NSButton()
    private let refreshModels = NSButton()
    private let modelStatus = NSTextField(wrappingLabelWithString: "")
    private var availableModels: [RewriteModel] = []
    private weak var selectionContainer: NSView?
    private var customModelRow: NSView?
    private var showingCustomModel = false
    private var availableEfforts: [RewriteEffort?] = []
    private var modelTasks: [RewriteBackend: Task<Void, Never>] = [:]
    private var modelMessages: [RewriteBackend: String] = [:]
    private(set) var selectionState = RewriteSelectionState(selection: RewriteSelection(backend: .codex))
    var selection: RewriteSelection { selectionState.selection }
    private var originEditor: NSTextView?
    private var confirmationPreview: (editor: NSTextView, original: NSAttributedString)?
    private var refinementPreviewTitle: NSTextField?
    private var showingConfirmationTerms = false
    private var draft: NSTextView?
    private var sourceCount: NSTextField?
    private var draftCount: NSTextField?
    private var warning: NSTextField?
    private var supplement: RewriteSupplement?
    private var supplementButton: NSButton?
    private var supplementTitle: NSTextField?
    private var rewriteScope: RewriteScope?
    private var scopeButtons: [NSButton] = []
    private var scopeStatus: NSTextField?
    private let quoteColor = NSColor.systemOrange.withAlphaComponent(0.14)
    private var supplementEdit = RewriteSupplementEdit()
    private var editingSupplement = false
    private var positionedEditors = false

    var confirmedDraft: String? { hasPendingModel ? nil : reviewAssessment?.confirmedDraft }

    private var reviewAssessment: RewriteReviewAssessment? {
        guard let generated, let source = originEditor?.string, let text = draft?.string,
              let replacementOriginal else { return nil }
        return RewriteReviewAssessment(
            submission: generated, source: source, draft: text, selection: selection,
            replacementOriginal: replacementOriginal, isComposing: hasMarkedText, status: regenerationMessage
        )
    }

    var regenerationSource: String? {
        guard !hasMarkedText, !hasPendingModel, let source = originEditor?.string,
              (try? ContextConversion.check(source)) != nil else { return nil }
        return source
    }

    var refinementSource: String? {
        guard generated?.canRefine == true, selectionState.forRefinement != nil, reviewAssessment?.current == true,
              !hasPendingModel, !hasMarkedText, let text = draft?.string,
              (try? ContextConversion.check(text)) != nil else { return nil }
        return text
    }

    private var modelInput: String { customModel.currentEditor()?.string ?? customModel.stringValue }

    private var hasPendingModel: Bool {
        !modelInput.isEmpty || (customModel.currentEditor() as? NSTextView)?.hasMarkedText() == true
    }

    var confirmedSubmission: RewriteSubmission? {
        guard !hasPendingModel else { return nil }
        if let refinementConfirmation { return refinementConfirmation }
        guard let confirmationRequest else { return nil }
        return RewriteSubmission(request: confirmationRequest, selection: selection)
    }

    private var hasMarkedText: Bool {
        originEditor?.hasMarkedText() == true || draft?.hasMarkedText() == true ||
            (customModel.currentEditor() as? NSTextView)?.hasMarkedText() == true
    }

    func showRegenerationMessage(_ message: String?) {
        regenerationMessage = message
        updateDraft()
    }

    init(stage: Stage, deadline: TimeInterval, selectionState transferredState: RewriteSelectionState? = nil) {
        let visible = NSScreen.main?.visibleFrame.size ?? NSSize(width: 1_050, height: 740)
        let ideal: NSSize
        switch stage {
        case .confirmation: ideal = NSSize(width: 650, height: 585)
        case .generation: ideal = NSSize(width: 485, height: 245)
        case let .review(submission, result, _, _):
            let longDraft = max(submission.reviewOriginal.count, result.rewrite.count) > 440
            ideal = NSSize(width: longDraft ? 960 : 860, height: 720)
        }
        let width = min(ideal.width, max(320, visible.width - 56))
        maximumHeight = min(ideal.height, max(230, visible.height - 76))
        bodyWidth = width - 52
        window = RewriteWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: 230),
            styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false
        )
        super.init()
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false

        let cancel = NSButton(title: "キャンセル", target: nil, action: nil)
        cancel.keyEquivalent = "\u{1b}"
        cancel.bezelStyle = .rounded
        cancel.controlSize = .large
        firstResponder = cancel
        let title: String
        let subtitle: String
        let symbol: String
        let body: NSView

        switch stage {
        case let .confirmation(submission, targetName, isRegeneration, rememberedCodex):
            title = submission.isRefinement ? "さらに改善する内容を確認" : "書き換え内容を確認"
            if submission.isRefinement {
                subtitle = "新しい会話で現在の書き換え案を改善します"
            } else {
                subtitle = isRegeneration ? "編集した原文で再生成します"
                    : (targetName == nil ? "選択した文章を書き換えます" : "現在の入力欄の全文を書き換えます")
            }
            symbol = "text.page"
            primary = primaryButton("")
            selectionState = transferredState ?? RewriteSelectionState(selection: submission.selection, rememberedCodex: rememberedCodex)
            body = submission.isRefinement
                ? confirmRefinement(submission)
                : confirmation(submission: submission, targetName: targetName, isRegeneration: isRegeneration)
        case let .generation(selection):
            title = "書き換えています"
            subtitle = selection.displayName
            symbol = "sparkles"
            body = generating()
        case let .review(submission, result, replacementOriginal, rememberedCodex):
            title = "書き換え案を確認"
            subtitle = "原文を編集して再生成するか、案を編集して置き換えられます"
            symbol = "rectangle.split.2x1"
            primary = primaryButton("置き換える")
            self.replacementOriginal = replacementOriginal ?? submission.reviewOriginal
            selectionState = transferredState ?? RewriteSelectionState(selection: submission.selection, rememberedCodex: rememberedCodex)
            body = comparison(submission: submission, result: result)
        }

        window.title = title
        modalButtons = primary.map { [$0, cancel] } ?? [cancel]
        if let regenerate { modalButtons.append(regenerate) }
        if let refine { modalButtons.append(refine) }
        install(body: body, header: header(title: title, subtitle: subtitle, symbol: symbol), cancel: cancel)
        update()
    }

    func update() {
        if editorHasMarkedText != hasMarkedText {
            editorHasMarkedText = hasMarkedText
            refreshConfirmation()
            updateDraft()
        }
        if !positionedEditors && window.isVisible {
            originEditor?.scrollRangeToVisible(NSRange(location: 0, length: 0))
            draft?.scrollRangeToVisible(NSRange(location: 0, length: 0))
            positionedEditors = true
        }
    }

    private func install(body: NSView, header: NSView, cancel: NSButton) {
        let host = NSView()
        window.contentView = host
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let width = body.widthAnchor.constraint(equalToConstant: bodyWidth)
        width.isActive = true
        body.layoutSubtreeIfNeeded()
        let bodyHeight = ceil(max(1, body.fittingSize.height)) + 4
        let wholeBody = RewriteDocumentView(frame: NSRect(x: 0, y: 0, width: bodyWidth, height: bodyHeight))
        wholeBody.addSubview(body)
        body.frame = NSRect(x: 0, y: 0, width: bodyWidth, height: bodyHeight - 4)
        scroll.documentView = wholeBody

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let actions = [cancel, regenerate, refine, primary].compactMap { $0 }
        let actionsWidth = actions.reduce(CGFloat.zero) { $0 + $1.fittingSize.width }
            + 8 * CGFloat(actions.count)
        let footer = actionsWidth <= bodyWidth
            ? horizontal([spacer] + actions, spacing: 8)
            : vertical(actions, spacing: 6)
        let divider = NSBox()
        divider.boxType = .separator
        divider.heightAnchor.constraint(equalToConstant: 1).isActive = true
        var sections: [NSView] = [header, scroll]
        if let warning {
            warning.setContentCompressionResistancePriority(.required, for: .vertical)
            sections.append(warning)
        }
        sections += [divider, footer]
        let spacing: CGFloat = 10
        let top: CGFloat = 18
        let bottom: CGFloat = 16
        let layout = vertical(sections, spacing: spacing)
        layout.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(layout)

        NSLayoutConstraint.activate([
            layout.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 20),
            layout.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -20),
            layout.topAnchor.constraint(equalTo: host.topAnchor, constant: top),
            layout.bottomAnchor.constraint(equalTo: host.bottomAnchor, constant: -bottom),
            header.widthAnchor.constraint(equalTo: layout.widthAnchor),
            scroll.widthAnchor.constraint(equalTo: layout.widthAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 24),
            divider.widthAnchor.constraint(equalTo: layout.widthAnchor),
            footer.widthAnchor.constraint(equalTo: layout.widthAnchor)
        ])
        header.setContentHuggingPriority(.required, for: .vertical)
        footer.setContentHuggingPriority(.required, for: .vertical)
        divider.setContentHuggingPriority(.required, for: .vertical)
        warning?.setContentHuggingPriority(.required, for: .vertical)

        let fixedHeight = top + bottom + CGFloat(sections.count - 1) * spacing
            + ceil(header.fittingSize.height) + ceil(footer.fittingSize.height)
            + ceil(warning?.fittingSize.height ?? 0) + 1
        window.setContentSize(NSSize(width: bodyWidth + 52, height: min(maximumHeight, fixedHeight + max(bodyHeight, 24) + 4)))
    }

    private func header(title: String, subtitle: String, symbol: String) -> NSView {
        let title = label(title, font: .systemFont(ofSize: 21, weight: .semibold))
        let subtitle = wrapping(subtitle, width: bodyWidth - 48, font: .systemFont(ofSize: 12), color: .secondaryLabelColor)
        let copy = vertical([title, subtitle], spacing: 4)
        copy.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        let icon = image(symbol, color: .controlAccentColor, size: 20)
        let tile = surface(icon, inset: 8, tint: .controlAccentColor, strength: 0.11)
        let header = horizontal([tile, copy], spacing: 12)
        header.alignment = .top
        return header
    }

    private func selectionControls() -> NSView {
        if selectionState.catalogs[.codex] == nil {
            selectionState.catalogs[.codex] = (try? RewriteModelCatalog.localCodexModels()) ?? RewriteModel.fallback(for: .codex)
        }
        func control(_ picker: NSPopUpButton, title: String) -> NSView {
            picker.target = self
            picker.action = #selector(changeSelection(_:))
            picker.setAccessibilityLabel(title)
            return vertical([label(title, font: .systemFont(ofSize: 12, weight: .semibold)), picker], spacing: 3)
        }

        backendPicker.addItems(withTitles: RewriteBackend.allCases.map(\.displayName))
        let backend = control(backendPicker, title: "書き換え先")
        let model = control(modelPicker, title: "モデル")
        let effort = control(effortPicker, title: "エフォート")
        modelPicker.widthAnchor.constraint(equalToConstant: min(190, bodyWidth - 104)).isActive = true
        modelPicker.cell?.lineBreakMode = .byTruncatingMiddle
        refreshModels.title = "モデル一覧を更新"
        refreshModels.bezelStyle = .rounded
        refreshModels.target = self
        refreshModels.action = #selector(refreshModelList(_:))
        refreshModels.keyEquivalent = ""
        let idLabel = label("モデルID", font: .systemFont(ofSize: 12, weight: .semibold))
        customModel.placeholderString = "一覧にないモデルID"
        customModel.setAccessibilityLabel("モデルID")
        customModel.widthAnchor.constraint(equalToConstant: min(275, bodyWidth - 145)).isActive = true
        customModel.delegate = self
        customModel.target = self
        customModel.action = #selector(chooseCustomModel(_:))
        applyModelButton.title = "モデルIDを適用"
        applyModelButton.target = self
        applyModelButton.action = #selector(chooseCustomModel(_:))
        applyModelButton.bezelStyle = .rounded
        applyModelButton.keyEquivalent = ""
        let customRow = horizontal([idLabel, customModel, applyModelButton], spacing: 5)
        customModelRow = customRow
        modelStatus.font = .systemFont(ofSize: 12)
        modelStatus.textColor = .secondaryLabelColor
        modelStatus.preferredMaxLayoutWidth = bodyWidth
        modelStatus.widthAnchor.constraint(equalToConstant: bodyWidth).isActive = true
        modelStatus.lineBreakMode = .byCharWrapping
        let compact = bodyWidth >= 550
        let modelControls: [NSView]
        if compact {
            let row = horizontal([backend, model, effort, refreshModels], spacing: 10)
            row.alignment = .bottom
            modelControls = [row]
        } else {
            let providerRow = horizontal([backend, refreshModels], spacing: 12)
            providerRow.alignment = .bottom
            modelControls = [providerRow, horizontal([model, effort], spacing: 12)]
        }
        let controls = vertical(modelControls + [customRow, modelStatus], spacing: 6)
        selectionContainer = controls
        updateModelControls()
        return controls
    }

    private func updateModelControls() {
        let backend = selection.backend
        backendPicker.selectItem(withTitle: backend.displayName)
        availableModels = selectionState.catalogs[backend] ?? RewriteModel.fallback(for: backend)
        if let current = selection.model, !availableModels.contains(where: { $0.id == current }) {
            availableModels.insert(RewriteModel(id: current, efforts: manualEfforts(for: backend), defaultEffort: nil), at: 0)
        }
        modelPicker.removeAllItems()
        modelPicker.addItems(withTitles: availableModels.map { $0.id.rawValue })
        if let current = selection.model { modelPicker.selectItem(withTitle: current.rawValue) }
        if backend == .apple {
            modelPicker.addItem(withTitle: "端末内の標準モデル")
        } else {
            modelPicker.menu?.addItem(.separator())
            modelPicker.addItem(withTitle: "モデル名を入力…")
        }

        let model = availableModels.first { $0.id == selection.model }
        let supported = model?.efforts ?? []
        let currentEffort = selection.effort
        availableEfforts = [nil] + supported.map(Optional.some)
        if let currentEffort, !supported.contains(currentEffort) { availableEfforts.append(currentEffort) }
        effortPicker.removeAllItems()
        effortPicker.addItems(withTitles: availableEfforts.map { $0?.rawValue ?? "既定" })
        effortPicker.selectItem(at: availableEfforts.firstIndex(of: currentEffort) ?? 0)
        modelPicker.isEnabled = backend != .apple
        effortPicker.isEnabled = !supported.isEmpty || currentEffort != nil
        customModel.isEnabled = backend != .apple
        applyModelButton.isEnabled = backend != .apple
        refreshModels.isEnabled = backend != .apple && modelTasks[backend] == nil
        customModelRow?.isHidden = !showingCustomModel || backend == .apple
        let selected = selection.model.map { $0.rawValue.count > 22 } == true ? [selection.displayName] : []
        let message: String?
        if hasPendingModel {
            let id = RewriteModelID(rawValue: modelInput)
            message = id?.isSupported(by: backend) == true
                ? "入力したモデルIDを使用するには「モデルIDを適用」を押してください。"
                : "利用できる形式のモデルIDを入力してください。"
        } else {
            message = modelMessages[backend]
        }
        modelStatus.stringValue = (selected + (message.map { [$0] } ?? [])).joined(separator: "\n")
        modelStatus.isHidden = modelStatus.stringValue.isEmpty
        refreshModels.toolTip = backend == .codex ? "Codexが保存したローカル一覧を読み込みます。" : nil
    }

    private func manualEfforts(for backend: RewriteBackend) -> [RewriteEffort] {
        switch backend {
        case .codex: RewriteEffort.allCases
        case .claude: RewriteModel.standardCodexEfforts
        case .apple, .gemini: []
        }
    }

    @objc private func changeSelection(_ sender: NSPopUpButton) {
        if sender === backendPicker {
            let backends = RewriteBackend.allCases
            let index = backendPicker.indexOfSelectedItem
            guard backends.indices.contains(index) else { return }
            if selection.backend != backends[index] {
                customModel.stringValue = ""
                showingCustomModel = false
            }
            selectionState.select(backends[index])
        } else if sender === modelPicker {
            if modelPicker.selectedItem?.title == "モデル名を入力…" {
                showingCustomModel = true
                updateModelControls()
                resizeScrollableBody()
                window.makeFirstResponder(customModel)
                return
            }
            let index = modelPicker.indexOfSelectedItem
            guard availableModels.indices.contains(index) else { return }
            showingCustomModel = false
            customModel.stringValue = ""
            let model = availableModels[index]
            selectionState.selectModel(model.id, effort: model.defaultEffort)
        } else if let model = selection.model, availableEfforts.indices.contains(effortPicker.indexOfSelectedItem) {
            selectionState.selectModel(model, effort: availableEfforts[effortPicker.indexOfSelectedItem])
        }
        selectionChanged()
    }

    @objc private func chooseCustomModel(_ sender: NSControl) {
        let backend = selection.backend
        let input = modelInput
        guard !hasMarkedText, let model = RewriteModelID(rawValue: input), model.isSupported(by: backend) else {
            modelMessages[backend] = "利用できる形式のモデルIDを入力してください。"
            updateModelControls()
            resizeScrollableBody()
            return
        }
        let entry = availableModels.first { $0.id == model }
        selectionState.selectModel(model, effort: entry?.defaultEffort)
        modelMessages[backend] = nil
        window.makeFirstResponder(nil)
        customModel.stringValue = ""
        showingCustomModel = false
        selectionChanged()
    }

    func controlTextDidChange(_ notification: Notification) {
        guard notification.object as? NSTextField === customModel else { return }
        updateModelControls()
        refreshConfirmation()
        updateDraft()
        resizeScrollableBody()
    }

    @objc private func refreshModelList(_ sender: NSButton) {
        let backend = selection.backend
        guard backend != .apple, modelTasks[backend] == nil else { return }
        let deadline = ProcessInfo.processInfo.systemUptime + 22
        modelMessages[backend] = "モデル一覧を取得しています。"
        modelTasks[backend] = Task { [weak self] in
            let worker = Task.detached(priority: .userInitiated) {
                try await RewriteModelCatalog.fetch(backend, deadline: deadline)
            }
            let result = await withTaskCancellationHandler { await worker.result } onCancel: { worker.cancel() }
            guard let self, !Task.isCancelled else { return }
            self.modelTasks[backend] = nil
            switch result {
            case .success(let models):
                self.selectionState.catalogs[backend] = models
                self.modelMessages[backend] = "利用できるモデルを\(models.count)件取得しました。"
            case .failure:
                self.modelMessages[backend] = "モデル一覧を取得できませんでした。選択中のモデルを引き続き使えます。"
            }
            if self.selection.backend == backend {
                self.updateModelControls()
                self.resizeScrollableBody()
            }
        }
        updateModelControls()
        resizeScrollableBody()
    }

    func cancelModelRefreshes() {
        for task in modelTasks.values { task.cancel() }
        for backend in modelTasks.keys { modelMessages[backend] = nil }
        modelTasks.removeAll()
        updateModelControls()
    }

    private func selectionChanged() {
        updateModelControls()
        refreshConfirmation()
        regenerationMessage = nil
        updateDraft()
        resizeScrollableBody()
    }

    func applyApprovedSelection(_ state: RewriteSelectionState) {
        selectionState = state
        selectionChanged()
    }

    private func confirmation(submission: RewriteSubmission, targetName: String?, isRegeneration: Bool) -> NSView {
        let target = label(
            targetName.map { "対象アプリ　\($0)" } ?? "対象　サービスを開いたアプリの選択範囲",
            font: .systemFont(ofSize: 14, weight: .semibold)
        )
        target.lineBreakMode = .byTruncatingTail
        scope = isRegeneration ? "編集した原文" : (targetName == nil ? "選択した文章" : "対象の入力欄の全文")
        let request = submission.request
        confirmationRequest = request
        let controls = selectionControls()
        let copy = wrapping("", width: bodyWidth)
        copy.lineBreakMode = .byCharWrapping
        scopeLabel = copy
        let height = editorHeight(for: [request.original], width: bodyWidth, minimum: 120, maximum: 245)
        let (field, source) = editor(request.original, width: bodyWidth, height: height, editable: false)
        originEditor = source
        confirmationPreview = (source, NSAttributedString(attributedString: source.attributedString()))
        let toggle = NSButton(title: "", target: self, action: #selector(toggleConfirmationTerms(_:)))
        toggle.keyEquivalent = ""
        toggle.bezelStyle = .rounded
        confirmationToggle = toggle
        let note = wrapping("書き換え案を確定するまで、元の入力欄は変わりません。", width: bodyWidth, color: .secondaryLabelColor)
        refreshConfirmation()
        return vertical([target, controls, copy, horizontal([toggle, NSView()], spacing: 0), field, note], spacing: 10)
    }

    private func confirmRefinement(_ submission: RewriteSubmission) -> NSView {
        refinementConfirmation = submission
        primary?.title = "送信してさらに改善"
        previewTerms = submission.previewTerms
        let terms = previewTerms.isEmpty ? "" : "、Clipyの用語名・定義（\(submission.request.glossaryScope)）"
        let details = wrapping(
            "原文と現在の書き換え案\(terms)を\(submission.selection.displayName)に送信します。利用枠を消費する場合があります。",
            width: bodyWidth
        )
        details.lineBreakMode = .byCharWrapping
        var views: [NSView] = [details]
        if let original = submission.refinementOriginal {
            let height = editorHeight(for: [original], width: bodyWidth, minimum: 85, maximum: 145)
            let (field, source) = editor(original, width: bodyWidth, height: height, editable: false)
            source.setAccessibilityLabel("送信する原文")
            views += [label("原文", font: .systemFont(ofSize: 13, weight: .semibold)), field]
        }
        let text = submission.request.original
        let height = editorHeight(for: [text], width: bodyWidth, minimum: 120, maximum: 195)
        let (field, source) = editor(text, width: bodyWidth, height: height, editable: false)
        confirmationPreview = (source, NSAttributedString(attributedString: source.attributedString()))
        let draftLabel = label("書き換え案", font: .systemFont(ofSize: 13, weight: .semibold))
        refinementPreviewTitle = draftLabel
        views += [draftLabel, field]
        if !previewTerms.isEmpty {
            let toggle = NSButton(title: "", target: self, action: #selector(toggleConfirmationTerms(_:)))
            toggle.keyEquivalent = ""
            toggle.bezelStyle = .rounded
            confirmationToggle = toggle
            views.append(horizontal([toggle, NSView()], spacing: 0))
        }
        showConfirmationPreview()
        let note = wrapping("改善案を確定するまで、元の入力欄は変わりません。", width: bodyWidth, color: .secondaryLabelColor)
        views.append(note)
        return vertical(views, spacing: 10)
    }

    private func refreshConfirmation() {
        guard let confirmationRequest else { return }
        let submission = RewriteSubmission(request: confirmationRequest, selection: selection)
        let backend = submission.selection.backend
        previewTerms = submission.previewTerms
        let details: String
        if backend.isOnDevice {
            let terms = previewTerms.isEmpty ? "用語は使用しません。" : "関連する用語の定義を最大1件使います。"
            details = "\(scope)をこのMacで処理します。外部には送信しません。\(terms)"
        } else {
            let input = previewTerms.isEmpty ? scope
                : "\(scope)とClipyの用語名・定義（\(submission.request.glossaryScope)）"
            let destination = backend == .gemini ? "Googleの" + selection.displayName : selection.displayName
            let key = backend == .gemini ? "専用キーで" : ""
            details = "\(input)を\(key)\(destination)に送信します。利用枠を消費する場合があります。"
                + (backend == .gemini ? "料金が発生する場合があります。" : "")
                + (previewTerms.isEmpty ? "" : "依頼と無関係な用語が含まれる場合があります。")
        }
        scopeLabel?.stringValue = details
        primary?.title = backend.isOnDevice ? "端末内で書き換える" : "送信して書き換える"
        primary?.isEnabled = !hasPendingModel
        confirmationToggle?.isEnabled = !previewTerms.isEmpty
        if previewTerms.isEmpty { showingConfirmationTerms = false }
        showConfirmationPreview()
    }

    private func resizeScrollableBody() {
        var view = selectionContainer
        while let parent = view?.superview, !(parent is RewriteDocumentView) { view = parent }
        if let body = view, let document = body.superview as? RewriteDocumentView {
            body.layoutSubtreeIfNeeded()
            let height = ceil(max(1, body.fittingSize.height))
            body.setFrameSize(NSSize(width: bodyWidth, height: height))
            document.setFrameSize(NSSize(width: bodyWidth, height: height + 4))
        }
    }

    @objc private func toggleConfirmationTerms(_ button: NSButton) {
        showingConfirmationTerms.toggle()
        showConfirmationPreview()
    }

    private func showConfirmationPreview() {
        guard let preview = confirmationPreview else { return }
        let text = showingConfirmationTerms ? confirmationTermText(previewTerms) : preview.original
        preview.editor.textStorage?.setAttributedString(text)
        let local = selection.backend.isOnDevice
        let previewLabel = refinementConfirmation == nil ? "原文" : "書き換え案"
        refinementPreviewTitle?.stringValue = showingConfirmationTerms ? "Clipyの用語名と定義" : previewLabel
        preview.editor.setAccessibilityLabel(showingConfirmationTerms ? (local ? "使用する用語と定義" : "送信する用語と定義") : previewLabel)
        confirmationToggle?.title = showingConfirmationTerms ? "\(previewLabel)に戻る" : (local ? "使用する用語を確認する" : "送信する用語を確認する")
        preview.editor.setSelectedRange(NSRange(location: 0, length: 0))
        preview.editor.scrollRangeToVisible(NSRange(location: 0, length: 0))
        if let scroll = preview.editor.enclosingScrollView {
            scroll.contentView.scroll(to: .zero)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    private func confirmationTermText(_ terms: [GlossaryTerm]) -> NSAttributedString {
        let text = NSMutableAttributedString()
        let nameStyle = NSMutableParagraphStyle()
        nameStyle.paragraphSpacing = 3
        let definitionStyle = NSMutableParagraphStyle()
        definitionStyle.lineSpacing = 4
        definitionStyle.paragraphSpacing = 13
        for (index, term) in terms.enumerated() {
            text.append(NSAttributedString(string: "\(index + 1). \(term.name)\n", attributes: [
                .font: NSFont.systemFont(ofSize: 14, weight: .semibold), .foregroundColor: NSColor.labelColor,
                .paragraphStyle: nameStyle
            ]))
            text.append(NSAttributedString(string: term.definition + "\n", attributes: [
                .font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.labelColor,
                .paragraphStyle: definitionStyle
            ]))
        }
        return text
    }

    private func generating() -> NSView {
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .regular
        spinner.startAnimation(nil)
        let copy = wrapping("取り消すと、元の入力欄はそのままです。", width: bodyWidth - 40, color: .secondaryLabelColor)
        return vertical([horizontal([spinner, copy], spacing: 12)], spacing: 10)
    }

    private func comparison(submission: RewriteSubmission, result: RewriteResult) -> NSView {
        let original = submission.reviewOriginal
        generated = submission
        let controls = selectionControls()
        supplement = result.supplement
        rewriteScope = result.scope
        let columnWidth = (bodyWidth - 14) / 2
        let editorHeight = editorHeight(for: [original, result.rewrite], width: columnWidth, minimum: 175, maximum: 345)
        let (sourceView, source) = editor(original, width: columnWidth, height: editorHeight, editable: true)
        originEditor = source
        source.delegate = self
        source.setAccessibilityLabel("原文")
        let (draftView, draft) = editor(result.rewrite, width: columnWidth, height: editorHeight, editable: true)
        self.draft = draft
        firstResponder = draft
        draft.delegate = self
        draft.textStorage?.delegate = self

        func column(_ title: String, text: String, editor: NSView, isSource: Bool) -> NSView {
            let title = label(title, font: .systemFont(ofSize: 14, weight: .semibold))
            let badge = label("編集可", font: .systemFont(ofSize: 11), color: .secondaryLabelColor)
            let count = label("\(text.count)字", font: .monospacedDigitSystemFont(ofSize: 12, weight: .regular), color: .secondaryLabelColor)
            if isSource { sourceCount = count } else { draftCount = count }
            let spacer = NSView()
            spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
            let heading = horizontal([title, badge, spacer, count], spacing: 6)
            let column = vertical([heading, editor], spacing: 7)
            column.widthAnchor.constraint(equalToConstant: columnWidth).isActive = true
            heading.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
            return column
        }

        let columns = horizontal([
            column("原文", text: original, editor: sourceView, isSource: true),
            column("書き換え案", text: result.rewrite, editor: draftView, isSource: false)
        ], spacing: 14)
        let warning = wrapping("", width: bodyWidth, color: .secondaryLabelColor)
        self.warning = warning
        let regenerate = primaryButton("再生成")
        regenerate.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)
        regenerate.imagePosition = .imageLeading
        self.regenerate = regenerate
        if submission.canRefine {
            let refine = primaryButton("さらに改善")
            refine.bezelColor = nil
            self.refine = refine
        }
        let generatedLabel = wrapping("この案の生成設定　\(submission.selection.displayName)", width: bodyWidth,
                                      font: .systemFont(ofSize: 12), color: .secondaryLabelColor)
        generatedLabel.lineBreakMode = .byCharWrapping
        let destination = label("", font: .systemFont(ofSize: 12), color: .secondaryLabelColor)
        destination.lineBreakMode = .byTruncatingTail
        destination.widthAnchor.constraint(lessThanOrEqualToConstant: bodyWidth - 110).isActive = true
        regenerationDestination = destination
        var views: [NSView] = [controls, generatedLabel, columns, destination]
        if let supplement { views.append(supplementCard(supplement)) }
        if rewriteScope != nil { views.append(scopeCard()) }
        updateDraft()
        return vertical(views, spacing: 11)
    }

    private func supplementCard(_ supplement: RewriteSupplement) -> NSView {
        let contentWidth = bodyWidth - 24
        let glyph = image("lightbulb", color: .systemOrange, size: 17)
        let title = label("補足の提案", font: .systemFont(ofSize: 13, weight: .semibold))
        supplementTitle = title
        let reason = wrapping(supplement.reason, width: contentWidth, color: .secondaryLabelColor)
        let replacement = wrapping(supplement.replacement, width: contentWidth, font: .systemFont(ofSize: 14))
        replacement.isSelectable = true
        let toggle = NSButton(title: "補足を採用", target: self, action: #selector(toggleSupplement(_:)))
        toggle.bezelStyle = .rounded
        toggle.keyEquivalent = ""
        supplementButton = toggle
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let heading = horizontal([glyph, title, spacer, toggle], spacing: 7)
        heading.widthAnchor.constraint(equalToConstant: contentWidth).isActive = true
        let card = vertical([heading, reason, replacement], spacing: 7)
        return surface(card, inset: 12, tint: .systemOrange, strength: 0.07)
    }

    private func scopeCard() -> NSView {
        let contentWidth = bodyWidth - 24
        let title = label("作業範囲", font: .systemFont(ofSize: 13, weight: .semibold))
        let status = wrapping("必要に応じて、作業範囲を案に加えられます。", width: contentWidth, color: .secondaryLabelColor)
        scopeStatus = status
        scopeButtons = ["追記を戻す", "調査まで", "修正・検証まで"].enumerated().map { index, name in
            let button = NSButton(title: name, target: self, action: #selector(selectScope(_:)))
            button.bezelStyle = .rounded
            button.tag = index
            if let rewriteScope, index > 0 { button.toolTip = index == 1 ? rewriteScope.investigate : rewriteScope.fix }
            return button
        }
        let width = scopeButtons.reduce(CGFloat.zero) { $0 + $1.fittingSize.width }
            + 7 * CGFloat(scopeButtons.count - 1)
        let actions = width <= contentWidth
            ? horizontal(scopeButtons, spacing: 7)
            : vertical(scopeButtons, spacing: 7)
        return surface(vertical([title, status, actions], spacing: 7), inset: 12, tint: .controlAccentColor, strength: 0.07)
    }

    @objc private func selectScope(_ sender: NSButton) {
        guard sender.isEnabled, let draft, let rewriteScope, !hasMarkedText else { return }
        let choices = [rewriteScope.investigate, rewriteScope.fix]
        guard let change = supplementEdit.scopeChange(choices, selecting: sender.tag, in: draft.string) else { return }
        replaceSupplement(change, action: "作業範囲を選択")
    }

    private func editorHeight(for texts: [String], width: CGFloat, minimum: CGFloat, maximum: CGFloat) -> CGFloat {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 4
        let size = NSSize(width: max(1, width - 34), height: CGFloat.greatestFiniteMagnitude)
        let height = texts.map { text in
            NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 15), .paragraphStyle: paragraph])
                .boundingRect(with: size, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil).height
        }.max() ?? 0
        return min(maximum, max(minimum, ceil(height) + 28))
    }

    private func editor(_ text: String, width: CGFloat, height: CGFloat, editable: Bool) -> (NSView, NSTextView) {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let editor = NSTextView(frame: NSRect(origin: .zero, size: scroll.contentSize))
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.minSize = NSSize(width: 0, height: scroll.contentSize.height)
        editor.textContainer?.containerSize = NSSize(width: scroll.contentSize.width, height: CGFloat.greatestFiniteMagnitude)
        editor.textContainer?.widthTracksTextView = true
        editor.textContainerInset = NSSize(width: 12, height: 12)
        editor.drawsBackground = false
        editor.isRichText = false
        editor.importsGraphics = false
        editor.isEditable = editable
        editor.isSelectable = true
        editor.allowsUndo = editable
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.autoresizingMask = [.width]
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 4
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph
        ]
        editor.defaultParagraphStyle = paragraph
        editor.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: attrs))
        editor.typingAttributes = attrs
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        editor.setAccessibilityLabel(editable ? "書き換え案" : "原文")
        scroll.documentView = editor
        let card = surface(scroll, inset: 1, tint: editable ? .controlAccentColor : nil, strength: 0.06)
        card.widthAnchor.constraint(equalToConstant: width).isActive = true
        card.heightAnchor.constraint(equalToConstant: height).isActive = true
        return (card, editor)
    }

    @objc private func toggleSupplement(_ button: NSButton) {
        guard button.isEnabled, let supplement, let draft,
              let change = supplementEdit.change(using: supplement, in: draft.string) else { return }
        let action = change.nextState == .offered ? "補足を戻す" : "補足を採用"
        replaceSupplement(change, action: action)
    }

    private func replaceSupplement(_ change: RewriteSupplementEdit.Change, action: String) {
        guard let draft, let storage = draft.textStorage, let history = draft.undoManager,
              history.isUndoRegistrationEnabled,
              let reverse = change.reversed(whenAppliedTo: draft.string) else { return }

        window.makeFirstResponder(draft)
        draft.breakUndoCoalescing()
        history.disableUndoRegistration()
        guard draft.shouldChangeText(in: change.range, replacementString: change.inserted) else {
            history.enableUndoRegistration()
            return
        }

        editingSupplement = true
        storage.replaceCharacters(in: change.range, with: change.inserted)
        supplementEdit.state = change.nextState
        draft.setSelectedRange(NSRange(location: NSMaxRange(reverse.range), length: 0))
        draft.scrollRangeToVisible(reverse.range)
        draft.didChangeText()
        editingSupplement = false
        draft.breakUndoCoalescing()
        history.enableUndoRegistration()
        history.registerUndo(withTarget: self) { panel in
            MainActor.assumeIsolated { panel.replaceSupplement(reverse, action: action) }
        }
        history.setActionName(action)
        updateDraft()
    }

    func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions, range editedRange: NSRange, changeInLength delta: Int) {
        guard !editingSupplement, editedMask.contains(.editedCharacters) else { return }
        supplementEdit.trackEdit(editedRange, delta: delta)
    }

    func textDidChange(_ notification: Notification) {
        regenerationMessage = nil
        updateDraft()
    }

    private func updateDraft() {
        guard let draft, let assessment = reviewAssessment, let source = originEditor?.string else { return }
        let text = draft.string
        primary?.isEnabled = confirmedDraft != nil
        regenerate?.isEnabled = assessment.sourceIsValid && !hasMarkedText && !hasPendingModel
        refine?.isEnabled = refinementSource != nil
        if selectionState.forRefinement == nil {
            refine?.toolTip = "推論レベル high に対応するCodexモデルを選んで再生成してください。"
        } else if (try? ContextConversion.check(text)) == nil {
            refine?.toolTip = "さらに改善するには、空白以外の文章を3,000文字以内で入力してください。"
        } else {
            refine?.toolTip = "原文と現在の案を確認してから、同じモデルの high でさらに改善します。"
        }
        let regenerateIsPrimary = regenerate?.isEnabled == true && assessment.confirmedDraft == nil
        regenerate?.bezelColor = regenerateIsPrimary ? .controlAccentColor : nil
        primary?.bezelColor = regenerateIsPrimary ? nil : .controlAccentColor
        regenerationDestination?.stringValue = selection.backend.isOnDevice
            ? "再生成はこのMac内で処理します。"
            : "再生成前に送信する原文と用語を確認します。"
        sourceCount?.stringValue = "\(source.count)字"
        draftCount?.stringValue = "\(text.count)字"
        warning?.stringValue = assessment.notices.isEmpty
            ? "数字・条件・固有名詞を原文と照らし合わせてください。"
            : assessment.notices.joined(separator: "\n")
        warning?.textColor = assessment.notices.isEmpty ? .secondaryLabelColor : .systemOrange
        if let supplement, let toggle = supplementButton {
            supplementEdit.validateAppliedText(using: supplement, in: text)
            let change = supplementEdit.change(using: supplement, in: text)
            let highlight: NSRange?
            switch supplementEdit.state {
            case .offered:
                supplementTitle?.stringValue = "補足の提案"
                toggle.title = "補足を採用"
                highlight = change?.range
            case .applied(let range):
                supplementTitle?.stringValue = "補足を適用中"
                toggle.title = "補足を戻す"
                highlight = RewriteSupplement.uniqueRange(of: supplement.replacement, in: text)
                    .map { NSRange($0, in: text) } == range ? range : nil
            case .edited:
                supplementTitle?.stringValue = "補足を手動編集済み"
                toggle.title = "補足を戻す"
                highlight = nil
            }
            toggle.isEnabled = assessment.current && !hasMarkedText && change != nil
            updateQuoteHighlight(highlight, in: draft)
        }
        if let rewriteScope {
            let choices = [rewriteScope.investigate, rewriteScope.fix]
            supplementEdit.validateScope(choices, in: text)
            let selected = supplementEdit.selectedScope(choices, in: text)
            for button in scopeButtons {
                button.isEnabled = assessment.current && !hasMarkedText && !hasPendingModel
                    && supplementEdit.scopeChange(choices, selecting: button.tag, in: text) != nil
            }
            switch selected {
            case 1: scopeStatus?.stringValue = "調査までの依頼を追記しました。"
            case 2: scopeStatus?.stringValue = "修正・検証までの依頼を追記しました。"
            default:
                scopeStatus?.stringValue = supplementEdit.state == .edited
                    ? "追記は手動編集済みです。"
                    : "必要に応じて、作業範囲を案に加えられます。"
            }
        }
    }

    private func updateQuoteHighlight(_ range: NSRange?, in draft: NSTextView) {
        guard let manager = draft.layoutManager, let length = draft.textStorage?.length, length > 0 else { return }
        let full = NSRange(location: 0, length: length)
        var location = 0
        var previous: [NSRange] = []
        while location < length {
            var effective = NSRange()
            if let color = manager.temporaryAttribute(.backgroundColor, atCharacterIndex: location, longestEffectiveRange: &effective, in: full) as? NSColor,
               color == quoteColor, effective.length > 0 {
                previous.append(effective)
            }
            location = max(location + 1, NSMaxRange(effective))
        }
        if let range, previous == [range] { return }
        for old in previous { manager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: old) }
        if let range, range.length > 0, NSMaxRange(range) <= length {
            manager.addTemporaryAttribute(.backgroundColor, value: quoteColor, forCharacterRange: range)
        }
    }

    private func primaryButton(_ title: String) -> NSButton {
        let button = NSButton(title: title, target: nil, action: nil)
        button.keyEquivalent = ""
        button.bezelStyle = .rounded
        button.bezelColor = .controlAccentColor
        button.controlSize = .large
        return button
    }

    private func surface(_ child: NSView, inset: CGFloat, tint: NSColor? = nil, strength: CGFloat = 0) -> NSView {
        let surface = RewriteSurface(tint: tint, strength: strength)
        child.translatesAutoresizingMaskIntoConstraints = false
        surface.addSubview(child)
        NSLayoutConstraint.activate([
            child.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: inset),
            child.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -inset),
            child.topAnchor.constraint(equalTo: surface.topAnchor, constant: inset),
            child.bottomAnchor.constraint(equalTo: surface.bottomAnchor, constant: -inset)
        ])
        return surface
    }

    private func label(_ title: String, font: NSFont = .systemFont(ofSize: 13), color: NSColor = .labelColor) -> NSTextField {
        let result = NSTextField(labelWithString: title)
        result.font = font
        result.textColor = color
        return result
    }

    private func wrapping(_ title: String, width: CGFloat, font: NSFont = .systemFont(ofSize: 14), color: NSColor = .labelColor) -> NSTextField {
        let result = NSTextField(wrappingLabelWithString: title)
        result.font = font
        result.textColor = color
        result.preferredMaxLayoutWidth = width
        result.widthAnchor.constraint(equalToConstant: width).isActive = true
        return result
    }

    private func image(_ symbol: String, color: NSColor, size: CGFloat) -> NSImageView {
        let result = NSImageView()
        result.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        result.contentTintColor = color
        result.widthAnchor.constraint(equalToConstant: size).isActive = true
        result.heightAnchor.constraint(equalToConstant: size).isActive = true
        return result
    }

    private func horizontal(_ views: [NSView], spacing: CGFloat) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = spacing
        return stack
    }

    private func vertical(_ views: [NSView], spacing: CGFloat) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = spacing
        return stack
    }
}

struct RewriteSupplementEdit {
    enum State: Equatable {
        case offered
        case applied(NSRange)
        case edited
    }

    struct Change {
        let range: NSRange
        let removed: String
        let inserted: String
        let expectedDraft: String
        let previousState: State
        let nextState: State

        func reversed(whenAppliedTo draft: String) -> Self? {
            guard draft.utf8.elementsEqual(expectedDraft.utf8),
                  let target = Range(range, in: draft),
                  draft[target].utf8.elementsEqual(removed.utf8) else { return nil }
            var updated = draft
            updated.replaceSubrange(target, with: inserted)
            return Self(
                range: NSRange(location: range.location, length: inserted.utf16.count),
                removed: inserted, inserted: removed, expectedDraft: updated,
                previousState: nextState, nextState: previousState
            )
        }
    }

    var state: State = .offered

    func change(using supplement: RewriteSupplement, in draft: String) -> Change? {
        switch state {
        case .offered:
            guard let range = supplement.range(in: draft) else { return nil }
            let target = NSRange(range, in: draft)
            let inserted = NSRange(location: target.location, length: supplement.replacement.utf16.count)
            return Change(
                range: target, removed: supplement.quote, inserted: supplement.replacement,
                expectedDraft: draft, previousState: state, nextState: .applied(inserted)
            )
        case .applied(let range):
            guard Self.matches(supplement.replacement, in: draft, at: range) else { return nil }
            return Change(
                range: range, removed: supplement.replacement, inserted: supplement.quote,
                expectedDraft: draft, previousState: state, nextState: .offered
            )
        case .edited:
            return nil
        }
    }

    func scopeChange(_ choices: [String], selecting index: Int, in draft: String) -> Change? {
        guard let selected = selectedScope(choices, in: draft),
              (0...choices.count).contains(index), index != selected else { return nil }
        let range: NSRange
        if case .applied(let active) = state { range = active }
        else { range = NSRange(location: draft.utf16.count, length: 0) }
        let removed = selected == 0 ? "" : Self.scopeSuffix(choices[selected - 1])
        let inserted = index == 0 ? "" : Self.scopeSuffix(choices[index - 1])
        guard draft.utf8.count - removed.utf8.count + inserted.utf8.count <= 24_000 else { return nil }
        let next: State = index == 0 ? .offered : .applied(NSRange(location: range.location, length: inserted.utf16.count))
        return Change(
            range: range, removed: removed, inserted: inserted, expectedDraft: draft,
            previousState: state, nextState: next
        )
    }

    func selectedScope(_ choices: [String], in draft: String) -> Int? {
        switch state {
        case .offered: return 0
        case .applied(let range):
            return choices.firstIndex { Self.matches(Self.scopeSuffix($0), in: draft, at: range) }.map { $0 + 1 }
        case .edited: return nil
        }
    }

    mutating func validateScope(_ choices: [String], in draft: String) {
        if case .applied = state, selectedScope(choices, in: draft) == nil { state = .edited }
    }

    private static func scopeSuffix(_ choice: String) -> String {
        "\n\n" + choice
    }

    mutating func trackEdit(_ changed: NSRange, delta: Int) {
        guard case .applied(var range) = state else { return }
        let oldEnd = changed.location + max(0, changed.length - delta)
        if oldEnd <= range.location {
            range.location += delta
            state = .applied(range)
        } else if changed.location < NSMaxRange(range) {
            state = .edited
        }
    }

    mutating func validateAppliedText(using supplement: RewriteSupplement, in draft: String) {
        if case .applied(let range) = state, !Self.matches(supplement.replacement, in: draft, at: range) {
            state = .edited
        }
    }

    private static func matches(_ value: String, in draft: String, at range: NSRange) -> Bool {
        guard let target = Range(range, in: draft) else { return false }
        return draft[target].utf8.elementsEqual(value.utf8)
    }
}
