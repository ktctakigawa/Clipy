import AppKit
import Combine
import CryptoKit
import Dependencies
import GRDB
import Security
import SQLiteData

enum PrivateClipboardError: Error {
    case unavailable
    case keyUnavailable
    case invalidRecord
    case cleanupPending
    case notFound
    case invalidInput
}

struct PrivateClipboardKey {
    let load: (_ mayCreate: Bool) throws -> SymmetricKey

    static var keychain: Self {
        Self { mayCreate in
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "com.clipy-app.Clipy") + ".private-clipboard",
                kSecAttrAccount as String: "encryption-v1",
                kSecAttrSynchronizable as String: false,
                kSecUseDataProtectionKeychain as String: false
            ]
            func existingKey(_ query: [String: Any]) throws -> SymmetricKey? {
                var request = query
                request[kSecReturnData as String] = true
                request[kSecMatchLimit as String] = kSecMatchLimitOne
                var result: CFTypeRef?
                let status = SecItemCopyMatching(request as CFDictionary, &result)
                if status == errSecItemNotFound { return nil }
                guard status == errSecSuccess, let bytes = result as? Data, bytes.count == 32 else {
                    throw PrivateClipboardError.keyUnavailable
                }
                return SymmetricKey(data: bytes)
            }

            if let key = try existingKey(query) { return key }
            guard mayCreate else { throw PrivateClipboardError.keyUnavailable }
            let key = SymmetricKey(size: .bits256)
            let generatedBytes = key.withUnsafeBytes { Data($0) }
            var item = query
            item[kSecValueData as String] = generatedBytes
            let status = SecItemAdd(item as CFDictionary, nil)
            if status == errSecDuplicateItem, let existing = try existingKey(query) { return existing }
            guard status == errSecSuccess, let reloaded = try existingKey(query),
                  reloaded.withUnsafeBytes({ Data($0) == generatedBytes }) else {
                throw PrivateClipboardError.keyUnavailable
            }
            return reloaded
        }
    }
}

struct PrivateClipboardCipher {
    enum Kind: String, CaseIterable {
        case history, savedTab, savedItem, privateSnippet
    }

    enum Field: String {
        case display, original, thumbnail
    }

    private let encryptionKey: SymmetricKey
    private let identifierKey: SymmetricKey
    private static let version = "clipy.private-clipboard.v1"

    init(key: SymmetricKey) throws {
        guard key.bitCount == 256 else { throw PrivateClipboardError.keyUnavailable }
        encryptionKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: key, info: Data((Self.version + "|encryption").utf8), outputByteCount: 32
        )
        identifierKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: key, info: Data((Self.version + "|identifier").utf8), outputByteCount: 32
        )
    }

    func historyStorageID(_ id: PasteboardHistory.ID) -> String {
        let message = Data((Self.version + "|history-id|" + id.rawValue).utf8)
        return HMAC<SHA256>.authenticationCode(for: message, using: identifierKey)
            .map { String(format: "%02x", $0) }.joined()
    }

    func verifier() throws -> Data {
        try seal(Data("clipboard-key".utf8), context: "key-verifier")
    }

    func verify(_ ciphertext: Data) throws {
        guard try open(ciphertext, context: "key-verifier") == Data("clipboard-key".utf8) else {
            throw PrivateClipboardError.invalidRecord
        }
    }

    func encode<Value: Encodable>(_ value: Value, at record: PrivateClipboardRecord, field: Field) throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try seal(encoder.encode(value), context: record.context(for: field))
    }

    func decode<Value: Decodable>(_ type: Value.Type, from row: Row, at record: PrivateClipboardRecord, field: Field) throws -> Value {
        let value: DatabaseValue = row[field.rawValue]
        guard case let .blob(bytes) = value.storage else { throw PrivateClipboardError.invalidRecord }
        let plaintext = try open(bytes, context: record.context(for: field))
        return try PropertyListDecoder().decode(type, from: plaintext)
    }

    private func seal(_ plaintext: Data, context: String) throws -> Data {
        let box = try AES.GCM.seal(plaintext, using: encryptionKey, authenticating: Data((Self.version + "|" + context).utf8))
        guard let combined = box.combined else { throw PrivateClipboardError.invalidRecord }
        return combined
    }

    private func open(_ ciphertext: Data, context: String) throws -> Data {
        try AES.GCM.open(AES.GCM.SealedBox(combined: ciphertext), using: encryptionKey, authenticating: Data((Self.version + "|" + context).utf8))
    }
}

