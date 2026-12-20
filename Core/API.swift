import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

protocol ControlTransport: Sendable {
    func send(method: String, path: String, token: String?, body: Data?) async throws -> (Int, Data)
}

protocol SmallFileTransport: Sendable {
    func smallFile(_ id:String, token:String, packet:Data?, digest:String) async throws -> (Int,Data,String)
}

/// A bare HTTPS origin. Validate the authority before URL can normalize it,
/// so display, credential isolation and transport all use the same spelling.
struct PaCoreOrigin: Equatable, Sendable {
    let address: String
    private let host: String
    private let port: Int?

    init(_ input: String) throws {
        let invalid = PaError.invalid("请填写 https:// 开头的域名，可带端口，不含路径或其他参数")
        guard input.utf8.count <= 268, input.utf8.allSatisfy({ (33...126).contains($0) }),
              input.lowercased().hasPrefix("https://") else { throw invalid }
        var authority = input.lowercased().dropFirst(8)
        if authority.hasSuffix("/") { authority.removeLast() }
        let fields = authority.split(separator:":",omittingEmptySubsequences:false)
        guard (1...2).contains(fields.count), fields[0].utf8.count <= 253 else { throw invalid }
        let labels = fields[0].split(separator:".",omittingEmptySubsequences:false)
        guard labels.count >= 2, let first = labels.last?.utf8.first, (97...122).contains(first),
              labels.allSatisfy({ label in
                  (1...63).contains(label.utf8.count) && !label.hasPrefix("-") && !label.hasSuffix("-")
                      && label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
              }) else { throw invalid }
        if fields.count == 2 {
            guard let number = Int(fields[1]), (1...65535).contains(number),
                  String(number) == fields[1] else { throw invalid }
            port = number == 443 ? nil : number
        } else { port = nil }
        host = String(fields[0])
        address = "https://" + host + (port.map { ":\($0)" } ?? "")
        guard let url = URL(string:address), url.scheme == "https", url.host == host,
              url.port == port, url.absoluteString == address else { throw invalid }
    }

    var storageID: String { Crypto.digest(Data(address.utf8)) }
    var sessionID: String { "session." + storageID }
    func identityID(_ name: String) -> String {
        "identity." + storageID + "." + Crypto.digest(Data(name.lowercased().utf8))
    }

    func endpoint(_ path: String) throws -> URL {
        let target = address + "/v1" + path
        guard path.hasPrefix("/"), !path.contains("//"), !path.contains("/chunks/"),
              path.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0)
                  || [38,45,47,61,63,95].contains($0) }),
              let url = URL(string:target), url.scheme == "https", url.host == host,
              url.port == port, url.absoluteString == target else { throw PaError.mismatch }
        return url
    }
}

/// Per-request delegate for opted-in verification and lease timings. It does
/// not retain the session or the viewer, or store URLSessionTaskMetrics.
private final class AuthTaskProbe: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var timing: RemoteAuthorization.Timing?
    private let started = ProcessInfo.processInfo.systemUptime

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    #if canImport(Darwin)
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didFinishCollecting metrics: URLSessionTaskMetrics) {
        let interval = metrics.taskInterval
        func ms(_ date: Date?) -> Int? {
            guard let date, date >= interval.start, date <= interval.end else { return nil }
            return Int((date.timeIntervalSince(interval.start) * 1000).rounded())
        }
        guard interval.duration >= 0, interval.duration <= 900 else { return }
        var sample = RemoteAuthorization.Timing(total: Int((interval.duration * 1000).rounded()))
        if let last = metrics.transactionMetrics.last {
            if last.isReusedConnection || last.connectStartDate != nil || last.requestStartDate != nil {
                sample.reused = last.isReusedConnection
            }
            sample.dnsStart = ms(last.domainLookupStartDate)
            sample.dnsEnd = ms(last.domainLookupEndDate)
            sample.connectStart = ms(last.connectStartDate)
            sample.connectEnd = ms(last.connectEndDate)
            sample.tlsStart = ms(last.secureConnectionStartDate)
            sample.tlsEnd = ms(last.secureConnectionEndDate)
            sample.sendStart = ms(last.requestStartDate)
            sample.sendEnd = ms(last.requestEndDate)
            sample.responseStart = ms(last.responseStartDate)
            sample.responseEnd = ms(last.responseEndDate)
        }
        lock.withLock { timing = sample }
    }
    #endif

    // The data task knows whether it actually timed out. Its metrics alone
    // cannot distinguish an incomplete transaction from a cancelled one.
    func result(failed: Bool, timedOut: Bool = false) -> RemoteAuthorization.Timing {
        let elapsed = Int(((ProcessInfo.processInfo.systemUptime - started) * 1000).rounded())
        var value = lock.withLock { timing } ?? RemoteAuthorization.Timing(total: max(0, elapsed))
        value.failed = failed
        value.timedOut = timedOut
        return value
    }
}

