import SwiftUI
import WatchKit
import Network
import WristCore

@MainActor
final class StudyModel: ObservableObject {
    @Published var decks: [Deck] = []
    @Published var totals: [DeckStats] = []
    @Published var conflicts: [ReviewConflict] = []
    @Published var preferences = StudyPreferences()
    @Published var paired = false
    @Published var pairing = false
    @Published var syncing = false
    @Published var online: Bool?
    @Published var issue: String?
    @Published var lastSync: Date?
    @Published var audioCount = 0
    @Published var audioTotal = 0
    @Published var audioBytes: Int64 = 0
    @Published var selected: String?
    @Published var card: Card?
    @Published private(set) var interaction = StudyInteraction()
    @Published private(set) var lastReview: RecordedReview?
    @Published private(set) var studyError: String?
    @Published private(set) var loadingAudio: String?
    @Published private(set) var syncResult: SyncFeedback = .silent
    @Published var haptics = UserDefaults.standard.object(forKey: "studyHaptics") as? Bool ?? true {
        didSet {
            defaults.set(haptics, forKey: "studyHaptics")
            if haptics { feedback(.click) }
        }
    }
    var active = false
    private var playback: Task<Void, Never>?
    @Published var reviewed = 0
    @Published var available = 0
    @Published var reviewing = false
    @Published var dbReady = false
    @Published var connectedUpstream: Bool?
    @Published var libraryCount: [String: Int] = [:]
    @Published var cachedCount: [String: Int] = [:]
    @Published var exclusions: [String: [String:Int]] = [:]
    private var account: Account?
    private var db: SQLiteReviewStore?
    private var engine: SyncEngine?
    private var audio: AudioLibrary?
    private var manifest: [String: Media] = [:]
    private let player = Pronunciation()
    private let link = CompanionLink()
    private let paths = NWPathMonitor()
    private var shownAt = Date()
    private var autoTask: Task<Void, Never>?
    private var queuedSetup: WatchSetup?
    private let defaults = UserDefaults.standard
    var totalCompleted: Int { totals.reduce(0) { $0 + $1.today_count } }
    var pending: Int { totals.reduce(0) { $0 + $1.queued_events } }
    var selectedStats: [DeckStats] { totals.filter { preferences.includes($0.deck_id) } }
    var remaining: Int { selectedStats.reduce(0) { $0 + $1.due_new + $1.due_learning + $1.due_review } }
    var downloaded: Int { totals.reduce(0) { $0 + $1.card_count } }
    var now: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }
    var networkLabel: String {
        if let online { return online ? "网络可用" : "离线" }
        return "网络待检测"
    }

    init() {
        if let data = defaults.data(forKey: "study"),
           let saved = try? JSONDecoder().decode(StudyPreferences.self, from: data) { preferences = saved }
        lastSync = defaults.object(forKey: "lastSync") as? Date
        issue = defaults.string(forKey: "lastError")
        do {
            if let saved = try CredentialStore.load() { try open(saved) }
        } catch { report(error) }
        link.onSetup = { [weak self] setup in Task { await self?.configure(setup) } }
        link.onError = { [weak self] message in self?.issue = message }
        link.activate()
        paths.pathUpdateHandler = { [weak self] path in
            let usable = path.status == .satisfied
            Task { @MainActor in
                guard let self else { return }
                let restored = self.online == false && usable
                self.online = usable
                if restored { self.automatic() }
            }
        }
        paths.start(queue: DispatchQueue(label: "org.wristcards.network"))
    }

    private func feedback(_ type: WKHapticType) {
        guard active, haptics else { return }
        WKInterfaceDevice.current().play(type)
    }

    private func report(_ error: Error) {
        issue = error.localizedDescription
        defaults.set(issue, forKey: "lastError")
    }

    private func open(_ saved: Account) throws {
        guard let uuid = UUID(uuidString: saved.credential.device_id) else { throw BridgeError.badResponse }
        let app = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                              appropriateFor: nil, create: true)
        let root = app.appendingPathComponent(uuid.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try SQLiteReviewStore(url: root.appendingPathComponent("study.sqlite"),
                                          device_id: saved.credential.device_id,
                                          time_zone_id: TimeZone.current.identifier)
        engine = SyncEngine(store: store, client: try saved.client())
        audio = try AudioLibrary(root: root)
        db = store
        account = saved
        paired = true
        try refresh()
        _ = try readInventory(store)
        dbReady = true
    }

    func configure(_ setup: WatchSetup, manual: Bool = false) async {
        guard !pairing, !syncing, !reviewing else {
            if !manual { queuedSetup = setup }
            else { issue = "正在同步或配对，请稍后重试" }
            return
        }
        pairing = true
        defer { pairing = false; applyQueuedSetup() }
        do {
            if let current = account {
                guard current.server == setup.server else {
                    throw BridgeError.server(409, "请先处理原服务器上的复习记录")
                }
                if manual {
                    guard pending == 0, conflicts.isEmpty else {
                        throw BridgeError.server(409, "仍有未确认记录，不能更换设备身份")
                    }
                    try await bind(setup)
                }
            } else {
                try await bind(setup)
            }
            let clearing = setup.preferences.clearAudioID != preferences.clearAudioID &&
                           setup.preferences.clearAudioID != nil
            if clearing { try await clearAudio() }
            if setup.preferences.deckIDs != preferences.deckIDs || setup.preferences.allDecks != preferences.allDecks {
                defaults.set(true, forKey: "needsSnapshot")
            }
            preferences = setup.preferences
            defaults.set(try JSONEncoder().encode(preferences), forKey: "study")
            try refresh()
            if preferences.autoSync || lastSync == nil {
                await synchronize(skipAudio: clearing)
            }
        } catch { report(error) }
    }

    private func applyQueuedSetup() {
        guard !pairing, !syncing, !reviewing, let setup = queuedSetup else { return }
        queuedSetup = nil
        Task { await configure(setup) }
    }

    private func bind(_ setup: WatchSetup) async throws {
        guard let code = setup.code, !code.isEmpty else { throw BridgeError.expired }
        let token = try await BridgeClient(server: setup.server).claim(code: code, name: "Apple Watch")
        let saved = Account(server: setup.server, credential: token)
        try CredentialStore.save(saved)
        try open(saved)
        defaults.set(true, forKey: "needsSnapshot")
    }

    private func refresh() throws {
        guard let db else { return }
        decks = try db.decks()
        totals = try db.deck_stats(now: now, timeZone: .current)
        conflicts = try db.conflicts()
    }

    private func readInventory(_ db: SQLiteReviewStore) throws -> Set<String> {
        let refs = try db.media_manifest()
        manifest = Dictionary(uniqueKeysWithValues: refs.map { ($0.media.id, $0.media) })
        let saved = Set(refs.filter(\.verified).map(\.id))
        var needed = Set<String>()
        var counts = [String:Int]()
        var cached = [String:Int]()
        var unsupported = [String:[String:Int]]()
        for deck in decks where preferences.includes(deck.id) {
            let hashes = try db.audioIDs(deckID: deck.id)
            needed.formUnion(hashes)
            counts[deck.id] = hashes.count
            cached[deck.id] = hashes.intersection(saved).count
            unsupported[deck.id] = try db.unsupportedCounts(deckID: deck.id)
        }
        libraryCount = counts
        cachedCount = cached
        exclusions = unsupported
        audioTotal = needed.count
        audioCount = needed.intersection(saved).count
        audioBytes = refs.filter(\.verified).reduce(Int64(0)) { $0 + $1.media.size }
        return needed
    }

    func automatic(refreshStats: Bool = true) {
        guard !reviewing, paired, !syncing, !pairing else { return }
        if refreshStats {
            do { try refresh() } catch { report(error); return }
        }
        guard preferences.autoSync else { return }
        autoTask?.cancel()
        autoTask = Task {
            do { try await Task.sleep(nanoseconds: 900_000_000) } catch { return }
            if !reviewing { await synchronize() }
        }
    }

    func synchronize(background: Bool = false, skipAudio: Bool = false, manual: Bool = false) async {
        guard !syncing, !reviewing, let engine, let db, let account, let audio else { return }
        syncing = true
        syncResult = .silent
        defer {
            syncing = false
            syncResult = .result(manual: manual && !background && !reviewing, failed: issue != nil,
                                 upstream: connectedUpstream == true, pending: pending, conflicts: conflicts.count)
            switch syncResult {
            case .success: feedback(.success)
            case .failure: feedback(.failure)
            case .pending: feedback(.click)
            case .silent: break
            }
            summary()
            applyQueuedSetup()
        }
        do {
            let ids = preferences.allDecks ? nil : Set(preferences.deckIDs)
            let status = try await engine.synchronize(deckIDs: ids, rebuild: defaults.bool(forKey: "needsSnapshot"))
            defaults.set(false, forKey: "needsSnapshot")
            connectedUpstream = status.upstream && status.write_enabled
            online = true
            try refresh()
            if !reviewing { lastReview = nil }
            issue = status.error?.isEmpty == false ? status.error : nil
            if issue == nil {
                lastSync = Date()
                defaults.set(lastSync, forKey: "lastSync")
            }
            defaults.set(issue, forKey: "lastError")
            if !background {
                let needed = try readInventory(db)
                if preferences.audio == .all && !skipAudio {
                    let client = try account.client()
                    audioCount = 0
                    for id in needed.sorted() {
                        try Task.checkCancellation()
                        if queuedSetup != nil { break }
                        guard let media = manifest[id] else { throw BridgeError.damagedAudio }
                        let url = try await audio.fetch(media, preferences: preferences, client: client)
                        try db.set_media_local_path(id: id, local_path: url.lastPathComponent, verified: true)
                        audioCount += 1
                    }
                }
                _ = try readInventory(db)
                audioBytes = try await audio.usage()
            }
        } catch {
            if let network = error as? URLError, network.code == .notConnectedToInternet { online = false }
            report(error)
            try? refresh()
        }
    }

    private func summary() {
        try? link.send(WatchSummary(syncedAt: lastSync, completed: totalCompleted, pending: pending,
                                    downloaded: downloaded, cachedBytes: audioBytes, issue: issue))
    }

    func clearAudio() async throws {
        try await audio?.clear()
        try db?.clearMediaReferences()
        audioCount = 0
        cachedCount = [:]
        audioBytes = 0
    }

    func pronounce(_ id: String) {
        guard reviewing, loadingAudio == nil, card?.audio.contains(id) == true else { return }
        loadingAudio = id
        studyError = nil
        playback = Task { await playAudio(id) }
    }

    private func stopAudio() {
        playback?.cancel()
        playback = nil
        loadingAudio = nil
        player.stop()
    }

    private func playAudio(_ id: String) async {
        defer { if !Task.isCancelled { loadingAudio = nil } }
        guard let audio, let account, let db else { return }
        do {
            try Task.checkCancellation()
            if manifest[id] == nil {
                manifest = Dictionary(uniqueKeysWithValues: try db.media_manifest().map { ($0.id, $0.media) })
            }
            guard let media = manifest[id] else { throw BridgeError.damagedAudio }
            let url = try await audio.fetch(media, preferences: preferences, client: account.client())
            try Task.checkCancellation()
            try db.set_media_local_path(id: id, local_path: url.lastPathComponent, verified: true)
            try await player.play(url)
            _ = try readInventory(db)
            audioBytes = try await audio.usage()
        } catch {
            guard !Task.isCancelled else { return }
            studyError = error.localizedDescription
            feedback(.failure)
        }
    }

    func begin(deck: String? = nil) {
        if !syncing { autoTask?.cancel() }
        reviewing = true
        selected = deck
        reviewed = 0
        lastReview = nil
        next()
    }

    func reloadStudy() {
        do { try refresh(); next() } catch { studyError = error.localizedDescription }
    }

    func next() {
        stopAudio()
        interaction.reset()
        studyError = nil
        guard let db else {
            card = nil
            available = 0
            studyError = "本地数据库不可用"
            return
        }
        do {
            let ids = decks.filter { preferences.includes($0.id) && (selected == nil || selected == $0.id) }.map(\.id)
            let queue = try db.queue(deck_ids: ids, now: now, limit: 1)
            card = queue.cards.first
            available = queue.new_remaining + queue.review_remaining + queue.learning_due
            shownAt = Date()
        } catch {
            card = nil
            available = 0
            studyError = error.localizedDescription
        }
    }

    func reveal(_ token: UUID) {
        guard reviewing, token == interaction.presentation, !interaction.showingAnswer,
              let card, card.unsupported?.isEmpty != false else { return }
        do {
            guard let deck = decks.first(where: { $0.id == card.deck_id }) else {
                throw BridgeError.server(409, "请同步牌组后重试")
            }
            let preview = try OfflineScheduler(config: deck.config, timeZone: db?.time_zone ?? .current)
                .preview(card: card, reviewed_at: now)
            guard interaction.reveal(preview, for: token) else { throw BridgeError.badResponse }
            studyError = nil
            feedback(.click)
        } catch {
            studyError = error.localizedDescription
            feedback(.failure)
        }
    }

    func hideAnswer(_ token: UUID) {
        guard token == interaction.presentation, interaction.showingAnswer else { return }
        interaction.reset()
        feedback(.click)
    }

    func rate(_ rating: Rating, token: UUID) {
        guard reviewing, let db, let card, interaction.canRate(rating, for: token) else { return }
        do {
            let duration = Int64(min(86400, max(0, Date().timeIntervalSince(shownAt))) * 1000)
            lastReview = try db.record(card_id: card.id, rating: rating, reviewed_at: now,
                                       duration_ms: duration, expectedCard: card)
        } catch StoreError.cardChanged, StoreError.missingCard(_) {
            next()
            studyError = studyError ?? "卡片已更新，本次未评分。请重新查看。"
            feedback(.failure)
            return
        } catch {
            studyError = "评分未保存 · \(error.localizedDescription)"
            feedback(.failure)
            return
        }
        reviewed += 1
        advance(after: "评分已保存", undo: false)
    }

    func undo(_ eventID: String) {
        guard reviewing, let db, let lastReview, lastReview.event.event_id == eventID else { return }
        do {
            _ = try db.undo_last_review(card_id: lastReview.card.id)
        } catch {
            studyError = "无法撤销，请检查同步状态。"
            feedback(.failure)
            return
        }
        self.lastReview = nil
        reviewed = max(0, reviewed - 1)
        advance(after: "评分已撤销", undo: true)
    }

    private func advance(after confirmation: String, undo: Bool) {
        next()
        if let problem = studyError { studyError = "\(confirmation)，载入下一张失败 · \(problem)" }
        // Keep aggregate queries for the summary screens off the per-card path.
        if card == nil {
            do { try refresh() } catch {
                studyError = studyError ?? "\(confirmation)，暂时无法更新统计"
            }
        }
        if undo { feedback(.directionDown) }
        else if card == nil && studyError == nil { feedback(.success) }
        else { feedback(.directionUp) }
    }

    func finish() {
        stopAudio()
        reviewing = false
        do { try refresh() } catch { report(error) }
        summary()
        applyQueuedSetup()
        if reviewed > 0 { automatic(refreshStats: false) }
    }
}
