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
    @Published var haptics = UserDefaults.standard.object(forKey: "managerHaptics") as? Bool ?? true {
        didSet { UserDefaults.standard.set(haptics, forKey: "managerHaptics") }
    }
    @Published private(set) var activity = ""

    private func feedback(_ type: UINotificationFeedbackGenerator.FeedbackType) {
        guard haptics, UIApplication.shared.applicationState == .active else { return }
        UINotificationFeedbackGenerator().notificationOccurred(type)
    }

    private let link = CompanionLink()
    private let preferencesKey = "org.wristcards.study-preferences.v1"

    init() {
        do {
            account = try CredentialStore.load()
            serverURL = account?.server ?? ""
        } catch {
            message = "无法读取本机授权：\(error.localizedDescription)"
        }
        if let data = UserDefaults.standard.data(forKey: preferencesKey),
           let saved = try? JSONDecoder().decode(StudyPreferences.self, from: data) {
            preferences = saved
        }
        link.onSummary = { [weak self] summary in self?.watchSummary = summary }
        link.onError = { [weak self] error in self?.message = "Watch Connectivity：\(error)" }
        link.activate()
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
            serverURL = server
            password = ""
            try persistPreferences()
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
        if !preferences.allDecks {
            preferences.deckIDs = preferences.deckIDs.filter { id in decks.contains(where: { $0.id == id }) }
            try persistPreferences()
        }
    }

    func syncAnki() async {
        guard !busy, let account else { return }
        activity = "正在请求 Anki 同步"
        busy = true
        defer { busy = false }
        message = nil
        do {
            let result = try await account.client().sync()
            status = result
            if let issue = result.error, !issue.isEmpty {
                message = "同步未完成 · \(issue)"
                feedback(.error)
            } else if !result.upstream || !result.write_enabled {
                message = "Bridge 已响应，上游写入未启用。"
                feedback(.warning)
            } else {
                message = "Bridge 同步请求完成。手表待确认数量以手表回报为准。"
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
            let code = try await account.client().pair()
            try link.send(WatchSetup(server: account.server, code: code, preferences: preferences))
            pairingCode = code
            feedback(.success)
        } catch { message = readable(error); feedback(.error) }
    }

    func preferencesChanged(_ updated: StudyPreferences) {
        preferences = updated
        do {
            try persistPreferences()
            if let account {
                try link.send(WatchSetup(server: account.server, code: nil, preferences: updated))
            }
        } catch { message = readable(error) }
    }

    func clearWatchAudio() {
        var updated = preferences
        updated.clearAudioID = UUID().uuidString
        if updated.audio == .all { updated.audio = .onDemand }
        preferences = updated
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
        do {
            try CredentialStore.remove()
            account = nil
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
