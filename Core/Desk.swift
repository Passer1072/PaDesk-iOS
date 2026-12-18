import Foundation
import Observation

@MainActor @Observable
final class Desk {
    private(set) var me: Device
    private(set) var user: User
    let api: API
    let identity: Identity
    let vault: LocalVault
    let queue: TransferQueue
    private(set) var peers: [String: Device] = [:]
    private(set) var threads: [Conversation] = []
    private(set) var driveKey: DriveKey?
    private(set) var history: History?
    private(set) var drafts: [String: Draft] = [:]
    private(set) var pending: [LocalText] = []
    private(set) var sendErrors: [String: String] = [:]
    private(set) var sending: Set<String> = []
    private(set) var online = false
    private(set) var ready = false
    private(set) var syncing = false
    private(set) var cloudVersion = 0
    var status: String?
    var alert: String?
    var cloudIssue: String?
    var selectedPeer: String?
    @ObservationIgnored var invalidated: (() -> Void)?
    @ObservationIgnored var signal: ((Event) async -> Void)?
    @ObservationIgnored var verifyRemote: (([String:Device]) -> Void)?
    @ObservationIgnored private var foreground = false
    @ObservationIgnored private var stopped = false
    @ObservationIgnored private var trust = LocalTrust()
    @ObservationIgnored private var eventCursor: Int?
    @ObservationIgnored private var heartbeatAt = 0
    @ObservationIgnored private var keyCheckAt = 0
    @ObservationIgnored private var polling: Task<Void, Never>?
    @ObservationIgnored private var mailing: Task<Void, Never>?
    @ObservationIgnored private var lastMailAttempt = 0
    @ObservationIgnored private var mailGeneration = 0
    @ObservationIgnored private var draftSaves: [String:Task<Void,Never>] = [:]
    @ObservationIgnored private var deviceRefresh: Task<Void, Error>?
    @ObservationIgnored private var refreshingDrive = false
    @ObservationIgnored private var threadGeneration = 0
    @ObservationIgnored private var initialized = false
    @ObservationIgnored private var longPoll = true

    init(account: Account, api: API, identity: Identity, vault: LocalVault, link: any ArchiveTransport,
         directFactory: FileTransportFactory? = nil) {
        me = account.device
        user = account.user
        self.api = api
        self.identity = identity
        self.vault = vault
        queue = TransferQueue(me:account.device,identity:identity,api:api,vault:vault,
                              link:link,directFactory:directFactory)
        queue.finished = { [weak self] message in
            guard let self else { return }
            cloudVersion += 1
            if let message { Task { await self.accept(message) } }
        }
        queue.failed = { [weak self] error in self?.handle(error, visible: false) }
    }