final class PrivateClipboardStore: @unchecked Sendable {
    enum Status: Equatable {
        case ready, keyUnavailable, protectionFailed, cleanupPending

        var message: String? {
            switch self {
            case .ready: nil
            case .keyUnavailable: String(localized: "Private clipboard locked. The Keychain key could not be accessed.")
            case .protectionFailed: String(localized: "Private clipboard locked. Its data could not be verified.")
            case .cleanupPending: String(localized: "Private clipboard locked. Restart Clipy to retry removing legacy data.")
            }
        }
    }

    let changes = CurrentValueSubject<Void, Never>(())
    private let lock = NSRecursiveLock()
    private let database: (any DatabaseWriter)?
    private let cipher: PrivateClipboardCipher?
    private var currentStatus: Status

    var status: Status {
        lock.withLock { currentStatus }
    }

    fileprivate init(database: (any DatabaseWriter)? = nil, cipher: PrivateClipboardCipher? = nil, status: Status) {
        self.database = database
        self.cipher = cipher
        self.currentStatus = status
    }

    static func open(database: any DatabaseWriter, key: PrivateClipboardKey) -> PrivateClipboardStore {
        do {
            let cipher = try database.write { connection in
                try prepare(connection, key: key)
            }
            do {
                try finishCleanup(database)
            } catch {
                return Self(status: .cleanupPending)
            }
            return Self(database: database, cipher: cipher, status: .ready)
        } catch PrivateClipboardError.keyUnavailable {
            return Self(status: .keyUnavailable)
        } catch {
            return Self(status: .protectionFailed)
        }
    }

    func failProtection() {
        let changed = lock.withLock {
            guard currentStatus == .ready else { return false }
            currentStatus = .protectionFailed
            return true
        }
        if changed { changes.send(()) }
    }

    func read<Result>(_ operation: (Database, PrivateClipboardCipher) throws -> Result) throws -> Result {
        try perform { database, cipher in
            try database.read { connection in
                try Self.verifyDatabase(connection, cipher: cipher)
                return try operation(connection, cipher)
            }
        }
    }

    func write<Result>(_ operation: (Database, PrivateClipboardCipher) throws -> Result) throws -> Result {
        let (result, changed) = try perform { database, cipher in
            try database.write { connection in
                try Self.verifyDatabase(connection, cipher: cipher)
                let previousChanges = connection.totalChangesCount
                let result = try operation(connection, cipher)
                return (result, connection.totalChangesCount != previousChanges)
            }
        }
        if changed { changes.send(()) }
        return result
    }

    private func perform<Result>(_ operation: (any DatabaseWriter, PrivateClipboardCipher) throws -> Result) throws -> Result {
        lock.lock()
        guard currentStatus == .ready, let database, let cipher else {
            lock.unlock()
            throw PrivateClipboardError.unavailable
        }
        do {
            let result = try operation(database, cipher)
            lock.unlock()
            return result
        } catch {
            switch error {
            case PrivateClipboardError.notFound, PrivateClipboardError.invalidInput:
                lock.unlock()
            default:
                currentStatus = .protectionFailed
                lock.unlock()
                changes.send(())
            }
            throw error
        }
    }

