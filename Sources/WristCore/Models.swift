import Foundation

public struct Deck: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var config: Config

    public init(id: String, name: String, config: Config) {
        self.id = id
        self.name = name
        self.config = config
    }
}

public struct Config: Codable, Equatable, Sendable {
    public var version: String
    public var autoplay: Bool? = nil
    public var fsrs: Bool
    public var weights: [Double]
    public var retention: Double
    public var max_interval: Int
    /// Learning and relearning step durations, in minutes.
    public var learn: [Double]
    public var relearn: [Double]
    public var new_limit: Int
    public var review_limit: Int
    /// Local Anki day rollover hour, 0...23.
    public var rollover: Int

    public init(
        version: String,
        fsrs: Bool,
        weights: [Double] = [],
        retention: Double = 0.9,
        max_interval: Int = 36_500,
        learn: [Double] = [],
        relearn: [Double] = [],
        new_limit: Int = 20,
        review_limit: Int = 200,
        rollover: Int = 4
    ) {
        self.version = version
        self.fsrs = fsrs
        self.weights = weights
        self.retention = retention
        self.max_interval = max_interval
        self.learn = learn
        self.relearn = relearn
        self.new_limit = new_limit
        self.review_limit = review_limit
        self.rollover = rollover
    }

    /// A deck can be stored and displayed even when its scheduler is unsupported.
    public var supportsOfflineStudy: Bool {
        fsrs && hasSupportedWeights
            && (try? OfflineScheduler(config: self, timeZone: .current)) != nil
    }

    public func validate() throws {
        guard !version.isEmpty else { throw ModelError.invalidConfig("empty config version") }
        guard max_interval > 0 else { throw ModelError.invalidConfig("max_interval must be positive") }
        guard (0...23).contains(rollover) else { throw ModelError.invalidConfig("rollover must be 0...23") }
        guard new_limit >= 0, review_limit >= 0 else { throw ModelError.invalidConfig("daily limits must be non-negative") }
        guard learn.allSatisfy({ $0.isFinite && $0 >= 0 }), relearn.allSatisfy({ $0.isFinite && $0 >= 0 }) else {
            throw ModelError.invalidConfig("learning steps must be finite non-negative minutes")
        }
        // Storage-level validation must not reject a deck merely because its
        // scheduler is unsupported: `supportsOfflineStudy` is the gate for that.
        // Rejecting here would fail the whole page transaction in Store.apply,
        // so the cursor would never advance and sync would stall forever.
        // Only values that cannot be represented at all are rejected.
        if fsrs {
            guard weights.allSatisfy(\.isFinite), retention.isFinite, retention > 0, retention <= 1 else {
                throw ModelError.invalidConfig("invalid FSRS weights or retention")
            }
        }
    }

    /// True when the stored configuration can actually drive offline scheduling.
    /// Decks with other weight counts are still stored and displayed.
    public var hasSupportedWeights: Bool {
        weights.isEmpty || weights.count == 21 || weights.count == 19
    }
}

public struct CardState: Codable, Equatable, Sendable {
    public var queue: Int
    public var type: Int
    public var step: Int
    public var due: Int64
    public var last: Int64?
    public var interval: Int
    public var reps: Int
    public var lapses: Int
    public var difficulty: Double?
    public var stability: Double?

    public init(
        queue: Int,
        type: Int,
        step: Int = 0,
        due: Int64 = 0,
        last: Int64? = nil,
        interval: Int = 0,
        reps: Int = 0,
        lapses: Int = 0,
        difficulty: Double? = nil,
        stability: Double? = nil
    ) {
        self.queue = queue
        self.type = type
        self.step = step
        self.due = due
        self.last = last
        self.interval = interval
        self.reps = reps
        self.lapses = lapses
        self.difficulty = difficulty
        self.stability = stability
    }

    public var isSuspended: Bool { queue == -1 }
}

public struct Card: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var note_id: String
    public var deck_id: String
    public var front: String
    public var back: String
    public var audio: [String]
    public var state: CardState
    public var config_version: String
    /// Original Anki scheduling JSON as an opaque string.
    public var raw: String
    public var unsupported: String?

    public init(
        id: String,
        note_id: String,
        deck_id: String,
        front: String,
        back: String,
        audio: [String] = [],
        state: CardState,
        config_version: String,
        raw: String = "{}",
        unsupported: String? = nil
    ) {
        self.id = id
        self.note_id = note_id
        self.deck_id = deck_id
        self.front = front
        self.back = back
        self.audio = audio
        self.state = state
        self.config_version = config_version
        self.raw = raw
        self.unsupported = unsupported
    }
}

