// 
//  SnippetRepository.swift
//
//  Clipy
//  GitHub: https://github.com/clipy
//  HP: https://clipy-app.com
// 
//  Created by Shunsuke Furubayashi on 2026/05/23.
// 
//  Copyright © 2015-2026 Clipy Project.
//

import Combine
import Darwin
import Dependencies
import Foundation
import SQLiteData

protocol SnippetRepositoryProtocol {
    var managedFileURL: URL? { get }
    var managedFileError: String? { get }
    func prepareDefaultSnippetFile()
    func createManagedFile(at url: URL) throws
    func openManagedFile(at url: URL) throws
    func ensureManagedFolderID(_ id: SnippetFolder.ID) throws

    func observeFolderDetails() -> AnyPublisher<[SnippetFolderDetail], Never>
    func fetchFolderDetails() -> [SnippetFolderDetail]
    func fetchFolderDetail(id: SnippetFolder.ID) -> SnippetFolderDetail?

    func insertFolder() -> SnippetFolder?
    func insertFolders(_ folders: [(title: String, snippets: [(title: String, content: String)])]) -> [SnippetFolderDetail]?
    func updateFolderTitle(_ id: SnippetFolder.ID, title: String)
    func updateFolderIsEnabled(_ id: SnippetFolder.ID, isEnabled: Bool)
    func updateFolderIndexes(_ folderIDs: [SnippetFolder.ID])
    func deleteFolder(_ id: SnippetFolder.ID)

    func fetchSnippet(id: Snippet.ID) -> Snippet?
    func insertSnippet(to id: SnippetFolder.ID) -> Snippet?
    func updateSnippetTitle(_ id: Snippet.ID, title: String)
    func updateSnippetContent(_ id: Snippet.ID, content: String)
    func updateSnippetIsEnabled(_ id: Snippet.ID, isEnabled: Bool)
    func updateSnippetIndexes(_ snippetIDs: [Snippet.ID])
    func moveSnippet(_ id: Snippet.ID, to folderID: SnippetFolder.ID, snippetIDs: [Snippet.ID])
    func deleteSnippet(_ id: Snippet.ID)
}

final class SnippetRepository: SnippetRepositoryProtocol {
    fileprivate static let managedPathKey = "managedSnippetFilePath"
    private static let defaultFileKey = "managedSnippetFileUsesDefaultLocation"
    private let managedLock = NSLock()
    private let defaults: UserDefaults?
    private var fileURL: URL?
    private var usesDefaultLocation = false
    private var fileError: String?
    private var snapshot: ManagedSnippetFile.Snapshot?
    private var observedFile: ManagedSnippetFile.Fingerprint?
    private var invalidFile: (fingerprint: ManagedSnippetFile.Fingerprint, message: String)?
    private var monitor: DispatchSourceTimer?

