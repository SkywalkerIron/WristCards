import Foundation
import WristCore

struct StudyProfile: Codable {
    let revision: Int64
    let preferences: StudyPreferences?
}

struct JournalRow: Codable, Identifiable {
    let id: Int64
    let at: Int64
    let kind: String
    let profile_revision: Int64
    let feed_revision: Int64
    let preferences: StudyPreferences?
    let completed: Int?
    let pending: Int?
}

/// Contains counters only. Never persist a pairing code, credential or arbitrary error text.
struct SyncEntry: Codable, Identifiable {
    var id = UUID().uuidString
    var at = Int64(Date().timeIntervalSince1970 * 1000)
    let kind: String
    var pending = 0
    var completed = 0
    var downloaded = 0
    var cachedBytes: Int64 = 0
    var failed = false
    var profile_revision: Int64? = nil
    var request_id: String? = nil
}

/// Each device has a private append-only journal. An interrupted POST retries the same UUID.
@MainActor
final class SyncJournal {
    private var sending = false
    private let directory: URL

    init(device: String) throws {
        guard let uuid = UUID(uuidString: device) else { throw BridgeError.badResponse }
        let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
        directory = root.appendingPathComponent(uuid.uuidString).appendingPathComponent("Journal")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private var reviewFile: URL {
        directory.deletingLastPathComponent().appendingPathComponent("review-history.json")
    }

    func cachedReviews() throws -> [ArchivedReview] {
        guard FileManager.default.fileExists(atPath: reviewFile.path) else { return [] }
        return try JSONDecoder().decode([ArchivedReview].self, from: Data(contentsOf: reviewFile))
    }

    func downloadReviews(_ client: BridgeClient) async throws -> [ArchivedReview] {
        let file = reviewFile
        return try await Task.detached(priority: .utility) {
            var rows: [ArchivedReview] = []
            try await client.readHistory { rows.append(contentsOf: $0.items) }
            rows.sort { $0.event.reviewed_at > $1.event.reviewed_at }
            try JSONEncoder().encode(rows).write(to: file, options: .atomic)
            return rows
        }.value
    }

    func append(_ entry: SyncEntry) throws {
        guard let key = UUID(uuidString: entry.id)?.uuidString else { throw BridgeError.badResponse }
        if FileManager.default.fileExists(atPath: directory.appendingPathComponent(key + ".sent").path) { return }
        try JSONEncoder().encode(entry).write(to: directory.appendingPathComponent(key + ".pending"), options: .atomic)
    }

    func flush(_ client: BridgeClient) async throws {
        guard !sending else { return }
        sending = true
        defer { sending = false }
        while true {
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "pending" }
            if files.isEmpty { break }
            for file in files {
                let entry = try JSONDecoder().decode(SyncEntry.self, from: Data(contentsOf: file))
                try await client.log(entry)
                try FileManager.default.moveItem(at: file, to: file.deletingPathExtension().appendingPathExtension("sent"))
            }
        }
    }
}