public extension Card {
    /// Never reveal answer audio from a question, including on older single-list snapshots.
    func audioIDs(showingAnswer: Bool, automatic: Bool = false) -> [String] {
        struct Sides: Decodable {
            let front_audio: [String]?
            let back_audio: [String]?
        }
        let sides = try? JSONDecoder().decode(Sides.self, from: Data(raw.utf8))
        guard let ids = showingAnswer ? sides?.back_audio : sides?.front_audio else {
            return showingAnswer && !automatic ? audio : []
        }
        let allowed = Set(audio)
        return ids.filter { allowed.contains($0) }
    }
}

public struct Media: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var size: Int64
    public var name: String

    public init(id: String, size: Int64, name: String) {
        self.id = id
        self.size = size
        self.name = name
    }
}

public enum ChangeKind: String, Codable, Sendable {
    case card
    case deck
    case media
}

public enum ChangeData: Equatable, Sendable {
    case card(Card)
    case deck(Deck)
    case media(Media)
}

public struct Change: Codable, Equatable, Sendable {
    public var revision: Int64
    public var kind: ChangeKind
    public var id: String
    public var deleted: Bool
    public var data: ChangeData?

    public init(revision: Int64, kind: ChangeKind, id: String, deleted: Bool, data: ChangeData?) {
        self.revision = revision
        self.kind = kind
        self.id = id
        self.deleted = deleted
        self.data = data
    }

    enum CodingKeys: String, CodingKey { case revision, kind, id, deleted, data }

