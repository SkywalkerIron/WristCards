import Foundation
import FSRSAdapter

public enum SchedulerError: Error, Equatable, Sendable {
    case unsupportedSM2
    case unsupportedWeights(Int)
    case unsupportedCard(String)
    case invalidState(String)
    case invalidStep(String)
    case invalidTimestamp
    case fsrsFailure(String)
}

/// Anki-compatible day arithmetic wrapped around the pinned FSRS algorithm.
/// Day intervals follow the deck rollover in the active time zone; minute
/// learning steps remain relative to the actual review timestamp.
public struct OfflineScheduler: Sendable {
    public let config: Config
    public let time_zone: TimeZone
    private let algorithm: NativeFsrScheduler
    private let scheduler_version: String
    private let uses_configured_steps: Bool

    public init(config: Config, timeZone: TimeZone = .current) throws {
        try config.validate()
        guard config.fsrs else { throw SchedulerError.unsupportedSM2 }
        // validate() only rejects unrepresentable values so that storing a deck
        // can never fail; an unsupported weight count is rejected here instead,
        // which is what `Config.supportsOfflineStudy` probes for.
        guard config.hasSupportedWeights else {
            throw SchedulerError.unsupportedWeights(config.weights.count)
        }

        let weights: [Double]
        if config.weights.isEmpty {
            weights = NativeFsrDefaults.defaultWv6
        } else {
            weights = config.weights
        }
        let isV6 = weights.count == 21
        let steps = try Self.stepStrings(config.learn)
        let relearnSteps = try Self.stepStrings(config.relearn)

        // v5's upstream BasicScheduler hardcodes its learning intervals. Use
        // its long-term FSRS math and apply the configured Anki steps below.
        let parameters = NativeFsrParameters(
            requestRetention: config.retention,
            maximumInterval: Double(config.max_interval),
            w: weights,
            enableFuzz: true,
            enableShortTerm: isV6,
            learningSteps: steps,
            relearningSteps: relearnSteps
        )
        self.algorithm = NativeFsrScheduler(parameters: parameters)
        self.config = config
        self.time_zone = timeZone
        self.scheduler_version = isV6 ? "fsrs6-v1" : "fsrs5-v1"
        self.uses_configured_steps = !isV6
    }

    public var version: String { scheduler_version }

    public func schedule(card: Card, rating: Rating, reviewed_at: Int64) throws -> ReviewOutcome {
        try validate(card: card, reviewed_at: reviewed_at)
        let day = try reviewDay(for: reviewed_at)
        let fsrsCard = makeFSRSCard(from: card.state, current_day: day.day_index)
        do {
            let item = try algorithm.next(card: fsrsCard, now: day.normalized_date, grade: rating.fsrsRating)
            return try outcome(
                item.card,
                raw: card.raw,
                original: card.state,
                rating: rating,
                reviewed_at: reviewed_at,
                review_day: day,
                step_override: uses_configured_steps ? configuredStep(card.state, rating: rating) : nil
            )
        } catch let error as SchedulerError {
            throw error
        } catch {
            throw SchedulerError.fsrsFailure(String(describing: error))
        }
    }

    public func preview(card: Card, reviewed_at: Int64) throws -> [Rating: ReviewOutcome] {
        try validate(card: card, reviewed_at: reviewed_at)
        let day = try reviewDay(for: reviewed_at)
        let fsrsCard = makeFSRSCard(from: card.state, current_day: day.day_index)
        do {
            let records = try algorithm.repeat(card: fsrsCard, now: day.normalized_date)
            var result: [Rating: ReviewOutcome] = [:]
            for rating in Rating.allCases {
                guard let item = records[rating.fsrsRating] else { continue }
                result[rating] = try outcome(
                    item.card,
                    raw: card.raw,
                    original: card.state,
                    rating: rating,
                    reviewed_at: reviewed_at,
                    review_day: day,
                    step_override: uses_configured_steps ? configuredStep(card.state, rating: rating) : nil
                )
            }
            return result
        } catch let error as SchedulerError {
            throw error
        } catch {
            throw SchedulerError.fsrsFailure(String(describing: error))
        }
    }

