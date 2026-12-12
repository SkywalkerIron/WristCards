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
    var muted = false
    var volume = 0.7
    var autoplay = false
    var studyHaptics = true
    var swipeReveal = true
    var managerHaptics = true

    init() {}

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        deckIDs = try values.decode([String].self, forKey: .deckIDs)
        allDecks = try values.decode(Bool.self, forKey: .allDecks)
        audio = try values.decode(AudioPolicy.self, forKey: .audio)
        wifiOnly = try values.decode(Bool.self, forKey: .wifiOnly)
        autoSync = try values.decode(Bool.self, forKey: .autoSync)
        cacheMB = try values.decode(Int.self, forKey: .cacheMB)
        clearAudioID = try values.decodeIfPresent(String.self, forKey: .clearAudioID)
        muted = try values.decodeIfPresent(Bool.self, forKey: .muted) ?? false
        volume = try values.decodeIfPresent(Double.self, forKey: .volume) ?? 0.7
        autoplay = try values.decodeIfPresent(Bool.self, forKey: .autoplay) ?? false
        studyHaptics = try values.decodeIfPresent(Bool.self, forKey: .studyHaptics) ?? true
        swipeReveal = try values.decodeIfPresent(Bool.self, forKey: .swipeReveal) ?? true
        managerHaptics = try values.decodeIfPresent(Bool.self, forKey: .managerHaptics) ?? true
    }

    var canPlay: Bool { audio != .none && !muted && volume > 0 }

    func includes(_ id: String) -> Bool { allDecks || deckIDs.contains(id) }
}

struct WatchSetup: Codable {
    let server: String
    let code: String?
    let preferences: StudyPreferences
    var revision: Int64? = nil
    var requestID: String? = nil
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
    var entry: SyncEntry? = nil
    var server: String? = nil
}

/// The application context only carries preferences, a one-time code, or aggregate counters.
final class CompanionLink: NSObject, WCSessionDelegate {
    var onSetup: ((WatchSetup) -> Void)?
    var onSummary: ((WatchSummary) -> Void)?
    var onError: ((String) -> Void)?
    private var setups: [[String: Any]] = []
    private var reports: [[String: Any]] = []
    func activate() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        session.activate()
    }
    func send(_ setup: WatchSetup) throws {
        // Setups are discrete commands (they can carry a one-time pairing code),
        // so they go through the queued transferUserInfo channel. Routing them
        // through updateApplicationContext would keep only the latest one and a
        // pairing code could be silently replaced by a later preference push.
        let payload = ["setup": try JSONEncoder().encode(setup)]
        guard WCSession.isSupported() else { throw BridgeError.badResponse }
        let session = WCSession.default
        if session.activationState == .activated {
            session.transferUserInfo(payload)
        } else {
            setups.append(payload)
            activate()
        }
    }
    func send(_ summary: WatchSummary) throws {
        // A summary is a state snapshot, so updateApplicationContext (latest
        // wins) is the right channel. Also pushing it through transferUserInfo
        // delivered the same payload twice to the receiver and made ordering
        // matter for no benefit.
        let payload = ["summary": try JSONEncoder().encode(summary)]
        guard WCSession.isSupported() else { throw BridgeError.badResponse }
        let session = WCSession.default
        if session.activationState == .activated {
            try session.updateApplicationContext(payload)
        } else {
            reports.append(payload)
            activate()
        }
    }
    func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {
        DispatchQueue.main.async {
            if let error { self.onError?(error.localizedDescription); return }
            guard state == .activated else { return }
            // Setups are commands: replay them before the latest summary.
            for setup in self.setups { session.transferUserInfo(setup) }
            self.setups.removeAll()
            for report in self.reports {
                do { try session.updateApplicationContext(report) }
                catch { self.onError?(error.localizedDescription) }
            }
            self.reports.removeAll()
            self.receive(session.receivedApplicationContext)
        }
    }
    func session(_ session: WCSession, didReceiveApplicationContext context: [String:Any]) {
        DispatchQueue.main.async { self.receive(context) }
    }
    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
        DispatchQueue.main.async { self.receive(userInfo) }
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
