import Foundation
import Observation
import Security

private enum Keyring {
    // Legacy entries had no authenticated origin. Never adopt them for a
    // manually entered server, even if the user types the same account name.
    private static let service = (Bundle.main.bundleIdentifier ?? "com.passer1072.PaDesk") + ".v2"
    private static func query(_ id: String) -> [String:Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: id,
         kSecAttrSynchronizable as String: false]
    }
    private static let unavailable = PaError.invalid("无法访问钥匙串，请先解锁 iPhone")
    static func read<T: Decodable>(_ type: T.Type, id: String) throws -> T? {
        var request = query(id)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, var data = item as? Data else { throw unavailable }
        defer { data.resetBytes(in: 0..<data.count) }
        return try Wire.decode(type, data)
    }
    static func store<T: Encodable>(_ value: T, id: String) throws {
        var bytes = try JSONEncoder().encode(value)
        defer { bytes.resetBytes(in: 0..<bytes.count) }
        let attrs: [String:Any] = [kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                                   kSecValueData as String: bytes]
        let query = query(id)
        let status = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            guard SecItemAdd(query.merging(attrs) { _, new in new } as CFDictionary, nil) == errSecSuccess else {
                throw unavailable
            }
        } else if status != errSecSuccess { throw unavailable }
    }
    static func clearSession(_ origin: PaCoreOrigin) throws {
        let status = SecItemDelete(query(origin.sessionID) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw unavailable }
    }
    static func identity(_ name: String, on origin: PaCoreOrigin, create: Bool) throws -> Identity {
        guard Wire.validName(name) else { throw PaError.invalid("账号需为 3–32 位英文字母、数字或 _ . -") }
        let account = origin.identityID(name)
        if let identity = try read(Identity.self, id: account) {
            try identity.validate()
            return identity
        }
        guard create else { throw PaError.invalid("本机设备密钥不存在，请重新登录并审批") }
        let identity = try Identity.generate()
        try store(identity, id: account)
        return identity
    }
}

@Observable @MainActor
final class Access {
    private(set) var origin: PaCoreOrigin?
    private(set) var desk: Desk?
    private(set) var pending: Device?
    private(set) var working = false
    private(set) var restored = false
    private(set) var offline = false
    @ObservationIgnored private var currentTicket: TicketSession?
    private(set) var remembered = false
    private(set) var automatic = false
    // This entry contains no username or ticket. Preserve an explicit opt-out
    // across a cold launch even when no session exists in the keychain.
    var loginDefaults: (remember:Bool, automatic:Bool) {
        guard let origin else { return (true,true) }
        let mode = UserDefaults.standard.string(forKey:"loginChoice." + origin.storageID)
        return (mode != "forget",mode != "forget" && mode != "manual")
    }

    var savedLogin: String? { remembered ? currentTicket?.name : nil }
    var savedLabel: String? { remembered ? currentTicket?.label : nil }

    private func retain(_ ticket: TicketSession, for server: PaCoreOrigin, remember: Bool) throws {
        try ticket.validate(on:server)
        if remember { try Keyring.store(ticket, id:server.sessionID) }
        else { try Keyring.clearSession(server) }
        currentTicket = ticket
        remembered = remember
        automatic = remember && ticket.autoLogin
        UserDefaults.standard.set(remember ? (automatic ? "auto" : "manual") : "forget",
                                  forKey:"loginChoice." + server.storageID)
    }

    func loginPreference(remember: Bool, auto: Bool) throws {
        guard let server = origin, var ticket = currentTicket, let desk,
              ticket.device == desk.me.id, ticket.matches(desk.user.username,on:server)
        else { throw PaError.noAccess }
        ticket.automatic = remember && auto
        ticket.label = desk.me.name
        try retain(ticket,for:server,remember:remember)
    }
    var notice: String?
    var viewer: Viewer?
    @ObservationIgnored private var auth: API?
    @ObservationIgnored private var poll: Task<Void, Never>?
    @ObservationIgnored private var http: PaCoreHTTPS?
    @ObservationIgnored private var isActive = true
    @ObservationIgnored private var opening = false
    @ObservationIgnored private var pendingUnlock: RecoveryKey?
    private(set) var pendingOwner = false
    private(set) var pendingRecovery = false
    private(set) var recovery: RecoveryRequest?

