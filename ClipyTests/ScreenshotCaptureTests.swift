import AppKit
import Dependencies
import DependenciesTestSupport
import Magnet
import os
import Sharing
import Testing
@testable import Clipy

@Suite(.dependencies)
@MainActor
struct ScreenshotCaptureTests {
    @Test
    func registersOnlyCommandShiftSixAndSevenAndRetriesOnlyFailedMode() throws {
        let fixture = try CaptureFixture()
        defer { fixture.cleanup() }
        let service = fixture.makeService { _ in Issue.record("Registration started capture") }
        let hotKeyService = HotKeyService()
        var attempted: [HotKey] = []

        let first = hotKeyService.registerScreenshotHotKeys(captureService: service) { hotKey in
            attempted.append(hotKey)
            return hotKey.keyCombo.key == .six
        }
        #expect(first == [.path])
        #expect(attempted.count == 2)
        #expect(Set(attempted.map(\.keyCombo.key)) == [.six, .seven])
        #expect(Set(attempted.map(\.identifier)).count == 2)
        for hotKey in attempted {
            #expect(hotKey.keyCombo.keyEquivalentModifierMask == [.command, .shift])
            #expect(hotKey.actionQueue == .session)
        }

        let second = hotKeyService.registerScreenshotHotKeys(captureService: service) { hotKey in
            #expect(hotKey.keyCombo.key == .seven)
            attempted.append(hotKey)
            return true
        }
        #expect(second == [.path, .image])
        #expect(attempted.count == 3)

        #expect(hotKeyService.registerScreenshotHotKeys(captureService: service) { _ in
            Issue.record("Successful hotkey was registered twice")
            return false
        } == [.path, .image])
        #expect(service.currentCapture == nil)
    }

    @Test
    func startupUsesStoredShortcutAndSkipsClearedMode() throws {
        @Dependency(\.defaultAppStorage) var defaults
        let customCombo = KeyCombo(key: .eight, cocoaModifiers: [.command, .shift])
        defaults.set(try JSONEncoder().encode(["path": customCombo]), forKey: AppStorageKeys.screenshotKeyCombos.rawValue)
        let fixture = try CaptureFixture()
        defer { fixture.cleanup() }
        let service = fixture.makeService { _ in Issue.record("Registration started capture") }
        var attempted: [KeyCombo] = []

        let registered = HotKeyService().registerScreenshotHotKeys(captureService: service) {
            attempted.append($0.keyCombo)
            return true
        }

        #expect(registered == [.path])
        #expect(attempted == [customCombo])
    }

    @Test(arguments: ScreenshotCaptureMode.allCases)
    func replacementKeepsWorkingShortcutOnConflictOrFailureAndRoutesTheSameMode(mode: ScreenshotCaptureMode) async throws {
        @Shared(.screenshotKeyCombos) var screenshotKeyCombos
        @Shared(.mainKeyCombo) var mainKeyCombo
        @Shared(.folderKeyCombos) var folderKeyCombos
        let original = try #require(screenshotKeyCombos[mode.rawValue])
        let otherMode: ScreenshotCaptureMode = mode == .path ? .image : .path
        let otherCombo = try #require(screenshotKeyCombos[otherMode.rawValue])
        let folderCombo = KeyCombo(key: .nine, cocoaModifiers: [.command, .shift])
        $folderKeyCombos.withLock { $0["test-folder"] = folderCombo }
        let replacement = KeyCombo(key: .eight, cocoaModifiers: [.command, .shift])
        let fixture = try CaptureFixture()
        defer { fixture.cleanup() }
        let bytes = fixture.png
        let capture = fixture.makeService { output in try bytes.write(to: output) }
        let service = HotKeyService()
        var active: [String: HotKey] = [:]
        let register: (HotKey) -> Bool = { key in
            guard active[key.identifier] == nil else { return false }
            active[key.identifier] = key
            return true
        }
        let unregister: (HotKey) -> Void = { key in
            #expect(active.removeValue(forKey: key.identifier) === key)
        }
        service.registerScreenshotHotKeys(captureService: capture, register: register)
        let previous = try #require(active.values.first { $0.keyCombo == original })
        let other = try #require(active.values.first { $0.keyCombo == otherCombo })

        for conflict in [otherCombo, try #require(mainKeyCombo), folderCombo] {
            #expect(!service.changeScreenshotKeyCombo(mode, keyCombo: conflict, captureService: capture, register: { _ in
                Issue.record("A conflicting combo was offered to the registrar")
                return true
            }, unregister: unregister))
        }
        let failed = service.changeScreenshotKeyCombo(
            mode,
            keyCombo: replacement,
            captureService: capture,
            register: {
                #expect($0.identifier != previous.identifier)
                #expect(active[previous.identifier] === previous)
                return false
            },
            unregister: unregister
        )
        #expect(!failed)
        #expect(service.changeScreenshotKeyCombo(mode, keyCombo: original, captureService: capture, register: { _ in
            Issue.record("An unchanged combo was registered again")
            return false
        }, unregister: unregister))
        #expect(active[previous.identifier] === previous)
        #expect(active[other.identifier] === other)
        #expect(screenshotKeyCombos[mode.rawValue] == original)

        previous.invoke()
        try await awaitCapture(capture)
        let changed = service.changeScreenshotKeyCombo(
            mode,
            keyCombo: replacement,
            captureService: capture,
            register: {
                #expect(active[previous.identifier] === previous)
                return register($0)
            },
            unregister: unregister
        )
        #expect(changed)
        #expect(active[previous.identifier] == nil)
        #expect(active[other.identifier] === other)
        #expect(screenshotKeyCombos[mode.rawValue] == replacement)

        let updated = try #require(active.values.first { $0.keyCombo == replacement })
        fixture.pasteboard.clearContents()
        updated.invoke()
        try await awaitCapture(capture)
        switch mode {
        case .path:
            let copiedPath = try #require(fixture.pasteboard.string(forType: .string))
            #expect(try Data(contentsOf: URL(fileURLWithPath: copiedPath)) == bytes)
            #expect(fixture.pasteboard.data(forType: .png) == nil)
        case .image:
            #expect(fixture.pasteboard.data(forType: .png) == bytes)
            #expect(fixture.pasteboard.string(forType: .string) == nil)
        }
    }

    @Test
    func commandShiftSixCopiesAbsolutePathAndSavesARecentScreenshot() async throws {
        let fixture = try CaptureFixture()
        defer { fixture.cleanup() }
        let bytes = fixture.png
        let service = fixture.makeService { output in
            #expect(!Thread.isMainThread)
            let attrs = try FileManager.default.attributesOfItem(atPath: output.deletingLastPathComponent().path)
            #expect(attrs[.posixPermissions] as? Int == 0o700)
            try bytes.write(to: output)
        }
        let keys = register(using: service)

        try await invoke(.path, keys: keys, service: service)

        #expect(fixture.pasteboard.string(forType: .string) == fixture.destination.path)
        #expect(fixture.pasteboard.data(forType: .fileURL) == nil)
        #expect(fixture.pasteboard.data(forType: .png) == nil)
        #expect(try Data(contentsOf: fixture.destination) == bytes)
        let screenshots = RecentFiles.list(in: [fixture.desktop], screenshotsOnly: true).files
        #expect(screenshots.map(\.url.lastPathComponent) == [fixture.destination.lastPathComponent])
        #expect(try fixture.scratchContents() == [])
    }

    @Test
    func commandShiftSevenCopiesPNGAndKeepsExistingFilesAndSymlinks() async throws {
        let fixture = try CaptureFixture()
        defer { fixture.cleanup() }
        let original = Data("existing".utf8)
        try original.write(to: fixture.destination)
        let link = fixture.desktop.appendingPathComponent("スクリーンショット 2026-12-15 18.19.20 (2).png")
        let missingTarget = fixture.desktop.appendingPathComponent("missing-target")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: missingTarget)
        let bytes = fixture.png
        let service = fixture.makeService { output in try bytes.write(to: output) }
        let keys = register(using: service)

        try await invoke(.image, keys: keys, service: service)

        let saved = fixture.desktop.appendingPathComponent("スクリーンショット 2026-12-15 18.19.20 (3).png")
        #expect(fixture.pasteboard.data(forType: .png) == bytes)
        #expect(fixture.pasteboard.data(forType: .fileURL) == nil)
        #expect(fixture.pasteboard.string(forType: .string) == nil)
        #expect(try Data(contentsOf: saved) == bytes)
        #expect(try Data(contentsOf: fixture.destination) == original)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == missingTarget.path)
        #expect(!FileManager.default.fileExists(atPath: missingTarget.path))
        let screenshots = RecentFiles.list(in: [fixture.desktop], screenshotsOnly: true).files
        #expect(screenshots.contains { $0.url.lastPathComponent == saved.lastPathComponent })
        #expect(try fixture.scratchContents() == [])
    }

    @Test(arguments: ["cancel", "launch failure", "invalid image", "save failure"])
    func unsuccessfulCaptureKeepsClipboardAndRecoversOnNextShortcut(scenario: String) async throws {
        let fixture = try CaptureFixture()
        defer { fixture.cleanup() }
        let attempt = OSAllocatedUnfairLock(initialState: 0)
        let bytes = fixture.png
        let service = fixture.makeService { output in
            let isFirst = attempt.withLock { count in
                count += 1
                return count == 1
            }
            if isFirst {
                switch scenario {
                case "cancel": return
                case "launch failure": throw CocoaError(.executableNotLoadable)
                case "invalid image": try Data("invalid".utf8).write(to: output)
                default: try bytes.write(to: output)
                }
            } else {
                try bytes.write(to: output)
            }
        }
        if scenario == "save failure" {
            try FileManager.default.removeItem(at: fixture.desktop)
        }
        let keys = register(using: service)
        #expect(fixture.pasteboard.setString("original", forType: .string))
        let changeCount = fixture.pasteboard.changeCount

        try await invoke(.image, keys: keys, service: service)

        #expect(!FileManager.default.fileExists(atPath: fixture.destination.path))
        #expect(fixture.pasteboard.changeCount == changeCount)
        #expect(fixture.pasteboard.string(forType: .string) == "original")
        #expect(try fixture.scratchContents() == [])
        #expect(service.currentCapture == nil)

        if scenario == "save failure" {
            try FileManager.default.createDirectory(at: fixture.desktop, withIntermediateDirectories: false)
        }
        try await invoke(.path, keys: keys, service: service)
        #expect(try Data(contentsOf: fixture.destination) == bytes)
        #expect(fixture.pasteboard.string(forType: .string) == fixture.destination.path)
        #expect(attempt.withLock { $0 } == 2)
    }

    @Test
    func overlappingKeyPressesStartOnlyOneCaptureAcrossBothModes() async throws {
        let fixture = try CaptureFixture()
        defer { fixture.cleanup() }
        let attempt = OSAllocatedUnfairLock(initialState: 0)
        let bytes = fixture.png
        let service = fixture.makeService { output in
            attempt.withLock { $0 += 1 }
            try bytes.write(to: output)
        }
        let keys = register(using: service)
        let path = try #require(keys[.path])
        let image = try #require(keys[.image])
        path.invoke()
        image.invoke()
        path.invoke()
        try await awaitCapture(service)

        #expect(attempt.withLock { $0 } == 1)
        #expect(fixture.pasteboard.string(forType: .string) == fixture.destination.path)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.desktop.path).count == 1)

        try await invoke(.image, keys: keys, service: service)
        #expect(attempt.withLock { $0 } == 2)
        #expect(fixture.pasteboard.data(forType: .png) == bytes)
    }

    private func register(using service: ScreenshotCaptureService) -> [ScreenshotCaptureMode: HotKey] {
        var keys: [ScreenshotCaptureMode: HotKey] = [:]
        HotKeyService().registerScreenshotHotKeys(captureService: service) { key in
            keys[key.keyCombo.key == .six ? .path : .image] = key
            return true
        }
        return keys
    }

    private func invoke(
        _ mode: ScreenshotCaptureMode,
        keys: [ScreenshotCaptureMode: HotKey],
        service: ScreenshotCaptureService
    ) async throws {
        try #require(keys[mode]).invoke()
        try await awaitCapture(service)
    }

    private func awaitCapture(_ service: ScreenshotCaptureService) async throws {
        let task = await withCheckedContinuation { continuation in
            // Magnet dispatches its callback to the main queue before the capture begins.
            DispatchQueue.main.async { continuation.resume(returning: service.currentCapture) }
        }
        try await #require(task).value
    }
}

