enum SupplementDiagnostic: CaseIterable, Sendable, Equatable {
    @TaskLocal static var report: (@Sendable (SupplementDiagnostic) -> Void)?

    case noProposal
    case localScope
    case quoteMismatch
    case unsafeNumber
    case definitionMismatch
    case restricted
    case unknownTerm
    case accepted
    case invalidCondition
    case invalidPhrase
    case invalidSupplementFormat
    case invalidSupplementRange
    case invalidBody
    case duplicateTerm
    case appleNoCandidate
    case appleCapacityExcluded
    case appleEvaluatingOne
    case appleModelDeclined
    case appleAlreadyPresent
    case appleApplicationMismatch
    case appleAcceptedBody

    var message: String {
        switch self {
        case .noProposal: "モデルは補足を返しませんでした。"
        case .localScope: "Clipyが症状の記述から作業範囲の選択肢を端末内で作成しました。"
        case .quoteMismatch: "Clipyが補足の引用箇所を確認できませんでした。"
        case .unsafeNumber: "Clipyが数値や序数のある補足を除外しました。"
        case .definitionMismatch: "Clipyが登録定義と一致しない補足を除外しました。"
        case .restricted: "Clipyが原文の制約により補足を除外しました。"
        case .unknownTerm: "Clipyが今回の候補にない登録語を除外しました。"
        case .accepted: "Clipyの検査を通った補足があります。"
        case .invalidCondition: "Clipyが適用条件として扱えない補足を除外しました。"
        case .invalidPhrase: "Clipyが補足の文面形式に合わない候補を除外しました。"
        case .invalidSupplementFormat: "補足のデータ形式が正しくないため、Clipyが応答を受け付けませんでした。"
        case .invalidSupplementRange: "Clipyが安全に追加できない補足を除外しました。"
        case .invalidBody: "Clipyが書き換え案を検査で除外しました。"
        case .duplicateTerm: "Clipyが重複した登録語の補足を除外しました。"
        case .appleNoCandidate: "端末内では関連する用語候補が見つかりませんでした。"
        case .appleCapacityExcluded: "端末内モデルの入力上限により用語候補を除外しました。"
        case .appleEvaluatingOne: "端末内モデルで優先度の高い候補1件を評価しました。"
        case .appleModelDeclined: "端末内モデルは候補が役立たないと判断しました。"
        case .appleAlreadyPresent: "用語が原文にあるため、端末内では追加しませんでした。"
        case .appleApplicationMismatch: "Clipyが適用条件との一致を確認できず、端末内の補足を除外しました。"
        case .appleAcceptedBody: "端末内で原文の指定を確認し、基本案に参考用語を加えました。"
        }
    }
}
