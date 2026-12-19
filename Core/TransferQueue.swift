import Foundation
import Observation

/// A composer draft has neither an outbound message nor a published drive entry. It is kept
/// outside the transfer queue until the user presses Send in this exact conversation.
struct StagedAttachment: Codable, Identifiable, Equatable {
    let item: DriveItem
    let peer, owner, publicKey: String
    let order: Int
    var id: String { item.id }
    func matches(_ recipient: Device) -> Bool {
        peer == recipient.id && owner == recipient.user_id && publicKey == recipient.public_key
    }
    func validate(me: Device) throws {
        guard peer != me.id, Wire.validID(peer), Wire.validID(owner), order >= 0 else { throw PaError.mismatch }
        _ = try Wire.b64(publicKey,length:32)
        try item.validate(id:id)
    }
}

struct Ticket: Codable, Identifiable {
    let upload: Bool
    let sender, recipient: String
    let item: DriveItem
    let message: API.Outbound?
    let entry: DriveEntry?
    // Absent on legacy jobs and personal-drive downloads. Only a validated
    // incoming chat message can authorize opportunistic peer discovery.
    var sourceMessage: String? = nil
    // Absent on pre-offer tickets. Never reinterpret a restored legacy upload.
    var offer: FileOffer?
    var offerAttempted: Bool?
    var offerPaused: Bool?
    var peerKey: String?
    var offered: Bool { message?.offer_size != nil || offer != nil }
    var endpoint: String { upload ? recipient : sender }
    var created = Wire.now
    var completed = false
    var id: String { item.id }
    var file: Manifest { item.attachment }

    func validate(me: Device) throws {
        guard Wire.validID(sender), Wire.validID(recipient) else { throw PaError.mismatch }
        try item.validate(id: id)
        if upload {
            guard sourceMessage == nil, sender == me.id, entry?.id == id,
                  (sender == recipient && message == nil) ||
                  (message?.transfer_id == id && message?.to == recipient) else { throw PaError.mismatch }
        } else if message != nil || entry != nil { throw PaError.mismatch }
        if let sourceMessage {
            guard Wire.validID(sourceMessage), recipient == me.id, sender != me.id else { throw PaError.mismatch }
        }
        if offered {
            guard sender != recipient, let peerKey else { throw PaError.mismatch }
            _ = try Wire.b64(peerKey,length:32)
            if upload {
                guard message?.offer_size == file.size, message?.offer_direct == true else { throw PaError.mismatch }
            } else if sourceMessage == nil { throw PaError.mismatch }
            try offer?.validate(self)
        }
    }
}

@Observable @MainActor
final class TransferJob: Identifiable {
    enum Phase: Equatable {
        case queued, uploading, downloading, committing, checking, paused, failed, done
        case waiting, connecting, retrying, closed
        var label: String {
            switch self {
            case .queued: return "本机排队"
            case .uploading: return "正在归档"
            case .downloading: return "正在下载"
            case .committing: return "正在发布"
            case .checking: return "正在校验"
            case .paused: return "已暂停"
            case .failed: return "传输失败"
            case .done: return "已校验保存"
            case .waiting: return "等待传输"
            case .connecting: return "正在直连"
            case .retrying: return "已排队，稍后重试"
            case .closed: return "已结束"
            }
        }
        var active: Bool { [.uploading,.downloading,.committing,.checking,.connecting].contains(self) }
    }

    nonisolated let id: String
    var ticket: Ticket
    var done: Int = 0
    var directBytes: Int = 0
    var phase: Phase
    var reason: String?
    var retryOnForeground = false
    var archiveRemoved = false
    var acceptedHere = false
    var pending: Bool { phase == .waiting || phase == .retrying }
    var busy: Bool { phase.active || phase == .queued || pending }
    // Only a verified server receipt separates delivery from the optional cloud copy.
    // A thumbnail or a completed upload does not imply that the recipient has the file.
    var delivered: Bool { ticket.upload && ticket.offer?.delivered == true }
    var backgroundCopy: Bool { delivered && phase != .done && phase != .closed && ticket.offer?.terminal == false }
    var attention: Bool { !backgroundCopy && (busy || phase == .failed) }
    var localReady: Bool { phase == .done || delivered }
    var showsProgress: Bool { phase.active && !backgroundCopy }
    var backupLabel: String {
        switch phase {
        case .failed: return "云端副本未完成"
        case .retrying: return "等待重试"
        case .committing: return "正在保存云端副本"
        default: return phase.label
        }
    }
    var label: String {
        if let offer = ticket.offer {
            if phase == .closed { return offer.terminal ? offer.status : phase.label }
            if delivered { return "对方已接收" }
            if phase == .waiting {
                if ticket.upload { return offer.status }
                return offer.directOnly ? "等待直连 · 仅直连" : "等待对方发送"
            }
            if phase == .done, ticket.upload, !archiveRemoved { return offer.status }
            if ticket.upload, phase == .uploading || phase == .committing { return "发送中" }
        }
        if phase == .done && ticket.upload { return archiveRemoved ? "本机副本" : "已归档" }
        return phase.label
    }

