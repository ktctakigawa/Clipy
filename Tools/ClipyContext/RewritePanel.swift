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
final class RewritePanel: NSObject, NSTextViewDelegate, @preconcurrency NSTextStorageDelegate {
    enum Stage {
        case confirmation(request: RewriteRequest, targetName: String?, backend: RewriteBackend)
        case generation(backend: RewriteBackend)
        case review(original: String, result: RewriteResult)
    }

    let window: NSPanel
    private(set) var modalButtons: [NSButton] = []
    private(set) var firstResponder: NSView?
    private var primary: NSButton?
    private let deadline: TimeInterval
    private let bodyWidth: CGFloat
    private let maximumHeight: CGFloat
    private let clock = NSTextField(labelWithString: "")
    private var lastSeconds = -1
    private var original: String?
    private var originEditor: NSTextView?
    private var confirmationPreview: (editor: NSTextView, original: NSAttributedString, request: RewriteRequest)?
    private var showingConfirmationTerms = false
    private var draft: NSTextView?
    private var draftCount: NSTextField?
    private var warning: NSTextField?
    private var supplement: RewriteSupplement?
    private var supplementButton: NSButton?
    private var supplementTitle: NSTextField?
    private let quoteColor = NSColor.systemOrange.withAlphaComponent(0.14)
    private var supplementEdit = RewriteSupplementEdit()
    private var editingSupplement = false
    private var positionedEditors = false

    var confirmedDraft: String? {
        guard primary?.isEnabled == true else { return nil }
        return draft?.string
    }

    init(stage: Stage, deadline: TimeInterval) {
        self.deadline = deadline
        let visible = NSScreen.main?.visibleFrame.size ?? NSSize(width: 1_050, height: 740)
        let ideal: NSSize
        switch stage {
        case .confirmation: ideal = NSSize(width: 650, height: 525)
        case .generation: ideal = NSSize(width: 485, height: 245)
        case let .review(original, result):
            let longDraft = max(original.count, result.rewrite.count) > 440
            ideal = NSSize(width: longDraft ? 960 : 860, height: 676)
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
        case let .confirmation(request, targetName, backend):
            title = backend.isOnDevice ? "Appleの端末内処理を確認" : "\(backend.displayName)に送信する内容を確認"
            subtitle = targetName == nil ? "選択した文章を書き換えます" : "現在の入力欄の全文を書き換えます"
            symbol = "text.page"
            primary = primaryButton(backend.isOnDevice ? "端末内で書き換える" : "送信して書き換える")
            body = confirmation(request: request, targetName: targetName, backend: backend)
        case let .generation(backend):
            title = "\(backend.displayName)で書き換えています"
            subtitle = "原文と用語の定義を照合しています"
            symbol = "sparkles"
            body = generating()
        case let .review(original, result):
            title = "書き換え案を確認"
            subtitle = "必要なら編集し、内容を確認してから置き換えてください"
            symbol = "rectangle.split.2x1"
            primary = primaryButton("置き換える")
            body = comparison(original: original, result: result)
        }

        window.title = title
        modalButtons = primary.map { [$0, cancel] } ?? [cancel]
        install(body: body, header: header(title: title, subtitle: subtitle, symbol: symbol), cancel: cancel)
        update()
    }

