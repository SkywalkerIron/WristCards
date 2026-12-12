import Foundation
import Security
import WatchConnectivity
import WristCore

enum AudioPolicy: String, Codable, CaseIterable {
    case none, onDemand, all
    var title: String {
        switch self {
        case .none: return "仅文字"
        case .onDemand: return "点播时下载"
        case .all: return "下载全部发音"
        }
    }
}

struct StudyPreferences: Codable, Equatable {
    var deckIDs: [String] = []
    var allDecks = true
    var audio: AudioPolicy = .all
    var wifiOnly = true
    var autoSync = true
    var cacheMB = 256
    var clearAudioID: String? = nil
    func includes(_ id: String) -> Bool { allDecks || deckIDs.contains(id) }
}

struct WatchSetup: Codable {
    let server: String
    let code: String?
    let preferences: StudyPreferences
}

struct Account: Codable {
    let server: String
    let credential: DeviceCredential
    func client() throws -> BridgeClient {
        try BridgeClient(server: server, token: credential.token)
    }
}

enum CredentialStore {
    enum Failure: Error { case keychain(OSStatus) }
    private static var query: [String:Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "org.wristcards.bridge.v1",
         kSecAttrAccount as String: "active",
         kSecAttrSynchronizable as String: false]
    }
    static func load() throws -> Account? {
        var request = query
        request[kSecReturnData as String] = true
        var value: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = value as? Data else { throw Failure.keychain(status) }
        return try JSONDecoder().decode(Account.self, from: data)
    }
    static func save(_ account: Account) throws {
        let fields: [String:Any] = [
            kSecValueData as String: try JSONEncoder().encode(account),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        var status = SecItemUpdate(query as CFDictionary, fields as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(fields) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Failure.keychain(status) }
    }
    static func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.keychain(status) }
    }
}

struct WatchSummary: Codable {
    let syncedAt: Date?
    let completed: Int
    let pending: Int
    let downloaded: Int
    let cachedBytes: Int64
    let issue: String?
}

/// The application context only carries preferences, a one-time code, or aggregate counters.
final class CompanionLink: NSObject, WCSessionDelegate {
    var onSetup: ((WatchSetup) -> Void)?
    var onSummary: ((WatchSummary) -> Void)?
    var onError: ((String) -> Void)?
    private var deferred: [String: Any]?
    func activate() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        session.activate()
    }
    func send(_ setup: WatchSetup) throws {
        try enqueue(["setup": JSONEncoder().encode(setup)])
    }
    func send(_ summary: WatchSummary) throws {
        try enqueue(["summary": JSONEncoder().encode(summary)])
    }
    private func enqueue(_ context: [String: Any]) throws {
        guard WCSession.isSupported() else { throw BridgeError.badResponse }
        let session = WCSession.default
        if session.activationState == .activated { try session.updateApplicationContext(context) }
        else { deferred = context; activate() }
    }
    func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {
        DispatchQueue.main.async {
            if let error { self.onError?(error.localizedDescription); return }
            guard state == .activated else { return }
            if let item = self.deferred {
                do { try session.updateApplicationContext(item); self.deferred = nil }
                catch { self.onError?(error.localizedDescription) }
            }
            self.receive(session.receivedApplicationContext)
        }
    }
    func session(_ session: WCSession, didReceiveApplicationContext context: [String:Any]) {
        DispatchQueue.main.async { self.receive(context) }
    }
    private func receive(_ context: [String: Any]) {
        do {
            #if os(watchOS)
            if let data = context["setup"] as? Data {
                onSetup?(try JSONDecoder().decode(WatchSetup.self, from: data))
            }
            #else
            if let data = context["summary"] as? Data {
                onSummary?(try JSONDecoder().decode(WatchSummary.self, from: data))
            }
            #endif
        } catch { onError?("配置版本不兼容") }
    }
    #if os(iOS)
    func sessionDidBecomeInactive(_ session: WCSession) {}
    func sessionDidDeactivate(_ session: WCSession) { session.activate() }
    #endif
}