    var isConsistent: Bool {
        guard !id.isEmpty else { return false }
        if deleted { return data == nil }
        switch (kind, data) {
        case (.card, .card(let card)): return card.id == id
        case (.deck, .deck(let deck)): return deck.id == id
        case (.media, .media(let media)): return media.id == id
        default: return false
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        revision = try container.decode(Int64.self, forKey: .revision)
        kind = try container.decode(ChangeKind.self, forKey: .kind)
        id = try container.decode(String.self, forKey: .id)
        deleted = try container.decode(Bool.self, forKey: .deleted)
        let dataIsNull = try container.decodeNil(forKey: .data)
        if dataIsNull {
            data = nil
        } else {
            switch kind {
            case .card: data = .card(try container.decode(Card.self, forKey: .data))
            case .deck: data = .deck(try container.decode(Deck.self, forKey: .data))
            case .media: data = .media(try container.decode(Media.self, forKey: .data))
            }
        }
        if !isConsistent {
            throw DecodingError.dataCorruptedError(forKey: .data, in: container, debugDescription: "inconsistent change payload")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(revision, forKey: .revision)
        try container.encode(kind, forKey: .kind)
        try container.encode(id, forKey: .id)
        try container.encode(deleted, forKey: .deleted)
        switch data {
        case .card(let card): try container.encode(card, forKey: .data)
        case .deck(let deck): try container.encode(deck, forKey: .data)
        case .media(let media): try container.encode(media, forKey: .data)
        case nil: try container.encodeNil(forKey: .data)
        }
    }
}

public struct SyncPage: Codable, Equatable, Sendable {
    public var items: [Change]
    public var cursor: Int64
    public var until: Int64
    public var more: Bool

    public init(items: [Change], cursor: Int64, until: Int64, more: Bool) {
        self.items = items
        self.cursor = cursor
        self.until = until
        self.more = more
    }
}

public enum Rating: Int, Codable, CaseIterable, Sendable {
    case again = 1
    case hard = 2
    case good = 3
    case easy = 4
}

public struct ReviewEvent: Codable, Equatable, Sendable, Identifiable {
    public var event_id: String
    public var device_id: String
    public var client_sequence: Int64
    public var card_id: String
    public var rating: Int
    public var reviewed_at: Int64
    public var duration_ms: Int64
    public var base_revision: Int64
    public var base_scheduler_state: CardState
    public var scheduler_version: String
    public var config_version: String
    public var resulting_scheduler_state: CardState

    public var id: String { event_id }

    public init(
        event_id: String,
        device_id: String,
        client_sequence: Int64,
        card_id: String,
        rating: Int,
        reviewed_at: Int64,
        duration_ms: Int64,
        base_revision: Int64,
        base_scheduler_state: CardState,
        scheduler_version: String,
        config_version: String,
        resulting_scheduler_state: CardState
    ) {
        self.event_id = event_id
        self.device_id = device_id
        self.client_sequence = client_sequence
        self.card_id = card_id
        self.rating = rating
        self.reviewed_at = reviewed_at
        self.duration_ms = duration_ms
        self.base_revision = base_revision
        self.base_scheduler_state = base_scheduler_state
        self.scheduler_version = scheduler_version
        self.config_version = config_version
        self.resulting_scheduler_state = resulting_scheduler_state
    }
}

public enum AckStatus: String, Codable, Sendable {
    case accepted
    case applied
    case synced_upstream
    case conflict
    case rejected
}

public struct Ack: Codable, Equatable, Sendable, Identifiable {
    public var event_id: String
    public var status: AckStatus
    public var reason: String?
    public var id: String { event_id }

    public init(event_id: String, status: AckStatus, reason: String? = nil) {
        self.event_id = event_id
        self.status = status
        self.reason = reason
    }
}

public struct ReviewOutcome: Equatable, Sendable {
    public var state: CardState
    public var interval_minutes: Int64
    public var interval_days: Int
    public var scheduler_version: String

    public init(state: CardState, interval_minutes: Int64, interval_days: Int, scheduler_version: String) {
        self.state = state
        self.interval_minutes = interval_minutes
        self.interval_days = interval_days
        self.scheduler_version = scheduler_version
    }
}

public struct RecordedReview: Equatable, Sendable {
    public var card: Card
    public var event: ReviewEvent
    public var outcome: ReviewOutcome

    public init(card: Card, event: ReviewEvent, outcome: ReviewOutcome) {
        self.card = card
        self.event = event
        self.outcome = outcome
    }
}

public struct ReviewQueue: Equatable, Sendable {
    public var cards: [Card]
    public var new_remaining: Int
    public var review_remaining: Int
    public var learning_due: Int

    public init(cards: [Card], new_remaining: Int, review_remaining: Int, learning_due: Int) {
        self.cards = cards
        self.new_remaining = new_remaining
        self.review_remaining = review_remaining
        self.learning_due = learning_due
    }
}

public struct DeckStats: Codable, Equatable, Sendable, Identifiable {
    public var deck_id: String
    public var deck_name: String
    public var today_count: Int
    public var today_again: Int
    public var today_hard: Int
    public var today_good: Int
    public var today_easy: Int
    public var today_duration_ms: Int64
    public var queued_events: Int
    public var synced_events: Int
    public var due_new: Int
    public var due_learning: Int
    public var due_review: Int
    public var card_count: Int
    public var id: String { deck_id }

    public init(deck_id: String, deck_name: String, today_count: Int, today_again: Int, today_hard: Int, today_good: Int, today_easy: Int, today_duration_ms: Int64, queued_events: Int, synced_events: Int, due_new: Int, due_learning: Int, due_review: Int, card_count: Int) {
        self.deck_id = deck_id
        self.deck_name = deck_name
        self.today_count = today_count
        self.today_again = today_again
        self.today_hard = today_hard
        self.today_good = today_good
        self.today_easy = today_easy
        self.today_duration_ms = today_duration_ms
        self.queued_events = queued_events
        self.synced_events = synced_events
        self.due_new = due_new
        self.due_learning = due_learning
        self.due_review = due_review
        self.card_count = card_count
    }
}

public struct DailyStats: Codable, Equatable, Sendable, Identifiable {
    public var day: String
    public var count: Int
    public var again: Int
    public var hard: Int
    public var good: Int
    public var easy: Int
    public var duration_ms: Int64
    public var id: String { day }

    public init(day: String, count: Int, again: Int, hard: Int, good: Int, easy: Int, duration_ms: Int64) {
        self.day = day
        self.count = count
        self.again = again
        self.hard = hard
        self.good = good
        self.easy = easy
        self.duration_ms = duration_ms
    }
}

public struct MediaReference: Codable, Equatable, Sendable, Identifiable {
    public var media: Media
    public var local_path: String?
    public var verified: Bool
    public var id: String { media.id }

    public init(media: Media, local_path: String?, verified: Bool) {
        self.media = media
        self.local_path = local_path
        self.verified = verified
    }
}

public struct ReviewConflict: Codable, Equatable, Sendable, Identifiable {
    public var event: ReviewEvent
    public var status: AckStatus
    public var reason: String?
    public var id: String { event.event_id }

    public init(event: ReviewEvent, status: AckStatus, reason: String?) {
        self.event = event
        self.status = status
        self.reason = reason
    }
}

public enum ModelError: Error, Equatable, Sendable {
    case invalidConfig(String)
    case invalidChange(String)
}


public enum ExtraStudy: String, Sendable {
    case newCards, dueReviews
}

public struct ArchivedReview: Codable, Sendable {
    public let event: ReviewEvent
    public let status: AckStatus
    public let reason: String?
}

public struct HistoryPage: Codable, Sendable {
    public let items: [ArchivedReview]
    public let cursor: Int64
    public let more: Bool
    public let next_sequence: Int64
}