    func update() {
        let seconds = max(0, Int(ceil(deadline - ProcessInfo.processInfo.systemUptime)))
        if seconds != lastSeconds {
            lastSeconds = seconds
            clock.stringValue = String(format: "残り %d:%02d", seconds / 60, seconds % 60)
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
        var actions: [NSView] = [spacer, cancel]
        if let primary { actions.append(primary) }
        let footer = horizontal(actions, spacing: 8)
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
        let subtitle = label(subtitle, font: .systemFont(ofSize: 12), color: .secondaryLabelColor)
        subtitle.lineBreakMode = .byTruncatingTail
        let copy = vertical([title, subtitle], spacing: 4)
        copy.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        clock.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        clock.textColor = .secondaryLabelColor
        let countdown = horizontal([image("clock", color: .secondaryLabelColor, size: 15), clock], spacing: 5)
        countdown.setContentHuggingPriority(.required, for: .horizontal)
        countdown.setContentCompressionResistancePriority(.required, for: .horizontal)
        let icon = image(symbol, color: .controlAccentColor, size: 20)
        let tile = surface(icon, inset: 8, tint: .controlAccentColor, strength: 0.11)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let header = horizontal([tile, copy, spacer, countdown], spacing: 12)
        header.alignment = .top
        return header
    }

    private func confirmation(request: RewriteRequest, targetName: String?, backend: RewriteBackend) -> NSView {
        let target = label(
            targetName.map { "対象アプリ　\($0)" } ?? "対象　サービスを開いたアプリの選択範囲",
            font: .systemFont(ofSize: 14, weight: .semibold)
        )
        target.lineBreakMode = .byTruncatingTail
        let scope = targetName == nil ? "選択した文章" : "対象の入力欄の全文"
        let hasTerms = !request.terms.isEmpty
        let input = hasTerms ? "\(scope)と、Clipyの用語名・定義（\(request.glossaryScope)）" : scope
        let details: String
        switch backend {
        case .apple:
            details = "\(input)をこのMacで処理します。外部には送信しません。"
        case .gemini:
            details = "\(input)を専用キーで\(backend.submissionName)に送信します。利用枠を消費し、料金が発生する場合があります。"
        case .codex, .claude:
            details = "\(input)を\(backend.submissionName)に送信します。アカウントの利用枠を消費する場合があります。"
        }
        let localLimit = backend.isOnDevice && hasTerms
            ? "用語集から関連候補を絞り、端末内モデルには原文と最大1件の定義を渡します。"
            : ""
        let emptyTerms = backend.isOnDevice ? "用語は使用しません。" : "用語は送信されません。"
        let copy = wrapping(details + (hasTerms ? localLimit : emptyTerms), width: bodyWidth)
        let height = editorHeight(for: [request.original], width: bodyWidth, minimum: 120, maximum: 245)
        let (field, source) = editor(request.original, width: bodyWidth, height: height, editable: false)
        originEditor = source
        var content: [NSView] = [target, copy]
        if hasTerms {
            confirmationPreview = (source, NSAttributedString(attributedString: source.attributedString()), request)
            let toggle = NSButton(title: backend.isOnDevice ? "使用する用語を確認する" : "送信する用語を確認する", target: self, action: #selector(toggleConfirmationTerms(_:)))
            toggle.identifier = NSUserInterfaceItemIdentifier(backend.rawValue)
            toggle.keyEquivalent = ""
            toggle.bezelStyle = .rounded
            let note = wrapping("すべての有効フォルダから「用語名：説明」の形式の定型文を抽出します。依頼と無関係な定型文も含まれる場合があります。",
                                width: bodyWidth, font: .systemFont(ofSize: 13), color: .secondaryLabelColor)
            content += [horizontal([toggle, NSView()], spacing: 0), note]
        }
        let note = wrapping("書き換え案を確定するまで、元の入力欄は変わりません。", width: bodyWidth, color: .secondaryLabelColor)
        return vertical(content + [field, note], spacing: 10)
    }

    @objc private func toggleConfirmationTerms(_ button: NSButton) {
        guard let preview = confirmationPreview else { return }
        showingConfirmationTerms.toggle()
        let text = showingConfirmationTerms ? confirmationTermText(for: preview.request) : preview.original
        preview.editor.textStorage?.setAttributedString(text)
        let local = button.identifier?.rawValue == RewriteBackend.apple.rawValue
        preview.editor.setAccessibilityLabel(showingConfirmationTerms ? (local ? "使用する用語と定義" : "送信する用語と定義") : "原文")
        button.title = showingConfirmationTerms ? "原文に戻る" : (local ? "使用する用語を確認する" : "送信する用語を確認する")
        preview.editor.setSelectedRange(NSRange(location: 0, length: 0))
        preview.editor.scrollRangeToVisible(NSRange(location: 0, length: 0))
        if let scroll = preview.editor.enclosingScrollView {
            scroll.contentView.scroll(to: .zero)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    private func confirmationTermText(for request: RewriteRequest) -> NSAttributedString {
        let text = NSMutableAttributedString()
        let nameStyle = NSMutableParagraphStyle()
        nameStyle.paragraphSpacing = 3
        let definitionStyle = NSMutableParagraphStyle()
        definitionStyle.lineSpacing = 4
        definitionStyle.paragraphSpacing = 13
        for (index, term) in request.confirmationTerms.enumerated() {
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

    private func comparison(original: String, result: RewriteResult) -> NSView {
        self.original = original
        supplement = result.supplement
        let columnWidth = (bodyWidth - 14) / 2
        let editorHeight = editorHeight(for: [original, result.rewrite], width: columnWidth, minimum: 175, maximum: 345)
        let (sourceView, source) = editor(original, width: columnWidth, height: editorHeight, editable: false)
        originEditor = source
        let (draftView, draft) = editor(result.rewrite, width: columnWidth, height: editorHeight, editable: true)
        self.draft = draft
        firstResponder = draft
        draft.delegate = self
        draft.textStorage?.delegate = self

        func column(_ title: String, text: String, editor: NSView, editable: Bool) -> NSView {
            let title = label(title, font: .systemFont(ofSize: 14, weight: .semibold))
            let badge = label(editable ? "編集可" : "読取専用", font: .systemFont(ofSize: 11), color: .secondaryLabelColor)
            let count = label("\(text.count)字", font: .monospacedDigitSystemFont(ofSize: 12, weight: .regular), color: .secondaryLabelColor)
            if editable { draftCount = count }
            let spacer = NSView()
            spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
            let heading = horizontal([title, badge, spacer, count], spacing: 6)
            let column = vertical([heading, editor], spacing: 7)
            column.widthAnchor.constraint(equalToConstant: columnWidth).isActive = true
            heading.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
            return column
        }

        let columns = horizontal([
            column("原文", text: original, editor: sourceView, editable: false),
            column("書き換え案", text: result.rewrite, editor: draftView, editable: true)
        ], spacing: 14)
        let warning = wrapping("", width: bodyWidth, color: .secondaryLabelColor)
        self.warning = warning
        var views: [NSView] = [columns]
        if let supplement { views.append(supplementCard(supplement)) }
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
        updateDraft()
    }

    private func updateDraft() {
        guard let draft, let original else { return }
        let text = draft.string
        let result = try? RewriteResult(original: original, rewrite: text)
        primary?.isEnabled = result != nil
        draftCount?.stringValue = "\(text.count)字"
        let changedNumbers = result?.warnings.contains("numeric_tokens_changed") == true
        warning?.stringValue = changedNumbers
            ? "数値や時刻に違いがあります。原文と照らし合わせてください。"
            : "数字・条件・固有名詞を原文と照らし合わせてください。"
        warning?.textColor = changedNumbers ? .systemOrange : .secondaryLabelColor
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
            toggle.isEnabled = change != nil
            updateQuoteHighlight(highlight, in: draft)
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
