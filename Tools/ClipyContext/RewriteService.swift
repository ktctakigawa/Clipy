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
        let selection = selectedRewriteBackend
        let trace = RewriteTrace()
        var outcome = RewriteDiagnosis.Outcome.notStarted
        defer { lastRewriteDiagnosis = trace.finish(backend: selection, outcome: outcome) }
        guard let backend = selection else { throw RewriteError.invalidProvider }
        let request = try RewriteRequest.load(original)
        let focus = verifyFocus.map(RewriteDialogFocus.init(check:))
        try focus?.validate()
        let confirmationDeadline = ProcessInfo.processInfo.systemUptime + RewriteTiming.confirmation
        guard try confirmSubmission(request, backend: backend, targetName: targetName, deadline: confirmationDeadline, focus: focus) else { return nil }
        try focus?.validate()
        let generationDeadline = ProcessInfo.processInfo.systemUptime + RewriteTiming.generation
        let result: RewriteResult
        do {
            guard let preview = try generatePreview(request, backend: backend, deadline: generationDeadline, focus: focus, trace: trace) else {
                outcome = .cancelled
                return nil
            }
            try focus?.validate()
            result = preview
        } catch {
            outcome = .generationFailure(error)
            throw error
        }
        let reviewDeadline = ProcessInfo.processInfo.systemUptime + RewriteTiming.review
        outcome = .review(hasSupplement: result.supplement != nil)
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

    private func generatePreview(_ request: RewriteRequest, backend: RewriteBackend, deadline: TimeInterval,
                                 focus: RewriteDialogFocus?, trace: RewriteTrace) throws -> RewriteResult? {
        guard ProcessInfo.processInfo.systemUptime < deadline else { throw RewriteError.timedOut }
        let state = Mutex<Result<RewriteResult, any Error>?>(nil)
        let operation = rewriteOperation
        let task = Task.detached(priority: .userInitiated) {
            do {
                let result = try await SupplementDiagnostic.$report.withValue(trace.record) {
                    try await operation(backend, request, deadline)
                }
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
