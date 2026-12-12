import Foundation
import SwiftUI
import UIKit
import WristCore

@MainActor
final class ManagerModel: ObservableObject {
    @Published var serverURL = ""
    @Published var deviceName = "WristCards iPhone"
    @Published var password = ""
    @Published private(set) var account: Account?
    @Published var preferences = StudyPreferences()
    @Published private(set) var decks: [Deck] = []
    @Published private(set) var status: BridgeStatus?
    @Published private(set) var devices: [BridgeDevice] = []
    @Published private(set) var media: [Media] = []
    @Published private(set) var watchSummary: WatchSummary?
    @Published private(set) var pairingCode: String?
    @Published private(set) var busy = false
    @Published var message: String?
    @Published private(set) var history: [JournalRow] = []
    @Published private(set) var reviews: [ArchivedReview] = []
    @Published private(set) var profileReady = false
    private var profileRevision: Int64 = 0
    private var journal: SyncJournal?
    private var saving = false
    private var saveTask: Task<Void, Never>?
    @Published private(set) var conflictingProfile: StudyProfile?
    private var reportTask: Task<Void, Never>?
    private var dirtyKey: String { legacyKey + ".pending." + (account?.server ?? "") }
    private var revisionKey: String { legacyKey + ".revision." + (account?.server ?? "") }
    @Published private(set) var activity = ""

    private func feedback(_ type: UINotificationFeedbackGenerator.FeedbackType) {
        guard preferences.managerHaptics, UIApplication.shared.applicationState == .active else { return }
        UINotificationFeedbackGenerator().notificationOccurred(type)
    }

    private let link = CompanionLink()
    private var preferencesKey: String { legacyKey + ".server." + (account?.server ?? "") }
    private let legacyKey = "org.wristcards.study-preferences.v1"

    init() {
        do {
            account = try CredentialStore.load()
            serverURL = account?.server ?? ""
        } catch {
            message = "无法读取本机授权：\(error.localizedDescription)"
        }
        if let account {
            loadPreferences(migrate: true)
            journal = try? SyncJournal(device: account.credential.device_id)
            reviews = (try? journal?.cachedReviews()) ?? []
        }
        link.onSummary = { [weak self] summary in self?.received(summary) }
        link.onError = { [weak self] error in self?.message = "Watch Connectivity：\(error)" }
        link.activate()
    }

    private func loadPreferences(migrate: Bool) {
        let defaults = UserDefaults.standard
        preferences = StudyPreferences()
        let legacy = migrate ? defaults.data(forKey: legacyKey) : nil
        if let data = defaults.data(forKey: preferencesKey) ?? legacy,
           let saved = try? JSONDecoder().decode(StudyPreferences.self, from: data) {
            preferences = saved
            defaults.set(data, forKey: preferencesKey)
            if migrate { defaults.removeObject(forKey: legacyKey) }
        }
    }

    var isLoggedIn: Bool { account != nil }

    var mediaBytes: Int64 { media.reduce(Int64(0)) { $0 + $1.size } }

    func login() async {
        guard !busy else { return }
        activity = "正在登录"
        busy = true
        defer { busy = false }
        message = nil
        do {
            let server = try validatedServer()
            let client = try BridgeClient(server: server)
            let credential = try await client.login(password: password, name: deviceName)
            let saved = Account(server: server, credential: credential)
            try CredentialStore.save(saved)
            account = saved
            loadPreferences(migrate: false)
            serverURL = server
            password = ""
            journal = try SyncJournal(device: saved.credential.device_id)
            try await refresh(using: saved.client())
            message = "iPhone 已连接并登录。授权只保存在本机 Keychain。"
            feedback(.success)
        } catch {
            password = ""
            message = readable(error)
            feedback(.error)
        }
    }

    func refresh(manual: Bool = true) async {
        guard !busy, let account else { return }
        activity = "正在刷新 Bridge"
        busy = true
        defer { busy = false }
        message = nil
        do {
            let client = try account.client()
            try await refresh(using: client)
            if manual {
                message = "Bridge 已刷新。手表汇总由手表单独发送。"
                feedback(status?.error?.isEmpty == false ? .warning : .success)
            }
        } catch {
            message = readable(error)
            if manual { feedback(.error) }
        }
    }