    private func validate(card: Card, reviewed_at: Int64) throws {
        guard reviewed_at >= 0 else { throw SchedulerError.invalidTimestamp }
        if let unsupported = card.unsupported, !unsupported.isEmpty {
            throw SchedulerError.unsupportedCard(unsupported)
        }
        if let last = card.state.last, reviewed_at <= last { throw SchedulerError.invalidTimestamp }
        guard (0...3).contains(card.state.type), (0...3).contains(card.state.queue) else {
            throw SchedulerError.invalidState("unsupported Anki queue/type")
        }
        guard card.state.step >= 0, card.state.reps >= 0, card.state.lapses >= 0 else {
            throw SchedulerError.invalidState("negative step or count")
        }
    }

    private func makeFSRSCard(from state: CardState, current_day: Int64) -> NativeFsrCard {
        let fsrsState: NativeFsrCardState
        switch state.type {
        case 0: fsrsState = .new
        case 1: fsrsState = .learning
        case 2: fsrsState = .review
        default: fsrsState = .relearning
        }
        let lastReview = state.last.map { timestamp in
            Date(timeIntervalSince1970: Double(dayIndex(timestamp)) * 86_400 + 43_200)
        }
        return NativeFsrCard(
            due: Date(timeIntervalSince1970: Double(current_day) * 86_400 + 43_200),
            stability: state.stability ?? 0,
            difficulty: state.difficulty ?? 0,
            elapsedDays: 0,
            scheduledDays: Double(max(0, state.interval)),
            learningSteps: state.step,
            reps: state.reps,
            lapses: state.lapses,
            state: fsrsState,
            lastReview: lastReview
        )
    }

    private func outcome(
        _ next: NativeFsrCard,
        raw: String,
        original: CardState,
        rating: Rating,
        reviewed_at: Int64,
        review_day: ReviewDay,
        step_override: StepDecision?
    ) throws -> ReviewOutcome {
        let actualState: NativeFsrCardState
        let due: Int64
        let intervalMinutes: Int64
        let intervalDays: Int
        let step: Int

        if let decision = step_override {
            if let minutes = decision.minutes {
                let dueValue = Double(reviewed_at) + Double(minutes) * 60_000
                guard dueValue.isFinite, dueValue <= Double(Int64.max) else { throw SchedulerError.invalidTimestamp }
                due = (Int64(dueValue.rounded()) / 1_000) * 1_000
                intervalMinutes = Int64(minutes)
                intervalDays = Int(max(0, dayIndex(due) - review_day.day_index))
                actualState = decision.kind == .relearning ? .relearning : .learning
                step = decision.next_index
            } else {
                actualState = .review
                intervalDays = boundedInterval(next.scheduledDays)
                due = try dueAtDay(intervalDays, after: review_day.start_ms)
                intervalMinutes = max(0, (due - reviewed_at) / 60_000)
                step = 0
            }
        } else if next.state == .learning || next.state == .relearning {
            actualState = next.state
            step = next.learningSteps
            var delta = Int64((next.due.timeIntervalSince(review_day.normalized_date) * 1_000).rounded())
            // Anki averages the first two steps in seconds, including half minutes.
            let steps = original.type == 3 ? config.relearn : config.learn
            if rating == .hard, original.step == 0, let first = steps.first {
                let seconds = steps.count > 1 ? (first + steps[1]) * 30 : min(first * 90, first * 60 + 86400)
                delta = Int64(seconds >= 86400 ? (seconds / 86400).rounded() * 86400 : seconds) * 1000
            }
            guard delta >= 0 else { throw SchedulerError.invalidState("FSRS returned a past learning due time") }
            due = ((reviewed_at + delta) / 1_000) * 1_000
            intervalMinutes = delta / 60_000
            intervalDays = Int(max(0, dayIndex(due) - review_day.day_index))
        } else {
            actualState = .review
            step = 0
            let nativeDraw = original.type == 0 && original.queue == 0 && rating == .easy
                ? NewCardFuzz.days(raw: raw, stability: next.stability, config: config) : nil
            // Anki LearningState::answer_easy requires at least one day
            // beyond the Good graduation interval, even for low stability.
            let minimum = (original.type == 1 && rating == .easy) ? 2 : 1
            intervalDays = min(config.max_interval, max(minimum, nativeDraw ?? boundedInterval(next.scheduledDays)))
            due = try dueAtDay(intervalDays, after: review_day.start_ms)
            intervalMinutes = max(0, (due - reviewed_at) / 60_000)
        }

        let type: Int
        let queue: Int
        switch actualState {
        case .new: type = 0; queue = 0
        case .learning: type = 1; queue = intervalDays > 0 ? 3 : 1
        case .review: type = 2; queue = 2
        case .relearning: type = 3; queue = intervalDays > 0 ? 3 : 1
        }
        let nextState = CardState(
            queue: queue,
            type: type,
            step: step,
            due: queue == 3 ? try dueAtDay(intervalDays, after: review_day.start_ms) : due,
            last: reviewed_at,
            interval: type == 1 ? original.interval : (type == 3 ? boundedInterval(next.scheduledDays) : intervalDays),
            reps: original.reps + 1,
            lapses: max(original.lapses, next.lapses),
            // Match Anki's persisted decimal precision before the next offline step.
            difficulty: Double(Float((next.difficulty * 1000).rounded() / 1000)),
            stability: Double(Float((next.stability * 10000).rounded() / 10000))
        )
        return ReviewOutcome(
            state: nextState,
            interval_minutes: intervalMinutes,
            interval_days: intervalDays,
            scheduler_version: scheduler_version
        )
    }

