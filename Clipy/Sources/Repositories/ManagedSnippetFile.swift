import CryptoKit
import Darwin
import Foundation

extension Notification.Name {
    static let managedSnippetFileDidReload = Notification.Name("managedSnippetFileDidReload")
    static let managedSnippetFileStatusChanged = Notification.Name("managedSnippetFileStatusChanged")
    static let managedSnippetWriteFailed = Notification.Name("managedSnippetWriteFailed")
}

enum ManagedSnippetFileError: LocalizedError {
    case unsupportedVersion
    case duplicateID
    case unavailable
    case notRegularFile
    case unsafeDefaultFile
    case invalid
    case tooLarge
    case changed
    case cannotWrite

    var canCacheForUnchangedFile: Bool {
        switch self {
        case .unsupportedVersion, .duplicateID, .invalid, .tooLarge: true
        case .unavailable, .notRegularFile, .unsafeDefaultFile, .changed, .cannotWrite: false
        }
    }

    var errorDescription: String? {
        switch self {
        case .unsupportedVersion:
            String(localized: "This snippet file version is not supported.")
        case .duplicateID:
            String(localized: "The snippet file contains duplicate identifiers.")
        case .unavailable:
            String(localized: "The snippet file is missing or unreadable.")
        case .notRegularFile:
            String(localized: "Choose a regular snippet file. Symbolic links and special files are not supported.")
        case .unsafeDefaultFile:
            String(localized: "The default snippet file must be owned by you and writable only by you.")
        case .invalid:
            String(localized: "The snippet file is not valid JSON or is missing required fields.")
        case .tooLarge:
            String(localized: "The snippet file exceeds the 16 MiB size limit.")
        case .changed:
            String(localized: "The snippet file changed outside Clipy. Review the updated snippets and try again.")
        case .cannotWrite:
            String(localized: "Clipy could not save the snippet file. Check that the file and folder are writable.")
        }
    }
}

struct ManagedSnippetFile: Codable {
    struct Folder: Codable {
        let id: UUID?
        let title: String
        let enabled: Bool?
        let snippets: [Entry]
    }

    struct Entry: Codable {
        let id: UUID?
        let title: String
        let content: String
        let enabled: Bool?
    }

    static let sizeLimit = 16 * 1024 * 1024

    let version: Int
    let folders: [Folder]

    struct Snapshot {
        let bytes: Data
        let folderIDs: Set<UUID>
        let snippetIDs: Set<UUID>
        let details: [SnippetFolderDetail]

        init(bytes: Data, document: ManagedSnippetFile, details: [SnippetFolderDetail]) {
            self.bytes = bytes
            self.details = details
            folderIDs = Set(document.folders.compactMap(\.id))
            snippetIDs = Set(document.folders.flatMap(\.snippets).compactMap(\.id))
        }

        func matches(_ otherDetails: [SnippetFolderDetail]) -> Bool {
            guard details == otherDetails else { return false }
            // Swift String equality permits canonically equivalent spellings. A managed
            // file must preserve the UTF-8 bytes of user-authored titles and content.
            return zip(details, otherDetails).allSatisfy { detail, other in
                detail.folder.title.utf8.elementsEqual(other.folder.title.utf8)
                    && zip(detail.snippets, other.snippets).allSatisfy { entry, otherEntry in
                        entry.title.utf8.elementsEqual(otherEntry.title.utf8)
                            && entry.content.utf8.elementsEqual(otherEntry.content.utf8)
                    }
            }
        }

