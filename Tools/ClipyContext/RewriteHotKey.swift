import AppKit
import ApplicationServices
import Carbon.HIToolbox

private func dispatchRewriteHotKey(_ next: EventHandlerCallRef?, _ event: EventRef?, _ userData: UnsafeMutableRawPointer?) -> OSStatus {
    guard let event, let userData,
          GetEventClass(event) == OSType(kEventClassKeyboard),
          GetEventKind(event) == UInt32(kEventHotKeyPressed) else { return OSStatus(eventNotHandledErr) }
    var identifier = EventHotKeyID()
    let status = GetEventParameter(
        event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
        MemoryLayout<EventHotKeyID>.size, nil, &identifier
    )
    guard status == noErr, identifier.signature == 0x436C7079, identifier.id == 1 else {
        return OSStatus(eventNotHandledErr)
    }
    let hotKey = Unmanaged<RewriteHotKey>.fromOpaque(userData).takeUnretainedValue()
    MainActor.assumeIsolated { hotKey.fire() }
    return noErr
}

struct RewriteShortcutPermission {
    enum RegistrationAction: Equatable { case pause, resume }

    private(set) var trusted: Bool?
    var paused = false

    mutating func updateTrust(_ granted: Bool) -> RegistrationAction? {
        guard trusted != granted else { return nil }
        trusted = granted
        if !granted { return .pause }
        return paused ? nil : .resume
    }
}

@MainActor
final class RewriteHotKey {
    enum Status {
        case active, paused, collision, unavailable
    }

    private let action: () -> Void
    private(set) var status: Status = .paused
    private var handler: EventHandlerRef?
    private var registration: EventHotKeyRef?

    init(action: @escaping () -> Void) { self.action = action }

    func resume() {
        guard registration == nil else { return }
        let target = GetApplicationEventTarget()
        var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let installed = InstallEventHandler(target, dispatchRewriteHotKey, 1, &event, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard installed == noErr else { status = .unavailable; return }
        let identifier = EventHotKeyID(signature: 0x436C7079, id: 1)
        let result = RegisterEventHotKey(UInt32(kVK_ANSI_R), UInt32(cmdKey | shiftKey), identifier, target, UInt32(kEventHotKeyExclusive), &registration)
        if result == noErr {
            status = .active
        } else {
            pause()
            status = result == OSStatus(eventHotKeyExistsErr) ? .collision : .unavailable
        }
    }

    func pause() {
        if let registration { UnregisterEventHotKey(registration) }
        if let handler { RemoveEventHandler(handler) }
        registration = nil
        handler = nil
        status = .paused
    }

    fileprivate func fire() {
        guard registration != nil else { return }
        action()
    }
}

extension ClipyContextService {
    func rewriteFocusedField() {
        guard !running else { return }
        running = true
        defer { running = false }
        let initialPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        func thirdApplicationIsActive() -> Bool {
            guard let current = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return false }
            return current != initialPID && current != ProcessInfo.processInfo.processIdentifier
        }
        do {
            let target = try FocusedRewriteTarget.capture()
            let monitor = RewriteFocusMonitor(targetPID: target.processID)
            defer { monitor.stop() }
            guard let revised = try performRewrite(original: target.original, targetName: target.name, verifyFocus: {
                try monitor.check()
                try target.checkProcess()
            }) else {
                target.restoreAfterCancellation(focusMonitor: monitor)
                return
            }
            try target.replace(with: revised, focusMonitor: monitor)
        } catch let failure as RewriteTargetError {
            if thirdApplicationIsActive() {
                indicateRewriteInterruption(message: failure.errorDescription ?? "")
                return
            }
            switch failure {
            case .accessibilityRequired: requestAccessibility()
            case .focusLeft: indicateRewriteInterruption()
            default: showFocusedRewriteError(failure)
            }
        } catch {
            let failure = error as? LocalizedError ?? RewriteError.processFailure
            if thirdApplicationIsActive() {
                indicateRewriteInterruption(message: failure.errorDescription ?? "")
            } else {
                showFocusedRewriteError(failure)
            }
        }
    }

    func requestAccessibility() {
        let alert = NSAlert()
        alert.messageText = "アクセシビリティの許可が必要です"
        alert.informativeText = RewriteTargetError.accessibilityRequired.errorDescription ?? ""
        alert.addButton(withTitle: "システムの許可案内を開く").keyEquivalent = ""
        alert.addButton(withTitle: "閉じる").keyEquivalent = "\u{1b}"
        let response = present(
            alert,
            deadline: ProcessInfo.processInfo.systemUptime + 60,
            allowsDefaultButton: false,
            restoreOriginalApp: false
        )
        if response == .alertFirstButtonReturn { showSystemAccessibilityPrompt() }
    }

    func showSystemAccessibilityPrompt() {
        guard !AXIsProcessTrusted() else { return }
        // kAXTrustedCheckOptionPrompt is imported as a mutable C global in Swift 6.
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    private func showFocusedRewriteError(_ failure: LocalizedError) {
        if let e = failure as? RewriteError, e == .canceled { return }
        let alert = NSAlert()
        alert.messageText = "書き換えを完了できませんでした"
        alert.informativeText = failure.errorDescription ?? ""
        alert.addButton(withTitle: "閉じる").keyEquivalent = "\u{1b}"
        present(alert, deadline: ProcessInfo.processInfo.systemUptime + 12, restoreOriginalApp: false)
    }
}
