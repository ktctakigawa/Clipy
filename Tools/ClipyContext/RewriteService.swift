import AppKit
import Foundation
import Synchronization

struct RewriteDiagnosis: Sendable {
    enum Outcome: Equatable {
        case notStarted, cancelled, timedOut, failed, invalidResponse, unchanged, review(hasSupplement: Bool)

        static func generationFailure(_ error: any Error) -> Self {
            if error is CancellationError || error is RewriteTargetError { return .cancelled }
            switch error as? RewriteError {
            case .canceled: return .cancelled
            case .timedOut: return .timedOut
            case .invalidResponse, .incompleteResponse, .unexpectedActivity: return .invalidResponse
            case .emptyOrUnchanged: return .unchanged
            default: return .failed
            }
        }

        var title: String {
            switch self {
            case .notStarted: "書き換えを開始しませんでした"
            case .cancelled: "確認画面を開く前に書き換えを中止しました"
            case .timedOut: "書き換えが時間内に完了しませんでした"
            case .failed: "書き換えに失敗しました"
            case .invalidResponse: "書き換え結果の検査を通過しませんでした"
            case .unchanged: "原文と同じで、適用できる補足もありませんでした"
            case .review(true): "確認画面に補足を表示しました"
            case .review(false): "確認画面に補足はありませんでした"
            }
        }
    }

    let backend: RewriteBackend?
    let outcome: Outcome
    let reasons: [SupplementDiagnostic]
    let date = Date()

    var details: String {
        let heading = "\(backend?.displayName ?? "未選択")　\(date.formatted(date: .abbreviated, time: .standard))"
        let steps = reasons.map { "・" + $0.message }.joined(separator: "\n")
        return [heading, steps, "記録は直近の1回分です。アプリを終了すると消えます。"]
            .filter { !$0.isEmpty }.joined(separator: "\n\n")
    }
}

// A cancelled provider can outlive its panel. Only the main actor publishes a
// snapshot, and late reports cannot change it or reach a later invocation.
final class RewriteTrace: Sendable {
    private let reasons = Mutex<[SupplementDiagnostic]?>([])

    func record(_ reason: SupplementDiagnostic) {
        reasons.withLock { values in
            if values?.contains(reason) == false { values?.append(reason) }
        }
    }

