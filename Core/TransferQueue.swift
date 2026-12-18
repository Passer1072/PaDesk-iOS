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
    }
}

@Observable @MainActor
final class TransferJob: Identifiable {
    enum Phase: Equatable {
        case queued, uploading, downloading, committing, checking, paused, failed, done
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
            }
        }
        var active: Bool { [.uploading,.downloading,.committing,.checking].contains(self) }
    }

    nonisolated let id: String
    var ticket: Ticket
    var done: Int = 0
    var directBytes: Int = 0
    var phase: Phase
    var reason: String?
    var retryOnForeground = false
    var archiveRemoved = false
    var busy: Bool { phase.active || phase == .queued }
    var label: String {
        if phase == .done && ticket.upload { return archiveRemoved ? "本机副本" : "已归档" }
        return phase.label
    }

    init(_ ticket: Ticket, restored: Bool = false) {
        id = ticket.id
        self.ticket = ticket
        phase = ticket.completed ? .done : (restored ? .paused : .queued)
        if ticket.completed { done = ticket.file.size }
    }
}

/// The queue is intentionally single-flight. Network cancellation cannot reorder the PUT
/// header and body, nor cause the next transfer to reuse a channel with an outstanding reply.
@Observable @MainActor
final class TransferQueue {
    let me: Device
    let files: ArchiveStore
    let direct: DirectFiles?
    @ObservationIgnored private let api: API
    @ObservationIgnored private let vault: LocalVault
    @ObservationIgnored private let pipe: TransferPipeline
    @ObservationIgnored private let identity: Identity
    @ObservationIgnored private var runner: Task<Void, Never>?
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
         directFactory: FileTransportFactory? = nil, smallFileBytes: Int? = nil) {
        self.me = me
        self.api = api
        self.vault = vault
        self.identity = identity
        files = vault.files
        direct = directFactory.map { DirectFiles(me:me,identity:identity,api:api,store:vault.files,factory:$0) }
        pipe = TransferPipeline(api: api, link: link, store: vault.files, smallFileBytes:smallFileBytes)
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
        for job in jobs where job.busy && job.ticket.message != nil && peers[job.ticket.recipient]?.active != true {
            pause(job)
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
            pump()
        } else {
            if let job = find(current) { job.retryOnForeground = true }
            runner?.cancel()
            let link = pipe.link
            Task { await link.stop() }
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
        let sender = me.id, identity = self.identity
        let ticket = try await offload {
            let payload = Payload(id:Wire.id(),from:sender,to:peer.id,kind:draft.item.kind,text:caption.text,
                                  reply_to:caption.reply,quote:caption.quote,attachment:draft.item.attachment)
            let packet = try identity.seal(payload,peerKey:peer.public_key)
            let outgoing = API.Outbound(id:payload.id,to:peer.id,body:packet,transfer_id:draft.id)
            return Ticket(upload:true,sender:sender,recipient:peer.id,item:draft.item,
                          message:outgoing,entry:try drive.seal(draft.item))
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
        let id = Wire.id(), files = self.files, sender = me, identity = self.identity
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
                    outbound = API.Outbound(id: payload.id, to: peer.id, body: body, transfer_id: file.id)
                }
                return Ticket(upload: true, sender: sender.id, recipient: peer?.id ?? sender.id,
                              item: item, message: outbound, entry: entry)
            }
            try await add(ticket)
        } catch {
            try? files.remove(id)
            throw error
        }
    }

    func forward(_ job: TransferJob, to device: Device) async throws {
        guard job.phase == .done else { throw PaError.invalid("请先下载并校验文件") }
        let item = job.ticket.item
        try await upload(to: device, hint: item.kind) { files, id in
            try files.duplicate(item.attachment, id: id)
        }
    }

    func download(_ item: DriveItem, sender: String, recipient: String, message: String? = nil) async throws {
        if let job = find(item.id) {
            guard job.ticket.item == item else { throw PaError.mismatch }
            if [.failed,.paused].contains(job.phase) { resume(job) }
            return
        }
        let origin = recipient == me.id && sender != me.id ? message : nil
        try await add(Ticket(upload:false,sender:sender,recipient:recipient,item:item,
                             message:nil,entry:nil,sourceMessage:origin))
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
        if current == job.id {
            direct?.forget(job.id)
            runner?.cancel()
        }
        else if job.phase == .queued { job.phase = .paused }
    }

    func resume(_ job: TransferJob) {
        guard [.paused,.failed].contains(job.phase), !closed, current != job.id else { return }
        job.reason = nil
        job.phase = .queued
        pump()
    }

    func discardLocal(_ job: TransferJob) async throws {
        guard !job.busy, current != job.id else { throw PaError.invalid("请先暂停传输") }
        direct?.forget(job.id)
        try await vault.remove(.transfers, job.id)
        jobs.removeAll { $0.id == job.id }
        let id = job.id, files = self.files
        try await offload { try files.remove(id) }
    }

    private func pump() {
        guard foreground, !closed, runner == nil, let job = jobs.last(where: { $0.phase == .queued }) else { return }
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
        guard current == id, let job = find(id) else { return }
        job.done = bytes
        if !job.ticket.upload && job.done == job.ticket.file.size { job.phase = .checking }
    }
    private func perform(_ job: TransferJob) async {
        var ticket = job.ticket
        let update: TransferPipeline.Progress = { [weak self] bytes in await self?.progress(job.id, bytes) }
        do {
            try Task.checkCancellation()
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
            if Task.isCancelled || error is CancellationError {
                job.phase = .paused
                if job.retryOnForeground && foreground { job.retryOnForeground = false; job.phase = .queued }
            } else {
                if case PaError.api(409, "quota_exceeded") = error { quotaFull = true }
                job.phase = .failed
                job.reason = friendly(error)
                failed?(error)
            }
        }
    }
}