    private func refresh(using client: BridgeClient) async throws {
        async let nextStatus = client.status()
        async let nextDecks = client.decks()
        async let nextDevices = client.devices()
        async let nextMedia = client.manifest()
        let loadedStatus = try await nextStatus
        let loadedDecks = try await nextDecks
        let loadedDevices = try await nextDevices
        let loadedMedia = try await nextMedia
        status = loadedStatus
        decks = loadedDecks.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        devices = loadedDevices
        media = loadedMedia
        try await reconcile(client)
        try await journal?.flush(client)
        history = try await client.journal()
        if let journal { reviews = try await journal.downloadReviews(client) }
    }

    private func received(_ summary: WatchSummary) {
        guard let account, summary.server == account.server else { return }
        let previous = watchSummary
        let newest = (previous?.entry?.at ?? 0) <= (summary.entry?.at ?? 0)
        if newest {
            watchSummary = summary
        }
        guard let entry = summary.entry, let journal else { return }
        do { try journal.append(entry) } catch { message = readable(error); return }
        let device = account.credential.device_id
        Task {
            do { try await journal.flush(account.client()) }
            catch {
                if self.account?.credential.device_id == device {
                    message = "回报已保存在手机，联网后重试上传。"
                }
            }
        }
        // The Watch upload can finish after the phone's own sync has returned.
        guard newest, entry.id != previous?.entry?.id,
              entry.request_id != nil || summary.syncedAt != previous?.syncedAt ||
              (previous?.pending ?? 0) > summary.pending else { return }
        reportTask?.cancel()
        reportTask = Task {
            await saveTask?.value
            repeat {
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            } while busy
            guard !Task.isCancelled, self.account?.credential.device_id == device else { return }
            busy = true
            activity = "正在更新手表复习记录"
            defer { busy = false }
            do {
                let client = try account.client()
                try await journal.flush(client)
                history = try await client.journal()
                reviews = try await journal.downloadReviews(client)
            } catch { message = "已收到手表回报，明细更新失败，请下拉刷新。" }
        }
    }

    private func reconcile(_ client: BridgeClient) async throws {
        guard !saving else { throw BridgeError.server(409, "正在保存设置") }
        saving = true
        defer { saving = false }
        let defaults = UserDefaults.standard
        var remote: StudyProfile = try await client.profile()
        if defaults.bool(forKey: dirtyKey) || remote.preferences == nil {
            let base = (defaults.object(forKey: revisionKey) as? NSNumber)?.int64Value ?? 0
            if remote.preferences != nil && remote.revision != base && remote.preferences != preferences {
                conflictingProfile = remote
                profileReady = false
                throw BridgeError.server(409, "其他设备也修改了设置。手机修改已保留，请选择要使用的版本。")
            }
            let snapshot = preferences
            remote = try await client.saveProfile(StudyProfile(revision: remote.revision, preferences: snapshot))
            defaults.set(remote.revision, forKey: revisionKey)
            if preferences == snapshot { defaults.set(false, forKey: dirtyKey) }
        }
        profileRevision = remote.revision
        defaults.set(profileRevision, forKey: revisionKey)
        if !defaults.bool(forKey: dirtyKey), let saved = remote.preferences {
            preferences = saved
            try persistPreferences()
        }
        conflictingProfile = nil
        profileReady = true
    }

    func resolveProfile(usePhone: Bool) async {
        guard !busy, let conflict = conflictingProfile, let remote = conflict.preferences else { return }
        let defaults = UserDefaults.standard
        if !usePhone {
            preferences = remote
            do { try persistPreferences() } catch { message = readable(error); return }
            defaults.set(false, forKey: dirtyKey)
        }
        // A newer edit after this choice must still trigger another conflict.
        defaults.set(conflict.revision, forKey: revisionKey)
        await refresh()
        if profileReady, let account {
            busy = true
            defer { busy = false }
            do {
                try sendSetup(account)
                try await journal?.flush(account.client())
            } catch { message = readable(error) }
        }
    }

    private func sendSetup(_ account: Account, code: String? = nil, sync: Bool = false) throws {
        guard profileReady, !UserDefaults.standard.bool(forKey: dirtyKey) else {
            throw BridgeError.server(409, "设置尚未保存，请刷新重试")
        }
        let request = sync ? UUID().uuidString : nil
        try link.send(WatchSetup(server: account.server, code: code, preferences: preferences,
                                 revision: profileRevision, requestID: request))
        try journal?.append(SyncEntry(kind: sync ? "phone_sync" : "phone_setup",
                                      profile_revision: profileRevision, request_id: request))
    }

