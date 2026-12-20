import Foundation
import Observation

/// Only the next tap on a friend uses this preference. Conversations, drafts
/// and pending messages keep their original device IDs throughout a refresh.
struct FriendTargets {
    private(set) var saved: [String:String]
    private(set) var pending: [String:String] = [:]
    private var confirmed: Set<String> = []
    private var settledDuringRead: Set<String> = []

    init(saved: [String:String] = [:]) { self.saved = saved }

    // Desk serializes roster reads. A write completed after a read began
    // wins over that response, including when the write failed locally.
    mutating func beginRead() { settledDuringRead.removeAll() }

    mutating func update(_ devices: [String:Device], owner: String) {
        for (friend, id) in saved {
            guard friend != owner, let d = devices[id], d.user_id == friend, d.active else {
                saved[friend] = nil
                pending[friend] = nil
                confirmed.remove(friend)
                continue
            }
            if d.account_friend != true { pending[friend] = nil; confirmed.remove(friend) }
            if pending[friend] == nil && !settledDuringRead.contains(friend) { confirmed.remove(friend) }
        }
        for d in devices.values where d.active && d.user_id != owner && d.account_friend == true && d.friend_last == true {
            guard pending[d.user_id] == nil, !settledDuringRead.contains(d.user_id) else { continue }
            saved[d.user_id] = d.id
            confirmed.insert(d.user_id)
        }
    }

    mutating func remember(_ device: Device, owner: String) {
        let friend = device.user_id
        guard device.active, friend != owner else { return }
        if saved[friend] != device.id { confirmed.remove(friend) }
        saved[friend] = device.id
        if device.account_friend == true && !confirmed.contains(friend) { pending[friend] = device.id }
    }

    mutating func finish(_ friend: String, device: String, success: Bool) {
        guard pending[friend] == device else { return }
        pending[friend] = nil
        settledDuringRead.insert(friend)
        if success { confirmed.insert(friend) }
    }

    func target(_ friend: String, group: [Device], peers: [String:Device], threads: [Conversation]) -> Device? {
        let eligible = group.compactMap { d -> Device? in
            guard d.active, d.user_id == friend, let current = peers[d.id], current.active,
                  current.user_id == friend, current.public_key == d.public_key else { return nil }
            return current
        }
        if let previous = eligible.first(where: { $0.id == saved[friend] }) { return previous }
        let ids = Set(eligible.map(\.id))
        let latest = threads.lazy.filter { ids.contains($0.id) && $0.latest_id != nil }
            .max { $0.latest_seq < $1.latest_seq }
        if let latest { return peers[latest.id] }
        return eligible.first(where: \.online) ?? eligible.first
    }
}

@MainActor @Observable
final class Desk {
    private(set) var me: Device
    private(set) var user: User
    let api: API
    let padot: DotSession?
    let identity: Identity
    let vault: LocalVault
    let queue: TransferQueue
    let diagnostics = DiagnosticMode()
    let historySync: HistorySync
    let historyDirect: DirectHistory?
    private(set) var peers: [String: Device] = [:]
    private(set) var threads: [Conversation] = []
    private var friendTargets = FriendTargets()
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
    @ObservationIgnored var controlInterrupted: (() -> Void)?
    @ObservationIgnored var verifyRemote: (([String:Device]) -> Void)?
    typealias RosterReceiver = @MainActor ([Device]) -> Void
    @ObservationIgnored var beginRemoteRoster: (@MainActor () -> RosterReceiver?)?
    @ObservationIgnored private var foreground = false
    @ObservationIgnored private var stopped = false
    @ObservationIgnored private var trust = LocalTrust()
    @ObservationIgnored private var unlock: RecoveryKey?
    @ObservationIgnored private var eventCursor: Int?
    @ObservationIgnored private var heartbeatAt = 0
    @ObservationIgnored private var keyCheckAt = 0
    @ObservationIgnored private var polling: Task<Void, Never>?
    @ObservationIgnored private var mailing: Task<Void, Never>?
    @ObservationIgnored private var lastMailAttempt = 0
    @ObservationIgnored private var mailGeneration = 0
    @ObservationIgnored private var draftSaves: [String:Task<Void,Never>] = [:]
    @ObservationIgnored private var targetSave: Task<Void,Never>?
    @ObservationIgnored private var targetWrites: [String:Task<Void,Never>] = [:]
    @ObservationIgnored private var deviceRefresh: Task<Void, Error>?
    @ObservationIgnored private var refreshingDrive = false
    @ObservationIgnored private var threadGeneration = 0
    @ObservationIgnored private var initialized = false
    @ObservationIgnored private var longPoll = true