        static func read(_ bytes: Data) throws -> Snapshot {
            try validateSize(bytes.count)
            let document: ManagedSnippetFile
            do {
                document = try JSONDecoder().decode(ManagedSnippetFile.self, from: bytes)
            } catch {
                throw ManagedSnippetFileError.invalid
            }
            guard document.version == 1 else { throw ManagedSnippetFileError.unsupportedVersion }

            let explicitFolderIDs = document.folders.compactMap(\.id)
            let explicitSnippetIDs = document.folders.flatMap(\.snippets).compactMap(\.id)
            var folderIDs = Set(explicitFolderIDs)
            var snippetIDs = Set(explicitSnippetIDs)
            guard folderIDs.count == explicitFolderIDs.count, snippetIDs.count == explicitSnippetIDs.count else {
                throw ManagedSnippetFileError.duplicateID
            }

            var folderTitles: [String: Int] = [:]
            let details = document.folders.enumerated().map { folderIndex, folder in
                let id = folder.id ?? reserveID(scope: "folder", title: folder.title, occurrences: &folderTitles, used: &folderIDs)

                let model = SnippetFolder(
                    id: SnippetFolder.ID(rawValue: id),
                    title: folder.title,
                    index: folderIndex,
                    isEnabled: folder.enabled ?? true
                )
                var snippetTitles: [String: Int] = [:]
                let snippets = folder.snippets.enumerated().map { snippetIndex, snippet in
                    let snippetID = snippet.id ?? reserveID(
                        scope: id.uuidString, title: snippet.title, occurrences: &snippetTitles, used: &snippetIDs
                    )

                    return Snippet(
                        id: Snippet.ID(rawValue: snippetID),
                        folderID: model.id,
                        title: snippet.title,
                        content: snippet.content,
                        index: snippetIndex,
                        isEnabled: snippet.enabled ?? true
                    )
                }
                return SnippetFolderDetail(folder: model, snippets: snippets)
            }
            return Snapshot(bytes: bytes, document: document, details: details)
        }

        private static func reserveID(
            scope: String, title: String, occurrences: inout [String: Int], used: inout Set<UUID>
        ) -> UUID {
            var occurrence = occurrences[title, default: 0]
            while true {
                let id = stableID(scope: scope, title: title, occurrence: occurrence)
                occurrence += 1
                if used.insert(id).inserted {
                    occurrences[title] = occurrence
                    return id
                }
            }
        }

        private static func stableID(scope: String, title: String, occurrence: Int) -> UUID {
            let key = "\(scope):\(occurrence):\(title)"
            var bytes = Array(SHA256.hash(data: Data(key.utf8)).prefix(16))
            bytes[6] = (bytes[6] & 0x0F) | 0x80
            bytes[8] = (bytes[8] & 0x3F) | 0x80
            return UUID(uuid: (
                bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
            ))
        }
    }

    init(details: [SnippetFolderDetail], folderIDs: Set<UUID>, snippetIDs: Set<UUID>) {
        version = 1
        folders = details.map { detail in
            let folder = detail.folder
            return Folder(
                id: folderIDs.contains(folder.id.rawValue) ? folder.id.rawValue : nil,
                title: folder.title,
                enabled: folder.isEnabled ? nil : false,
                snippets: detail.snippets.map { snippet in
                    Entry(
                        id: snippetIDs.contains(snippet.id.rawValue) ? snippet.id.rawValue : nil,
                        title: snippet.title,
                        content: snippet.content,
                        enabled: snippet.isEnabled ? nil : false
                    )
                }
            )
        }
    }

    func encoded() throws -> Data {
        // Count a lower bound first so oversized in-app edits cannot allocate unbounded encoder output.
        let minimumEntrySize = 25 // Each folder or snippet contains two required fields.
        var minimumSize = 1
        for folder in folders {
            minimumSize += folder.title.utf8.count + minimumEntrySize
            try Self.validateSize(minimumSize)
            for snippet in folder.snippets {
                minimumSize += snippet.title.utf8.count + snippet.content.utf8.count + minimumEntrySize
                try Self.validateSize(minimumSize)
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var bytes = try encoder.encode(self)
        bytes.append(0x0A)
        try Self.validateSize(bytes.count)
        return bytes
    }

    private static func validateSize(_ count: Int) throws {
        guard count <= sizeLimit else { throw ManagedSnippetFileError.tooLarge }
    }

    private static func validateSize(_ size: off_t) throws {
        guard size <= off_t(sizeLimit) else { throw ManagedSnippetFileError.tooLarge }
    }

    struct Fingerprint: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int
        let mode: mode_t
        let owner: uid_t
        let group: gid_t

        init(_ info: stat) throws {
            guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
                throw ManagedSnippetFileError.notRegularFile
            }
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanoseconds = info.st_ctimespec.tv_nsec
            mode = info.st_mode & 0o7777
            owner = info.st_uid
            group = info.st_gid
        }
    }