    func loadEarlier() async {
        guard let account, let last = history.last, !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let earlier: [JournalRow] = try await account.client().journal(before: last.id)
            history += earlier
            if earlier.isEmpty { message = "已显示全部记录" }
        } catch { message = readable(error) }
    }

    func syncAnki() async {
        guard !busy, let account else { return }
        activity = "正在请求 Anki 同步"
        busy = true
        defer { busy = false }
        message = nil
        do {
            let client = try account.client()
            try await reconcile(client)
            // An unreachable companion must not block an independent Bridge request.
            let requested: Bool
            do {
                try sendSetup(account, sync: true)
                requested = true
            } catch { requested = false }
            try await journal?.flush(client)
            let result = try await client.sync()
            history = try await client.journal()
            if let journal { reviews = try await journal.downloadReviews(client) }
            status = result
            if let issue = result.error, !issue.isEmpty {
                message = "同步未完成 · \(issue)"
                feedback(.error)
            } else if !result.upstream || !result.write_enabled {
                message = "Bridge 已响应，上游写入未启用。"
                feedback(.warning)
            } else {
                message = requested ? "Bridge 已完成。手表独立上传，请核对最新回报。" : "Bridge 已完成，未能通知手表，请在手表同步。"
                feedback(.success)
            }
        } catch { message = readable(error); feedback(.error) }
    }

    func pairWatch() async {
        guard !busy, let account else { return }
        activity = "正在生成配对码"
        busy = true
        defer { busy = false }
        message = nil
        do {
            let client = try account.client()
            try await reconcile(client)
            let code = try await client.pair()
            pairingCode = code
            try sendSetup(account, code: code)
            try await journal?.flush(client)
            feedback(.success)
        } catch { message = readable(error); feedback(.error) }
    }

    func preferencesChanged(_ updated: StudyPreferences) {
        guard let account, profileReady, !busy else { return }
        preferences = updated
        UserDefaults.standard.set(true, forKey: dirtyKey)
        do { try persistPreferences() } catch { message = readable(error); return }
        saveTask?.cancel()
        saveTask = Task {
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            guard !Task.isCancelled, !busy else { return }
            busy = true
            activity = "正在保存手表设置"
            defer { busy = false }
            do {
                let client = try account.client()
                try await reconcile(client)
                try sendSetup(account)
                try await journal?.flush(client)
                history = try await client.journal()
                message = "设置已备份，已发送到手表。"
            } catch { message = readable(error) }
        }
    }

    func clearWatchAudio() {
        var updated = preferences
        updated.clearAudioID = UUID().uuidString
        if updated.audio == .all { updated.audio = .onDemand }
        preferencesChanged(updated)
    }

    func revoke(_ device: BridgeDevice) async {
        guard !busy, let account, device.device_id != account.credential.device_id,
              !device.revoked else { return }
        activity = "正在撤销授权"
        busy = true
        defer { busy = false }
        message = nil
        do {
            try await account.client().revoke(deviceID: device.device_id)
            devices = try await account.client().devices()
            message = "设备授权已撤销。"
            feedback(.success)
        } catch { message = readable(error); feedback(.error) }
    }

    func forgetLogin() {
        guard !busy else { return }
        do {
            try CredentialStore.remove()
            saveTask?.cancel()
            reportTask?.cancel()
            account = nil
            preferences = StudyPreferences()
            profileRevision = 0
            conflictingProfile = nil
            pairingCode = nil
            profileReady = false
            history = []
            reviews = []
            journal = nil
            status = nil
            devices = []
            decks = []
            media = []
            watchSummary = nil
            message = "已移除此 iPhone 的本机授权。Watch 授权需在设备列表中单独撤销。"
        } catch { message = readable(error) }
    }

    func hidePairingCode() { pairingCode = nil }

    private func validatedServer() throws -> String {
        let value = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try BridgeClient(server: value)
        return value
    }

    private func persistPreferences() throws {
        UserDefaults.standard.set(try JSONEncoder().encode(preferences), forKey: preferencesKey)
    }

    private func readable(_ error: Error) -> String {
        if let localized = error as? LocalizedError, let description = localized.errorDescription {
            return description
        }
        return error.localizedDescription
    }
}