    var own: [Device] { ordered.filter { $0.user_id == user.id } }
    var friends: [Device] { ordered.filter { $0.user_id != user.id } }
    var approvals: [Device] {
        peers.values.filter { $0.user_id == user.id && $0.status == "pending" }.sorted { $0.last_seen > $1.last_seen }
    }
    var ordered: [Device] {
        let sorted = threads.compactMap { peers[$0.id] }.filter { $0.active && $0.id != me.id }
        let known = Set(sorted.map(\.id))
        let extra = peers.values.filter { $0.active && $0.id != me.id && !known.contains($0.id) }
        return sorted + extra.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    func display(_ peer: Device) -> String {
        let matches = peers.values.filter { $0.active && $0.name.caseInsensitiveCompare(peer.name) == .orderedSame }
        var count = 6
        while count < 36 && matches.contains(where: { $0.id != peer.id && $0.id.suffix(count) == peer.id.suffix(count) }) {
            count += 4
        }
        return matches.count > 1 ? "\(peer.name) · \(peer.id.suffix(count))" : peer.name
    }
    func ownerLabel(_ peer: Device) -> String {
        if peer.user_id == user.id { return "我的设备" }
        if let alias = peer.alias, !alias.isEmpty { return alias }
        return "@\(peer.username)"
    }
    func target(_ peer: Device) -> String { "\(ownerLabel(peer)) · \(display(peer))" }

    private func restore() async throws {
        guard !initialized else { return }
        trust = try await vault.load(LocalTrust.self, .trust, "account") ?? LocalTrust()
        try trust.pins.verify(me)
        drafts = try await vault.list(Draft.self, .drafts)
        pending = try await vault.list(LocalText.self, .outbox).values.sorted { $0.created < $1.created }
        try await queue.restore()
        initialized = true
    }

    func start() {
        guard !stopped, polling == nil else { return }
        foreground = true
        history?.foreground(true)
        polling = Task { [weak self] in
            var initial = true
            var failures = 0
            while !Task.isCancelled {
                guard let self, !stopped else { return }
                do {
                    try await restore()
                    if initial || Wire.now - heartbeatAt >= 25 {
                        try await api.heartbeat(fileDirect:queue.direct != nil)
                        try await refreshDevices()
                        try await refreshThreads()
                        heartbeatAt = Wire.now
                    }
                    if driveKey == nil && Wire.now - keyCheckAt >= 4 { await syncDrive() }
                    try Task.checkCancellation()
                    ready = true
                    online = true
                    status = nil
                    if initial {
                        queue.setActive(true)
                        if let history, !history.loaded { await history.load() }
                    }
                    if initial || Wire.now - lastMailAttempt >= 10 { flushOutbox() }
                    initial = false
                    try await readEvents()
                    failures = 0
                } catch {
                    if Task.isCancelled || stopped { return }
                    online = false
                    heartbeatAt = 0
                    queue.direct?.disconnect()
                    status = friendly(error)
                    verifyRemote?([:])
                    handle(error, visible: false)
                    let delay = [1,2,4,8,15][min(failures,4)]
                    failures += 1
                    do { try await Task.sleep(for: .milliseconds(delay * 1000 + Int.random(in: 0...450))) }
                    catch { return }
                    continue
                }
                if !longPoll || eventCursor == nil {
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                }
            }
        }
    }

    func pause() {
        foreground = false
        polling?.cancel()
        polling = nil
        mailing?.cancel()
        mailGeneration += 1
        mailing = nil
        deviceRefresh?.cancel()
        history?.foreground(false)
        queue.setActive(false)
        saveDrafts()
        verifyRemote?([:])
    }
    func shutdown() {
        stopped = true
        pause()
        queue.shutdown()
        driveKey = nil
        invalidated = nil
        signal = nil
        verifyRemote = nil
    }

    func handle(_ error: Error, visible: Bool = true) {
        guard !stopped, !(error is CancellationError) else { return }
        if case PaError.api(401, _) = error { invalidated?(); return }
        if case PaError.api(409, "quota_exceeded") = error { queue.quotaFull = true; return }
        if visible { alert = friendly(error) }
    }
    func perform(_ action: @escaping @MainActor () async throws -> Void) {
        Task { [weak self] in
            do { try await action() } catch { self?.handle(error) }
        }
    }

    func refresh() async {
        guard !syncing else { return }
        syncing = true
        defer { syncing = false }
        do {
            try await refreshDevices()
            try await refreshThreads()
            if let history { await history.load() }
            flushOutbox()
            cloudVersion += 1
        } catch { handle(error) }
    }
    func refreshThreads() async throws {
        threadGeneration += 1
        let generation = threadGeneration
        let update = try await api.threads()
        guard generation == threadGeneration, !stopped else { return }
        guard update.event_cursor >= 0, Set(update.conversations.map(\.id)).count == update.conversations.count
        else { throw PaError.mismatch }
        // Only the very first compact snapshot can set the event starting point.
        if eventCursor == nil { eventCursor = update.event_cursor }
        threads = update.conversations.filter { $0.id != me.id && Wire.validID($0.id) }
    }
    func refreshDevices() async throws {
        if let deviceRefresh { try await deviceRefresh.value; return }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            let list = try await api.devices()
            try Task.checkCancellation()
            guard !stopped else { return }
            var trusted = trust
            var devices: [String: Device] = [:]
            for device in list {
                guard devices[device.id] == nil else { throw PaError.mismatch }
                try trusted.pins.verify(device)
                devices[device.id] = device
            }
            guard let current = devices[me.id], current.active, current.user_id == user.id,
                  current.public_key == identity.publicKey.base64EncodedString()
            else { throw PaError.api(401, "revoked") }
            if trusted != trust { try await vault.save(trusted, .trust, "account") }
            try Task.checkCancellation()
            trust = trusted
            me = current
            peers = devices
            queue.devices(devices)
            if let selectedPeer, devices[selectedPeer]?.active != true { closeHistory() }
            verifyRemote?(devices)
            await syncDrive()
        }
        deviceRefresh = task
        defer { deviceRefresh = nil }
        try await task.value
    }

