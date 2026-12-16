import AppKit
import Darwin
import UniformTypeIdentifiers

struct RecentFile {
    let url: URL
    fileprivate let version: RecentFileVersion
    let isImage: Bool

    var actions: [RecentFileAction] {
        var actions: [RecentFileAction] = [.file]
        if !url.path.contains(where: \.isNewline) {
            actions.append(.path)
        }
        if isImage {
            actions.append(.image)
        }
        return actions
    }

    fileprivate func readImage() -> NSImage? {
        // Nonblocking also prevents a replacement FIFO from stalling the menu.
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }

        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        guard RecentFileVersion(descriptor: handle.fileDescriptor) == version,
              let data = try? handle.readToEnd(),
              RecentFileVersion(descriptor: handle.fileDescriptor) == version
        else { return nil }

        return NSImage(data: data)
    }
}

fileprivate struct RecentFileVersion: Equatable {
    struct Timestamp: Equatable, Comparable {
        let seconds: Int
        let nanoseconds: Int

        init(_ time: timespec) {
            seconds = time.tv_sec
            nanoseconds = time.tv_nsec
        }

        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.seconds, lhs.nanoseconds) < (rhs.seconds, rhs.nanoseconds)
        }
    }

    private let device: dev_t
    private let inode: ino_t
    private let size: off_t
    private let changedAt: Timestamp
    let modifiedAt: Timestamp

    init?(at url: URL) {
        var metadata = stat()
        guard lstat(url.path, &metadata) == 0 else { return nil }
        self.init(metadata)
    }

    init?(descriptor: Int32) {
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0 else { return nil }
        self.init(metadata)
    }

    private init?(_ metadata: stat) {
        guard metadata.st_mode & S_IFMT == S_IFREG else { return nil }
        device = metadata.st_dev
        inode = metadata.st_ino
        size = metadata.st_size
        modifiedAt = Timestamp(metadata.st_mtimespec)
        changedAt = Timestamp(metadata.st_ctimespec)
    }
}

enum RecentFileAction: String {
    case file = "ファイルとして貼り付け"
    case path = "パスとして貼り付け"
    case image = "画像として貼り付け"

    @discardableResult
    func perform(on file: RecentFile, pasteboard: NSPasteboard, paste: () -> Void) -> Bool {
        // Start with a fresh URL to avoid the resource values cached during enumeration.
        guard let current = RecentFiles.file(at: URL(fileURLWithPath: file.url.path)),
              current.version == file.version, current.actions.contains(self)
        else { return false }

        let object: NSPasteboardWriting
        switch self {
        case .file:
            object = current.url as NSURL
        case .path:
            object = current.url.path as NSString
        case .image:
            guard let bytes = current.readImage()?.tiffRepresentation else { return false }
            let item = NSPasteboardItem()
            guard item.setData(bytes, forType: .tiff) else { return false }
            object = item
        }

        guard RecentFileVersion(at: current.url) == file.version else { return false }
        pasteboard.clearContents()
        guard pasteboard.writeObjects([object]) else { return false }
        paste()
        return true
    }
}

enum RecentFiles {
    struct Listing {
        let files: [RecentFile]
        let hasUnavailableFolders: Bool
    }

    private static let resourceKeys: Set<URLResourceKey> = [
        .isHiddenKey, .isReadableKey, .contentTypeKey
    ]
    private static let downloadExtensions: Set<String> = ["download", "crdownload", "part", "partial", "opdownload"]
    private static let screenshotName = #"^(スクリーンショット|Screen ?Shot) [0-9]{4}-[0-9]{2}-[0-9]{2}( at)? [0-9]{1,2}\.[0-9]{2}\.[0-9]{2}([ \u202F][AP]M)?( \([0-9]+\))?\z"#

    static func file(at url: URL) -> RecentFile? {
        guard !url.lastPathComponent.hasPrefix("."),
              !downloadExtensions.contains(url.pathExtension.lowercased()),
              let values = try? url.resourceValues(forKeys: resourceKeys),
              values.isHidden == false, values.isReadable == true,
              let version = RecentFileVersion(at: url)
        else { return nil }

        return RecentFile(
            url: url,
            version: version,
            isImage: values.contentType?.conforms(to: .image) == true
        )
    }

    static func list(in folders: [URL], screenshotsOnly: Bool = false) -> Listing {
        var files: [RecentFile] = []
        var hasUnavailableFolders = folders.isEmpty
        for folder in folders {
            do {
                let urls = try FileManager.default.contentsOfDirectory(
                    at: folder,
                    includingPropertiesForKeys: Array(resourceKeys),
                    options: .skipsHiddenFiles
                )
                files.append(contentsOf: urls.compactMap { url in
                    if screenshotsOnly && url.deletingPathExtension().lastPathComponent.range(
                        of: screenshotName, options: [.regularExpression, .caseInsensitive]
                    ) == nil {
                        return nil
                    }
                    guard let file = file(at: url), !screenshotsOnly || file.isImage else { return nil }
                    return file
                })
            } catch {
                hasUnavailableFolders = true
            }
        }

        files.sort { first, second in
            if first.version.modifiedAt != second.version.modifiedAt {
                return first.version.modifiedAt > second.version.modifiedAt
            }
            let order = first.url.lastPathComponent.localizedStandardCompare(second.url.lastPathComponent)
            if order != .orderedSame { return order == .orderedAscending }
            return first.url.path < second.url.path
        }
        return Listing(files: Array(files.prefix(15)), hasUnavailableFolders: hasUnavailableFolders)
    }
}
