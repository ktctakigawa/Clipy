import AppKit
import Foundation
import Synchronization

@MainActor
private final class RewriteDialogFocus {
    private let check: () throws -> Void
    private var failure: (any Error)?

    init(check: @escaping () throws -> Void) { self.check = check }

    func changed() -> Bool {
        if failure != nil { return true }
        do { try check(); return false }
        catch { failure = error; return true }
    }

    func validate() throws {
        if changed(), let failure { throw failure }
    }
}

extension ClipyContextService {
    private enum RewriteTiming {
        static let confirmation: TimeInterval = 60
        static let generation: TimeInterval = 55
        static let review: TimeInterval = 180
        static let service: TimeInterval = 330
    }

    @objc(rewrite:userData:error:)
    func rewrite(_ pasteboard: NSPasteboard, userData: String?, error errorOut: AutoreleasingUnsafeMutablePointer<NSString?>?) {
        guard !running else {
            errorOut?.pointee = "ほかの操作を確認中です。"
            return
        }
        guard let original = pasteboard.string(forType: .string) else {
            errorOut?.pointee = "入力欄で文章を選択してから実行してください。"
            return
        }

        running = true
        var returned = false
        defer {
            if !returned { pasteboard.clearContents() }
            running = false
        }
        let serviceDeadline = ProcessInfo.processInfo.systemUptime + RewriteTiming.service
        do {
            guard let revised = try performRewrite(original: original) else { return }
            guard ProcessInfo.processInfo.systemUptime < serviceDeadline else { throw RewriteError.reviewTimedOut }

            pasteboard.declareTypes([.string], owner: nil)
            returned = pasteboard.setString(revised, forType: .string)
            if !returned { errorOut?.pointee = "書き換え結果を入力欄に返せませんでした。" }
        } catch {
            let failure = error as? RewriteError ?? .processFailure
            if failure == .canceled { return }
            let alert = NSAlert()
            switch failure {
            case .confirmationTimedOut, .timedOut, .reviewTimedOut: alert.messageText = "書き換えの時間制限に達しました"
            case .rateLimited: alert.messageText = "書き換えを利用できません"
            default: alert.messageText = "書き換え結果を反映できませんでした"
            }
            alert.informativeText = failure.errorDescription ?? ""
            alert.addButton(withTitle: "閉じる").keyEquivalent = "\u{1b}"
            if ProcessInfo.processInfo.systemUptime < serviceDeadline {
                present(alert, deadline: min(serviceDeadline, ProcessInfo.processInfo.systemUptime + 9))
            } else {
                errorOut?.pointee = alert.informativeText as NSString
            }
        }
    }

    func performRewrite(
        original: String,
        targetName: String? = nil,
        verifyFocus: (() throws -> Void)? = nil
    ) throws -> String? {
        guard let backend = selectedRewriteBackend else { throw RewriteError.invalidProvider }
        let request = try RewriteRequest.load(original)
        let focus = verifyFocus.map(RewriteDialogFocus.init(check:))
        try focus?.validate()
        let confirmationDeadline = ProcessInfo.processInfo.systemUptime + RewriteTiming.confirmation
        guard try confirmSubmission(request, backend: backend, targetName: targetName, deadline: confirmationDeadline, focus: focus) else { return nil }
        try focus?.validate()
        let generationDeadline = ProcessInfo.processInfo.systemUptime + RewriteTiming.generation
        guard let result = try generatePreview(request, backend: backend, deadline: generationDeadline, focus: focus) else { return nil }
        try focus?.validate()
        let reviewDeadline = ProcessInfo.processInfo.systemUptime + RewriteTiming.review
        guard let revised = try review(original: original, result: result, deadline: reviewDeadline, focus: focus),
              RewriteResult.isApplicable(revised, to: original) else { return nil }
        try focus?.validate()
        return revised
    }

    private func confirmSubmission(
        _ request: RewriteRequest,
        backend: RewriteBackend,
        targetName: String?,
        deadline: TimeInterval,
        focus: RewriteDialogFocus?
    ) throws -> Bool {
        let panel = RewritePanel(
            stage: .confirmation(request: request, targetName: targetName, backend: backend),
            deadline: deadline
        )
        let response = presentPanel(panel, deadline: deadline, focus: focus)
        try focus?.validate()
        if response == .abort || ProcessInfo.processInfo.systemUptime >= deadline {
            throw RewriteError.confirmationTimedOut
        }
        return response == .alertFirstButtonReturn
    }

    private func generatePreview(_ request: RewriteRequest, backend: RewriteBackend, deadline: TimeInterval, focus: RewriteDialogFocus?) throws -> RewriteResult? {
        guard ProcessInfo.processInfo.systemUptime < deadline else { throw RewriteError.timedOut }
        let state = Mutex<Result<RewriteResult, any Error>?>(nil)
        let operation = rewriteOperation
        let task = Task.detached(priority: .userInitiated) {
            do {
                let result = try await operation(backend, request, deadline)
                state.withLock { $0 = .success(result) }
            } catch {
                state.withLock { $0 = .failure(error) }
            }
        }
        defer { task.cancel() }

        let panel = RewritePanel(stage: .generation(backend: backend), deadline: deadline)
        var result: Result<RewriteResult, any Error>?
        let response = presentPanel(panel, deadline: deadline, focus: focus) {
            result = state.withLock { $0 }
            return result != nil
        }
        try focus?.validate()
        if response == .abort || ProcessInfo.processInfo.systemUptime >= deadline { throw RewriteError.timedOut }
        if let result { return try result.get() }
        return nil
    }

    private func review(original: String, result: RewriteResult, deadline: TimeInterval, focus: RewriteDialogFocus?) throws -> String? {
        let panel = RewritePanel(stage: .review(original: original, result: result), deadline: deadline)
        let response = presentPanel(panel, deadline: deadline, focus: focus)
        try focus?.validate()
        if response == .abort || ProcessInfo.processInfo.systemUptime >= deadline {
            throw RewriteError.reviewTimedOut
        }
        guard response == .alertFirstButtonReturn else { return nil }
        return panel.confirmedDraft
    }

    private func presentPanel(
        _ panel: RewritePanel, deadline: TimeInterval, focus: RewriteDialogFocus?, ready: () -> Bool = { false }
    ) -> NSApplication.ModalResponse {
        present(
            window: panel.window,
            buttons: panel.modalButtons,
            deadline: deadline,
            initialFirstResponder: panel.firstResponder,
            restoreOriginalApp: focus == nil
        ) {
            panel.update()
            return focus?.changed() == true || ready()
        }
    }
}