    init(account: Account, api: API, identity: Identity, vault: LocalVault, link: any ArchiveTransport,
         directFactory: FileTransportFactory? = nil, historyFactory: FileTransportFactory? = nil) {
        me = account.device
        unlock = account.unlock
        user = account.user
        self.api = api
        padot = account.user.padot_v1 == 1 && account.device.active ? DotSession(api:api) : nil
        self.identity = identity
        self.vault = vault
        historySync = HistorySync(api: api, store:vault.chats)
        historyDirect = historyFactory.map {
            DirectHistory(me:account.device,identity:identity,api:api,store:vault.chats,factory:$0)
        }
        queue = TransferQueue(me:account.device,identity:identity,api:api,vault:vault,
                              link:link,directFactory:directFactory,smallFileBytes:account.user.small_file_bytes,
                              transferOffers:account.user.transfer_offers == 1)
        queue.finished = { [weak self] message in
            guard let self else { return }
            cloudVersion += 1
            if let message { Task { await self.accept(message) } }
        }
        queue.failed = { [weak self] error in self?.handle(error, visible: false) }
        historySync.onError = { [weak self] error in self?.handle(error, visible: false) }
        historySync.onStored = { [weak self] ids in await self?.history?.refreshCached(ids) }
        historyDirect?.onError = { [weak self] error in self?.handle(error, visible:false) }
        historySync.fill = { [weak self] index, peer in
            guard let self, self.foreground, self.historySync.enabled else { return [] }
            return try await self.historyDirect?.fetch(index,peer:peer) ?? []
        }
    }