    func finish(backend: RewriteBackend?, outcome: RewriteDiagnosis.Outcome) -> RewriteDiagnosis {
        reasons.withLock { values in
            defer { values = nil }
            return RewriteDiagnosis(backend: backend, outcome: outcome, reasons: values ?? [])
        }
    }
}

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
            guard let revised = try performRewrite(original: original, serviceDeadline: serviceDeadline) else { return }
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
        serviceDeadline: TimeInterval? = nil,
        verifyFocus: (() throws -> Void)? = nil
    ) throws -> String? {
        let deadline = serviceDeadline ?? ProcessInfo.processInfo.systemUptime + RewriteTiming.service
        let focus = verifyFocus.map(RewriteDialogFocus.init(check:))
        guard let backend = selectedRewriteBackend else {
            lastRewriteDiagnosis = RewriteTrace().finish(backend: nil, outcome: .notStarted)
            throw RewriteError.invalidProvider
        }
        guard let initial = try attemptRewrite(
            original: original, selectionState: RewriteSelectionState(selection: RewriteSelection(backend: backend)), targetName: targetName,
            deadline: deadline, focus: focus, isRegeneration: false
        ) else { return nil }

        let reviewDeadline = min(deadline, ProcessInfo.processInfo.systemUptime + RewriteTiming.review)
        var panel = RewritePanel(
            stage: .review(submission: initial.submission, result: initial.result, replacementOriginal: original,
                           rememberedCodex: initial.selectionState.rememberedCodex),
            deadline: reviewDeadline, selectionState: initial.selectionState
        )
        while ProcessInfo.processInfo.systemUptime < reviewDeadline {
            let response = presentPanel(panel, deadline: reviewDeadline, focus: focus)
            try focus?.validate()
            if response == .abort || ProcessInfo.processInfo.systemUptime >= reviewDeadline { break }
            if response == .alertFirstButtonReturn {
                guard let draft = panel.confirmedDraft,
                      RewriteResult.isApplicable(draft, to: original) else { continue }
                return draft
            }
            guard response == .alertThirdButtonReturn else { return nil }
            guard let source = panel.regenerationSource else { continue }
            do {
                if let updated = try attemptRewrite(
                    original: source, selectionState: panel.selectionState, targetName: targetName,
                    deadline: reviewDeadline, focus: focus, isRegeneration: true,
                    onApproval: panel.applyApprovedSelection
                ) {
                    panel = RewritePanel(
                        stage: .review(submission: updated.submission, result: updated.result, replacementOriginal: original,
                                       rememberedCodex: updated.selectionState.rememberedCodex),
                        deadline: reviewDeadline, selectionState: updated.selectionState
                    )
                } else {
                    panel.showRegenerationMessage("再生成を取り消しました。")
                }
            } catch {
                try focus?.validate()
                let failure = error as? RewriteError ?? .providerFailure
                panel.showRegenerationMessage(failure.errorDescription)
            }
        }
        throw RewriteError.reviewTimedOut
    }

    private func attemptRewrite(
        original: String,
        selectionState: RewriteSelectionState,
        targetName: String?,
        deadline: TimeInterval,
        focus: RewriteDialogFocus?,
        isRegeneration: Bool,
        onApproval: ((RewriteSelectionState) -> Void)? = nil
    ) throws -> (submission: RewriteSubmission, result: RewriteResult, selectionState: RewriteSelectionState)? {
        var attempted = selectionState.selection
        let trace = RewriteTrace()
        var outcome = RewriteDiagnosis.Outcome.notStarted
        defer { lastRewriteDiagnosis = trace.finish(backend: attempted.backend, outcome: outcome) }

        let request = try RewriteRequest.load(original)
        try focus?.validate()
        let confirmationDeadline = min(deadline, ProcessInfo.processInfo.systemUptime + RewriteTiming.confirmation)
        let confirmation = RewritePanel(
            stage: .confirmation(submission: RewriteSubmission(request: request, selection: selectionState.selection),
                                 targetName: targetName, isRegeneration: isRegeneration,
                                 rememberedCodex: selectionState.rememberedCodex),
            deadline: confirmationDeadline, selectionState: selectionState
        )
        let response = presentPanel(confirmation, deadline: confirmationDeadline, focus: focus)
        attempted = confirmation.selection
        try focus?.validate()
        if response == .abort || ProcessInfo.processInfo.systemUptime >= confirmationDeadline {
            throw RewriteError.confirmationTimedOut
        }
        guard response == .alertFirstButtonReturn, let submission = confirmation.confirmedSubmission else { return nil }

        let approvedState = confirmation.selectionState
        onApproval?(approvedState)
        let generationDeadline = min(deadline, ProcessInfo.processInfo.systemUptime + RewriteTiming.generation)
        do {
            guard let result = try generatePreview(submission, deadline: generationDeadline, focus: focus, trace: trace) else {
                outcome = .cancelled
                return nil
            }
            try focus?.validate()
            outcome = .review(hasSupplement: result.supplement != nil)
            return (submission, result, approvedState)
        } catch {
            outcome = .generationFailure(error)
            throw error
        }
    }

    private func generatePreview(_ submission: RewriteSubmission, deadline: TimeInterval,
                                 focus: RewriteDialogFocus?, trace: RewriteTrace) throws -> RewriteResult? {
        guard ProcessInfo.processInfo.systemUptime < deadline else { throw RewriteError.timedOut }
        let state = Mutex<Result<RewriteResult, any Error>?>(nil)
        let operation = rewriteOperation
        let task = Task.detached(priority: .userInitiated) {
            do {
                let result = try await SupplementDiagnostic.$report.withValue(trace.record) {
                    try await operation(submission, deadline)
                }
                state.withLock { $0 = .success(result) }
            } catch {
                state.withLock { $0 = .failure(error) }
            }
        }
        defer { task.cancel() }

        let panel = RewritePanel(stage: .generation(selection: submission.selection), deadline: deadline)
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

    private func presentPanel(
        _ panel: RewritePanel, deadline: TimeInterval, focus: RewriteDialogFocus?, ready: () -> Bool = { false }
    ) -> NSApplication.ModalResponse {
        defer { panel.cancelModelRefreshes() }
        return present(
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
