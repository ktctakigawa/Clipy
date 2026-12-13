import AppKit
import ApplicationServices
import Foundation

enum RewriteTargetError: LocalizedError {
    case accessibilityRequired
    case noFocusedField
    case protectedField
    case unsupportedField
    case incompleteText
    case targetChanged
    case focusLeft
    case activationFailed
    case selectionMismatch
    case writeFailed
    case resultUnconfirmed

    var errorDescription: String? {
        switch self {
        case .accessibilityRequired: "システム設定 → プライバシーとセキュリティ → アクセシビリティで、Clipy Contextを許可してください。許可後は、入力欄に戻って⌘⇧Rを押してください。"
        case .noFocusedField: "書き換える文章が入った入力欄にカーソルを置いて、⌘⇧Rを押してください。"
        case .protectedField: "パスワード欄や保護された欄は書き換えできません。"
        case .unsupportedField: "この欄は全文の読み取りと書き換えに対応していません。"
        case .incompleteText: "入力欄から全文を読み取れませんでした。"
        case .targetChanged: "元のアプリ、入力欄、または文章が変わったため、置き換えませんでした。"
        case .focusLeft: "別のアプリに切り替わったため、書き換えを中止しました。"
        case .activationFailed: "元のアプリに戻れなかったため、置き換えませんでした。"
        case .selectionMismatch: "元の入力欄で全文を選択したことを確認できなかったため、文章は置き換えませんでした。"
        case .writeFailed: "元の入力欄への書き込みに失敗しました。入力欄の内容を確認してください。"
        case .resultUnconfirmed: "書き込み後の内容を確認できませんでした。入力欄の内容を確認してください。"
        }
    }
}

enum FieldWriteMethod: Equatable {
    case value
    case selectedText
}

enum FocusedRewritePolicy {
    static func method(
        role: String?,
        subrole: String?,
        isProtected: Bool,
        isEnabled: Bool?,
        isEditable: Bool?,
        valueWritable: Bool,
        textWritable: Bool,
        rangeWritable: Bool
    ) throws -> FieldWriteMethod {
        if isProtected || role == "AXSecureTextField" || subrole == "AXSecureTextField" {
            throw RewriteTargetError.protectedField
        }
        guard role == "AXTextField" || role == "AXTextArea",
              isEnabled != false, isEditable != false else { throw RewriteTargetError.unsupportedField }
        if valueWritable { return .value }
        if textWritable && rangeWritable { return .selectedText }
        throw RewriteTargetError.unsupportedField
    }

    static func sameBytes(_ first: String, _ second: String) -> Bool {
        first.utf8.elementsEqual(second.utf8)
    }

    static func identityMatches(sameProcess: Bool, sameWindow: Bool, sameField: Bool) -> Bool {
        sameProcess && sameWindow && sameField
    }

    static func mayInitializeAccessibility(role: String?, bundleIdentifier: String?) -> Bool {
        guard bundleIdentifier == "com.openai.codex" else { return false }
        switch role {
        case nil, "AXApplication", "AXUnknown", "AXGroup", "AXWebArea": return true
        default: return false
        }
    }

    static func verifiesSelection(original: String, location: Int, length: Int, selection: String) -> Bool {
        location == 0 && length == original.utf16.count && sameBytes(original, selection)
    }
}

@MainActor
final class FocusedRewriteTarget {
    private let application: NSRunningApplication
    private let launchDate: Date
    private let accessibilityApp: AXUIElement
    private let window: AXUIElement
    private let field: AXUIElement
    private let method: FieldWriteMethod
    let original: String
    let name: String
    var processID: pid_t { application.processIdentifier }

    private init(
        application: NSRunningApplication,
        launchDate: Date,
        accessibilityApp: AXUIElement,
        window: AXUIElement,
        field: AXUIElement,
        method: FieldWriteMethod,
        original: String
    ) {
        self.application = application
        self.launchDate = launchDate
        self.accessibilityApp = accessibilityApp
        self.window = window
        self.field = field
        self.method = method
        self.original = original
        let applicationName = application.localizedName ?? application.bundleIdentifier ?? "元のアプリ"
        self.name = String(applicationName.prefix(80))
    }