    init(defaults: UserDefaults? = nil, monitorsFile: Bool = true) {
        self.defaults = defaults
        if let path = defaults?.string(forKey: Self.managedPathKey) {
            fileURL = URL(fileURLWithPath: path)
            usesDefaultLocation = defaults?.bool(forKey: Self.defaultFileKey) ?? false
            reloadManagedFileIfNeeded()
        }
        if monitorsFile, defaults != nil {
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now() + .seconds(1), repeating: .seconds(1), leeway: .milliseconds(100))
            timer.setEventHandler { [weak self] in self?.reloadManagedFileIfNeeded() }
            timer.resume()
            monitor = timer
        }
    }

    deinit {
        monitor?.cancel()
    }

    var managedFileURL: URL? {
        managedLock.withLock { fileURL }
    }

    var managedFileError: String? {
        managedLock.withLock { fileError }
    }

    @Dependency(\.defaultDatabase)
    private var database

    @FetchAll(SnippetFolder.all.order(by: \.index))
    private var folders
    @FetchAll(Snippet.all.order(by: \.index))
    private var snippets

    func observeFolderDetails() -> AnyPublisher<[SnippetFolderDetail], Never> {
        Publishers.CombineLatest(_folders.publisher, _snippets.publisher)
            .map { Self.folderDetails(folders: $0, snippets: $1) }
            .eraseToAnyPublisher()
    }

    func fetchFolderDetails() -> [SnippetFolderDetail] {
        withErrorReporting {
            try database.read { database in
                try Self.fetchFolderDetails(database)
            }
        } ?? []
    }

    func fetchFolderDetail(id: SnippetFolder.ID) -> SnippetFolderDetail? {
        withErrorReporting {
            try database.read { database in
                guard let folder = try SnippetFolder.find(id).fetchOne(database) else {
                    return nil
                }
                let snippets = try Snippet.where { $0.folderID.eq(id) }.order(by: \.index).fetchAll(database)
                return SnippetFolderDetail(folder: folder, snippets: snippets)
            }
        }
    }

    func insertFolder() -> SnippetFolder? {
        withErrorReporting {
            return try writeSnippets(fallback: nil) { database in
                let lastIndex = try SnippetFolder.order { $0.index.desc() }
                    .select { $0.index }
                    .fetchOne(database) ?? -1
                let folder = SnippetFolder.Draft(
                    title: "untitled folder",
                    index: lastIndex + 1,
                    isEnabled: true
                )
                return try SnippetFolder.insert { folder }.returning(\.self).fetchOne(database)
            }
        }
    }

    func insertFolders(_ folders: [(title: String, snippets: [(title: String, content: String)])]) -> [SnippetFolderDetail]? {
        withErrorReporting {
            try writeSnippets(fallback: nil) { database in
                let lastIndex = try SnippetFolder.order { $0.index.desc() }
                    .select { $0.index }
                    .fetchOne(database) ?? -1
                var details = [SnippetFolderDetail]()
                try folders.enumerated().forEach { index, folders in
                    let folder = SnippetFolder.Draft(
                        title: folders.title,
                        index: lastIndex + index + 1,
                        isEnabled: true
                    )
                    guard let insertedFolder = try SnippetFolder.insert(values: { folder }).returning(\.self).fetchOne(database) else {
                        return
                    }
                    let snippets = folders.snippets.enumerated().map { snippetIndex, snippet in
                        Snippet.Draft(
                            folderID: insertedFolder.id,
                            title: snippet.title,
                            content: snippet.content,
                            index: snippetIndex,
                            isEnabled: true
                        )
                    }
                    let insertedSnippets = try Snippet.insert { snippets }.returning(\.self).fetchAll(database)
                    details.append(SnippetFolderDetail(folder: insertedFolder, snippets: insertedSnippets))
                }
                return details
            }
        }
    }

    func updateFolderTitle(_ id: SnippetFolder.ID, title: String) {
        withErrorReporting {
            try writeSnippets { database in
                try SnippetFolder.where { $0.id.eq(id) }
                    .update { $0.title = title }
                    .execute(database)
            }
        }
    }

    func updateFolderIsEnabled(_ id: SnippetFolder.ID, isEnabled: Bool) {
        withErrorReporting {
            try writeSnippets { database in
                try SnippetFolder.where { $0.id.eq(id) }
                    .update { $0.isEnabled = isEnabled }
                    .execute(database)
            }
        }
    }

    func updateFolderIndexes(_ folderIDs: [SnippetFolder.ID]) {
        withErrorReporting {
            try writeSnippets { database in
                try folderIDs.enumerated().forEach { index, folderID in
                    try SnippetFolder.where { $0.id.eq(folderID) }
                        .update { $0.index = index }
                        .execute(database)
                }
            }
        }
    }

    func deleteFolder(_ id: SnippetFolder.ID) {
        withErrorReporting {
            try writeSnippets { database in
                try SnippetFolder.delete().where { $0.id.eq(id) }.execute(database)
            }
        }
    }

    func fetchSnippet(id: Snippet.ID) -> Snippet? {
        withErrorReporting {
            try database.read { database in
                try Snippet.find(id).fetchOne(database)
            }
        }
    }

    func insertSnippet(to id: SnippetFolder.ID) -> Snippet? {
        withErrorReporting {
            return try writeSnippets(fallback: nil) { database in
                let lastIndex = try Snippet.where { $0.folderID.eq(id) }
                    .order { $0.index.desc() }
                    .select { $0.index }
                    .fetchOne(database) ?? -1
                let snippet = Snippet.Draft(
                    folderID: id,
                    title: "untitled snippet",
                    content: "",
                    index: lastIndex + 1,
                    isEnabled: true
                )
                // On macOS 13, fetchOne caused snippet insertion to fail with "Transaction was aborted".
                // Use fetchAll to consume the RETURNING result completely before committing.
                // https://github.com/Clipy/Clipy/issues/660
                return try Snippet.insert { snippet }.returning(\.self).fetchAll(database).first
            }
        }
    }

    func updateSnippetTitle(_ id: Snippet.ID, title: String) {
        withErrorReporting {
            try writeSnippets { database in
                try Snippet.where { $0.id.eq(id) }
                    .update { $0.title = title }
                    .execute(database)
            }
        }
    }

    func updateSnippetContent(_ id: Snippet.ID, content: String) {
        withErrorReporting {
            try writeSnippets { database in
                try Snippet.where { $0.id.eq(id) }
                    .update { $0.content = content }
                    .execute(database)
            }
        }
    }

    func updateSnippetIsEnabled(_ id: Snippet.ID, isEnabled: Bool) {
        withErrorReporting {
            try writeSnippets { database in
                try Snippet.where { $0.id.eq(id) }
                    .update { $0.isEnabled = isEnabled }
                    .execute(database)
            }
        }
    }

    func updateSnippetIndexes(_ snippetIDs: [Snippet.ID]) {
        withErrorReporting {
            try writeSnippets { database in
                try snippetIDs.enumerated().forEach { index, snippetID in
                    try Snippet.where { $0.id.eq(snippetID) }
                        .update { $0.index = index }
                        .execute(database)
                }
            }
        }
    }

    func moveSnippet(_ id: Snippet.ID, to folderID: SnippetFolder.ID, snippetIDs: [Snippet.ID]) {
        withErrorReporting {
            try writeSnippets { database in
                try Snippet.where { $0.id.eq(id) }
                    .update { $0.folderID = folderID }
                    .execute(database)
                try snippetIDs.enumerated().forEach { index, snippetID in
                    try Snippet.where { $0.id.eq(snippetID) }
                        .update { $0.index = index }
                        .execute(database)
                }
            }
        }
    }

    func deleteSnippet(_ id: Snippet.ID) {
        withErrorReporting {
            try writeSnippets { database in
                try Snippet.delete().where { $0.id.eq(id) }.execute(database)
            }
        }
    }
}