    private enum LearningKind { case learning, relearning }
    private struct StepDecision {
        var minutes: Int?
        var next_index: Int
        var kind: LearningKind
    }

    private func configuredStep(_ state: CardState, rating: Rating) -> StepDecision? {
        let kind: LearningKind
        let steps: [Double]
        if state.type == 2 {
            guard rating == .again else { return nil }
            kind = .relearning
            steps = config.relearn
        } else if state.type == 3 {
            kind = .relearning
            steps = config.relearn
        } else if state.type == 0 || state.type == 1 {
            kind = .learning
            steps = config.learn
        } else {
            return nil
        }
        guard !steps.isEmpty else { return nil }

        if state.type == 2 || rating == .again {
            return StepDecision(minutes: try? integerMinutes(steps[0]), next_index: 0, kind: kind)
        }
        if rating == .hard {
            let first = (try? integerMinutes(steps[0])) ?? 0
            let hard: Int
            if steps.count == 1 {
                hard = Int((Double(first) * 1.5).rounded(.toNearestOrAwayFromZero))
            } else {
                let second = (try? integerMinutes(steps[1])) ?? first
                hard = Int((Double(first + second) / 2).rounded(.toNearestOrAwayFromZero))
            }
            return StepDecision(minutes: hard, next_index: state.step, kind: kind)
        }
        if rating == .good, state.step + 1 < steps.count {
            return StepDecision(minutes: try? integerMinutes(steps[state.step + 1]), next_index: state.step + 1, kind: kind)
        }
        return nil
    }