    init(_ ticket: Ticket, restored: Bool = false) {
        id = ticket.id
        self.ticket = ticket
        let recoverSend = ticket.offered && ticket.upload && ticket.offerPaused != true
        phase = ticket.completed ? .done : (restored && !recoverSend ? .paused : .queued)
        if ticket.offer?.terminal == true && !ticket.completed { phase = .closed }
        if ticket.completed { done = ticket.file.size }
    }
}

/// One outstanding command per link. A slow cloud copy after a direct receipt must
/// not block the next invitation, accepted transfer or download.
@Observable @MainActor
final class TransferQueue {
    let me: Device
    let files: ArchiveStore
    let direct: DirectFiles?
    let transferOffers: Bool
    private(set) var offers = [String:FileOffer]()
    @ObservationIgnored private var poller: Task<Void,Never>?
    @ObservationIgnored private var pollCursor = 0
    @ObservationIgnored private let api: API
    @ObservationIgnored private let vault: LocalVault
    @ObservationIgnored private let pipe: TransferPipeline
    @ObservationIgnored private let backupPipe: TransferPipeline?
    @ObservationIgnored private let identity: Identity
    @ObservationIgnored private var runner: Task<Void, Never>?
    @ObservationIgnored private var backupRunner: Task<Void, Never>?
    @ObservationIgnored private var backupID: String?
    private(set) var jobs: [TransferJob] = []
    private(set) var staged = [StagedAttachment]()
    private(set) var editing = Set<String>()
    @ObservationIgnored private var nextOrder = 0
    private(set) var current: String?
    private(set) var preparing = 0
    var quotaFull = false
    @ObservationIgnored var finished: ((Message?) -> Void)?
    @ObservationIgnored var failed: ((Error) -> Void)?
    @ObservationIgnored var drive: DriveKey?
    @ObservationIgnored private var foreground = false
    @ObservationIgnored private var closed = false
    @ObservationIgnored private var peers: [String: Device] = [:]

    init(me: Device, identity: Identity, api: API, vault: LocalVault, link: any ArchiveTransport,
         directFactory: FileTransportFactory? = nil, smallFileBytes: Int? = nil, transferOffers: Bool = false) {
        self.me = me
        self.transferOffers = transferOffers
        self.api = api
        self.vault = vault
        self.identity = identity
        files = vault.files
        direct = directFactory.map { DirectFiles(me:me,identity:identity,api:api,store:vault.files,factory:$0) }
        pipe = TransferPipeline(api: api, link: link, store: vault.files, smallFileBytes:smallFileBytes)
        backupPipe = link.backgroundLink().map {
            TransferPipeline(api:api,link:$0,store:vault.files,smallFileBytes:smallFileBytes)
        }
    }

    func restore() async throws {
        let saved = try await vault.list(Ticket.self, .transfers)
        var drafts = try await vault.list(StagedAttachment.self,.staged)
        // A crash can occur after a queued transfer has been persisted but before its draft
        // metadata was removed. Prefer the paused transfer, never enqueue that draft a second time.
        for id in saved.keys where drafts.removeValue(forKey:id) != nil { try await vault.remove(.staged,id) }
        let attachments = drafts
        let files = self.files
        let device = me
        try await offload {
            for (id, ticket) in saved {
                guard id == ticket.id else { throw PaError.mismatch }
                try ticket.validate(me: device)
            }
            try files.prunePreviews()
            for (id, attachment) in attachments {
                guard id == attachment.id else { throw PaError.mismatch }
                try attachment.validate(me:device)
            }
            try files.pruneOrphans(keep: Set(saved.keys).union(attachments.keys))
        }
        jobs = saved.values.sorted(by: { $0.created > $1.created }).map { TransferJob($0, restored: true) }
        staged = attachments.values.sorted { $0.order < $1.order }
        nextOrder = staged.last?.order ?? 0
    }

    func devices(_ approved: [String:Device]) {
        peers = approved
        direct?.update(approved)
        for job in jobs where job.busy && (job.ticket.message != nil || job.ticket.offered) {
            let peer = peers[job.ticket.endpoint]
            if peer?.active != true || (job.ticket.offered && peer?.public_key != job.ticket.peerKey) { pause(job) }
        }
    }

