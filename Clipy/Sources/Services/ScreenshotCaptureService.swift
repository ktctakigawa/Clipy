import AppKit
import Darwin
import ImageIO
import OSLog
import UniformTypeIdentifiers

enum ScreenshotCaptureMode: String, CaseIterable {
    case path
    case image
}

@MainActor
final class ScreenshotCaptureService {
    private let capture: @Sendable (URL) throws -> Void
    private let temporaryDirectory: URL
    private let desktopDirectory: @Sendable () throws -> URL
    private let pasteboard: NSPasteboard
    private let now: () -> Date
    private(set) var currentCapture: Task<Void, Never>?

    private nonisolated static let logger = Logger(subsystem: "com.clipy-app.Clipy", category: "ScreenshotCapture")

    init(
        capture: @escaping @Sendable (URL) throws -> Void = { try ScreenshotCaptureService.runSystemCapture(to: $0) },
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        desktopDirectory: @escaping @Sendable () throws -> URL = {
            try FileManager.default.url(for: .desktopDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
        },
        pasteboard: NSPasteboard = .general,
        now: @escaping () -> Date = Date.init
    ) {
        self.capture = capture
        self.temporaryDirectory = temporaryDirectory
        self.desktopDirectory = desktopDirectory
        self.pasteboard = pasteboard
        self.now = now
    }

    func start(_ mode: ScreenshotCaptureMode) {
        guard currentCapture == nil else { return }
        let date = now()
        currentCapture = Task {
            defer { currentCapture = nil }
            do {
                guard let screenshot = try await captureAndSave(at: date) else {
                    Self.logger.notice("Screenshot capture produced no output for \(mode.rawValue, privacy: .public).")
                    return
                }
                let item = NSPasteboardItem()
                let prepared: Bool
                switch mode {
                case .path:
                    prepared = item.setString(screenshot.url.path, forType: .string)
                case .image:
                    prepared = item.setData(screenshot.bytes, forType: .png)
                }
                guard prepared else {
                    Self.logger.error("Could not prepare screenshot copy for \(mode.rawValue, privacy: .public).")
                    return
                }
                pasteboard.clearContents()
                if pasteboard.writeObjects([item]) {
                    Self.logger.notice("Saved and copied screenshot for \(mode.rawValue, privacy: .public).")
                } else {
                    Self.logger.error("Could not copy screenshot for \(mode.rawValue, privacy: .public).")
                }
            } catch {
                Self.logger.error("Could not capture or save screenshot for \(mode.rawValue, privacy: .public).")
            }
        }
    }

    private func captureAndSave(at date: Date) async throws -> Screenshot? {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { [capture, temporaryDirectory, desktopDirectory] in
                continuation.resume(with: Result {
                    let scratch = temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                    try FileManager.default.createDirectory(
                        at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
                    )
                    defer {
                        do {
                            try FileManager.default.removeItem(at: scratch)
                        } catch {
                            Self.logger.error("Could not clean up screenshot capture data.")
                        }
                    }
                    let output = scratch.appendingPathComponent("capture.png")
                    try capture(output)
                    let bytes: Data
                    do {
                        bytes = try Data(contentsOf: output)
                    } catch CocoaError.fileReadNoSuchFile {
                        return nil
                    }

                    guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
                          CGImageSourceGetType(source) as String? == UTType.png.identifier,
                          CGImageSourceGetStatus(source) == .statusComplete,
                          CGImageSourceCreateImageAtIndex(source, 0, nil) != nil
                    else { throw CaptureError.invalidPNG }

                    let url = try Self.save(bytes, in: desktopDirectory(), at: date)
                    return Screenshot(url: url, bytes: bytes)
                })
            }
        }
    }

    private nonisolated static func runSystemCapture(to output: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-i", "-t", "png", output.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        // macOS can report the same exit status for Escape and success.
        // The caller distinguishes them by checking the output.
        process.waitUntilExit()
    }

    private nonisolated static func save(_ bytes: Data, in folder: URL, at date: Date) throws -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let stem = "スクリーンショット \(formatter.string(from: date))"

        var index = 1
        while true {
            let suffix = index == 1 ? "" : " (\(index))"
            let url = folder.appendingPathComponent("\(stem)\(suffix).png")
            // Create a new file from the validated bytes so no metadata from screencapture is copied.
            let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            if descriptor == -1 {
                guard errno == EEXIST else { throw CaptureError.cannotCreateFile }
                index += 1
                continue
            }

            let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            do {
                try file.write(contentsOf: bytes)
                try file.close()
                return url
            } catch {
                // Exclusive creation above guarantees this file belongs to this capture.
                try FileManager.default.removeItem(at: url)
                throw error
            }
        }
    }

    private struct Screenshot {
        let url: URL
        let bytes: Data
    }

    private enum CaptureError: Error {
        case invalidPNG
        case cannotCreateFile
    }
}
