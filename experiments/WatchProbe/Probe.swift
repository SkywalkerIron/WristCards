import SwiftUI
import FSRS

@main
struct WristProbe: App {
    var body: some Scene {
        WindowGroup {
            VStack {
                Text("WristCards")
                Text("Int · \(MemoryLayout<Int>.size * 8)")
                Text(probe)
            }
        }
    }

    var probe: String {
        let fsrs = FSRS(parameters: .init(w: FSRSDefaults.defaultWv6))
        let now = Date()
        let card = FSRSDefaults().createEmptyCard(now: now)
        do {
            let result = try fsrs.next(card: card, now: now, grade: .good)
            return "Good · \(result.card.due.formatted())"
        } catch { return "FSRS error" }
    }
}