    var own: [Device] { ordered.filter { $0.user_id == user.id } }
    var friends: [Device] { ordered.filter { $0.user_id != user.id } }
    var friendSync: Bool { peers.values.contains { $0.account_friend != nil } }
    func friendTarget(_ friend: String, group: [Device]) -> Device? {
        guard friend != user.id else { return nil }
        return friendTargets.target(friend, group: group, peers: peers, threads: threads)
    }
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
        friendTargets = FriendTargets(saved: try await vault.load([String:String].self, .friendTargets, user.id) ?? [:])
        drafts = try await vault.list(Draft.self, .drafts)
        pending = try await vault.list(LocalText.self, .outbox).values.sorted { $0.created < $1.created }
        try await queue.restore()
        initialized = true
    }

    func start() {
        guard !stopped, polling == nil else { return }
        foreground = true
        historySync.setActive(true)
        history?.foreground(true)
        polling = Task { [weak self] in
            var initial = true
            var failures = 0
            while !Task.isCancelled {
                guard let self, !stopped else { return }
                do {
                    try await restore()
                    if initial || Wire.now - heartbeatAt >= 25 {
                        try await api.heartbeat(fileDirect:queue.direct != nil,
                                                historyDirect:historyDirect != nil && (user.history_sync == 1 || historySync.enabled))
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
                        if let history { await history.load() }
                    }
                    if initial || Wire.now - lastMailAttempt >= 10 { flushOutbox() }
                    initial = false
                    try await readEvents()
                    failures = 0
                } catch {
                    if Task.isCancelled || stopped { return }
                    online = false
                    diagnostics.cancelTURNTest()
                    heartbeatAt = 0
                    queue.direct?.disconnect()
                    historyDirect?.disconnect()
                    status = friendly(error)
                    if (error as? PaError)?.permanent == true { verifyRemote?([:]) }
                    else { controlInterrupted?() }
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
        diagnostics.stop()
        foreground = false
        polling?.cancel()
        polling = nil
        mailing?.cancel()
        mailGeneration += 1
        mailing = nil
        deviceRefresh?.cancel()
        history?.foreground(false)
        historySync.setActive(false)
        historyDirect?.disconnect()
        queue.setActive(false)
        saveDrafts()
        verifyRemote?([:])
    }
    func shutdown() {
        stopped = true
        padot?.invalidate()
        for write in targetWrites.values { write.cancel() }
        pause()
        queue.shutdown()
        driveKey = nil
        unlock = nil
        historySync.lock()
        history?.foreground(false)
        history = nil
        invalidated = nil
        signal = nil
        verifyRemote = nil
        beginRemoteRoster = nil
        controlInterrupted = nil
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
        let update = try await api.threads(history: historySync.enabled)
        guard generation == threadGeneration, !stopped else { return }
        guard update.event_cursor >= 0, Set(update.conversations.map(\.id)).count == update.conversations.count
        else { throw PaError.mismatch }
        // Only the very first compact snapshot can set the event starting point.
        if eventCursor == nil { eventCursor = update.event_cursor }
        threads = update.conversations.filter { $0.id != me.id && Wire.validID($0.id) }
    }
    func refreshDevices() async throws {
        // A device change may arrive while the previous request is in flight.
        // Wait for a read started after the change before consuming that event.
        if let prior = deviceRefresh {
            try await prior.value
            try Task.checkCancellation()
            if let next = deviceRefresh, next != prior { try await next.value; return }
        }
        let task = Task { @MainActor [weak self] in
            guard let self, !stopped else { return }
            friendTargets.beginRead()
            // Bind this response to the viewer present when the GET starts.
            let receiveRoster = beginRemoteRoster?()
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
            let historyOnline = Set(peers.values.filter { DirectHistory.eligible($0,me:self.me) }.map(\.id))
            me = current
            peers = devices
            let previous = friendTargets.saved
            friendTargets.update(devices, owner: user.id)
            if friendTargets.saved != previous { saveTargets() }
            queue.devices(devices)
            if let selectedPeer, devices[selectedPeer]?.active != true { closeHistory() }
            verifyRemote?(devices)
            receiveRoster?(list)
            await syncDrive()
            if let history, historySync.enabled,
               devices.values.contains(where: { DirectHistory.eligible($0,me:self.me) && !historyOnline.contains($0.id) }) {
                history.retryMissing()
            }
        }
        deviceRefresh = task
        defer { if deviceRefresh == task { deviceRefresh = nil } }
        try await task.value
    }

    private func syncDrive() async {
        guard !refreshingDrive, peers[me.id]?.active == true else { return }
        refreshingDrive = true
        defer { refreshingDrive = false }
        keyCheckAt = Wire.now
        let broker = DriveBroker(api: api, me: me, identity: identity, pins: trust.pins, unlock: unlock)
        do {
            guard let (key, missing) = try await broker.resolve(prior: trust.drive) else {
                driveKey = nil
                queue.drive = nil
                historySync.lock()
                historyDirect?.disconnect()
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
            unlock = nil
            queue.drive = key
            cloudIssue = nil
            if !missing.isEmpty { try await broker.provision(key, missing: missing, devices: Array(peers.values)) }
            let changed = historySync.context?.drive?.currentID != key.currentID
            try await historySync.enable(ChatContext(me: me, identity: identity, roster: peers, drive: key))
            if historySync.enabled && foreground { historyDirect?.update(peers) } else { historyDirect?.disconnect() }
            if changed, historySync.enabled, let history { Task { await history.load() } }
        } catch {
            if Task.isCancelled { return }
            if error as? PaError == .mismatch {
                driveKey = nil
                queue.drive = nil
                historySync.lock()
                historyDirect?.disconnect()
            }
            cloudIssue = friendly(error)
            handle(error, visible: false)
        }
    }

    /// Keep the account summary aligned with the validated server page.
    /// No extra control request is needed when the drive isn't being viewed.
    func applyUsage(_ page: DrivePage) throws {
        let cap = page.file_quota_bytes ?? page.quota_bytes
        let used = page.file_used_bytes ?? page.used_bytes
        guard page.user.id == user.id, page.user.username == user.username, page.user.role == user.role,
              page.user.quota_bytes == page.quota_bytes, page.user.used_bytes == page.used_bytes,
              cap >= 0, used >= 0, used <= page.used_bytes, page.reserved_bytes >= 0, page.quota_bytes >= 0,
              cap <= page.quota_bytes, page.used_bytes - used == (page.chat_bytes ?? 0),
              page.available_bytes == max(0, max(0, cap - used) - page.reserved_bytes)
        else { throw PaError.mismatch }
        if user != page.user { user = page.user }
    }

    func changedStorage() {
        cloudVersion += 1
        historySync.retry()
        if let history { Task { await history.load() } }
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
        var compact = false, quotaChanged = false, timelineChanged = false, migrate = false
        for event in page.events {
            try Task.checkCancellation()
            // DriveView observes cloudVersion. Reload once per page, even if
            // several quota edits arrived while this device was suspended.
            if event.type == "quota" {
                guard event.id == me.id, event.peer == me.id else { throw PaError.mismatch }
                quotaChanged = true
                migrate = true
                continue
            }
            if event.type == "history_clear" {
                guard event.id == user.id, event.peer == me.id else { throw PaError.mismatch }
                quotaChanged = true
                timelineChanged = history != nil
                migrate = true
                continue
            }
            if event.type == "history" {
                compact = true
                if history?.peer.id == event.peer { timelineChanged = true }
                continue
            }
            if event.type == "offer" {
                do { try await queue.offerChanged(event) }
                catch PaError.api(404,_) { continue }
                catch PaError.api(403,_) { continue }
                if history?.peer.id == event.peer { timelineChanged = true }
                continue
            }
            if event.type == "signal" {
                var incoming = event
                if incoming.signal == nil, queue.direct?.eligible(event.peer) == true ||
                    queue.expectsSignal(event.peer) || historyDirect?.eligible(event.peer) == true {
                    incoming.signal = try? await api.signal(event.id)
                }
                if let envelope = incoming.signal, envelope.kind == "files" {
                    await queue.receiveSignal(incoming,envelope:envelope)
                } else if let envelope = incoming.signal, envelope.kind == "history" {
                    historyDirect?.receive(incoming,envelope:envelope)
                } else {
                    await signal?(incoming)
                }
                continue
            }
            if event.type == "retract" { queue.retract(event.id) }
            if event.type == "message" { migrate = true }
            compact = true
            if let history, history.peer.id == event.peer, ["message","read","retract"].contains(event.type),
               event.type == "message" || history.rows.contains(where: { $0.id == event.id }) {
                if event.type == "message", historySync.enabled { timelineChanged = true; continue }
                do { try await history.update(event.id, event: event.type) }
                catch PaError.api(404, _) { continue }
                catch PaError.api(403, _) { continue }
            } else if event.type == "retract" || event.type == "read" {
                if let local = try await vault.chats.row(event.id), try local.message.peer(me.id) == event.peer {
                    let old = local.message
                    let retracted = old.retracted || event.type == "retract"
                    let row = IndexRow(id: old.id, seq: old.seq, from: old.from, to: old.to,
                                       created_at: old.created_at, transfer_id: old.transfer_id,
                                       read_at: old.read_at ?? Wire.now, retracted: retracted,
                                       archived: !retracted && old.archived == true, available: !retracted)
                    _ = try await vault.chats.reconcile([row], expected: vault.chats.generation)
                }
            }
        }
        if compact { try await refreshThreads() }
        if migrate { historySync.retry() }
        if timelineChanged, let history { Task { await history.load() } }
        if quotaChanged { cloudVersion += 1 }
        eventCursor = page.cursor
    }

    func setFileConsent(_ peer: Device, allow: Bool) async throws {
        guard let current = peers[peer.id], current.active, current.user_id == peer.user_id,
              current.public_key == peer.public_key, current.user_id != me.user_id,
              !stopped, let direct = queue.direct else { throw PaError.mismatch }
        if !allow { queue.block(peer.id) }
        _ = try await api.direct(peer.id,allow:allow)
        try await refreshDevices()
        if allow { direct.unblock(peer.id) }
    }

    private func saveTargets() {
        let saved = friendTargets.saved, prior = targetSave, id = user.id
        targetSave = Task { [weak self, vault] in
            await prior?.value
            do { try await vault.save(saved, .friendTargets, id) }
            catch { self?.handle(error) }
        }
    }

    private func rememberFriend(_ target: Device) {
        let friend = target.user_id
        guard friend != user.id else { return }
        let previous = friendTargets.saved[friend]
        friendTargets.remember(target, owner: user.id)
        if previous != target.id { saveTargets() }
        guard friendTargets.pending[friend] != nil, targetWrites[friend] == nil else { return }
        // One writer per friend. While it is waiting, taps only replace the
        // pending destination. Never replay the intermediate selections.
        targetWrites[friend] = Task { [weak self] in
            guard let self else { return }
            defer { targetWrites[friend] = nil }
            while !stopped, let device = friendTargets.pending[friend],
                  let d = peers[device], d.active, d.account_friend == true, d.user_id == friend {
                do {
                    try await api.lastDevice(friend, device: device)
                    friendTargets.finish(friend, device: device, success: true)
                } catch {
                    guard !stopped else { return }
                    handle(error, visible: false)
                    if friendTargets.pending[friend] == device {
                        friendTargets.finish(friend, device: device, success: false)
                        alert = "上次打开的设备未能同步，已保留在本机"
                    }
                }
            }
        }
    }

    func select(_ id: String) {
        guard !stopped, ready, let target = peers[id], target.active, target.id != me.id else { return }
        rememberFriend(target)
        if selectedPeer == id, history?.peer.id == id { history?.foreground(foreground); return }
        history?.foreground(false)
        selectedPeer = id
        let model = History(me: me, peer: target, api: api, identity: identity, vault: vault, sync: historySync)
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

    func submit(_ caption: Draft, attachments: [StagedAttachment], to peer: Device) async throws {
        guard !stopped, selectedPeer == peer.id, let current = peers[peer.id], current.active,
              current.user_id == peer.user_id, current.public_key == peer.public_key,
              attachments.allSatisfy({ $0.matches(peer) }), Set(attachments.map(\.id)).count == attachments.count
        else { throw PaError.invalid("目标会话已切换，请在原会话重新发送") }
        if attachments.isEmpty { try await send(caption,to:peer.id,clear:true); return }
        for (index,attachment) in attachments.enumerated() {
            try Task.checkCancellation()
            try await queue.enqueueDraft(attachment,to:peer,caption:index == 0 ? caption : Draft())
            if index == 0, draft(peer.id) == caption { changeDraft(peer.id,Draft()) }
        }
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
        historySync.retry()
        do {
            if let history, message.to == history.peer.id { try await history.insert([message]) }
            else if let peer = peers[message.to], message.from == me.id, !message.retracted {
                let body = try identity.read(message, me: me.id, peer: peer)
                _ = try await vault.chats.merge([ChatRow(message: message.metadata(), body: body)])
            }
            try await refreshThreads()
        } catch { handle(error, visible: false) }
    }
}