    func setActive(_ active: Bool) {
        guard !closed else { return }
        foreground = active
        direct?.setActive(active)
        if active {
            for job in jobs where job.retryOnForeground && job.phase == .paused {
                job.retryOnForeground = false
                job.phase = .queued
            }
            pollOffers()
        } else {
            poller?.cancel()
            poller = nil
            if let job = find(current) { job.retryOnForeground = true }
            if let job = find(backupID) { job.retryOnForeground = true }
            runner?.cancel()
            backupRunner?.cancel()
            let link = pipe.link, backup = backupPipe?.link
            Task { await link.stop(); await backup?.stop() }
        }
    }

    func shutdown() {
        setActive(false)
        closed = true
        drive = nil
        finished = nil
        failed = nil
    }

    func find(_ id: String?) -> TransferJob? {
        guard let id else { return nil }
        return jobs.first { $0.id == id }
    }

    func drafts(for peer: Device) -> [StagedAttachment] { staged.filter { $0.matches(peer) } }

    func stage(for peer: Device, source: @escaping @Sendable (ArchiveStore,String) throws -> Manifest) async throws {
        try checkTarget(peer)
        guard !closed, foreground, nextOrder < Int.max else { throw CancellationError() }
        nextOrder += 1
        let order = nextOrder, id = Wire.id(), files = self.files
        preparing += 1
        defer { preparing -= 1 }
        do {
            let file = try await offload { try source(files,id) }
            try Task.checkCancellation()
            guard !closed, foreground, file.id == id else { throw CancellationError() }
            try checkTarget(peer)
            let kind = file.isFolder ? Kind.folder : Kind.classify(URL(fileURLWithPath:file.name))
            let value = StagedAttachment(item:DriveItem(id:id,kind:kind,attachment:file),peer:peer.id,
                                         owner:peer.user_id,publicKey:peer.public_key,order:order)
            try value.validate(me:me)
            try await vault.save(value,.staged,id)
            staged.append(value)
            staged.sort { $0.order < $1.order }
        } catch { try? files.remove(id); throw error }
    }

    func discardDraft(_ item: StagedAttachment, peer: Device) async throws {
        guard !closed, item.matches(peer), staged.contains(item), editing.insert(item.id).inserted else {
            throw PaError.mismatch
        }
        defer { editing.remove(item.id) }
        try await vault.remove(.staged,item.id)
        staged.removeAll { $0.id == item.id }
        let files = self.files
        try await offload { try files.remove(item.id) }
    }

    func enqueueDraft(_ draft: StagedAttachment, to peer: Device, caption: Draft) async throws {
        try checkTarget(peer)
        guard let drive, drive.owner == me.user_id else { throw PaError.invalid("等待可信设备同步云盘密钥") }
        guard !closed, foreground, draft.matches(peer), staged.contains(draft), editing.insert(draft.id).inserted else {
            throw PaError.mismatch
        }
        defer { editing.remove(draft.id) }
        let sender = me.id, identity = self.identity, offers = transferOffers
        let ticket = try await offload {
            let payload = Payload(id:Wire.id(),from:sender,to:peer.id,kind:draft.item.kind,text:caption.text,
                                  reply_to:caption.reply,quote:caption.quote,attachment:draft.item.attachment)
            let packet = try identity.seal(payload,peerKey:peer.public_key)
            let outgoing = API.Outbound(id:payload.id,to:peer.id,body:packet,transfer_id:draft.id,
                                        offer_size:offers ? draft.item.attachment.size : nil,offer_direct:offers ? true : nil)
            return Ticket(upload:true,sender:sender,recipient:peer.id,item:draft.item,
                          message:outgoing,entry:try drive.seal(draft.item),peerKey:offers ? peer.public_key : nil)
        }
        try checkTarget(peer)
        guard !closed, foreground else { throw CancellationError() }
        try await add(ticket)
        staged.removeAll { $0.id == draft.id }
        do { try await vault.remove(.staged,draft.id) }
        catch { failed?(error) }
    }