    private func reviewDay(for timestamp: Int64) throws -> ReviewDay {
        let date = Date(timeIntervalSince1970: Double(timestamp) / 1_000)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = time_zone
        guard let localStart = calendar.dateInterval(of: .day, for: date)?.start else {
            throw SchedulerError.invalidTimestamp
        }
        let localHour = calendar.component(.hour, from: date)
        var boundaryComponents = calendar.dateComponents([.year, .month, .day], from: localStart)
        boundaryComponents.hour = config.rollover
        boundaryComponents.minute = 0
        boundaryComponents.second = 0
        guard var boundary = calendar.date(from: boundaryComponents) else { throw SchedulerError.invalidTimestamp }
        if date < boundary {
            guard let previous = calendar.date(byAdding: .day, value: -1, to: boundary) else { throw SchedulerError.invalidTimestamp }
            boundary = previous
        } else if localHour < config.rollover {
            // Calendar normalization around DST gaps can move the boundary.
            guard let previous = calendar.date(byAdding: .day, value: -1, to: boundary) else { throw SchedulerError.invalidTimestamp }
            boundary = previous
        }
        let components = calendar.dateComponents([.year, .month, .day], from: boundary)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        var utcComponents = DateComponents()
        utcComponents.year = components.year
        utcComponents.month = components.month
        utcComponents.day = components.day
        utcComponents.hour = 12
        guard let normalized = utc.date(from: utcComponents) else { throw SchedulerError.invalidTimestamp }
        let normalizedDay = Int64((normalized.timeIntervalSince1970 / 86_400).rounded(.down))
        return ReviewDay(
            start_ms: Int64((boundary.timeIntervalSince1970 * 1_000).rounded()),
            day_index: normalizedDay,
            normalized_date: Date(timeIntervalSince1970: Double(normalizedDay) * 86_400 + 43_200)
        )
    }

    private func dayIndex(_ timestamp: Int64) -> Int64 {
        let date = Date(timeIntervalSince1970: Double(timestamp) / 1_000)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = time_zone
        guard let start = calendar.dateInterval(of: .day, for: date)?.start else { return 0 }
        var components = calendar.dateComponents([.year, .month, .day], from: start)
        components.hour = config.rollover
        components.minute = 0
        components.second = 0
        var boundary = calendar.date(from: components) ?? start
        if date < boundary, let previous = calendar.date(byAdding: .day, value: -1, to: boundary) {
            boundary = previous
        }
        let ymd = calendar.dateComponents([.year, .month, .day], from: boundary)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        var normalized = DateComponents()
        normalized.year = ymd.year
        normalized.month = ymd.month
        normalized.day = ymd.day
        normalized.hour = 12
        guard let utcDate = utc.date(from: normalized) else { return 0 }
        return Int64((utcDate.timeIntervalSince1970 / 86_400).rounded(.down))
    }

    private func dueAtDay(_ day: Int, after start_ms: Int64) throws -> Int64 {
        guard day >= 0 else { throw SchedulerError.invalidState("negative interval") }
        let start = Date(timeIntervalSince1970: Double(start_ms) / 1_000)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = time_zone
        guard let date = calendar.date(byAdding: .day, value: day, to: start) else { throw SchedulerError.invalidTimestamp }
        return Int64((date.timeIntervalSince1970 * 1_000).rounded())
    }

    private func boundedInterval(_ scheduled: Double) -> Int {
        let finite = scheduled.isFinite ? scheduled : 0
        return min(config.max_interval, max(1, Int(finite.rounded(.down))))
    }

    private func integerMinutes(_ value: Double) throws -> Int {
        guard value.isFinite, value >= 0, value.rounded(.towardZero) == value, value <= Double(Int.max) else {
            throw SchedulerError.invalidStep("step durations must be whole minutes")
        }
        return Int(value)
    }

    private static func stepStrings(_ steps: [Double]) throws -> [String] {
        try steps.map { value in
            guard value.isFinite, value > 0, value.rounded(.towardZero) == value, value <= 525600 else {
                throw SchedulerError.invalidStep("step durations must be whole minutes")
            }
            return "\(Int(value))m"
        }
    }

    private struct ReviewDay {
        var start_ms: Int64
        var day_index: Int64
        var normalized_date: Date
    }
}

private extension Rating {
    var fsrsRating: NativeFsrRating {
        switch self {
        case .again: return .again
        case .hard: return .hard
        case .good: return .good
        case .easy: return .easy
        }
    }
}