extension SnippetRepository {
    func prepareDefaultSnippetFile() {
        prepareDefaultSnippetFile(in: FileManager.default.homeDirectoryForCurrentUser)
    }

    func prepareDefaultSnippetFile(in home: URL) {
        guard let defaults else { return }
        let shouldReload = managedLock.withLock {
            guard fileURL == nil, defaults.object(forKey: Self.managedPathKey) == nil else { return false }

            let trustedHome = home.resolvingSymlinksInPath().standardizedFileURL
            let directory = trustedHome.appendingPathComponent(".clipy", isDirectory: true)
            let url = directory.appendingPathComponent("snippets.json")
            do {
                try Self.validatePrivateDirectory(at: trustedHome)
                let createdDirectory = mkdir(directory.path, 0o700) == 0
                if !createdDirectory, errno != EEXIST { throw DefaultDirectoryError.unsafe }
                try Self.validatePrivateDirectory(at: directory, newlyCreated: createdDirectory)
                var info = stat()
                if lstat(url.path, &info) == 0 {
                    // Remember the path even when the file needs repair. A later reload
                    // can adopt valid data without risking the existing SQLite cache.
                    associate(url, snapshot: nil, usesDefaultLocation: true)
                    return true
                }
                guard errno == ENOENT else { throw ManagedSnippetFileError.unavailable }
                try BundledDevelopmentGlossary().install(defaults: defaults)
                do {
                    try createManagedFileLocked(at: url, usesDefaultLocation: true)
                } catch {
                    // Another process can create the default file after the initial check.
                    guard lstat(url.path, &info) == 0 else { throw error }
                    associate(url, snapshot: nil, usesDefaultLocation: true)
                    return true
                }
            } catch {
                fileError = error.localizedDescription
            }
            return false
        }
        if shouldReload { reloadManagedFileIfNeeded() }
        postManagedNotification(.managedSnippetFileStatusChanged)
    }