    private func syncDrive() async {
        guard !refreshingDrive, peers[me.id]?.active == true else { return }
        refreshingDrive = true
        defer { refreshingDrive = false }
        keyCheckAt = Wire.now
        let broker = DriveBroker(api: api, me: me, identity: identity, pins: trust.pins)
        do {
            guard let (key, missing) = try await broker.resolve(prior: trust.drive) else {
                driveKey = nil
                queue.drive = nil
                cloudIssue = "等待另一台已批准设备同步云盘密钥"
                return
            }
            try Task.checkCancellation()
            if trust.drive == nil {
                var next = trust
                next.drive = key.fingerprint
                try await vault.save(next, .trust, "account")
                trust.drive = key.fingerprint
            }
            guard !stopped else { return }
            driveKey = key
            queue.drive = key
            cloudIssue = nil
            if !missing.isEmpty { try await broker.provision(key, missing: missing, devices: Array(peers.values)) }
        } catch {
            if Task.isCancelled { return }
            if error as? PaError == .mismatch {
                driveKey = nil
                queue.drive = nil
            }
            cloudIssue = friendly(error)
            handle(error, visible: false)
        }
    }

    /// Keep the account summary aligned with the validated server page.
    /// No extra control request is needed when the drive isn't being viewed.
    func applyUsage(_ page: DrivePage) throws {
        guard page.user.id == user.id, page.user.username == user.username, page.user.role == user.role,
              page.user.quota_bytes == page.quota_bytes, page.user.used_bytes == page.used_bytes,
              page.used_bytes >= 0, page.reserved_bytes >= 0, page.quota_bytes >= 0,
              page.available_bytes == max(0, max(0, page.quota_bytes - page.used_bytes) - page.reserved_bytes)
        else { throw PaError.mismatch }
        if user != page.user { user = page.user }
    }

    func readEvents() async throws {
        guard let start = eventCursor else { return }
        let waitSeconds = min(driveKey == nil ? 4 : 15, max(1, heartbeatAt + 25 - Wire.now))
        let page: Events
        do {
            page = try await api.events(after: start, waitMS: longPoll ? waitSeconds * 1000 : nil)
        } catch PaError.api(400, _) where longPoll {
            longPoll = false
            page = try await api.events(after: start)
        }
        guard page.cursor >= start, page.cursor == (page.events.last?.seq ?? start),
              page.events.allSatisfy({ $0.seq > start && Wire.validID($0.id) && Wire.validID($0.peer) })
        else { throw PaError.mismatch }
        if page.events.isEmpty { return }
        if page.events.contains(where: { $0.type == "device" }) { try await refreshDevices() }
        var compact = false, quotaChanged = false
        for event in page.events {
            try Task.checkCancellation()
            // DriveView observes cloudVersion. Reload once per page, even if
            // several quota edits arrived while this device was suspended.
            if event.type == "quota" {
                guard event.id == me.id, event.peer == me.id else { throw PaError.mismatch }
                quotaChanged = true
                continue
            }
            if event.type == "signal" {
                var incoming = event
                if incoming.signal == nil, queue.direct?.eligible(event.peer) == true {
                    incoming.signal = try? await api.signal(event.id)
                }
                if let envelope = incoming.signal, envelope.kind == "files" {
                    queue.direct?.receive(incoming,envelope:envelope)
                } else {
                    await signal?(incoming)
                }
                continue
            }
            if event.type == "retract" { queue.direct?.retract(event.id) }
            compact = true
            if let history, history.peer.id == event.peer, ["message","read","retract"].contains(event.type) {
                do { try await history.update(event.id, event: event.type) }
                catch PaError.api(404, _) { continue }
                catch PaError.api(403, _) { continue }
            }
        }
        if compact { try await refreshThreads() }
        if quotaChanged { cloudVersion += 1 }
        eventCursor = page.cursor
    }