@MainActor
private struct CaptureFixture {
    let root: URL
    let desktop: URL
    let scratch: URL
    let destination: URL
    let pasteboard: NSPasteboard
    let png: Data
    let date: Date

    init() throws {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        date = try #require(formatter.date(from: "2026-12-15 18.19.20"))
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        bitmap.setColor(.red, atX: 0, y: 0)
        png = try #require(bitmap.representation(using: .png, properties: [:]))
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        desktop = root.appendingPathComponent("Desktop", isDirectory: true)
        scratch = root.appendingPathComponent("scratch", isDirectory: true)
        destination = desktop.appendingPathComponent("スクリーンショット 2026-12-15 18.19.20.png")
        pasteboard = NSPasteboard.withUniqueName()
        try FileManager.default.createDirectory(at: desktop, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
    }

    func makeService(capture: @escaping @Sendable (URL) throws -> Void) -> ScreenshotCaptureService {
        ScreenshotCaptureService(
            capture: capture, temporaryDirectory: scratch, desktopDirectory: { [desktop] in desktop },
            pasteboard: pasteboard, now: { date }
        )
    }

    func scratchContents() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: scratch.path)
    }

    func cleanup() {
        pasteboard.clearContents()
        try? FileManager.default.removeItem(at: root)
    }
}