    func createManagedFile(at url: URL) throws {
        try managedLock.withLock {
            try createManagedFileLocked(at: url.standardizedFileURL)
        }
        postManagedNotification(.managedSnippetFileStatusChanged)
    }

    func openManagedFile(at url: URL) throws {
        let url = url.resolvingSymlinksInPath().standardizedFileURL
        try managedLock.withLock {
            let file = try ManagedSnippetFile.read(at: url)
            let snapshot = try ManagedSnippetFile.Snapshot.read(file.bytes)
            try replaceSnippetCache(with: snapshot.details)
            associate(url, snapshot: snapshot)
            observedFile = file.fingerprint
        }
        postManagedNotification(.managedSnippetFileDidReload)
        postManagedNotification(.managedSnippetFileStatusChanged)
    }

    func ensureManagedFolderID(_ id: SnippetFolder.ID) throws {
        do {
            try managedLock.withLock {
                guard let url = fileURL else { return }
                guard let snapshot else { throw ManagedSnippetFileError.unavailable }
                try validateManagedFileParent(at: url)
                // Verify even when the ID is already in the file, in case the folder just changed.
                guard try ManagedSnippetFile.read(at: url, ownerControlled: usesDefaultLocation).bytes == snapshot.bytes else {
                    throw ManagedSnippetFileError.changed
                }
                guard snapshot.details.contains(where: { $0.folder.id == id }) else {
                    throw ManagedSnippetFileError.changed
                }
                guard !snapshot.folderIDs.contains(id.rawValue) else { return }
                self.snapshot = try save(
                    snapshot.details,
                    folderIDs: snapshot.folderIDs.union([id.rawValue]),
                    snippetIDs: snapshot.snippetIDs,
                    at: url,
                    expected: snapshot.bytes
                )
            }
        } catch {
            reloadManagedFileIfNeeded()
            throw error
        }
    }

    func reloadManagedFileIfNeeded() {
        let result = managedLock.withLock {
            guard let fileURL else { return (reloaded: false, statusChanged: false) }
            let previousError = fileError
            do {
                try validateManagedFileParent(at: fileURL)
                let fingerprint = try ManagedSnippetFile.fingerprint(at: fileURL)
                if let invalidFile, fingerprint == invalidFile.fingerprint {
                    fileError = invalidFile.message
                    return (reloaded: false, statusChanged: fileError != previousError)
                }
                invalidFile = nil
                var reloaded = false
                if fingerprint != observedFile {
                    do {
                        let file = try ManagedSnippetFile.read(at: fileURL, ownerControlled: usesDefaultLocation)
                        if file.bytes != snapshot?.bytes {
                            let newSnapshot = try ManagedSnippetFile.Snapshot.read(file.bytes)
                            if snapshot?.matches(newSnapshot.details) != true {
                                try replaceSnippetCache(with: newSnapshot.details)
                                reloaded = true
                            }
                            snapshot = newSnapshot
                        }
                        observedFile = file.fingerprint
                        if usesDefaultLocation {
                            defaults?.set(true, forKey: BundledDevelopmentGlossary.installedKey)
                        }
                    } catch let error as ManagedSnippetFileError where error.canCacheForUnchangedFile {
                        if (try? ManagedSnippetFile.fingerprint(at: fileURL)) == fingerprint {
                            invalidFile = (fingerprint, error.localizedDescription)
                        }
                        throw error
                    }
                }
                fileError = nil
                return (reloaded: reloaded, statusChanged: previousError != nil)
            } catch {
                fileError = error.localizedDescription
                return (reloaded: false, statusChanged: fileError != previousError)
            }
        }
        if result.reloaded { postManagedNotification(.managedSnippetFileDidReload) }
        if result.statusChanged { postManagedNotification(.managedSnippetFileStatusChanged) }
    }
}

