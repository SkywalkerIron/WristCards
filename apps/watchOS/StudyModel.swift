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
    @Published private(set) var lastReview: ReviewEvent?
    @Published private(set) var extra: ExtraStudy?
    @Published private(set) var extraRemaining = 0
    @Published private(set) var extraNew = 0
    @Published private(set) var extraReviews = 0
    private var extraEvents: [String: ExtraStudy] = [:]
    private var journal: SyncJournal?
    private var profileRevision: Int64 { Int64(defaults.integer(forKey: "profileRevision")) }
    @Published private(set) var nextLearningAt: Date?
    @Published private(set) var pending = 0
    @Published private(set) var studyError: String?
    @Published private(set) var loadingAudio: String?
    @Published private(set) var syncResult: SyncFeedback = .silent
    var active = false {
        didSet {
            guard reviewing, active != oldValue else { return }
            if active {
                shownAt = ProcessInfo.processInfo.systemUptime
                if card == nil, let due = nextLearningAt, due <= Date() { next() }
            } else {
                elapsed += max(0, ProcessInfo.processInfo.systemUptime - shownAt)
                stopAudio()
            }
        }
    }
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
    private var shownAt: TimeInterval = 0
    private var elapsed: TimeInterval = 0
    private var autoTask: Task<Void, Never>?
    @Published private var queuedSetup: WatchSetup?
    private var currentRequest: String?
    private let defaults = UserDefaults.standard
    var totalCompleted: Int { selectedStats.reduce(0) { $0 + $1.today_count } }
    var selectedStats: [DeckStats] { totals.filter { preferences.includes($0.deck_id) } }
    var remaining: Int { selectedStats.reduce(0) { $0 + $1.due_new + $1.due_learning + $1.due_review } }
    var downloaded: Int { selectedStats.reduce(0) { $0 + $1.card_count } }
    var now: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }
    var networkLabel: String {
        if let online { return online ? "网络可用" : "离线" }
        return "网络待检测"
    }

    init() {
        if let data = defaults.data(forKey: "study"),
           let saved = try? JSONDecoder().decode(StudyPreferences.self, from: data) { preferences = saved }
        lastSync = defaults.object(forKey: "lastSync") as? Date
        // Do not resurrect a persisted error at launch. `issue` feeds
        // syncResult.failed, so a stale message would make every later manual
        // sync report failure (and buzz) even when the request succeeded, on a
        // device that has never completed a sync. Keep it only as a hint.
        if let saved = defaults.string(forKey: "lastError"), defaults.object(forKey: "lastSync") != nil {
            issue = saved
        }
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
        guard active, preferences.studyHaptics else { return }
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
        journal = try SyncJournal(device: saved.credential.device_id)
        engine = SyncEngine(store: store, client: try saved.client())
        audio = try AudioLibrary(root: root)
        db = store
        account = saved
        paired = true
        try refresh()
        _ = try readInventory(store)
        dbReady = try store.cursor() > 0 && !defaults.bool(forKey: "restoring")
    }

    func configure(_ setup: WatchSetup, manual: Bool = false) async {
        guard !pairing, !syncing, !reviewing else {
            if !manual {
                if let account, setup.server != account.server { return }
                if let previous = queuedSetup, let old = previous.revision,
                   let incoming = setup.revision, incoming < old { return }
                queuedSetup = setup
                if reviewing, let restrictions = queuedPreferences {
                    if !restrictions.canPlay || !restrictions.autoplay { stopAudio() }
                    if let card, !restrictions.includes(card.deck_id) {
                        next()
                    } else if card == nil {
                        next()
                    } else if let lastReview, let target = try? db?.card(id: lastReview.card_id),
                              !restrictions.includes(target.deck_id) {
                        self.lastReview = nil
                    }
                }
            }
            else { issue = "正在同步或配对，请稍后重试" }
            return
        }
        autoTask?.cancel()
        pairing = true
        defer { pairing = false; applyQueuedSetup() }
        do {
            if let current = account {
                guard current.server == setup.server else {
                    throw BridgeError.server(409, "请先处理原服务器上的复习记录")
                }
                if manual {
                    guard let db, try db.unresolvedCount() == 0, conflicts.isEmpty else {
                        throw BridgeError.server(409, "仍有未确认记录，不能更换设备身份")
                    }
                    try await bind(setup)
                }
            } else {
                try await bind(setup)
            }
            if !manual, let revision = setup.revision, revision > profileRevision {
                let merging = defaults.bool(forKey: "watchSettingsChanged")
                try await install(merged(setup.preferences), revision: revision)
                // install() clears the flag because the merge has been folded
                // into `preferences`. Writing the pre-install value back would
                // leave it set forever, so `merged()` would keep overriding the
                // phone's settings with a stale watchSettingsBase and the watch
                // could never accept a new phone configuration.
                if merging, defaults.bool(forKey: "watchSettingsChanged") {
                    defaults.set(true, forKey: "watchSettingsChanged")
                }
            }
            if let request = setup.requestID, request != defaults.string(forKey: "lastPhoneRequest") {
                currentRequest = request
            }
            if preferences.autoSync || !dbReady || currentRequest != nil || manual {
                await synchronize()
            }
        } catch { report(error) }
    }

    func change<Value>(_ path: WritableKeyPath<StudyPreferences, Value>, to value: Value) {
        guard !syncing, !pairing else { return }
        if !defaults.bool(forKey: "watchSettingsChanged") {
            defaults.set(try? JSONEncoder().encode(preferences), forKey: "watchSettingsBase")
        }
        preferences[keyPath: path] = value
        if !preferences.canPlay { stopAudio() }
        defaults.set(try? JSONEncoder().encode(preferences), forKey: "study")
        defaults.set(true, forKey: "watchSettingsChanged")
    }

    private func install(_ updated: StudyPreferences, revision: Int64) async throws {
        if updated.clearAudioID != nil && updated.clearAudioID != preferences.clearAudioID {
            try await clearAudio()
        }
        if preferences.deckIDs != updated.deckIDs || preferences.allDecks != updated.allDecks {
            defaults.set(true, forKey: "needsSnapshot")
        }
        preferences = updated
        defaults.set(try JSONEncoder().encode(updated), forKey: "study")
        defaults.set(revision, forKey: "profileRevision")
        defaults.set(false, forKey: "watchSettingsChanged")
        try refresh()
    }

    private func merged(_ remote: StudyPreferences) -> StudyPreferences {
        guard defaults.bool(forKey: "watchSettingsChanged"),
              let data = defaults.data(forKey: "watchSettingsBase"),
              let base = try? JSONDecoder().decode(StudyPreferences.self, from: data) else { return remote }
        var update = remote
        if base.volume != preferences.volume { update.volume = preferences.volume }
        if base.muted != preferences.muted { update.muted = preferences.muted }
        if base.autoplay != preferences.autoplay { update.autoplay = preferences.autoplay }
        if base.studyHaptics != preferences.studyHaptics { update.studyHaptics = preferences.studyHaptics }
        if base.swipeReveal != preferences.swipeReveal { update.swipeReveal = preferences.swipeReveal }
        return update
    }

    private func restoreSettings(_ client: BridgeClient) async throws {
        var remote: StudyProfile = try await client.profile()
        if defaults.bool(forKey: "watchSettingsChanged"), let saved = remote.preferences {
            remote = try await client.saveProfile(StudyProfile(revision: remote.revision, preferences: merged(saved)))
        }
        if let saved = remote.preferences {
            try await install(saved, revision: remote.revision)
        }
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
        totals = try db.deck_stats(now: now)
        pending = try db.unresolvedCount()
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
        guard preferences.autoSync || !dbReady else { return }
        autoTask?.cancel()
        autoTask = Task {
            do { try await Task.sleep(nanoseconds: 900_000_000) } catch { return }
            if !reviewing && !pairing && !Task.isCancelled { await synchronize() }
        }
    }

    func synchronize(background: Bool = false, manual: Bool = false) async {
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
            if let request = currentRequest {
                defaults.set(request, forKey: "lastPhoneRequest")
                currentRequest = nil
            }
            applyQueuedSetup()
        }
        do {
            let client = try account.client()
            try await restoreSettings(client)
            if !dbReady { defaults.set(true, forKey: "restoring") }
            let ids = preferences.allDecks ? nil : Set(preferences.deckIDs)
            let status = try await engine.synchronize(deckIDs: ids, rebuild: defaults.bool(forKey: "needsSnapshot"))
            defaults.set(false, forKey: "needsSnapshot")
            defaults.set(false, forKey: "restoring")
            dbReady = true
            connectedUpstream = status.upstream && status.write_enabled
            online = true
            try refresh()
            lastReview = nil
            issue = status.error?.isEmpty == false ? status.error : nil
            do {
                let needed = try readInventory(db)
                let missing = needed.subtracting(manifest.keys)
                if !missing.isEmpty && preferences.audio != .none {
                    let authorized = try await client.manifest()
                    try db.fillMissingMedia(authorized, needed: missing)
                    _ = try readInventory(db)
                }
                if preferences.audio == .all {
                    audioCount = 0
                    for id in needed.sorted() {
                        try Task.checkCancellation()
                        if queuedSetup != nil { throw CancellationError() }
                        guard let media = manifest[id] else { throw BridgeError.damagedAudio }
                        let url = try await audio.fetch(media, preferences: preferences, client: client)
                        try db.set_media_local_path(id: id, local_path: url.lastPathComponent, verified: true)
                        audioCount += 1
                    }
                }
                _ = try readInventory(db)
                audioBytes = try await audio.usage()
            }
            if issue == nil {
                lastSync = Date()
                defaults.set(lastSync, forKey: "lastSync")
            }
            defaults.set(issue, forKey: "lastError")
            try journal?.append(entry(kind: "watch_sync", failed: issue != nil))
            try await journal?.flush(client)
        } catch is CancellationError {
            // Cancellation is normal control flow here: the audio loop aborts
            // when a new setup arrives, and Task cancellation is expected when
            // the view goes away. Reporting it as a failure writes a meaningless
            // "The operation couldn't be completed" into lastError, buzzes the
            // user and survives a restart.
            try? refresh()
        } catch {
            // A failed restore leaves the `restoring` flag set, and open()
            // requires it to be clear before dbReady can become true, so the
            // device would stay "database unavailable" across every restart
            // with no way to recover. Clear it on the failure path.
            defaults.set(false, forKey: "restoring")
            if let network = error as? URLError, network.code == .notConnectedToInternet { online = false }
            report(error)
            try? refresh()
            try? journal?.append(entry(kind: "watch_failed", failed: true))
            if !(error is URLError), !Task.isCancelled, let client = try? account.client() {
                try? await journal?.flush(client)
            }
        }
    }

    private func entry(kind: String, failed: Bool = false) -> SyncEntry {
        SyncEntry(kind: kind, pending: pending, completed: totalCompleted, downloaded: downloaded,
                  cachedBytes: audioBytes, failed: failed, profile_revision: profileRevision,
                  request_id: currentRequest)
    }

    private func summary() {
        try? link.send(WatchSummary(syncedAt: lastSync, completed: totalCompleted, pending: pending,
                                    downloaded: downloaded, cachedBytes: audioBytes, issue: issue,
                                    entry: entry(kind: "watch_report", failed: issue != nil), server: account?.server))
    }

    func clearAudio() async throws {
        try await audio?.clear()
        try db?.clearMediaReferences()
        audioCount = 0
        cachedCount = [:]
        audioBytes = 0
    }

    // Reductions apply as soon as the phone message arrives. Expansions wait for reconciliation.
    private var queuedPreferences: StudyPreferences? {
        guard let setup = queuedSetup, setup.server == account?.server,
              let revision = setup.revision, revision > profileRevision else { return nil }
        return setup.preferences
    }

    var canPlay: Bool { preferences.canPlay && queuedPreferences?.canPlay != false }

    func pronounce(_ id: String, token: UUID) {
        guard interaction.presentation == token,
              card?.audioIDs(showingAnswer: interaction.showingAnswer).contains(id) == true else { return }
        startPlayback([id])
    }

    private func autoplay(front: Bool) {
        stopAudio()
        guard preferences.autoplay, queuedPreferences?.autoplay != false, let card,
              decks.first(where: { $0.id == card.deck_id })?.config.autoplay == true else { return }
        startPlayback(card.audioIDs(showingAnswer: !front, automatic: true))
    }

    private func startPlayback(_ ids: [String]) {
        guard active, reviewing, canPlay, loadingAudio == nil, let card,
              !ids.isEmpty, ids.allSatisfy({ card.audio.contains($0) }) else { return }
        loadingAudio = ids.first
        studyError = nil
        playback = Task {
            for id in ids {
                guard !Task.isCancelled, active, canPlay else { return }
                loadingAudio = id
                await playAudio(id)
                if studyError != nil { break }
            }
        }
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
            guard active, canPlay else { return }
            try await player.play(url, volume: min(preferences.volume, queuedPreferences?.volume ?? 1))
            _ = try readInventory(db)
            audioBytes = try await audio.usage()
        } catch {
            guard !Task.isCancelled else { return }
            studyError = error.localizedDescription
            feedback(.failure)
        }
    }

    func begin(deck: String? = nil) {
        // `reviewing` must be part of the guard. StudySession calls
        // startWhenReady() from three onChange handlers, so a dbReady flap
        // during an active session would otherwise re-enter begin(), reset
        // `reviewed` to zero and wipe the extra-study session state.
        guard !syncing, !pairing, !reviewing, dbReady else { return }
        autoTask?.cancel()
        reviewing = true
        selected = deck
        reviewed = 0
        extra = nil
        extraEvents.removeAll()
        extraRemaining = 0
        next()
    }

    func reloadStudy() {
        do { try refresh(); next() } catch { studyError = error.localizedDescription }
    }

    func extend(_ mode: ExtraStudy, count: Int) {
        guard reviewing, card == nil, !syncing, count > 0 else { return }
        extra = mode
        extraRemaining = min(count, mode == .newCards ? extraNew : extraReviews)
        next()
    }

    func next() {
        guard reviewing, !syncing else { return }
        nextLearningAt = nil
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
            let ids = decks.filter {
                preferences.includes($0.id) && queuedPreferences?.includes($0.id) != false &&
                (selected == nil || selected == $0.id) && $0.config.supportsOfflineStudy
            }.map(\.id)
            if extraRemaining == 0 { extra = nil }
            let time = now
            var queue = try db.queue(deck_ids: ids, now: time, limit: 1, extra: extra)
            if extra != nil && queue.cards.isEmpty {
                extra = nil
                extraRemaining = 0
                queue = try db.queue(deck_ids: ids, now: time, limit: 1)
            }
            card = queue.cards.first
            available = queue.new_remaining + queue.review_remaining + queue.learning_due
            if extra != nil { available = min(available, extraRemaining) }
            if card == nil {
                if let due = try db.nextLearningTime(deckIDs: ids) {
                    nextLearningAt = Date(timeIntervalSince1970: Double(due) / 1000)
                }
                extraNew = try db.queue(deck_ids: ids, now: time, limit: 1, extra: .newCards).new_remaining
                extraReviews = try db.queue(deck_ids: ids, now: time, limit: 1, extra: .dueReviews).review_remaining
            }
            if let candidate = try db.undoCandidate(),
               let target = try db.card(id: candidate.card_id), ids.contains(target.deck_id) {
                lastReview = candidate
            } else {
                lastReview = nil
            }
            elapsed = 0
            shownAt = ProcessInfo.processInfo.systemUptime
            autoplay(front: true)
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
            autoplay(front: false)
        } catch {
            studyError = error.localizedDescription
            feedback(.failure)
        }
    }

    func hideAnswer(_ token: UUID) {
        guard token == interaction.presentation, interaction.showingAnswer else { return }
        interaction.reset()
        feedback(.click)
        autoplay(front: true)
    }

    func rate(_ rating: Rating, token: UUID) {
        guard active, reviewing, !syncing, let db, let card, interaction.canRate(rating, for: token) else { return }
        do {
            let activeTime = active ? max(0, ProcessInfo.processInfo.systemUptime - shownAt) : 0
            let duration = Int64(min(86400, elapsed + activeTime) * 1000)
            let saved = try db.record(card_id: card.id, rating: rating, reviewed_at: now,
                                      duration_ms: duration, expectedCard: card)
            lastReview = saved.event
            if let extra {
                extraRemaining -= 1
                extraEvents[saved.event.event_id] = extra
            }
            stopAudio()
            feedback(.click)
        } catch let error as StoreError where error == .cardChanged || error == .missingCard(card.id) {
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
        guard active, reviewing, !syncing, let db, let lastReview, lastReview.event_id == eventID else { return }
        do {
            _ = try db.undo_last_review(event_id: eventID)
            if let mode = extraEvents.removeValue(forKey: eventID) {
                if extra != mode { extraRemaining = 0 }
                extra = mode
                extraRemaining += 1
            } else {
                extra = nil
                extraRemaining = 0
            }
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
    }

    func finish() {
        guard reviewing else { return }
        stopAudio()
        card = nil
        interaction.reset()
        nextLearningAt = nil
        reviewing = false
        do { try refresh() } catch { report(error) }
        summary()
        applyQueuedSetup()
        if reviewed > 0 && !pairing && !syncing { automatic(refreshStats: false) }
    }
}
