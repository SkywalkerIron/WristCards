import Foundation

/// Each presentation is distinct, even when the scheduler repeats the same card.
public struct StudyInteraction: Sendable {
    public private(set) var presentation = UUID()
    public private(set) var options: [Rating: ReviewOutcome] = [:]
    public var showingAnswer: Bool { !options.isEmpty }

    public init() {}

    public mutating func reset() {
        presentation = UUID()
        options.removeAll()
    }

    @discardableResult
    public mutating func reveal(_ preview: [Rating: ReviewOutcome], for token: UUID) -> Bool {
        guard token == presentation, !showingAnswer, preview.count == Rating.allCases.count else { return false }
        options = preview
        return true
    }

    public func canRate(_ rating: Rating, for token: UUID) -> Bool {
        presentation == token && options[rating] != nil
    }

    public static func isRevealSwipe(x: Double, y: Double) -> Bool {
        x <= -44 && -x > 2 * abs(y)
    }
}

public enum SyncFeedback: Equatable, Sendable {
    case silent, success, pending, failure

    public static func result(manual: Bool, failed: Bool, upstream: Bool, pending: Int, conflicts: Int) -> Self {
        guard manual else { return .silent }
        if failed || conflicts > 0 { return .failure }
        return upstream && pending == 0 ? .success : .pending
    }
}