    /// Source access and snapshotting run outside the main actor. The upload target was fixed
    /// at confirmation and is checked again after the provider finishes materializing the file.
    func upload(to peer: Device?, caption: Draft = Draft(), hint: Kind? = nil,
                source: @escaping @Sendable (ArchiveStore, String) throws -> Manifest) async throws {
        guard let drive, drive.owner == me.user_id else { throw PaError.invalid("等待可信设备同步云盘密钥") }
        if let peer { try checkTarget(peer) }
        preparing += 1
        defer { preparing -= 1 }
        let id = Wire.id(), files = self.files, sender = me, identity = self.identity, offers = transferOffers
        let file = try await offload { try source(files, id) }
        do {
            try Task.checkCancellation()
            guard !closed, foreground, file.id == id else { throw CancellationError() }
            if let peer { try checkTarget(peer) }
            let ticket = try await offload {
                let kind = file.isFolder ? .folder : hint ?? Kind.classify(URL(fileURLWithPath: file.name))
                let item = DriveItem(id: file.id, kind: kind, attachment: file)
                let entry = try drive.seal(item)
                var outbound: API.Outbound?
                if let peer {
                    let payload = Payload(id: Wire.id(), from: sender.id, to: peer.id, kind: kind, text: caption.text,
                                          reply_to: caption.reply, quote: caption.quote, attachment: file)
                    let body = try identity.seal(payload, peerKey: peer.public_key)
                    outbound = API.Outbound(id:payload.id,to:peer.id,body:body,transfer_id:file.id,
                                            offer_size:offers ? file.size : nil,offer_direct:offers ? true : nil)
                }
                return Ticket(upload: true, sender: sender.id, recipient: peer?.id ?? sender.id,
                              item: item, message: outbound, entry: entry, peerKey:offers ? peer?.public_key : nil)
            }
            try await add(ticket)
        } catch {
            try? files.remove(id)
            throw error
        }
    }

    func forward(_ job: TransferJob, to device: Device) async throws {
        guard job.localReady else { throw PaError.invalid("请先下载并校验文件") }
        let item = job.ticket.item
        try await upload(to: device, hint: item.kind) { files, id in
            try files.duplicate(item.attachment, id: id)
        }
    }

    func download(_ item: DriveItem, sender: String, recipient: String, message: String? = nil,
                  offer: FileOffer? = nil) async throws {
        if let job = find(item.id) {
            guard job.ticket.item == item else { throw PaError.mismatch }
            if [.failed,.paused].contains(job.phase) { resume(job) }
            return
        }
        let origin = recipient == me.id && sender != me.id ? message : nil
        // A projected copy is not the original receiving endpoint. It can only open
        // a committed cloud copy after an explicit tap, never consent for another device.
        var offer = offer
        if offer == nil && transferOffers && origin != nil {
            // Backups deliberately carry no live consent state. A user tap may
            // resolve a retained offer or a normal pre-offer cloud archive.
            do { offer = try await api.fileOffer(item.id) }
            catch PaError.api(404,_) { }
        }
        if let offer {
            guard !offer.terminal, offer.from == sender, offer.to == recipient, offer.id == item.id,
                  offer.size == item.attachment.size, origin != nil || offer.stage == .cloud else { throw PaError.noAccess }
        }
        let scoped = origin == nil ? nil : offer
        try await add(Ticket(upload:false,sender:sender,recipient:recipient,item:item,
                             message:nil,entry:nil,sourceMessage:origin,offer:scoped,
                             peerKey:scoped == nil ? nil : peers[sender]?.public_key))
    }

    private func checkTarget(_ device: Device) throws {
        guard device.id != me.id, device.active, let trusted = peers[device.id], trusted.active,
              trusted.public_key == device.public_key, trusted.user_id == device.user_id else {
            throw PaError.invalid("目标设备已变更或失效")
        }
    }

    private func add(_ ticket: Ticket) async throws {
        try ticket.validate(me: me)
        guard !closed, find(ticket.id) == nil else { throw PaError.mismatch }
        try await vault.save(ticket, .transfers, ticket.id)
        if find(ticket.id) == nil { jobs.insert(TransferJob(ticket), at: 0) }
        pump()
    }

    func pause(_ job: TransferJob) {
        job.retryOnForeground = false
        if job.ticket.offered {
            direct?.forget(job.id)
            markPaused(job,true)
        }
        if current == job.id {
            direct?.forget(job.id)
            runner?.cancel()
        }
        else if backupID == job.id { backupRunner?.cancel() }
        else if job.phase == .queued || job.pending { job.phase = .paused }
    }

    func resume(_ job: TransferJob) {
        guard [.paused,.failed].contains(job.phase), !closed, current != job.id, backupID != job.id else { return }
        if job.ticket.offered { markPaused(job,false) }
        job.acceptedHere = false
        job.reason = nil
        job.phase = .queued
        pump()
    }