    private static func prepare(_ connection: Database, key: PrivateClipboardKey) throws -> PrivateClipboardCipher {
        try connection.execute(sql: "PRAGMA secure_delete = ON")
        let stateExists = try connection.tableExists("privateClipboardState")
        let recordsExist = try connection.tableExists("privateClipboardRecords")
        guard stateExists == recordsExist else { throw PrivateClipboardError.invalidRecord }

        guard try stateExists || connection.tableExists("pasteboardHistories") else { throw PrivateClipboardError.invalidRecord }
        let cipher = try PrivateClipboardCipher(key: key.load(!stateExists))
        if stateExists {
            try verifyDatabase(connection, cipher: cipher)
            let legacyTables = try Bool.fetchOne(
                connection, sql: "SELECT EXISTS (SELECT 1 FROM sqlite_schema WHERE name GLOB 'pasteboardHistor*')"
            )
            guard legacyTables == false else { throw PrivateClipboardError.invalidRecord }
            try verifyRecords(connection, cipher: cipher)
            return cipher
        }

        try connection.execute(sql: """
            CREATE TABLE privateClipboardState (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                verifier BLOB NOT NULL,
                cleanupPending INTEGER NOT NULL
            ) STRICT;
            CREATE TABLE privateClipboardRecords (
                kind TEXT NOT NULL CHECK (kind IN ('history', 'savedTab', 'savedItem', 'privateSnippet')),
                id TEXT NOT NULL,
                parentID TEXT NOT NULL,
                display BLOB NOT NULL,
                original BLOB,
                thumbnail BLOB,
                PRIMARY KEY (kind, id),
                CHECK ((kind = 'savedItem') = (parentID != '')),
                CHECK ((kind != 'savedTab') = (original IS NOT NULL)),
                CHECK (kind IN ('history', 'savedItem') OR thumbnail IS NULL)
            ) STRICT;
            CREATE INDEX privateClipboardRecordsParent ON privateClipboardRecords (kind, parentID);
            """)
        try connection.execute(sql: "INSERT INTO privateClipboardState VALUES (1, ?, 1)", arguments: [try cipher.verifier()])
        try migrateLegacyHistories(connection, cipher: cipher)
        try connection.execute(sql: """
            DROP TRIGGER insert_pasteboardHistories_into_pasteboardHistorySearches;
            DROP TRIGGER update_pasteboardHistories_in_pasteboardHistorySearches;
            DROP TRIGGER delete_pasteboardHistories_from_pasteboardHistorySearches;
            DROP TABLE pasteboardHistorySearches;
            DROP TABLE pasteboardHistoryThumbnailAssets;
            DROP TABLE pasteboardHistoryAssets;
            DROP TABLE pasteboardHistories;
            """)
        return cipher
    }

    private static func verifyDatabase(_ connection: Database, cipher: PrivateClipboardCipher) throws {
        let verifier = try Data.fetchOne(connection, sql: "SELECT verifier FROM privateClipboardState WHERE id = 1")
        guard let verifier else { throw PrivateClipboardError.invalidRecord }
        try cipher.verify(verifier)
    }

    private static func finishCleanup(_ database: any DatabaseWriter) throws {
        try database.writeWithoutTransaction { connection in
            guard try Bool.fetchOne(connection, sql: "SELECT cleanupPending FROM privateClipboardState WHERE id = 1") == true else { return }
            try checkpoint(connection)
            try connection.execute(sql: "VACUUM")
            try checkpoint(connection)
            try connection.execute(sql: "UPDATE privateClipboardState SET cleanupPending = 0 WHERE id = 1")
        }
    }

    private static func checkpoint(_ connection: Database) throws {
        guard try Int.fetchOne(connection, sql: "PRAGMA wal_checkpoint(TRUNCATE)") == 0 else {
            throw PrivateClipboardError.cleanupPending
        }
    }
}

extension DependencyValues {
    var privateClipboardStore: PrivateClipboardStore {
        get { self[PrivateClipboardStoreKey.self] }
        set { self[PrivateClipboardStoreKey.self] = newValue }
    }

    private enum PrivateClipboardStoreKey: DependencyKey {
        static let liveValue = PrivateClipboardStore(status: .protectionFailed)
    }
}