    static func capture() throws -> FocusedRewriteTarget {
        guard AXIsProcessTrusted() else { throw RewriteTargetError.accessibilityRequired }
        guard let application = NSWorkspace.shared.frontmostApplication, !application.isTerminated,
              application.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              let launched = application.launchDate else { throw RewriteTargetError.noFocusedField }
        let element = AXUIElementCreateApplication(application.processIdentifier)
        _ = AXUIElementSetMessagingTimeout(element, 0.25)
        let (window, field) = try captureFocusedElements(element, application: application, launchDate: launched)
        let method = try writeMethod(field)
        let original = try readFullText(field)
        do { try ContextConversion.check(original) }
        catch { throw RewriteError.invalidInput }
        let target = FocusedRewriteTarget(
            application: application, launchDate: launched, accessibilityApp: element,
            window: window, field: field, method: method, original: original
        )
        try target.validateOriginal()
        return target
    }

    func checkProcess() throws {
        guard !application.isTerminated,
              let running = NSRunningApplication(processIdentifier: processID),
              !running.isTerminated, running.launchDate == launchDate,
              running.bundleIdentifier == application.bundleIdentifier else {
            throw RewriteTargetError.targetChanged
        }
    }

    func restoreAfterCancellation(focusMonitor: RewriteFocusMonitor) {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier,
              (try? focusMonitor.check()) != nil, (try? checkProcess()) != nil else { return }
        NSApp.yieldActivation(to: application)
        _ = application.activate(options: [])
    }

