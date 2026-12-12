import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct DeviceCredential: Codable, Sendable {
    public let device_id: String
    public let token: String
    public init(device_id: String, token: String) {
        self.device_id = device_id
        self.token = token
    }
}

public struct BridgeDevice: Codable, Identifiable, Sendable {
    public let device_id: String
    public let name: String
    public let revoked: Bool
    public var id: String { device_id }
}

public struct BridgeStatus: Codable, Sendable {
    public let version: String
    public let anki_version: String
    public let upstream: Bool
    public let write_enabled: Bool
    public let counts: [String: Int64]
    public let error: String?

    public init(version: String, anki_version: String, upstream: Bool,
                write_enabled: Bool, counts: [String: Int64], error: String?) {
        self.version = version
        self.anki_version = anki_version
        self.upstream = upstream
        self.write_enabled = write_enabled
        self.counts = counts
        self.error = error
    }
}

public enum BridgeError: LocalizedError, Equatable {
    case address, badResponse, expired, incompleteAck, unsafePage, damagedAudio, storageFull
    case server(Int, String)
    public var errorDescription: String? {
        switch self {
        case .address: return "请输入有效的 HTTPS 服务地址"
        case .badResponse: return "服务返回了无法识别的数据"
        case .expired: return "授权无效或已过期，请重新配对"
        case .incompleteAck: return "确认记录不完整，已保留本地复习"
        case .unsafePage: return "同步游标异常，已停止写入"
        case .damagedAudio: return "音频校验失败，请重试"
        case .storageFull: return "音频缓存已满"
        case let .server(status, code): return "Bridge · \(status) · \(code)"
        }
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public final class BridgeClient: Sendable {
    private struct Code: Decodable { let code: String }
    private struct Batch: Encodable { let events: [ReviewEvent] }
    private struct Receipt: Decodable { let acks: [Ack] }
    private struct OK: Decodable { let ok: Bool }
    private struct Problem: Decodable { let detail: String }
    private let base: URL
    private let token: String?
    private let session: URLSession

    public init(server: String, token: String? = nil) throws {
        guard let url = URL(string: server), url.scheme?.lowercased() == "https",
              url.host?.isEmpty == false, url.user == nil, url.password == nil,
              url.fragment == nil, url.query == nil else { throw BridgeError.address }
        self.base = url.appendingPathComponent("api/v1")
        self.token = token
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 180
        self.session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }
    deinit { session.finishTasksAndInvalidate() }

    private func send(_ path: String, body: Data? = nil, query: [URLQueryItem] = [],
                      wifiOnly: Bool = false, retry: Bool = false,
                      timeout: TimeInterval? = nil) async throws -> Data {
        guard var parts = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false)
        else { throw BridgeError.address }
        if !query.isEmpty { parts.queryItems = query }
        guard let url = parts.url else { throw BridgeError.address }
        var request = URLRequest(url: url)
        // The session-wide request timeout is 45s, which is far too short for
        // `/sync`: that endpoint drives an upstream Anki sync and can take
        // minutes. A healthy but slow sync would abort and leave the watch
        // looking permanently offline.
        request.timeoutInterval = timeout ?? 45
        request.setValue("1", forHTTPHeaderField: "X-WristCards-Version")
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        #if !os(Linux)
        request.allowsCellularAccess = !wifiOnly
        if wifiOnly { request.allowsExpensiveNetworkAccess = false }
        #endif
        for attempt in 0...2 {
            do {
                let (data, reply) = try await session.data(for: request)
                guard let http = reply as? HTTPURLResponse else { throw BridgeError.badResponse }
                if http.statusCode == 401 {
                    // A 401 while holding a token means the credential is stale
                    // and the user must re-pair. Without a token it is a plain
                    // wrong password on login/claim, and telling the user to
                    // re-pair there is misleading.
                    if token != nil { throw BridgeError.expired }
                    let detail = (try? JSONDecoder().decode(Problem.self, from: data).detail) ?? "unauthorized"
                    throw BridgeError.server(401, String(detail.prefix(80)))
                }
                if (200...299).contains(http.statusCode) { return data }
                let code = (try? JSONDecoder().decode(Problem.self, from: data).detail) ?? "request_failed"
                // 429 carries the server's own retry window. Ignoring it makes
                // the client hammer a limiter that has already told it to wait.
                if http.statusCode == 429, retry, attempt < 2 {
                    let wait = min(Double(http.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 1, 10)
                    try await Task.sleep(nanoseconds: UInt64(max(wait, 0.2) * 1_000_000_000))
                    continue
                }
                if !retry || attempt == 2 || ![502,503,504].contains(http.statusCode) {
                    throw BridgeError.server(http.statusCode, String(code.prefix(80)))
                }
            } catch let error as URLError {
                guard retry, attempt < 2, [.timedOut,.networkConnectionLost,.cannotConnectToHost].contains(error.code)
                else { throw error }
            }
            try await Task.sleep(nanoseconds: UInt64(attempt + 1) * 600_000_000)
        }
        throw BridgeError.badResponse
    }

    private func get<T: Decodable>(_ path: String, _ query: [URLQueryItem] = []) async throws -> T {
        try JSONDecoder().decode(T.self, from: await send(path, query: query, retry: true))
    }
    private func post<T: Decodable>(_ path: String, _ payload: [String:String] = [:],
                                    timeout: TimeInterval? = nil) async throws -> T {
        try JSONDecoder().decode(T.self, from: await send(path, body: JSONEncoder().encode(payload),
                                                         timeout: timeout))
    }
    public func history(after: Int64) async throws -> HistoryPage {
        try await get("reviews/history", [URLQueryItem(name: "after", value: String(after))])
    }

    public func readHistory(_ visit: (HistoryPage) throws -> Void) async throws {
        var position: Int64 = 0
        while true {
            try Task.checkCancellation()
            let page = try await history(after: position)
            guard !page.more || page.cursor > position else { throw BridgeError.unsafePage }
            try visit(page)
            if !page.more { break }
            position = page.cursor
        }
    }

    public func profile<T: Decodable>() async throws -> T { try await get("profile") }

    public func saveProfile<T: Decodable, P: Encodable>(_ value: P) async throws -> T {
        let reply = try await send("profile", body: JSONEncoder().encode(value))
        return try JSONDecoder().decode(T.self, from: reply)
    }

    public func journal<T: Decodable>(before: Int64 = Int64.max) async throws -> T {
        try await get("sync/journal", [URLQueryItem(name: "before", value: String(before))])
    }

    public func log<T: Encodable>(_ value: T) async throws {
        let reply = try await send("sync/journal", body: JSONEncoder().encode(value), retry: true)
        guard try JSONDecoder().decode(OK.self, from: reply).ok else { throw BridgeError.badResponse }
    }

    public func login(password: String, name: String) async throws -> DeviceCredential {
        try await post("auth/login", ["password":password,"name":name])
    }
    public func claim(code: String, name: String) async throws -> DeviceCredential {
        try await post("devices/claim", ["code":code, "name":name])
    }
    public func pair() async throws -> String {
        let result: Code = try await post("devices/pair")
        return result.code
    }
    public func revoke(deviceID: String) async throws {
        let result: OK = try await post("devices/revoke", ["device_id":deviceID])
        guard result.ok else { throw BridgeError.badResponse }
    }
    public func devices() async throws -> [BridgeDevice] { try await get("devices") }
    public func decks() async throws -> [Deck] { try await get("decks") }
    public func status() async throws -> BridgeStatus { try await get("sync/status") }
    public func sync() async throws -> BridgeStatus { try await post("sync/anki", timeout: 170) }
    public func manifest() async throws -> [Media] { try await get("media/manifest") }
    public func page(bootstrap: Bool, after: Int64, until: Int64?) async throws -> SyncPage {
        var query = [URLQueryItem(name:"after", value:String(after)), URLQueryItem(name:"limit", value:"80")]
        if let until { query.append(URLQueryItem(name:"until", value:String(until))) }
        let page: SyncPage = try await get(bootstrap ? "sync/bootstrap" : "sync/changes", query)
        try Self.check(page, after: after, until: until, bootstrap: bootstrap)
        return page
    }
    static func check(_ page: SyncPage, after: Int64, until: Int64?, bootstrap: Bool = false) throws {
        guard page.until >= page.cursor, page.cursor >= after,
              until == nil || page.until == until,
              page.more ? (page.cursor > after && page.cursor < page.until) : page.cursor == page.until
        else { throw BridgeError.unsafePage }
        var previous = after
        for item in page.items {
            guard item.isConsistent, item.revision > previous, item.revision <= page.cursor else { throw BridgeError.unsafePage }
            // The snapshot omits superseded versions. The incremental log never does.
            guard bootstrap || item.revision == previous + 1 else { throw BridgeError.unsafePage }
            previous = item.revision
        }
        guard previous == page.cursor else { throw BridgeError.unsafePage }
    }
    public func upload(_ events: [ReviewEvent]) async throws -> [Ack] {
        let data = try JSONEncoder().encode(Batch(events: events))
        let reply = try await send("reviews/batch", body: data, retry: true)
        let acks = try JSONDecoder().decode(Receipt.self, from: reply).acks
        guard acks.count == events.count,
              Set(acks.map(\.event_id)) == Set(events.map(\.event_id))
        else { throw BridgeError.incompleteAck }
        return acks
    }
    public func audio(id: String, wifiOnly: Bool) async throws -> Data {
        guard id.utf8.count == 64, id.allSatisfy({ $0.isHexDigit }) else { throw BridgeError.damagedAudio }
        return try await send("media/"+id, wifiOnly: wifiOnly, retry: true)
    }
}