    func setFileConsent(_ peer: Device, allow: Bool) async throws {
        guard let current = peers[peer.id], current.active, current.user_id == peer.user_id,
              current.public_key == peer.public_key, current.user_id != me.user_id,
              !stopped, let direct = queue.direct else { throw PaError.mismatch }
        if !allow { direct.block(peer.id) }
        _ = try await api.direct(peer.id,allow:allow)
        try await refreshDevices()
        if allow { direct.unblock(peer.id) }
    }

    func select(_ id: String) {
        guard ready, let target = peers[id], target.active, target.id != me.id else { return }
        if selectedPeer == id, history?.peer.id == id { history?.foreground(foreground); return }
        history?.foreground(false)
        selectedPeer = id
        let model = History(me: me, peer: target, api: api, identity: identity, vault: vault)
        model.onError = { [weak self] error in self?.handle(error, visible: false) }
        history = model
        model.foreground(foreground)
        Task { await model.load() }
    }
    func closeHistory() {
        history?.foreground(false)
        history = nil
        selectedPeer = nil
        saveDrafts()
    }

    func draft(_ id: String) -> Draft { drafts[id] ?? Draft() }
    func changeDraft(_ id: String, _ draft: Draft) {
        drafts[id] = draft
        draftSaves[id]?.cancel()
        draftSaves[id] = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(350))
                try await self?.persist(id, draft)
            } catch { if !Task.isCancelled { self?.handle(error) } }
        }
    }
    private func saveDrafts() {
        for (id, task) in draftSaves {
            task.cancel()
            let value = draft(id)
            Task { [self] in
                do { try await persist(id, value) } catch { handle(error) }
            }
        }
        draftSaves.removeAll()
    }
    private func persist(_ id: String, _ draft: Draft) async throws {
        if draft.empty { try await vault.remove(.drafts, id) }
        else { try await vault.save(draft, .drafts, id) }
    }

    func send(_ draft: Draft, to peerID: String, clear: Bool = false) async throws {
        guard !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard let peer = peers[peerID], peer.active, peer.id != me.id, !stopped else { throw PaError.mismatch }
        let payload = Payload(id: Wire.id(), from: me.id, to: peer.id, kind: .text,
                              text: draft.text, reply_to: draft.reply, quote: draft.quote)
        let identity = self.identity
        let packet = try await offload { try identity.seal(payload, peerKey: peer.public_key) }
        let out = API.Outbound(id: payload.id, to: peer.id, body: packet, transfer_id: nil)
        let record = LocalText(wire: out, created: Wire.now)
        try await vault.save(record, .outbox, record.id)
        pending.append(record)
        if clear && self.draft(peerID) == draft { changeDraft(peerID, Draft()) }
        flushOutbox()
    }
    func removePending(_ id: String) async throws {
        guard !sending.contains(id) else { throw PaError.invalid("正在发送，稍后再试") }
        try await vault.remove(.outbox, id)
        pending.removeAll { $0.id == id }
        sendErrors[id] = nil
    }
    func retry(_ id: String) { sendErrors[id] = nil; flushOutbox() }
    private func flushOutbox() {
        guard !stopped, foreground, mailing == nil, !pending.isEmpty else { return }
        lastMailAttempt = Wire.now
        let generation = mailGeneration
        mailing = Task { [weak self] in
            guard let self else { return }
            defer { if generation == mailGeneration { mailing = nil } }
            while !Task.isCancelled, let record = pending.first(where: { self.sendErrors[$0.id] == nil }) {
                guard peers[record.wire.to]?.active == true else {
                    sendErrors[record.id] = "设备不可用"
                    continue
                }
                sending.insert(record.id)
                defer { sending.remove(record.id) }
                do {
                    let delivered = try await api.deliver(record.wire)
                    guard delivered.from == me.id else { throw PaError.mismatch }
                    try await vault.remove(.outbox, record.id)
                    pending.removeAll { $0.id == record.id }
                    await accept(delivered)
                } catch {
                    if Task.isCancelled { return }
                    handle(error, visible: false)
                    if (error as? PaError)?.permanent == true { sendErrors[record.id] = friendly(error) }
                    else { return }
                }
            }
        }
    }
    private func accept(_ message: Message) async {
        do {
            if let history, message.to == history.peer.id { try await history.insert([message]) }
            try await refreshThreads()
        } catch { handle(error, visible: false) }
    }
}