    func replace(with replacement: String, focusMonitor: RewriteFocusMonitor) throws {
        try focusMonitor.check()
        try checkProcess()
        guard let front = NSWorkspace.shared.frontmostApplication?.processIdentifier else {
            throw RewriteTargetError.activationFailed
        }
        if front != processID {
            guard front == ProcessInfo.processInfo.processIdentifier else { throw RewriteTargetError.targetChanged }
            NSApp.yieldActivation(to: application)
            _ = application.activate(options: [])
            let deadline = ProcessInfo.processInfo.systemUptime + 0.75
            while NSWorkspace.shared.frontmostApplication?.processIdentifier != processID
                && ProcessInfo.processInfo.systemUptime < deadline {
                try focusMonitor.check()
                RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.025))
            }
        }
        try focusMonitor.check()
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == processID else {
            throw RewriteTargetError.activationFailed
        }
        switch method {
        case .value:
            try focusMonitor.check()
            try validateOriginal()
            guard AXUIElementSetAttributeValue(field, "AXValue" as CFString, replacement as CFString) == .success else {
                throw RewriteTargetError.writeFailed
            }
        case .selectedText:
            try focusMonitor.check()
            try validateOriginal()
            guard let range = Self.rangeValue(length: original.utf16.count),
                  AXUIElementSetAttributeValue(field, "AXSelectedTextRange" as CFString, range) == .success else {
                throw RewriteTargetError.selectionMismatch
            }

            try focusMonitor.check()
            try validateOriginal()
            guard let chosenRange = try Self.attribute("AXSelectedTextRange", of: field),
                  CFGetTypeID(chosenRange) == AXValueGetTypeID(),
                  let selection = try Self.attribute("AXSelectedText", of: field) as? String else {
                throw RewriteTargetError.selectionMismatch
            }
            var extent = CFRange(location: -1, length: -1)
            guard AXValueGetValue(chosenRange as! AXValue, .cfRange, &extent),
                  FocusedRewritePolicy.verifiesSelection(original: original, location: extent.location, length: extent.length, selection: selection) else {
                throw RewriteTargetError.selectionMismatch
            }
            try focusMonitor.check()
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == processID else {
                throw RewriteTargetError.targetChanged
            }
            guard AXUIElementSetAttributeValue(field, "AXSelectedText" as CFString, replacement as CFString) == .success else {
                throw RewriteTargetError.writeFailed
            }
        }

        // Some inputs update their accessibility value asynchronously. Read the
        // same field after the single write, without retrying the write itself.
        let deadline = ProcessInfo.processInfo.systemUptime + 0.40
        repeat {
            guard (try? validateIdentity()) != nil, (try? Self.writeMethod(field)) == method else {
                throw RewriteTargetError.resultUnconfirmed
            }
            if let actual = try? Self.readFullText(field, maximumBytes: 24_000),
               FocusedRewritePolicy.sameBytes(actual, replacement) { return }
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.025))
        } while ProcessInfo.processInfo.systemUptime < deadline
        throw RewriteTargetError.resultUnconfirmed
    }

    private func validateIdentity() throws {
        try checkProcess()
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == processID,
              let (newWindow, newField) = try? Self.focusedElements(accessibilityApp, pid: processID),
              FocusedRewritePolicy.identityMatches(
                  sameProcess: NSWorkspace.shared.frontmostApplication?.processIdentifier == processID,
                  sameWindow: CFEqual(window, newWindow), sameField: CFEqual(field, newField)
              ) else {
            throw RewriteTargetError.targetChanged
        }
    }

    private func validateOriginal() throws {
        try validateIdentity()
        guard (try? Self.writeMethod(field)) == method,
              let current = try? Self.readFullText(field),
              FocusedRewritePolicy.sameBytes(current, original) else { throw RewriteTargetError.targetChanged }
    }

    private static func captureFocusedElements(
        _ element: AXUIElement,
        application: NSRunningApplication,
        launchDate: Date
    ) throws -> (AXUIElement, AXUIElement) {
        let pid = application.processIdentifier
        func isSameForegroundApplication() -> Bool {
            let current = NSWorkspace.shared.frontmostApplication
            return !application.isTerminated && current?.processIdentifier == pid && current?.launchDate == launchDate
        }

        func availableField() throws -> (AXUIElement, AXUIElement)? {
            do {
                let pair = try focusedElements(element, pid: pid)
                let role = try attribute("AXRole", of: pair.1) as? String
                guard FocusedRewritePolicy.mayInitializeAccessibility(role: role, bundleIdentifier: application.bundleIdentifier) else {
                    return pair
                }
                let subrole = try attribute("AXSubrole", of: pair.1) as? String
                let protected = try attribute("AXProtectedContent", of: pair.1) as? Bool == true
                    || attribute("AXContainsProtectedContent", of: pair.1) as? Bool == true
                if protected || subrole == "AXSecureTextField" { throw RewriteTargetError.protectedField }
                if try attribute("AXIsEditable", of: pair.1) as? Bool == true { return pair }
                return nil
            } catch RewriteTargetError.noFocusedField {
                return nil
            }
        }

        if let pair = try availableField() { return pair }
        guard FocusedRewritePolicy.mayInitializeAccessibility(role: nil, bundleIdentifier: application.bundleIdentifier) else {
            throw RewriteTargetError.noFocusedField
        }
        guard isSameForegroundApplication() else { throw RewriteTargetError.targetChanged }
        guard writable("AXManualAccessibility", of: element) else { throw RewriteTargetError.noFocusedField }
        guard isSameForegroundApplication() else { throw RewriteTargetError.targetChanged }
        guard AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanTrue) == .success else {
            throw RewriteTargetError.noFocusedField
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 0.45
        repeat {
            guard isSameForegroundApplication() else { throw RewriteTargetError.targetChanged }
            if let pair = try availableField() { return pair }
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.025))
        } while ProcessInfo.processInfo.systemUptime < deadline
        throw RewriteTargetError.noFocusedField
    }

    private static func focusedElements(_ application: AXUIElement, pid: pid_t) throws -> (AXUIElement, AXUIElement) {
        guard let window = try elementAttribute("AXFocusedWindow", of: application),
              let field = try elementAttribute("AXFocusedUIElement", of: application),
              owner(of: window) == pid, owner(of: field) == pid else { throw RewriteTargetError.noFocusedField }
        _ = AXUIElementSetMessagingTimeout(field, 0.20)
        if let enclosing = try elementAttribute("AXWindow", of: field), !CFEqual(enclosing, window) {
            throw RewriteTargetError.targetChanged
        }
        return (window, field)
    }

    private static func writeMethod(_ field: AXUIElement) throws -> FieldWriteMethod {
        let role = try attribute("AXRole", of: field) as? String
        let subrole = try attribute("AXSubrole", of: field) as? String
        if role == "AXSecureTextField" || subrole == "AXSecureTextField" { throw RewriteTargetError.protectedField }
        let isProtected = try attribute("AXProtectedContent", of: field) as? Bool == true
            || attribute("AXContainsProtectedContent", of: field) as? Bool == true
        return try FocusedRewritePolicy.method(
            role: role, subrole: subrole, isProtected: isProtected,
            isEnabled: try attribute("AXEnabled", of: field) as? Bool,
            isEditable: try attribute("AXIsEditable", of: field) as? Bool,
            valueWritable: writable("AXValue", of: field),
            textWritable: writable("AXSelectedText", of: field),
            rangeWritable: writable("AXSelectedTextRange", of: field)
        )
    }

    private static func readFullText(_ field: AXUIElement, maximumBytes: Int = 12_000) throws -> String {
        let count = (try attribute("AXNumberOfCharacters", of: field) as? NSNumber)?.intValue
        let value = try attribute("AXValue", of: field)
        if let text = value as? String {
            guard text.utf8.count <= maximumBytes else { throw RewriteError.invalidInput }
            guard count == nil || count == text.utf16.count else { throw RewriteTargetError.incompleteText }
            return text
        }
        guard let count, count >= 0 else { throw RewriteTargetError.incompleteText }
        guard count <= maximumBytes else { throw RewriteError.invalidInput }
        guard let range = rangeValue(length: count) else { throw RewriteTargetError.incompleteText }
        var result: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(field, "AXStringForRange" as CFString, range, &result) == .success,
              let text = result as? String, text.utf16.count == count else {
            throw RewriteTargetError.incompleteText
        }
        guard text.utf8.count <= maximumBytes else { throw RewriteError.invalidInput }
        return text
    }

    private static func attribute(_ name: String, of element: AXUIElement) throws -> CFTypeRef? {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, name as CFString, &value)
        switch status {
        case .success: return value
        case .noValue, .attributeUnsupported, .notImplemented: return nil
        case .apiDisabled: throw RewriteTargetError.accessibilityRequired
        default: throw RewriteTargetError.incompleteText
        }
    }

    private static func elementAttribute(_ name: String, of element: AXUIElement) throws -> AXUIElement? {
        guard let value = try attribute(name, of: element) else { return nil }
        guard CFGetTypeID(value) == AXUIElementGetTypeID() else { throw RewriteTargetError.incompleteText }
        return (value as! AXUIElement)
    }

    private static func owner(of element: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        return AXUIElementGetPid(element, &pid) == .success ? pid : nil
    }

    private static func writable(_ name: String, of element: AXUIElement) -> Bool {
        var allowed = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, name as CFString, &allowed) == .success && allowed.boolValue
    }

    private static func rangeValue(length: Int) -> AXValue? {
        var range = CFRange(location: 0, length: length)
        return AXValueCreate(.cfRange, &range)
    }
}

@MainActor
final class RewriteFocusMonitor {
    private let targetPID: pid_t
    private let ownPID = ProcessInfo.processInfo.processIdentifier
    private let center = NSWorkspace.shared.notificationCenter
    private var token: NSObjectProtocol?
    private var invalidated = false

    init(targetPID: pid_t) {
        self.targetPID = targetPID
        token = center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] notification in
            guard let pid = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier else { return }
            MainActor.assumeIsolated { self?.observe(pid) }
        }
    }

    private func observe(_ pid: pid_t) {
        if pid != targetPID && pid != ownPID { invalidated = true }
    }

    func check() throws {
        if let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier { observe(pid) }
        if invalidated { throw RewriteTargetError.focusLeft }
    }

    func stop() {
        if let token { center.removeObserver(token) }
        token = nil
    }
}
