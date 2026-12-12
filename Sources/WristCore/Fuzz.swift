import Foundation

/// A new card has no previous review date. The bridge can therefore provide
/// its actual seeded Anki Easy draw. Only reuse it after local FSRS has produced
/// the memory state and the draw is within the independently calculated bounds.
enum NewCardFuzz {
    private struct Sample: Decodable { let native_new_easy_days: Int }

    static func days(raw: String, stability: Double, config: Config) -> Int? {
        guard let sample = try? JSONDecoder().decode(Sample.self, from: Data(raw.utf8)),
              stability.isFinite, stability > 0, config.retention > 0, config.retention < 1,
              config.weights.count == 21 || config.weights.isEmpty else { return nil }
        let decay = config.weights.last ?? 0.1542
        guard (0.1...0.8).contains(decay) else { return nil }
        let interval = stability * expm1(log(config.retention) / -decay) / expm1(log(0.9) / -decay)
        guard interval.isFinite else { return nil }
        let base = min(Double(config.max_interval), max(1, interval.rounded()))
        var delta = 0.0
        if base >= 2.5 {
            delta = 1.0 + (min(7,base) - 2.5) * 0.15
            delta += max(0, min(20,base) - 7) * 0.1
            delta += max(0, base - 20) * 0.05
        }
        let candidate = sample.native_new_easy_days
        guard candidate > 0, candidate <= config.max_interval,
              Double(candidate) >= (base-delta).rounded(),
              Double(candidate) <= (base+delta).rounded() else { return nil }
        return candidate
    }
}