    func selectServer(_ input: String) {
        guard !working, origin == nil, desk == nil, pending == nil else { return }
        do {
            origin = try PaCoreOrigin(input)
            notice = nil
        } catch { notice = friendly(error) }
    }

    func changeServer() {
        guard !working, desk == nil, pending == nil else { return }
        signOut()
        origin = nil
    }

    func restore(manualAccount: String? = nil, autoNext: Bool? = nil) async {
        guard !working, desk == nil, pending == nil else { return }
        working = true
        defer { working = false; restored = true }
        do {
            guard let address = try Keyring.read(String.self, id: "activeOrigin") else { return }
            let server = try PaCoreOrigin(address)
            guard server.address == address else { throw PaError.mismatch }
            origin = server
            guard var saved = try Keyring.read(TicketSession.self, id: server.sessionID) else {
                currentTicket = nil; remembered = false; automatic = false
                if manualAccount != nil { notice = "登录已失效，请输入密码" }
                return
            }
            try saved.validate(on:server)
            currentTicket = saved
            remembered = true
            automatic = saved.autoLogin
            if let manualAccount {
                guard saved.matches(manualAccount,on:server) else { throw PaError.mismatch }
            } else if !saved.autoLogin { return }
            let identity = try Keyring.identity(saved.name, on: server, create: false)
            let adapter = PaCoreHTTPS(origin: server)
            let api = try API(adapter).authenticated(saved.token)
            let current = try await api.me()
            try current.validate(name: saved.name, identity: identity)
            guard current.device.id == saved.device else { throw PaError.mismatch }
            if let autoNext {
                saved.automatic = autoNext
                saved.label = current.device.name
                try retain(saved,for:server,remember:true)
            }
            try await install(current, api: api, adapter: adapter, identity: identity)
        } catch PaError.api(401, _) {
            currentTicket = nil; remembered = false; automatic = false
            if let origin { try? Keyring.clearSession(origin) }
            notice = "请重新登录"
            offline = false
        } catch {
            offline = true
            notice = friendly(error)
        }
    }

    func submit(server: PaCoreOrigin, username: String, name: String, password: String, invite: String?, remember: Bool, auto: Bool) async {
        guard !working, desk == nil, pending == nil, origin == server else { return }
        let username = username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        working = true
        notice = nil
        defer { working = false }
        do {
            let identity = try Keyring.identity(username, on: server, create: true)
            let adapter = PaCoreHTTPS(origin: server)
            let guest = API(adapter)
            let current = try await guest.signIn(username, password: password, name: name, code: invite,
                                                identity: identity)
            guard let token = current.token else { throw PaError.mismatch }
            let api = try guest.authenticated(token)
            do {
                try Keyring.store(server.address, id: "activeOrigin")
                let ticket = TicketSession(origin:server.address, name:username, token:token, device:current.device.id,
                                           label:current.device.name, automatic:remember && auto)
                try retain(ticket,for:server,remember:remember)
            } catch {
                try? await api.logout()
                throw error
            }
            try await install(current, api: api, adapter: adapter, identity: identity)
        } catch { notice = friendly(error) }
    }