private extension SnippetRepository {
    static func insertFolderDetails(_ details: [SnippetFolderDetail], into database: Database) throws {
        for detail in details {
            try SnippetFolder.insert { detail.folder }.execute(database)
            for snippet in detail.snippets {
                try Snippet.insert { snippet }.execute(database)
            }
        }
    }

    struct ManagedWriteFailure: Error {
        let cause: Error
    }

    enum DefaultDirectoryError: LocalizedError {
        case unsafe

        var errorDescription: String? {
            String(localized: "Clipy could not use the default folder ~/.clipy. It must be a real directory owned by you and writable only by you.")
        }
    }

    static func validatePrivateDirectory(at url: URL, newlyCreated: Bool = false) throws {
        guard ManagedSnippetFile.isOwnerControlledDirectory(at: url, newlyCreated: newlyCreated) else {
            throw DefaultDirectoryError.unsafe
        }
    }

    func validateManagedFileParent(at url: URL) throws {
        if usesDefaultLocation {
            try Self.validatePrivateDirectory(at: url.deletingLastPathComponent().deletingLastPathComponent())
            try Self.validatePrivateDirectory(at: url.deletingLastPathComponent())
        }
    }

    func createManagedFileLocked(at url: URL, usesDefaultLocation: Bool = false) throws {
        let details = try database.read { try Self.fetchFolderDetails($0) }
        let document = ManagedSnippetFile(
            details: details,
            folderIDs: Set(details.map(\.folder.id.rawValue)),
            snippetIDs: []
        )
        let bytes = try document.encoded()
        _ = try ManagedSnippetFile.Snapshot.read(bytes)
        if usesDefaultLocation {
            try Self.validatePrivateDirectory(at: url.deletingLastPathComponent())
        }
        try ManagedSnippetFile.create(bytes, at: url)
        associate(url, snapshot: .init(bytes: bytes, document: document, details: details), usesDefaultLocation: usesDefaultLocation)
    }

    func associate(_ url: URL, snapshot: ManagedSnippetFile.Snapshot?, usesDefaultLocation: Bool = false) {
        fileURL = url
        self.usesDefaultLocation = usesDefaultLocation
        self.snapshot = snapshot
        observedFile = nil
        invalidFile = nil
        fileError = nil
        defaults?.set(usesDefaultLocation, forKey: Self.defaultFileKey)
        defaults?.set(url.path, forKey: Self.managedPathKey)
    }

    func replaceSnippetCache(with details: [SnippetFolderDetail]) throws {
        try database.write { database in
            try Snippet.delete().execute(database)
            try SnippetFolder.delete().execute(database)
            try Self.insertFolderDetails(details, into: database)
        }
    }

    func writeSnippets(_ change: (Database) throws -> Void) throws {
        try writeSnippets(fallback: (), change)
    }

    func writeSnippets<T>(fallback: T, _ change: (Database) throws -> T) throws -> T {
        do {
            return try managedLock.withLock {
                guard let url = fileURL else { return try database.write { try change($0) } }
                var savedSnapshot: ManagedSnippetFile.Snapshot?
                do {
                    guard let snapshot else { throw ManagedSnippetFileError.unavailable }
                    try validateManagedFileParent(at: url)
                    guard try ManagedSnippetFile.read(at: url, ownerControlled: usesDefaultLocation).bytes == snapshot.bytes else {
                        throw ManagedSnippetFileError.changed
                    }
                    let result = try database.write { database in
                        let result = try change(database)
                        let details = try Self.fetchFolderDetails(database)
                        if !snapshot.matches(details) {
                            savedSnapshot = try save(
                                details,
                                folderIDs: snapshot.folderIDs,
                                snippetIDs: snapshot.snippetIDs,
                                at: url,
                                expected: snapshot.bytes
                            )
                        }
                        return result
                    }
                    if let savedSnapshot { self.snapshot = savedSnapshot }
                    return result
                } catch {
                    // If SQLite failed to commit after the file was saved, retry from the file
                    // before allowing any further edits.
                    if savedSnapshot != nil {
                        self.snapshot = nil
                        observedFile = nil
                    }
                    throw ManagedWriteFailure(cause: error)
                }
            }
        } catch let failure as ManagedWriteFailure {
            postManagedNotification(.managedSnippetWriteFailed, message: failure.cause.localizedDescription)
            reloadManagedFileIfNeeded()
            return fallback
        }
    }