    func discardLocal(_ job: TransferJob) async throws {
        guard !job.busy, current != job.id, backupID != job.id else { throw PaError.invalid("请先暂停传输") }
        guard !job.ticket.upload || job.ticket.offer == nil || job.phase == .done || job.phase == .closed else {
            throw PaError.invalid("请先取消发送或完成归档")
        }
        direct?.forget(job.id)
        try await vault.remove(.transfers, job.id)
        jobs.removeAll { $0.id == job.id }
        let id = job.id, files = self.files
        try await offload { try files.remove(id) }
    }

    private func pump() {
        guard foreground, !closed else { return }
        if backupPipe != nil, backupRunner == nil,
           let job = jobs.last(where:{ $0.phase == .queued && $0.backgroundCopy && $0.id != current }) {
            backupID = job.id
            backupRunner = Task(priority:.utility) { [weak self] in
                guard let self else { return }
                await perform(job)
                backupID = nil
                backupRunner = nil
                pump()
            }
        }
        guard runner == nil, let job = jobs.last(where: {
            $0.phase == .queued && $0.id != backupID && (backupPipe == nil || !$0.backgroundCopy)
        }) else { return }
        current = job.id
        runner = Task { [weak self] in
            guard let self else { return }
            await perform(job)
            current = nil
            runner = nil
            pump()
        }
    }
    private func directProgress(_ id: String, _ bytes: Int) {
        guard current == id, let job = find(id) else { return }
        job.directBytes = bytes
    }
    private func progress(_ id: String, _ bytes: Int) {
        guard current == id || backupID == id, let job = find(id) else { return }
        job.done = bytes
        if !job.ticket.upload && job.done == job.ticket.file.size { job.phase = .checking }
    }
    private func perform(_ job: TransferJob) async {
        var ticket = job.ticket
        let update: TransferPipeline.Progress = { [weak self] bytes in await self?.progress(job.id, bytes) }
        do {
            try Task.checkCancellation()
            if ticket.offered {
                try await performOffer(job,progress:update)
                return
            }
            var delivered: Message?
            if ticket.upload {
                guard let drive, var entry = ticket.entry, drive.knows(entry.key_id) else {
                    throw PaError.invalid("请等待云盘密钥同步")
                }
                if entry.key_id != drive.currentID {
                    entry = try drive.seal(drive.open(entry, expected: entry.id))
                }
                if ticket.message != nil && peers[ticket.recipient]?.active != true { throw PaError.mismatch }
                job.phase = .uploading
                try await pipe.upload(ticket.file,sender:ticket.sender,to:ticket.recipient,kind:ticket.item.kind,progress:update)
                job.phase = .committing
                try await drive.publish(entry, api: api)
                if let message = ticket.message {
                    guard peers[message.to]?.active == true else { throw PaError.mismatch }
                    delivered = try await api.deliver(message)
                    guard let delivered, delivered.from == me.id else { throw PaError.mismatch }
                    direct?.remember(ticket.file,message:delivered)
                }
            } else {
                job.phase = .downloading
                job.directBytes = 0
                let onPeer: TransferPipeline.Progress = { [weak self] bytes in
                    await self?.directProgress(job.id,bytes)
                }
                try await pipe.download(ticket.file,sender:ticket.sender,to:ticket.recipient,kind:ticket.item.kind,
                                        message:ticket.sourceMessage,direct:direct,
                                        peerProgress:onPeer,progress:update)
            }
            ticket.completed = true
            try await vault.save(ticket, .transfers, ticket.id)
            job.ticket = ticket
            job.done = ticket.file.size
            job.phase = .done
            finished?(delivered)
        } catch {
            if job.phase == .closed { return }
            if Task.isCancelled || error is CancellationError {
                job.phase = .paused
                if job.retryOnForeground && foreground { job.retryOnForeground = false; job.phase = .queued }
            } else if ticket.offered, Self.retryable(error) {
                job.reason = friendly(error)
                waitForOffer(job,retry:true)
            } else {
                if ticket.offered { direct?.forget(job.id); markPaused(job,true) }
                if case PaError.api(409, "quota_exceeded") = error, !job.delivered { quotaFull = true }
                job.phase = .failed
                job.reason = friendly(error)
                failed?(error)
            }
        }
    }
}

// MARK: Single-file consent and background archival
extension TransferQueue {
    private func markPaused(_ job: TransferJob, _ value: Bool) {
        job.ticket.offerPaused = value
        let saved = job.ticket
        Task { [weak self] in
            guard let self, find(job.id) === job, job.ticket.offerPaused == value else { return }
            do { try await vault.save(saved,.transfers,job.id) }
            catch { failed?(error) }
        }
    }

