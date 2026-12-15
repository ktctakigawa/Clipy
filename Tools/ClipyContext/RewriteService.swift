import AppKit
import CoreFoundation
import Foundation
import Synchronization

struct CodexUsage: Sendable, Equatable {
    @TaskLocal static var report: (@Sendable (CodexUsage) -> Void)?

    let inputTokens: Int
    let cachedInputTokens: Int
    let outputTokens: Int
    let reasoningOutputTokens: Int?

    static func parse(_ value: Any?) -> Self? {
        guard let fields = value as? [String: Any] else { return nil }
        func count(_ value: Any?) -> Int? {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let count = Int(number.stringValue), count >= 0 else { return nil }
            return count
        }

        guard let input = count(fields["input_tokens"]),
              let cached = count(fields["cached_input_tokens"]), cached <= input,
              let output = count(fields["output_tokens"]) else { return nil }
        let reasoningValue = fields["reasoning_output_tokens"]
        let reasoning = count(reasoningValue)
        guard reasoningValue == nil || reasoningValue is NSNull || reasoning != nil else { return nil }
        return Self(inputTokens: input, cachedInputTokens: cached, outputTokens: output, reasoningOutputTokens: reasoning)
    }
}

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
            case .unchanged: "送信した文章からの変更や新しい補足はありませんでした"
            case .review(true): "確認画面に補足を表示しました"
            case .review(false): "確認画面に補足はありませんでした"
            }
        }
    }

    let backend: RewriteBackend?
    let outcome: Outcome
    let reasons: [SupplementDiagnostic]
    let model: RewriteModelID?
    let effort: RewriteEffort?
    let usage: CodexUsage?
    let elapsed: TimeInterval?
    let date = Date()

    var details: String {
        let heading = "\(backend?.displayName ?? "未選択")　\(date.formatted(date: .abbreviated, time: .standard))"
        let steps = reasons.map { "・" + $0.message }.joined(separator: "\n")
        return [heading, generationDetails, steps, "記録は直近の1回分です。アプリを終了すると消えます。"]
            .filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    private var generationDetails: String {
        let settings = [model?.rawValue, effort?.rawValue].compactMap { $0 }.joined(separator: " / ")
        var lines = settings.isEmpty ? [] : [settings]
        if let elapsed { lines.append("生成時間 \(elapsed.formatted(.number.precision(.fractionLength(1))))秒") }
        if let usage {
            let percentage = usage.inputTokens > 0
                ? "（\(String(format: "%.1f", Double(usage.cachedInputTokens) / Double(usage.inputTokens) * 100))%）" : ""
            lines.append("入力 \(usage.inputTokens)、キャッシュ再利用 \(usage.cachedInputTokens)\(percentage)、出力 \(usage.outputTokens) トークン")
            if let reasoning = usage.reasoningOutputTokens { lines.append("推論 \(reasoning) トークン") }
        } else if backend == .codex, elapsed != nil {
            lines.append("トークン数は未取得です。")
        }
        return lines.joined(separator: "\n")
    }
}

// A cancelled provider can outlive its panel. Only the main actor publishes a
// snapshot, and late reports cannot change it or reach a later invocation.
final class RewriteTrace: Sendable {
    private struct Recording {
        var reasons: [SupplementDiagnostic] = []
        var usage: CodexUsage?
        var startedAt: TimeInterval?
    }

    private let recording = Mutex<Recording?>(Recording())

    func record(_ reason: SupplementDiagnostic) {
        recording.withLock { current in
            if current?.reasons.contains(reason) == false { current?.reasons.append(reason) }
        }
    }

    func startGeneration() {
        recording.withLock { current in
            if current?.startedAt == nil { current?.startedAt = ProcessInfo.processInfo.systemUptime }
        }
    }

    func recordUsage(_ usage: CodexUsage) {
        recording.withLock { $0?.usage = usage }
    }

    func finish(backend: RewriteBackend?, outcome: RewriteDiagnosis.Outcome, selection: RewriteSelection? = nil) -> RewriteDiagnosis {
        let snapshot = recording.withLock { current in
            defer { current = nil }
            return current
        }
        let knownModel = selection.flatMap { selection in
            RewriteModel.fallback(for: selection.backend).first { $0.id == selection.model }?.id
        }
        let elapsed = snapshot?.startedAt.map { ProcessInfo.processInfo.systemUptime - $0 }
        return RewriteDiagnosis(backend: backend, outcome: outcome, reasons: snapshot?.reasons ?? [],
                                model: knownModel, effort: selection?.effort, usage: snapshot?.usage, elapsed: elapsed)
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
            let refining = response.rawValue == NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + 3
            guard refining || response == .alertThirdButtonReturn else { return nil }
            guard let source = panel.regenerationSource else { continue }
            let input: String
            let settings: RewriteSelectionState
            if refining {
                guard let draft = panel.refinementSource, let high = panel.selectionState.forRefinement else { continue }
                input = draft
                settings = high
            } else {
                input = source
                settings = panel.selectionState
            }
            do {
                if let updated = try attemptRewrite(
                    original: input, selectionState: settings, targetName: targetName,
                    deadline: reviewDeadline, focus: focus, isRegeneration: true,
                    refinementOriginal: refining ? source : nil,
                    onApproval: { if !refining { panel.applyApprovedSelection($0) } }
                ) {
                    panel = RewritePanel(
                        stage: .review(submission: updated.submission, result: updated.result, replacementOriginal: original,
                                       rememberedCodex: updated.selectionState.rememberedCodex),
                        deadline: reviewDeadline, selectionState: updated.selectionState
                    )
                } else {
                    panel.showRegenerationMessage(refining ? "さらに改善を取り消しました。" : "再生成を取り消しました。")
                }
            } catch {
                try focus?.validate()
                let failure = error as? RewriteError ?? .providerFailure
                if refining && failure == .emptyOrUnchanged {
                    panel.showRegenerationMessage(panel.confirmedDraft == nil
                        ? "追加の変更はありません。現在の案を編集できます。"
                        : "追加の変更はありません。現在の案をそのまま使えます。")
                } else {
                    panel.showRegenerationMessage(failure.errorDescription)
                }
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
        refinementOriginal: String? = nil,
        onApproval: ((RewriteSelectionState) -> Void)? = nil
    ) throws -> (submission: RewriteSubmission, result: RewriteResult, selectionState: RewriteSelectionState)? {
        var attempted = selectionState.selection
        let trace = RewriteTrace()
        var outcome = RewriteDiagnosis.Outcome.notStarted
        defer { lastRewriteDiagnosis = trace.finish(backend: attempted.backend, outcome: outcome, selection: attempted) }

        let request = try RewriteRequest.load(original, refinementOriginal: refinementOriginal)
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
            outcome = .review(hasSupplement: result.supplement != nil || result.scope != nil)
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
        trace.startGeneration()
        let task = Task.detached(priority: .userInitiated) {
            do {
                let result = try await CodexUsage.$report.withValue(trace.recordUsage) {
                    try await SupplementDiagnostic.$report.withValue(trace.record) {
                        try await operation(submission, deadline)
                    }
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
