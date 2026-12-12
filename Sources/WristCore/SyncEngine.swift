import Foundation

public protocol BridgeTransport: Sendable {
    func sync() async throws -> BridgeStatus
    func upload(_ events: [ReviewEvent]) async throws -> [Ack]
    func page(bootstrap: Bool, after: Int64, until: Int64?) async throws -> SyncPage
}
extension BridgeClient: BridgeTransport {}

/// One instance per device database. A failed page never advances the cursor.
/// Requests may be repeated after a crash, but the event UUID never changes.
public actor SyncEngine {
    private let db: SQLiteReviewStore
    private let bridge: any BridgeTransport
    private var active = false
    public init(store: SQLiteReviewStore, client: any BridgeTransport) {
        db = store
        bridge = client
    }

    public func synchronize(deckIDs: Set<String>?, rebuild: Bool = false) async throws -> BridgeStatus {
        guard !active else { throw BridgeError.server(409, "sync_in_progress") }
        active = true
        defer { active = false }
        // Reclaim every in-flight batch: the `active` guard above guarantees no
        // upload of this engine is running concurrently, so anything still
        // marked in flight was abandoned by a crash or a lost reply and must be
        // re-sent. Using an age threshold here silently strands those events.
        _ = try db.release_stale_in_flight(before: Int64.max)
        var last: Int64 = 0
        // An upload failure must not prevent the download below: otherwise a
        // single event the server keeps rejecting would block new cards from
        // ever arriving, and the caller never reaches `dbReady = true`, so
        // study would stop working entirely. The failure is reported through
        // `BridgeStatus.error` instead of being thrown.
        var uploadError: Error?
        do {
            // Send every page first. An unavailable upstream must not prevent durable receipt.
            while true {
                try Task.checkCancellation()
                let events = try db.pending_events(limit: 40, after: last)
                guard let end = events.last else { break }
                guard end.client_sequence > last else { throw BridgeError.unsafePage }
                try await transmit(events)
                last = end.client_sequence
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            uploadError = error
        }
        let status: BridgeStatus
        do {
            status = try await bridge.sync()
        } catch {
            // Without a status there is nothing to fall back on, so surface the
            // upload failure when that is the root cause.
            throw uploadError ?? error
        }
        if uploadError == nil {
            // Re-sending a batch queries its durable result. It never triggers another apply.
            var checked: Int64 = 0
            while checked < last {
                try Task.checkCancellation()
                let events = try db.pending_events(limit: 40, after: checked).filter { $0.client_sequence <= last }
                guard let end = events.last else { break }
                guard end.client_sequence > checked else { throw BridgeError.unsafePage }
                try await transmit(events)
                checked = end.client_sequence
            }
        }
        let saved = try db.cursor()
        do {
            try await download(from: rebuild ? 0 : saved, deckIDs: deckIDs)
        } catch BridgeError.server(409, _) where saved > 0 && !rebuild {
            try await download(from: 0, deckIDs: deckIDs)
        }
        if let client = bridge as? BridgeClient {
            let store = db
            try await client.readHistory { try store.restore($0) }
        }
        if let uploadError {
            return BridgeStatus(
                version: status.version,
                anki_version: status.anki_version,
                upstream: status.upstream,
                write_enabled: status.write_enabled,
                counts: status.counts,
                error: "upload_failed: \(uploadError)"
            )
        }
        return status
    }

    private func transmit(_ events: [ReviewEvent]) async throws {
        _ = try db.mark_sent(event_ids: events.map(\.event_id))
        let acks = try await bridge.upload(events)
        guard acks.count == events.count, Set(acks.map(\.event_id)) == Set(events.map(\.event_id))
        else { throw BridgeError.incompleteAck }
        try db.acknowledge(acks)
    }

    private func download(from start: Int64, deckIDs: Set<String>?) async throws {
        let bootstrap = start == 0
        var cursor = start
        var until: Int64?
        repeat {
            try Task.checkCancellation()
            var page = try await bridge.page(bootstrap: bootstrap, after: cursor, until: until)
            try BridgeClient.check(page, after: cursor, until: until, bootstrap: bootstrap)
            until = page.until
            if let deckIDs {
                // A moved card must no longer appear under the old selected deck.
                page.items = page.items.map { change in
                    if case let .card(card) = change.data, !deckIDs.contains(card.deck_id) {
                        // A previous item in this very page can create the card.
                        // Let the transaction resolve it in order, including deferred changes.
                        return Change(revision: change.revision, kind: .card, id: card.id, deleted: true, data: nil)
                    }
                    return change
                }
            }
            try db.apply(page: page, restarting: bootstrap && cursor == 0)
            cursor = page.cursor
            if !page.more { break }
        } while true
    }
}