    private static func retryable(_ error: Error) -> Bool {
        if error is ArchiveUnavailable || ArchiveUnavailable(error) != nil { return true }
        return (error as? PaError)?.permanent == false
    }

    private func requireActive(_ job: TransferJob) throws {
        try Task.checkCancellation()
        guard foreground, !closed, find(job.id) === job, job.phase != .closed,
              job.ticket.offerPaused != true else { throw CancellationError() }
        guard let peer = peers[job.ticket.endpoint], peer.active,
              peer.public_key == job.ticket.peerKey else { throw PaError.noAccess }
    }

    private func waitForOffer(_ job: TransferJob, retry: Bool = false) {
        guard job.phase != .closed, job.ticket.offerPaused != true else { return }
        job.phase = retry ? .retrying : .waiting
        guard poller == nil, foreground, !closed else { return }
        poller = Task { [weak self] in
            do { try await Task.sleep(for:.seconds(12)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            poller = nil
            pollOffers()
        }
    }

    private func pollOffers() {
        guard foreground, !closed else { return }
        let pending = jobs.filter(\.pending)
        // Event delivery is the fast path. Limit background presence recovery to
        // one small round even if the sender has hundreds of unanswered files.
        if !pending.isEmpty {
            for offset in 0..<min(pending.count,24) {
                pending[(pollCursor + offset) % pending.count].phase = .queued
            }
            pollCursor = (pollCursor + 24) % pending.count
            if let waiting = pending.first(where:\.pending) {
                waitForOffer(waiting,retry:waiting.phase == .retrying)
            }
        }
        pump()
    }

    private func cache(_ value: FileOffer) {
        if offers.count >= 256, offers[value.id] == nil,
           let first = offers.min(by:{ $0.value.updated_at < $1.value.updated_at }) {
            offers[first.key] = nil
        }
        offers[value.id] = value
    }

    @discardableResult private func update(_ value: FileOffer, job: TransferJob) async throws -> FileOffer {
        try value.validate(job.ticket)
        try requireActive(job)
        cache(value)
        if !value.directNow { direct?.forget(job.id) }
        if job.ticket.offer != value {
            job.ticket.offer = value
            try await vault.save(job.ticket,.transfers,job.id)
        }
        if value.terminal { job.phase = .closed; job.reason = nil; return value }
        try requireActive(job)
        return value
    }

    private func performOffer(_ job: TransferJob, progress: @escaping TransferPipeline.Progress) async throws {
        try requireActive(job)
        job.reason = nil
        let ticket = job.ticket
        var current: FileOffer?
        if ticket.offer != nil || ticket.offerAttempted == true {
            do { current = try await api.fileOffer(job.id) }
            catch PaError.api(404,_) where ticket.upload && ticket.offer == nil { /* No prior ack. */ }
        }
        if let outbound = ticket.message, ticket.offer == nil {
            try requireActive(job)
            let message: Message
            if current != nil {
                // Lost POST acknowledgement: recover the same card without publishing twice.
                message = try await api.message(outbound.id,history:true)
            } else {
                job.ticket.offerAttempted = true
                try await vault.save(job.ticket,.transfers,job.id)
                try requireActive(job)
                message = try await api.deliver(outbound)
            }
            guard message.from == me.id, message.to == outbound.to, message.id == outbound.id,
                  message.transfer_id == job.id, !message.retracted,
                  let state = current ?? message.offer else { throw PaError.mismatch }
            current = try await update(state,job:job)
            finished?(message)
        }
        guard let current else { throw PaError.mismatch }
        let state = try await update(current,job:job)
        guard !state.terminal else { return }
        if ticket.upload { try await sendOffer(job,state,progress:progress) }
        else { try await receiveOffer(job,state,progress:progress) }
    }

    private func requestCloud(_ job: TransferJob) async throws -> FileOffer {
        try requireActive(job)
        do { return try await update(api.fileOffer(job.id,action:.cloud),job:job) }
        catch PaError.api(409,_) {
            // Space may have been consumed between checking the offer and reserving it.
            return try await update(api.fileOffer(job.id),job:job)
        }
    }

    private func sendOffer(_ job: TransferJob, _ initial: FileOffer,
                           progress: @escaping TransferPipeline.Progress) async throws {
        var state = initial
        let ticket = job.ticket
        // Receipt was verified and persisted by update(). Hand the remaining work to
        // the separate link, rechecking the offer before any reservation or PUT.
        if job.backgroundCopy, backupPipe != nil, backupID != job.id {
            job.phase = .queued
            return
        }
        if state.canRequestCloud && (state.delivered || !state.peer_online) {
            state = try await requestCloud(job)
        }
        if state.terminal { return }
        if state.stage == .received && !state.can_cloud {
            try await complete(job)
            return
        }
        if [.waiting,.accepted,.received].contains(state.stage) {
            if state.directNow { try direct?.provide(ticket.file,offer:state) }
            waitForOffer(job)
            return
        }
        guard [.cloudRequested,.uploading,.cloud].contains(state.stage) else { throw PaError.mismatch }
        guard let drive, var entry = ticket.entry, drive.knows(entry.key_id) else {
            waitForOffer(job,retry:true)
            return
        }
        if entry.key_id != drive.currentID {
            entry = try drive.seal(drive.open(entry,expected:entry.id))
        }
        let clock = ArchiveTiming()
        clock.trace("archive_start")
        do {
            if state.stage != .cloud {
                job.phase = .uploading
                let target = backupID == job.id ? (backupPipe ?? pipe) : pipe
                try await target.upload(ticket.file,sender:ticket.sender,to:ticket.recipient,
                                        kind:ticket.item.kind,progress:progress)
                state = try await update(api.fileOffer(job.id),job:job)
            }
            if state.terminal { return }
            guard state.stage == .cloud else { throw PaError.mismatch }
            job.phase = .committing
            try await drive.publish(entry,api:api)
            try await complete(job)
            clock.trace("archive_done")
        } catch PaError.api(409,"quota_exceeded") {
            let next = try await update(api.fileOffer(job.id),job:job)
            if next.directNow { try direct?.provide(ticket.file,offer:next) }
            clock.trace("archive_retry")
            waitForOffer(job)
        } catch {
            if !Task.isCancelled && !(error is CancellationError) {
                clock.trace(Self.retryable(error) ? "archive_retry" : "archive_error")
            }
            throw error
        }
    }

    private func receiveOffer(_ job: TransferJob, _ initial: FileOffer,
                              progress: @escaping TransferPipeline.Progress) async throws {
        var state = initial
        let ticket = job.ticket
        if !job.acceptedHere {
            state = try await update(api.fileOffer(job.id,action:.accept),job:job)
            if state.terminal { return }
            guard state.accepted else { throw PaError.noAccess }
            job.acceptedHere = true
        }
        guard state.accepted else { throw PaError.noAccess }
        var verified = false
        if state.directNow {
            job.phase = .connecting
            do {
                if ticket.file.chunks == 0 {
                    let store = files
                    try await offload { try store.verify(ticket.file) }
                } else {
                    guard let direct else { throw PaError.disconnected }
                    let peerProgress: TransferPipeline.Progress = { [weak self] bytes in
                        await self?.directProgress(job.id,bytes)
                        await progress(bytes)
                    }
                    try await direct.receiveOffer(ticket.file,grant:state,progress:peerProgress)
                }
                verified = true
            } catch {
                try requireActive(job)
                let latest = try await update(api.fileOffer(job.id),job:job)
                if latest.terminal { return }
                // A sender can choose immediate archival during ICE setup. Only follow
                // that existing transition or a genuine transport failure.
                if latest.directNow {
                    guard ArchiveUnavailable(error) != nil else { throw error }
                    if !latest.can_cloud { waitForOffer(job); return }
                    state = try await requestCloud(job)
                } else {
                    guard [.cloudRequested,.uploading,.cloud].contains(latest.stage),
                          (error as? PaError) == .noAccess || ArchiveUnavailable(error) != nil else { throw error }
                    state = latest
                }
            }
        } else if state.delivered {
            // The received acknowledgement can have arrived even if its response was lost.
            let store = files
            verified = (try? await offload { try store.verify(ticket.file); return true }) == true
        }
        if !verified {
            if state.terminal { return }
            if state.stage == .received && !state.can_cloud {
                throw PaError.invalid("仅直连文件没有可用的云端副本")
            }
            guard state.stage == .cloud else { waitForOffer(job); return }
            job.phase = .downloading
            try await pipe.download(ticket.file,sender:ticket.sender,to:ticket.recipient,
                                    kind:ticket.item.kind,progress:progress)
        }
        try requireActive(job)
        job.phase = .checking
        let receipt = try await update(api.fileOffer(job.id,action:.received),job:job)
        guard receipt.delivered else { throw PaError.mismatch }
        try await complete(job)
    }

    private func complete(_ job: TransferJob) async throws {
        try requireActive(job)
        direct?.forget(job.id)
        job.ticket.completed = true
        try await vault.save(job.ticket,.transfers,job.id)
        job.done = job.ticket.file.size
        job.phase = .done
        finished?(nil)
    }
}

// MARK: Offer actions and event recovery
extension TransferQueue {
    func offerFor(_ id: String, fallback: FileOffer? = nil) -> FileOffer? {
        let saved = find(id)?.ticket.offer
        let cached = offers[id] ?? saved
        if let fallback, fallback.updated_at > (cached?.updated_at ?? 0) { return fallback }
        return cached ?? fallback
    }

    func sendNow(_ job: TransferJob) async throws {
        guard job.ticket.upload, !job.delivered, job.ticket.offer?.canRequestCloud == true, job.pending else {
            throw PaError.noAccess
        }
        let state = try await requestCloud(job)
        guard !state.terminal else { return }
        if job.pending { job.phase = .queued; pump() }
    }

    func stopOffer(_ value: FileOffer) async throws {
        let sending = value.from == me.id
        guard foreground, !closed, !value.delivered, sending || value.to == me.id,
              value.canDecline || (sending && value.stage == .cloudRequested) else { throw PaError.noAccess }
        let job = find(value.id)
        if let job {
            try value.validate(job.ticket)
            if job.busy { pause(job) }
        }
        let state = try await api.fileOffer(value.id,action:sending ? .cancel : .decline)
        guard state.id == value.id, state.from == value.from, state.to == value.to,
              state.message_id == value.message_id, state.size == value.size, state.terminal else {
            throw PaError.mismatch
        }
        try await closeOffer(state,job:job)
    }

    private func closeOffer(_ state: FileOffer, job: TransferJob?) async throws {
        cache(state)
        direct?.forget(state.id)
        guard let job else { return }
        if current == job.id { runner?.cancel() }
        if backupID == job.id { backupRunner?.cancel() }
        job.ticket.offer = state
        job.ticket.offerPaused = true
        job.retryOnForeground = false
        job.reason = nil
        if !job.ticket.completed { job.phase = .closed }
        if state.stage == .deleted { job.archiveRemoved = true }
        try await vault.save(job.ticket,.transfers,job.id)
    }

    func retract(_ id: String) {
        direct?.retract(id)
        for job in jobs where job.ticket.offered && (job.ticket.message?.id == id || job.ticket.sourceMessage == id) {
            if job.ticket.completed { continue }
            pause(job)
            job.phase = .closed
        }
    }

    func block(_ peer: String) {
        direct?.block(peer)
        for job in jobs where job.ticket.offered && job.ticket.endpoint == peer && job.busy { pause(job) }
    }

    func offerChanged(_ notice: Event) async throws {
        guard foreground, !closed, transferOffers, Wire.validID(notice.id), Wire.validID(notice.peer) else { return }
        let state = try await api.fileOffer(notice.id)
        guard state.id == notice.id, foreground, !closed else { return }
        let job = find(state.id)
        if let job, job.ticket.offered { try state.validate(job.ticket) }
        let scopedJob = job?.ticket.offered == true ? job : nil
        if state.terminal { try await closeOffer(state,job:scopedJob); return }
        cache(state)
        if !state.directNow { direct?.forget(state.id) }
        guard let job = scopedJob else { return }
        if job.phase == .done || job.phase == .paused {
            job.ticket.offer = state
            try await vault.save(job.ticket,.transfers,job.id)
        } else if job.pending {
            if job.ticket.upload && state.delivered {
                // A receipt can arrive while the interactive link is downloading something
                // else. Persist it now so even a lost follow-up GET cannot undo delivery.
                job.ticket.offer = state
                try await vault.save(job.ticket,.transfers,job.id)
                guard job.pending, foreground, !closed else { return }
            }
            job.phase = .queued
            pump()
        }
    }

    func expectsSignal(_ peer: String) -> Bool {
        jobs.contains { $0.ticket.offered && $0.busy && $0.ticket.endpoint == peer }
    }

    func receiveSignal(_ notice: Event, envelope: SessionSignal) async {
        guard let direct, foreground, !closed else { return }
        if let id = envelope.transfer_id {
            guard let job = find(id), job.ticket.offered, job.busy,
                  job.ticket.endpoint == notice.peer, envelope.from == notice.peer else { return }
            // The first SDP may be delivered in the same poll as the acceptance,
            // before a busy archive queue has had a chance to arm a source.
            if job.ticket.upload {
                if !direct.provides(id) {
                    do {
                        let value = try await api.fileOffer(id)
                        try value.validate(job.ticket)
                        try requireActive(job)
                        guard value.directNow else { return }
                        try direct.provide(job.ticket.file,offer:value)
                    } catch { return }
                }
            } else if !job.acceptedHere { return }
        }
        direct.receive(notice,envelope:envelope)
    }
}