/// Control traffic and optionally one encrypted small file. Bearer credentials never follow
/// a redirect or enter an SDP/DataChannel.
final class PaCoreHTTPS: NSObject, ControlTransport, SmallFileTransport, URLSessionTaskDelegate, @unchecked Sendable {
    let origin: PaCoreOrigin
    private let session: URLSession
    private let authorizationMetrics: RemoteAuthorization.MetricsSink?
    private let leaseMetrics: RemoteAuthorization.MetricsSink?

    init(origin: PaCoreOrigin, remoteChecks: Bool = false, replyPolling: Bool = false,
         authorizationMetrics: RemoteAuthorization.MetricsSink? = nil,
         leaseMetrics: RemoteAuthorization.MetricsSink? = nil) {
        self.origin = origin
        self.authorizationMetrics = remoteChecks ? authorizationMetrics : nil
        self.leaseMetrics = remoteChecks ? nil : leaseMetrics
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = remoteChecks ? Double(RemoteAuthorization.requestMS) / 1000 : 30
        config.timeoutIntervalForResource = remoteChecks ? Double(RemoteAuthorization.resourceMS) / 1000 : 50
        if replyPolling {
            // The short signaling poll has its own pool and timing budget.
            config.timeoutIntervalForRequest = 4.25
            config.timeoutIntervalForResource = 4.5
        }
        config.httpMaximumConnectionsPerHost = remoteChecks || replyPolling ? 1 : 5
        session = URLSession(configuration: config)
        super.init()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func cancel() { session.invalidateAndCancel() }
    deinit { session.invalidateAndCancel() }

    func smallFile(_ id:String,token:String,packet:Data?,digest:String) async throws -> (Int,Data,String) {
        try Task.checkCancellation()
        guard Wire.isDigest(token), (packet?.count ?? 0) <= SmallFallback.maxBytes + Wire.overhead else {
            throw PaError.mismatch
        }
        let url = try origin.endpoint("/transfers/\(Wire.checked(id))/fallback")
        var request = URLRequest(url:url)
        request.httpMethod = packet == nil ? "GET" : "PUT"
        request.setValue("Bearer \(token)",forHTTPHeaderField:"Authorization")
        request.setValue("no-store",forHTTPHeaderField:"Cache-Control")
        request.setValue("identity",forHTTPHeaderField:"Accept-Encoding")
        if let packet {
            guard Wire.isDigest(digest) else { throw PaError.mismatch }
            request.httpBody = packet
            request.setValue("application/octet-stream",forHTTPHeaderField:"Content-Type")
            request.setValue(digest,forHTTPHeaderField:"X-Chunk-SHA256")
        }
        let (data,response) = try await session.data(for:request,delegate:self)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, http.url == url, !(300..<400).contains(http.statusCode),
              data.count <= SmallFallback.maxBytes + Wire.overhead else { throw PaError.mismatch }
        return (http.statusCode,data,http.value(forHTTPHeaderField:"X-Chunk-SHA256") ?? "")
    }

    func send(method: String, path: String, token: String?, body: Data?) async throws -> (Int, Data) {
        let url = try origin.endpoint(path)
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let token {
            guard Wire.isDigest(token) else { throw PaError.mismatch }
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        let data: Data, response: URLResponse
        let isCheck = method == "GET" && (path == "/auth/me" || path == "/devices") && body == nil
        let isLease = method == "POST" && path == "/sessions/turn"
        // Report a stalled claim before the viewer's 14 s outer deadline.
        // The permit is single use. Do not replay this POST after a timeout.
        if isLease { request.timeoutInterval = 12.75 }
        if let report = isCheck ? authorizationMetrics : (isLease ? leaseMetrics : nil), token != nil {
            let probe = AuthTaskProbe()
            do {
                (data, response) = try await session.data(for: request, delegate: probe)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if !Task.isCancelled {
                    await report(probe.result(failed: !(200...299).contains(status)))
                }
            } catch {
                if !Task.isCancelled {
                    let timeout = (error as? URLError)?.code == .timedOut
                    await report(probe.result(failed: true, timedOut: timeout))
                }
                throw error
            }
        } else {
            (data, response) = try await session.data(for: request, delegate: self)
        }
        guard let http = response as? HTTPURLResponse, http.url == url, !(300..<400).contains(http.statusCode),
              data.count <= 64 * 1024 * 1024
        else { throw PaError.mismatch }
        return (http.statusCode, data)
    }
}

struct Service: Decodable, Identifiable {
    let id, name: String
    let actions: [String]
}

struct API: Sendable {
    private let transport: any ControlTransport
    private let token: String?
    var controlOrigin: PaCoreOrigin? { (transport as? PaCoreHTTPS)?.origin }

    init(_ transport: any ControlTransport, token: String? = nil) {
        self.transport = transport
        self.token = token
    }
    func authenticated(_ token: String) throws -> API {
        guard Wire.isDigest(token) else { throw PaError.mismatch }
        return API(transport, token: token)
    }

    func exchangeSmall(_ file:Manifest,kind:Kind?,index:Int,advertised:Int?,packet:Data?) async throws -> Data {
        try Task.checkCancellation()
        guard let token, Wire.isDigest(token), let http = transport as? any SmallFileTransport,
              SmallFallback.eligible(file,kind:kind,index:index,advertised:advertised)
        else { throw PaError.noAccess }
        let expected = file.size + Wire.overhead
        guard packet == nil || packet?.count == expected else { throw PaError.mismatch }
        let response = try await http.smallFile(file.id,token:token,packet:packet,digest:packet.map(Crypto.digest) ?? "")
        try Task.checkCancellation()
        guard (200...299).contains(response.0) else { throw PaError.api(response.0,"archive") }
        if packet != nil {
            guard try Wire.decode(ActionOK.self,response.1).ok else { throw PaError.mismatch }
            return Data()
        }
        guard response.1.count == expected, Wire.isDigest(response.2), Crypto.digest(response.1) == response.2
        else { throw PaError.mismatch }
        return response.1
    }

    private struct Failure: Decodable { let error: String }
    func call<T: Decodable>(_ method: String, _ path: String, _ body: Data? = nil) async throws -> T {
        try Task.checkCancellation()
        guard (body?.count ?? 0) <= 8 * 1024 * 1024 else { throw PaError.invalid("消息过长") }
        let (status, data) = try await transport.send(method: method, path: path, token: token, body: body)
        try Task.checkCancellation()
        guard (200...299).contains(status) else {
            let raw = (try? JSONDecoder().decode(Failure.self, from: data).error) ?? "http_error"
            let valid = raw.utf8.count <= 40 && raw.utf8.allSatisfy { (97...122).contains($0) || $0 == 95 }
            throw PaError.api(status, valid ? raw : "http_error")
        }
        return try Wire.decode(T.self, data)
    }
    func post<P: Encodable, T: Decodable>(_ path: String, _ payload: P) async throws -> T {
        // These routes take no argument. Do not leave an unread "{}" on an HTTP/1.x connection.
        if payload is Empty { return try await call("POST", path) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return try await call("POST", path, encoder.encode(payload))
    }
    func action<P: Encodable>(_ path: String, _ payload: P) async throws {
        let reply: ActionOK = try await post(path, payload)
        guard reply.ok else { throw PaError.invalid("PaCore 未确认此操作") }
    }
    private func delete(_ path: String) async throws {
        let reply: ActionOK = try await call("DELETE", path)
        guard reply.ok else { throw PaError.invalid("PaCore 未确认删除") }
    }
    private struct Empty: Encodable {}
    private struct Credentials: Encodable {
        let username, password, name, platform, public_key, challenge_id, proof: String
        let code: String?
    }

    func signIn(_ username: String, password: String, name: String,
                code: String?, identity: Identity) async throws -> Account {
        guard token == nil, Wire.validName(username) else { throw PaError.invalid("账号需为 3–32 位英文字母、数字或 _ . -") }
        guard password.unicodeScalars.count >= 12, password.utf8.count <= 1024 else {
            throw PaError.invalid("密码至少 12 位，最多 1024 字节")
        }
        guard !name.isEmpty, name.unicodeScalars.count <= 80,
              name.rangeOfCharacter(from: .controlCharacters) == nil else { throw PaError.invalid("请填写设备名，最多 80 字") }
        guard code?.isEmpty != true else { throw PaError.invalid("请填写邀请码") }
        try identity.validate()
        let key = identity.publicKey.base64EncodedString()
        let challenge: Challenge = try await post("/auth/challenge", ["public_key":key])
        if challenge.opaque != nil || challenge.required == true {
            let request = try await accountProof(username: username, password: password, newPassword: nil,
                                                 challenge: challenge, name: name, identity: identity, code: code)
            var reply: Account = try await post("/auth/opaque/finish", request.finish)
            try reply.validate(name: username, identity: identity)
            guard let token = reply.token, Wire.isDigest(token) else { throw PaError.mismatch }
            reply.unlock = request.key
            return reply
        }
        let credentials = Credentials(username: username.lowercased(), password: password, name: name,
                                      platform: "ios", public_key: key, challenge_id: challenge.id,
                                      proof: try identity.proof(challenge), code: code)
        let reply: Account = try await post(code == nil ? "/auth/login" : "/auth/register", credentials)
        try reply.validate(name: username, identity: identity)
        guard let token = reply.token, Wire.isDigest(token) else { throw PaError.mismatch }
        return reply
    }

    func me() async throws -> Account { try await call("GET", "/auth/me") }

    // A one-use claim can wait for both the host permit and the provider.
    // Keep it off the long-poll pool and outside the shorter /auth/me timeout.
    func remoteLeaseSession(metrics: RemoteAuthorization.MetricsSink?) -> API {
        guard let http = transport as? PaCoreHTTPS else { return self }
        return API(PaCoreHTTPS(origin:http.origin,leaseMetrics:metrics),token:token)
    }

    func remoteReplySession() -> API {
        guard let http = transport as? PaCoreHTTPS else { return self }
        return API(PaCoreHTTPS(origin:http.origin,replyPolling:true),token:token)
    }

    // The primary identity check has a dedicated connection. A slow primary
    // can overlap one fresh roster read on the signed-in Desk connection.
    func remoteCheckSession(authorizationMetrics: RemoteAuthorization.MetricsSink? = nil) -> API {
        guard let http = transport as? PaCoreHTTPS else { return self }
        return API(PaCoreHTTPS(origin: http.origin, remoteChecks: true,
                              authorizationMetrics: authorizationMetrics), token: token)
    }
    func logout() async throws { try await action("/auth/logout", Empty()) }
    func heartbeat(fileDirect: Bool = false, historyDirect: Bool = false) async throws {
        var features = ["chat","files","remote-viewer-v1"]
        if fileDirect { features.append(FileWire.capability) }
        if historyDirect { features.append("history-direct-v1") }
        try await action("/devices/heartbeat", ["capabilities":features])
    }
    func devices() async throws -> [Device] {
        let page: DevicePage = try await call("GET", "/devices")
        return page.devices
    }
    func remoteRoster() async throws -> [Device] {
        try await withThrowingTaskGroup(of: [Device].self) { group in
            group.addTask { try await self.devices() }
            group.addTask {
                try await Task.sleep(for: .milliseconds(RemoteAuthorization.resourceMS))
                throw PaError.timedOut
            }
            // Cancel this one read, never the shared Desk session.
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw CancellationError() }
            return result
        }
    }
    enum Decision: String { case approve, revoke, logout }
    func decide(_ id: String, _ decision: Decision) async throws {
        try await action("/devices/\(Wire.checked(id))/\(decision.rawValue)", Empty())
    }
    func rename(_ id: String, _ name: String) async throws {
        try await action("/devices/\(Wire.checked(id))/rename", ["name":name])
    }
    func invite(member: Bool) async throws -> Invite {
        try await post(member ? "/auth/invites" : "/contacts/invites", Empty())
    }
    func accept(_ code: String) async throws { try await action("/contacts/accept", ["code":code]) }
    func unlink(_ id: String) async throws { try await delete("/contacts/\(Wire.checked(id))") }
    func threads(history: Bool = false) async throws -> Threads {
        try await call("GET", "/conversations?compact=1" + (history ? "&history=1" : ""))
    }
    func renameFriend(_ id: String, alias: String) async throws {
        guard alias.unicodeScalars.count <= 40, alias.rangeOfCharacter(from: .controlCharacters) == nil
        else { throw PaError.invalid("备注最多 40 字") }
        try await action("/friends/\(Wire.checked(id))/alias", ["alias":alias])
    }
    func unfriend(_ id: String) async throws { try await delete("/friends/\(Wire.checked(id))") }
    func lastDevice(_ friend: String, device: String) async throws {
        try await action("/friends/\(Wire.checked(friend))/last-device", ["device_id": Wire.checked(device)])
    }
    func direct(_ device: String, allow: Bool) async throws -> Bool {
        struct Result: Decodable { let allowed: Bool }
        let result: Result = try await post("/contacts/\(Wire.checked(device))/direct", ["allow":allow])
        return result.allowed
    }
    func pin(_ peer: String, pinned: Bool) async throws {
        try await action("/conversations/\(Wire.checked(peer))/pin", ["pinned":pinned])
    }
    func events(after: Int, waitMS: Int? = nil) async throws -> Events {
        let extra = waitMS.map { "&wait_ms=\(min(15_000,max(0,$0)))&inline=1" } ?? ""
        return try await call("GET", "/events?after=\(max(0,after))&limit=50\(extra)")
    }
    func messages(peer: String, before: Int = 0) async throws -> MessagePage {
        try await call("GET", "/messages?peer=\(Wire.checked(peer))&before=\(max(0,before))&limit=40")
    }
    func message(_ id: String, history: Bool = false) async throws -> Message {
        try await call("GET", "/messages/\(Wire.checked(id))" + (history ? "?history=1" : ""))
    }
    func historyKey(_ target: HistoryTarget) async throws {
        try await action("/history/key", ["key_id": Wire.checked(target.key_id), "public_key": target.public_key])
    }
    func historyPending(before: Int = 0) async throws -> MessagePage {
        try await call("GET", "/history/pending?before=\(max(0,before))&limit=24")
    }
    struct HistoryResult: Decodable { let id, owner, status: String }
    struct BatchReply: Decodable {
        let ok, chat_paused: Bool
        let chat_bytes, chat_count, history_revision: Int
        var results: [HistoryResult]?
    }
    func historyBatch(_ entries: [HistoryEntry]) async throws -> BatchReply {
        guard (1...48).contains(entries.count) else { throw PaError.mismatch }
        let reply: BatchReply = try await post("/history/batch", ["entries":entries])
        guard reply.ok else { throw PaError.mismatch }
        if let results = reply.results {
            let expected = Set(entries.map { $0.id + "/" + $0.owner })
            guard results.count == entries.count, Set(results.map { $0.id + "/" + $0.owner }) == expected,
                  results.allSatisfy({ ["pending","rolled","cleared","withdrawn","archived"].contains($0.status) })
            else { throw PaError.mismatch }
        }
        return reply
    }
    func historyIndex(peer: String?, before: Int = 0, cloud: Bool = false) async throws -> HistoryIndex {
        guard peer != nil || cloud else { throw PaError.mismatch }
        let address = try peer.map { "peer=\(try Wire.checked($0))&" } ?? ""
        let path = "/history/index?\(address)before=\(max(before,0))&limit=40" + (cloud ? "&scope=cloud" : "")
        return try await call("GET", path)
    }
    func historyFetch(_ ids: [String]) async throws -> MessagePage {
        guard (1...40).contains(ids.count), ids.allSatisfy(Wire.validID), Set(ids).count == ids.count else {
            throw PaError.mismatch
        }
        return try await post("/history/fetch", ["ids":ids])
    }
    func historyUsage() async throws -> HistoryUsage { try await call("GET", "/history/usage") }
    func historyQuota(bytes: Int, reset: Bool) async throws -> HistoryPreview {
        struct Request: Encodable { let chat_quota_bytes: Int; let reset: Bool }
        guard (0...500_000_000).contains(bytes) else { throw PaError.invalid("同步预留不可超过 500 MB") }
        return try await post("/history/quota/preview", Request(chat_quota_bytes: bytes, reset: reset))
    }
    func historyClear(_ scope: HistoryScope) async throws -> HistoryPreview {
        guard scope.peer.map(Wire.validID) ?? true, scope.ids?.allSatisfy(Wire.validID) ?? true,
              scope.ids?.isEmpty != true, scope.since ?? 0 < scope.until ?? Int.max else { throw PaError.mismatch }
        return try await post("/history/cleanup/preview", scope)
    }
    func historyConfirm(_ preview: HistoryPreview, quota: Bool) async throws {
        guard !preview.code.isEmpty, preview.count >= 0, preview.bytes >= 0,
              !quota || preview.chat_quota_bytes != nil else { throw PaError.mismatch }
        try await action(quota ? "/history/quota/confirm" : "/history/cleanup/confirm", ["code":preview.code])
    }
    func historyPeer(_ peer: String) async throws {
        let valid: ActionOK = try await call("GET", "/history/peer/\(Wire.checked(peer))")
        guard valid.ok else { throw PaError.mismatch }
    }
    func historySignal(id: String, to: String, encrypted: String) async throws {
        guard !encrypted.isEmpty, encrypted.utf8.count <= 110_000 else { throw PaError.mismatch }
        try await action("/sessions", ["id":Wire.checked(id),"to":Wire.checked(to),
                                       "kind":"history","payload":encrypted])
    }
    func markRead(_ ids: [String]) async throws {
        guard (1...50).contains(ids.count), ids.allSatisfy(Wire.validID) else { throw PaError.mismatch }
        try await action("/messages/read", ["ids":ids])
    }
    func retract(_ id: String) async throws { try await action("/messages/\(Wire.checked(id))/retract", Empty()) }

    struct Outbound: Codable, Equatable, Identifiable {
        let id, to, body: String
        let transfer_id: String?
        var offer_size: Int?
        var offer_direct: Bool?
    }
    func deliver(_ draft: Outbound) async throws -> Message {
        let message: Message = try await post("/messages", draft)
        guard message.id == draft.id, message.to == draft.to, message.transfer_id == draft.transfer_id,
              message.retracted || message.body == draft.body else { throw PaError.mismatch }
        return message
    }
    func reserve(_ manifest: Manifest, to: String) async throws -> Transfer {
        struct Reserve: Encodable { let id, to: String; let size: Int }
        return try await post("/transfers", Reserve(id: Wire.checked(manifest.id), to: Wire.checked(to), size: manifest.size))
    }
    func transfer(_ id: String) async throws -> Transfer {
        try await call("GET", "/transfers/\(Wire.checked(id))")
    }
    func commit(_ id: String) async throws -> Transfer {
        try await post("/transfers/\(Wire.checked(id))/commit", Empty())
    }
    func remove(_ id: String) async throws { try await delete("/transfers/\(Wire.checked(id))") }
    func library() async throws -> Library { try await call("GET", "/library") }

    func driveKey() async throws -> DriveStatus { try await call("GET", "/drive/key") }
    func grant(_ request: DriveGrant) async throws { try await action("/drive/key", request) }
    func saveEntry(_ entry: DriveEntry) async throws {
        try await action("/drive/entries/\(Wire.checked(entry.id))", ["key_id":entry.key_id, "body":entry.body])
    }
    func driveEntry(_ id: String) async throws -> DriveEntry {
        try await call("GET", "/drive/entries/\(Wire.checked(id))")
    }
    func drive(_ scope: DriveScope, before: Int = 0) async throws -> DrivePage {
        try await call("GET", "/drive?before=\(max(0,before))&limit=40&scope=\(scope.rawValue)")
    }
    func previewCleanup(_ selection: CleanupSelection) async throws -> CleanupPreview {
        switch selection {
        case .scope(let scope): return try await post("/drive/cleanup/preview", ["scope":scope.rawValue])
        case .IDs(let ids):
            guard (1...500).contains(ids.count), ids.allSatisfy(Wire.validID) else {
                throw PaError.invalid("每次可勾选 1–500 个文件")
            }
            return try await post("/drive/cleanup/preview", ["ids":ids.sorted()])
        }
    }
    func cleanup(_ preview: CleanupPreview) async throws -> CleanupResult {
        guard preview.expires_at > Wire.now, preview.count > 0, !preview.code.isEmpty else {
            throw PaError.invalid("清理预览已过期，请重新确认")
        }
        let result: CleanupResult = try await post("/drive/cleanup/confirm", ["code":preview.code])
        guard result.ok, result.count == preview.count, result.bytes == preview.bytes else { throw PaError.mismatch }
        return result
    }

    func offer(_ sdp: String) async throws -> String {
        guard !sdp.isEmpty, sdp.utf8.count <= 65_536 else { throw PaError.mismatch }
        let answer: SessionDescription = try await post("/rtc/offer", SessionDescription(type: "offer", sdp: sdp))
        guard answer.type == "answer", !answer.sdp.isEmpty, answer.sdp.utf8.count <= 65_536 else { throw PaError.mismatch }
        return answer.sdp
    }
    func signal(_ id: String) async throws -> SessionSignal { try await call("GET", "/sessions/\(Wire.checked(id))") }
    func sendSignal(id: String, peer: String, encrypted: String) async throws {
        try await action("/sessions", ["id": Wire.checked(id), "to": Wire.checked(peer),
                                      "kind":"remote", "payload":encrypted])
    }
    func sendFileSignal(_ signal: FileSignal, encrypted: String, offer: Bool = false) async throws {
        guard signal.kind == "files", signal.v == 1, signal.from != signal.to,
              !encrypted.isEmpty, encrypted.utf8.count <= 110_000 else { throw PaError.mismatch }
        var body = ["id":try Wire.checked(signal.id),"to":try Wire.checked(signal.to),
                    "kind":"files","payload":encrypted]
        if offer { body["transfer_id"] = try Wire.checked(signal.tid) }
        try await action("/sessions", body)
    }
    func fileGrant(_ route: FileRoute) async throws -> FileGrant {
        guard route.valid else { throw PaError.mismatch }
        return try await call("GET","/transfers/\(route.tid)/direct?message=\(route.mid)&peer=\(route.peer)")
    }
    func services() async throws -> [Service] {
        struct Page: Decodable { let services: [Service] }
        let page: Page = try await call("GET", "/services")
        return page.services
    }
    func run(service: String, action name: String) async throws -> Int {
        struct Result: Decodable { let ok: Bool; let status: Int }
        let result: Result = try await post("/actions", ["service":service, "action":name])
        guard result.ok else { throw PaError.invalid("服务返回 \(result.status)") }
        return result.status
    }
}