    static func fingerprint(at url: URL) throws -> Fingerprint {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw ManagedSnippetFileError.unavailable }
        return try Fingerprint(info)
    }

    static func read(at url: URL, ownerControlled: Bool = false) throws -> (bytes: Data, fingerprint: Fingerprint) {
        try withSourceFile(at: url) { file in
            try read(file, at: url, ownerControlled: ownerControlled)
        }
    }

    private static func withSourceFile<T>(at url: URL, perform: (FileHandle) throws -> T) throws -> T {
        // Guard against a link or FIFO being swapped in between the metadata check and open.
        _ = try fingerprint(at: url)
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else {
            if errno == ELOOP { throw ManagedSnippetFileError.notRegularFile }
            throw ManagedSnippetFileError.unavailable
        }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        return try perform(file)
    }

    private static func read(
        _ file: FileHandle, at url: URL, ownerControlled: Bool
    ) throws -> (bytes: Data, fingerprint: Fingerprint) {
        let descriptor = file.fileDescriptor
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw ManagedSnippetFileError.unavailable }
        let before = try Fingerprint(info)
        if ownerControlled {
            guard info.st_uid == geteuid(), info.st_mode & 0o022 == 0,
                  hasNoWriteGrants(descriptor) else {
                throw ManagedSnippetFileError.unsafeDefaultFile
            }
        }
        try validateSize(before.size)
        let bytes: Data
        do {
            bytes = try file.read(upToCount: Int(before.size) + 1) ?? Data()
        } catch {
            throw ManagedSnippetFileError.unavailable
        }
        try validateSize(bytes.count)
        guard fstat(descriptor, &info) == 0 else { throw ManagedSnippetFileError.unavailable }
        guard off_t(bytes.count) == before.size, before == (try Fingerprint(info)), before == (try fingerprint(at: url)) else {
            throw ManagedSnippetFileError.changed
        }
        return (bytes, before)
    }

    static func create(_ bytes: Data, at url: URL) throws {
        try withStagingFile(for: url, bytes: bytes) { stagingURL, _ in
            try FileManager.default.linkItem(at: stagingURL, to: url)
        }
    }

    static func replace(_ bytes: Data, at url: URL, expected: Data, ownerControlled: Bool = false) throws {
        try withStagingFile(for: url, bytes: bytes) { stagingURL, stagingDescriptor in
            try withSourceFile(at: url) { source in
                let current = try read(source, at: url, ownerControlled: ownerControlled)
                guard current.bytes == expected else { throw ManagedSnippetFileError.changed }
                if !ownerControlled {
                    try preserveSecurity(from: source.fileDescriptor, to: stagingDescriptor, current.fingerprint)
                }
                guard try fingerprint(at: url) == current.fingerprint else {
                    throw ManagedSnippetFileError.changed
                }
                // The staging file is on the same volume, so readers see either complete file.
                guard rename(stagingURL.path, url.path) == 0 else { throw ManagedSnippetFileError.cannotWrite }
            }
        }
    }

    private static func preserveSecurity(from source: Int32, to staging: Int32, _ original: Fingerprint) throws {
        // Install any deny entries before widening the staging file's permissions.
        let originalACL = acl_get_fd_np(source, ACL_TYPE_EXTENDED)
        guard originalACL != nil || errno == ENOENT,
              let acl = originalACL ?? acl_init(0) else {
            throw ManagedSnippetFileError.cannotWrite
        }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        var info = stat()
        guard acl_set_fd_np(staging, acl, ACL_TYPE_EXTENDED) == 0,
              fstat(staging, &info) == 0 else { throw ManagedSnippetFileError.cannotWrite }
        if info.st_uid != original.owner || info.st_gid != original.group {
            guard fchown(staging, original.owner, original.group) == 0 else {
                throw ManagedSnippetFileError.cannotWrite
            }
        }
        guard fchmod(staging, original.mode) == 0,
              fstat(staging, &info) == 0,
              info.st_uid == original.owner, info.st_gid == original.group,
              info.st_mode & 0o7777 == original.mode else {
            throw ManagedSnippetFileError.cannotWrite
        }
    }

    static func isOwnerControlledDirectory(at url: URL, newlyCreated: Bool = false) -> Bool {
        let descriptor = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else {
            return false
        }
        if newlyCreated {
            guard clearACL(descriptor), fchmod(descriptor, 0o700) == 0 else { return false }
        }
        guard hasNoWriteGrants(descriptor) else { return false }
        var current = stat()
        return lstat(url.path, &current) == 0 && current.st_dev == info.st_dev && current.st_ino == info.st_ino
    }

    private static func clearACL(_ descriptor: Int32) -> Bool {
        guard let acl = acl_init(0) else { return false }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        return acl_set_fd_np(descriptor, acl, ACL_TYPE_EXTENDED) == 0
    }

    private static func hasNoWriteGrants(_ descriptor: Int32) -> Bool {
        guard let acl = acl_get_fd_np(descriptor, ACL_TYPE_EXTENDED) else { return errno == ENOENT }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        let writePermissions = [
            ACL_WRITE_DATA, ACL_APPEND_DATA, ACL_DELETE, ACL_DELETE_CHILD, ACL_WRITE_ATTRIBUTES,
            ACL_WRITE_EXTATTRIBUTES, ACL_WRITE_SECURITY, ACL_CHANGE_OWNER
        ]
        var entry: acl_entry_t?
        var entryID = Int32(ACL_FIRST_ENTRY.rawValue)
        while acl_get_entry(acl, entryID, &entry) == 0 {
            entryID = Int32(ACL_NEXT_ENTRY.rawValue)
            guard let entry else { return false }
            var tag = ACL_UNDEFINED_TAG
            guard acl_get_tag_type(entry, &tag) == 0 else { return false }
            if tag == ACL_EXTENDED_ALLOW {
                var flags: acl_flagset_t?
                guard acl_get_flagset_np(UnsafeMutableRawPointer(entry), &flags) == 0, let flags else { return false }
                let inheritsOnly = acl_get_flag_np(flags, ACL_ENTRY_ONLY_INHERIT)
                guard inheritsOnly >= 0 else { return false }
                if inheritsOnly == 0 {
                    var permissions: acl_permset_t?
                    guard acl_get_permset(entry, &permissions) == 0, let permissions,
                          writePermissions.allSatisfy({ acl_get_perm_np(permissions, $0) == 0 }) else {
                        return false
                    }
                }
            }
        }
        // Darwin reports EINVAL once the last entry of a valid ACL has been visited.
        return errno == EINVAL
    }

    private static func withStagingFile(
        for url: URL, bytes: Data, perform: (URL, Int32) throws -> Void
    ) throws {
        try validateSize(bytes.count)
        let directory = url.deletingLastPathComponent()
            .appendingPathComponent(".clipy-snippets-\(UUID().uuidString)")
        guard mkdir(directory.path, 0o700) == 0 else { throw ManagedSnippetFileError.cannotWrite }
        defer { _ = rmdir(directory.path) }
        // Remove inherited grants before any staging file exists.
        guard isOwnerControlledDirectory(at: directory, newlyCreated: true) else {
            throw ManagedSnippetFileError.cannotWrite
        }
        let stagingURL = directory.appendingPathComponent("snippets")
        let descriptor = open(stagingURL.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else { throw ManagedSnippetFileError.cannotWrite }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer {
            try? file.close()
            try? FileManager.default.removeItem(at: stagingURL)
        }
        do {
            guard fchmod(descriptor, 0o600) == 0 else { throw ManagedSnippetFileError.cannotWrite }
            try file.write(contentsOf: bytes)
            try perform(stagingURL, descriptor)
        } catch let error as ManagedSnippetFileError {
            throw error
        } catch {
            throw ManagedSnippetFileError.cannotWrite
        }
    }
}