    private func install(_ current: Account, api: API, adapter: PaCoreHTTPS, identity: Identity) async throws {
        guard !Task.isCancelled, origin == adapter.origin else { throw CancellationError() }
        offline = false
        notice = nil
        auth = api
        http = adapter
        if !current.device.active {
            pending = current.device
            pendingUnlock = current.unlock
            pendingRecovery = current.user.history_sync == 1
            pendingOwner = current.user.role == "owner"
            if pendingRecovery { Task { await self.refreshRecovery() } }
            pollApproval()
            return
        }
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: true)
        let base = support.appendingPathComponent("PaDesk", isDirectory: true)
            .appendingPathComponent(adapter.origin.storageID, isDirectory: true)
        let vault = try LocalVault(root: base, me: current.device, identity: identity)
        let model = Desk(account:current,api:api,identity:identity,vault:vault,link:ArchiveLink(api:api),
                         directFactory:{ try FileRTC(requester:$0) },historyFactory:{ try FileRTC(requester:$0,history:true) })
        model.invalidated = { [weak self] in self?.signOut(expired: true) }
        model.signal = { [weak self] event in await self?.viewer?.receive(event) }
        model.verifyRemote = { [weak self] peers in self?.viewer?.check(peers) }
        model.controlInterrupted = { [weak self] in self?.viewer?.signalInterrupted() }
        pending = nil
        pendingUnlock = nil
        recovery = nil
        desk = model
        if isActive { model.start() }
    }

    private func pollApproval() {
        guard pending != nil, isActive, poll == nil else { return }
        poll = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                guard let self, pending != nil, !Task.isCancelled else { return }
                await checkApproval()
            }
        }
    }
    func checkApproval() async {
        guard let pending, let auth, let http, !opening else { return }
        opening = true
        defer { opening = false }
        do {
            let identity = try Keyring.identity(pending.username, on: http.origin, create: false)
            var latest = try await auth.me()
            // A late response belongs to the login that started the poll. A
            // new login on this same iPhone can have the same device ID.
            guard self.http === http, self.pending?.id == pending.id, !Task.isCancelled else { return }
            try latest.validate(name: pending.username, identity: identity, prior: pending)
            latest.unlock = pendingUnlock
            if latest.device.active { try await install(latest, api: auth, adapter: http, identity: identity) }
            notice = nil
        } catch {
            guard self.http === http, self.pending?.id == pending.id, !Task.isCancelled else { return }
            if case PaError.api(401, _) = error { signOut(expired: true) }
            else { notice = friendly(error) }
        }
    }

    func resume() {
        isActive = true
        if pending != nil { pollApproval() }
        desk?.start()
    }
    func refreshRecovery() async {
        guard pending != nil, pendingRecovery, let auth, let http else { return }
        do {
            let request = try await auth.recoveryStatus()
            if self.http === http && pending != nil { recovery = request }
        } catch {
            guard self.http === http else { return }
            if case PaError.api(401, _) = error { signOut(expired: true) }
            else { notice = friendly(error) }
        }
    }
    func requestRecovery(code: String? = nil) async {
        guard pending != nil, pendingRecovery, !working, let auth, let http else { return }
        working = true
        defer { working = false }
        do {
            if let code, pendingOwner {
                try await auth.emergencyRecovery(code)
                guard self.http === http else { return }
                signOut(expired: true)
                notice = "已批准。请在 10 分钟内用原密码在本机重新登录。"
            } else {
                let request = try await auth.requestRecovery()
                if self.http === http && pending != nil { recovery = request }
            }
        } catch {
            guard self.http === http else { return }
            if case PaError.api(401, _) = error { signOut(expired: true) }
            else if case PaError.api(409, _) = error { notice = "需要已有加密恢复包。请核实申请状态或使用仍受信任的设备。" }
            else { notice = friendly(error) }
        }
    }
    func obscure() { viewer?.releaseFocus() }
    func background() {
        isActive = false
        viewer?.stop("已离开 PaDesk", background:true)
        desk?.pause()
        poll?.cancel()
        poll = nil
    }
    func signOut(expired: Bool = false) {
        let current = auth, adapter = http
        poll?.cancel()
        poll = nil
        viewer?.stop("已退出登录", exit:true)
        viewer = nil
        if let desk { TaskAlerts.clear(scope:TaskAlerts.scope(desk)) }
        desk?.shutdown()
        desk = nil
        pending = nil
        pendingUnlock = nil
        recovery = nil
        pendingOwner = false
        pendingRecovery = false
        auth = nil
        http = nil
        currentTicket = nil; remembered = false; automatic = false
        offline = false
        notice = expired ? "会话已失效，请重新登录" : nil
        if let origin {
            do { try Keyring.clearSession(origin) } catch { notice = friendly(error) }
        }
        Task {
            if !expired { try? await current?.logout() }
            adapter?.cancel()
        }
    }
}