    func save(
        _ details: [SnippetFolderDetail],
        folderIDs: Set<UUID>,
        snippetIDs: Set<UUID>,
        at url: URL,
        expected: Data
    ) throws -> ManagedSnippetFile.Snapshot {
        let document = ManagedSnippetFile(details: details, folderIDs: folderIDs, snippetIDs: snippetIDs)
        let bytes = try document.encoded()
        _ = try ManagedSnippetFile.Snapshot.read(bytes)
        try validateManagedFileParent(at: url)
        try ManagedSnippetFile.replace(bytes, at: url, expected: expected, ownerControlled: usesDefaultLocation)
        return .init(bytes: bytes, document: document, details: details)
    }

    func postManagedNotification(_ name: Notification.Name, message: String? = nil) {
        let post = {
            NotificationCenter.default.post(name: name, object: self, userInfo: message.map { ["message": $0] })
        }
        if Thread.isMainThread {
            post()
        } else {
            DispatchQueue.main.async(execute: post)
        }
    }

    static func fetchFolderDetails(_ database: Database) throws -> [SnippetFolderDetail] {
        let folders = try SnippetFolder.all.order(by: \.index).fetchAll(database)
        let snippets = try Snippet.all.order(by: \.index).fetchAll(database)
        return folderDetails(folders: folders, snippets: snippets)
    }

    static func folderDetails(folders: [SnippetFolder], snippets: [Snippet]) -> [SnippetFolderDetail] {
        let snippetsByFolderID = Dictionary(grouping: snippets, by: \.folderID)
        return folders.map { folder in
            SnippetFolderDetail(
                folder: folder,
                snippets: snippetsByFolderID[folder.id] ?? []
            )
        }
    }
}

extension DependencyValues {
    var snippetRepository: SnippetRepositoryProtocol {
        get { self[SnippetRepositoryKey.self] }
        set { self[SnippetRepositoryKey.self] = newValue }
    }

    private enum SnippetRepositoryKey: DependencyKey {
        static let liveValue: any SnippetRepositoryProtocol = SnippetRepository(defaults: .standard)
    }
}

struct BundledDevelopmentGlossary {
    static let installedKey = "installedBundledDevelopmentGlossary"

    @Dependency(\.defaultDatabase)
    private var database

    func install(defaults: UserDefaults = .standard, load: () throws -> Data = Self.loadResource) throws {
        guard !defaults.bool(forKey: Self.installedKey) else { return }
        if defaults.object(forKey: SnippetRepository.managedPathKey) != nil {
            defaults.set(true, forKey: Self.installedKey)
            return
        }

        try database.write { database in
            guard try SnippetFolder.all.fetchOne(database) == nil else { return }
            let snapshot = try ManagedSnippetFile.Snapshot.read(load())
            guard !snapshot.details.isEmpty else { throw ManagedSnippetFileError.invalid }
            try SnippetRepository.insertFolderDetails(snapshot.details, into: database)
        }
        defaults.set(true, forKey: Self.installedKey)
    }

    private static func loadResource() throws -> Data {
        guard let url = Bundle.main.url(forResource: "DevelopmentGlossary", withExtension: "json") else {
            throw CocoaError(.fileNoSuchFile)
        }
        return try Data(contentsOf: url)
    }
}
