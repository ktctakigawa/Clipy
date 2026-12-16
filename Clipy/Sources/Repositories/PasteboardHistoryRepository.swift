//
//  PasteboardHistoryRepository.swift
//
//  Clipy
//  GitHub: https://github.com/clipy
//  HP: https://clipy-app.com
//
//  Created by Shunsuke Furubayashi on 2026/05/28.
//
//  Copyright © 2015-2026 Clipy Project.
//

import AppKit
import Combine
import Dependencies
import GRDB
import SQLiteData

protocol PasteboardHistoryRepositoryProtocol {
    func observeHistories() -> AnyPublisher<[PasteboardHistory], Never>
    func hasHistories() -> Bool
    func fetchHistoryDetails(
        sortsByCreatedAt: Bool,
        includesThumbnailAsset: Bool,
        limit: Int,
    ) -> [PasteboardHistoryDetail]
    func fetchHistory(id: PasteboardHistory.ID) -> PasteboardHistory?
    func fetchContent(id: PasteboardHistory.ID) -> PasteboardContent?

    func save(id: PasteboardHistory.ID, content: PasteboardContent, updateAt: Int)
    func updateOCRText(id: PasteboardHistory.ID, ocrText: String)
    func deleteHistory(id: PasteboardHistory.ID)
    func deleteAll()
    func deleteOverflowingHistories(sortsByCreatedAt: Bool, maxHistorySize: Int)
}

final class PasteboardHistoryRepository: PasteboardHistoryRepositoryProtocol {
    @Dependency(\.privateClipboardStore)
    private var store
    @Dependency(\.deviceIdentifier)
    private var deviceIdentifier

    func observeHistories() -> AnyPublisher<[PasteboardHistory], Never> {
        store.changes
            .map { [weak self] in self?.fetchHistoryDetails(sortsByCreatedAt: false, includesThumbnailAsset: false, limit: -1).map(\.history) ?? [] }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }

    func hasHistories() -> Bool {
        (try? store.read { connection, cipher in
            guard let row = try Row.fetchOne(
                connection,
                sql: "SELECT \(PrivateClipboardStore.displayColumns) FROM privateClipboardRecords WHERE kind = 'history' LIMIT 1"
            ) else { return false }
            _ = try cipher.historyDisplay(row)
            return true
        }) ?? false
    }

    func fetchHistoryDetails(
        sortsByCreatedAt: Bool,
        includesThumbnailAsset: Bool,
        limit: Int
    ) -> [PasteboardHistoryDetail] {
        (try? store.read { connection, cipher in
            let histories = try PrivateClipboardStore.orderedHistories(connection, cipher: cipher, sortsByCreatedAt: sortsByCreatedAt)
            let selected = limit < 0 ? histories[...] : histories.prefix(limit)
            return try selected.map { display in
                let history = display.history
                var thumbnail: PasteboardHistoryThumbnailAsset?
                if includesThumbnailAsset, display.hasThumbnail {
                    let row = try PrivateClipboardStore.historyRow(
                        connection, storageID: cipher.historyStorageID(history.id),
                        columns: "kind, id, parentID, thumbnail"
                    )
                    guard let row else { throw PrivateClipboardError.invalidRecord }
                    thumbnail = try cipher.thumbnail(row, expected: true)?.asset(id: history.id)
                }
                return PasteboardHistoryDetail(history: history, thumbnailAsset: thumbnail)
            }
        }) ?? []
    }

    func fetchHistory(id: PasteboardHistory.ID) -> PasteboardHistory? {
        try? store.read { connection, cipher in
            try PrivateClipboardStore.historyRow(connection, storageID: cipher.historyStorageID(id)).map(cipher.historyDisplay)?.history
        }
    }

    func fetchContent(id: PasteboardHistory.ID) -> PasteboardContent? {
        try? store.read { connection, cipher in
            guard let row = try PrivateClipboardStore.historyRow(
                connection, storageID: cipher.historyStorageID(id), columns: "kind, id, parentID, display, original"
            ) else { return nil }
            let display = try cipher.historyDisplay(row)
            return try cipher.content(row, expectedTypes: display.pasteboardTypes)
        }
    }

    func save(id: PasteboardHistory.ID, content: PasteboardContent, updateAt: Int) {
        _ = try? store.write { connection, cipher in
            let storageID = cipher.historyStorageID(id)
            if let row = try PrivateClipboardStore.historyRow(connection, storageID: storageID) {
                var display = try cipher.historyDisplay(row)
                guard content.types == display.pasteboardTypes else { throw PrivateClipboardError.invalidRecord }
                display.title = content.stringValue.map { String($0.prefix(10000)) } ?? ""
                display.updateAt = updateAt
                display.deviceID = deviceIdentifier
                try PrivateClipboardRecord(.history, storageID).storeDisplay(connection, cipher: cipher, display: display)
            } else {
                let history = PasteboardHistory(
                    id: id,
                    title: content.stringValue.map { String($0.prefix(10000)) } ?? "",
                    ocrText: nil,
                    pasteboardTypes: content.types,
                    createdAt: updateAt,
                    updateAt: updateAt,
                    deviceID: deviceIdentifier
                )
                try PrivateClipboardStore.saveHistory(
                    history, content: content, thumbnail: .init(content: content), connection: connection, cipher: cipher
                )
            }
        }
    }

    func updateOCRText(id: PasteboardHistory.ID, ocrText: String) {
        _ = try? store.write { connection, cipher in
            let storageID = cipher.historyStorageID(id)
            guard let row = try PrivateClipboardStore.historyRow(connection, storageID: storageID) else { return }
            var display = try cipher.historyDisplay(row)
            display.ocrText = ocrText
            try PrivateClipboardRecord(.history, storageID).storeDisplay(connection, cipher: cipher, display: display)
        }
    }

    func deleteHistory(id: PasteboardHistory.ID) {
        _ = try? store.write { connection, cipher in
            try PrivateClipboardStore.deleteHistory(connection, cipher: cipher, id: id)
        }
    }

    func deleteAll() {
        deleteOverflowingHistories(sortsByCreatedAt: false, maxHistorySize: 0)
    }

    func deleteOverflowingHistories(sortsByCreatedAt: Bool, maxHistorySize: Int) {
        _ = try? store.write { connection, cipher in
            let histories = try PrivateClipboardStore.orderedHistories(connection, cipher: cipher, sortsByCreatedAt: sortsByCreatedAt)
            for display in histories.dropFirst(max(0, maxHistorySize)) {
                try PrivateClipboardStore.deleteHistory(connection, cipher: cipher, id: .init(rawValue: display.id))
            }
        }
    }
}

extension DependencyValues {
    var pasteboardHistoryRepository: PasteboardHistoryRepositoryProtocol {
        get { self[PasteboardHistoryRepositoryKey.self] }
        set { self[PasteboardHistoryRepositoryKey.self] = newValue }
    }

    private enum PasteboardHistoryRepositoryKey: DependencyKey {
        static let liveValue: any PasteboardHistoryRepositoryProtocol = PasteboardHistoryRepository()
    }
}
