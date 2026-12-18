import Foundation

/// Session and source indexes are memory-only. All identity, consent and
/// lifetime decisions are serialized with device changes on the main actor.
/// Network I/O, disk access and whole-block hashing run off that actor.
@MainActor
final class DirectFiles {
    private struct Source {
        let route: FileRoute
        let peer: Device
        let file: Manifest
        let expires: ContinuousClock.Instant
    }
    private final class Link {
        let route: FileRoute
        let peer: Device
        let sid: String
        let requester: Bool
        var line: (any FileTransport)?
        var opening, answering, service, timeout: Task<Void,Never>?
        var remoteMid: String?
        var pending = [ICE]()
        var candidates = Set<String>()
        var served = Set<Int>()
        var sent = 0, batches = 0
        var busy = false
        var ready: Bool { line?.open == true && remoteMid != nil }
        init(_ route: FileRoute, peer: Device, sid: String, requester: Bool) {
            self.route = route
            self.peer = peer
            self.sid = sid
            self.requester = requester
        }
    }

    private let me: Device
    private let identity: Identity
    private let api: API
    private let store: ArchiveStore
    private let factory: FileTransportFactory
    private var devices = [String:Device]()
    private var blocked = Set<String>()
    private var sources = [String:Source]()
    private var links = [String:Link]()
    private var seen = [String:ContinuousClock.Instant]()
    private var foreground = false
    private var reachable = false

    init(me: Device, identity: Identity, api: API, store: ArchiveStore, factory: @escaping FileTransportFactory) {
        self.me = me
        self.identity = identity
        self.api = api
        self.store = store
        self.factory = factory
    }

    func setActive(_ value: Bool) {
        foreground = value
        if !value { disconnect() }
    }

    func disconnect() {
        reachable = false
        for link in Array(links.values) { close(link) }
        sources.removeAll()
    }

    func update(_ devices: [String:Device]) {
        guard let current = devices[me.id], current.id == me.id, current.active, current.user_id == me.user_id,
              current.public_key == identity.publicKey.base64EncodedString() else {
            self.devices.removeAll()
            disconnect()
            return
        }
        self.devices = devices
        reachable = true
        blocked = blocked.filter { devices[$0]?.direct_allowed == true }
        validate()
    }

    func block(_ peer: String) {
        blocked.insert(peer)
        validate()
    }
    func unblock(_ peer: String) { blocked.remove(peer) }

    private func approved(_ id: String) -> Device? {
        guard foreground, reachable, !blocked.contains(id), let peer = devices[id],
              peer.id == id, FileWire.eligible(me: me, peer: peer) else { return nil }
        return peer
    }
    func eligible(_ id: String) -> Bool { approved(id) != nil }

    private func approved(_ saved: Device) -> Bool {
        guard let current = approved(saved.id) else { return false }
        return current.public_key == saved.public_key && current.user_id == saved.user_id
    }

    private func active(_ link: Link) -> Bool {
        guard links[link.sid] === link, link.line?.failed != true, approved(link.peer) else { return false }
        if link.requester { return true }
        guard let src = sources[link.route.tid] else { return false }
        return src.expires > .now && src.route == link.route && approved(src.peer)
    }

    private func validate() {
        let now = ContinuousClock.now
        seen = seen.filter { $0.value > now }
        sources = sources.filter { $0.value.expires > now && approved($0.value.peer) }
        for link in Array(links.values) where !active(link) { close(link) }
    }

    func remember(_ file: Manifest, message: Message) {
        guard !message.retracted, message.from == me.id, message.transfer_id == file.id,
              file.chunks >= 2, let peer = approved(message.to) else { return }
        let route = FileRoute(peer:peer.id, tid:file.id, mid:message.id)
        guard route.valid else { return }
        validate()
        forget(file.id)
        if sources.count >= 16, let first = sources.min(by:{ $0.value.expires < $1.value.expires }) {
            forget(first.key)
        }
        sources[file.id] = Source(route:route, peer:peer, file:file, expires:.now.advanced(by:.seconds(1800)))
    }
    func forgetSent() {
        for tid in Array(sources.keys) { forget(tid) }
    }
    func forget(_ tid: String) {
        sources[tid] = nil
        for link in Array(links.values) where link.route.tid == tid { close(link) }
    }
    func retract(_ mid: String) {
        sources = sources.filter { $0.value.route.mid != mid }
        for link in Array(links.values) where link.route.mid == mid { close(link) }
    }
    func stop(_ sid: String) {
        if let link = links[sid] { close(link) }
    }
    private func close(_ link: Link) {
        guard links[link.sid] === link else { return }
        links[link.sid] = nil
        link.timeout?.cancel()
        link.opening?.cancel()
        link.answering?.cancel()
        link.service?.cancel()
        link.line?.close()
        link.line = nil
    }
    private func arm(_ link: Link, seconds: Int) {
        link.timeout?.cancel()
        link.timeout = Task { [weak self,weak link] in
            do { try await Task.sleep(for:.seconds(seconds)) } catch { return }
            guard !Task.isCancelled, let link else { return }
            self?.close(link)
        }
    }

    /// Called only for a user-initiated chat download, after validating PaCore's
    /// committed transfer AND its binding to the decrypted original message.
    func begin(_ file: Manifest, message: String, remote: Transfer) -> String? {
        guard file.chunks >= 2, remote.state == "committed", remote.message_id == message,
              remote.to == me.id, remote.id == file.id, remote.size == file.size,
              let peer = approved(remote.from) else { return nil }
        let route = FileRoute(peer:peer.id, tid:file.id, mid:message)
        guard route.valid else { return nil }
        validate()
        let sid = Wire.id()
        guard create(route, peer:peer, sid:sid, offer:nil) != nil else { return nil }
        return sid
    }

    /// A pending connection never delays an archive read. Exactly one block
    /// can be in flight on the direct channel. An invalid packet closes it.
    func fetch(_ sid: String, index: Int, bytes: Int) async -> Data? {
        guard !Task.isCancelled, let link = links[sid], link.requester, active(link),
              link.ready, !link.busy, let line = link.line else { return nil }
        link.busy = true
        defer { link.busy = false }
        arm(link, seconds:12)
        do {
            let packet = try await withTaskCancellationHandler {
                try await FileReader.read(line,index:index,bytes:bytes)
            } onCancel: { line.close() }
            try Task.checkCancellation()
            guard active(link) else { throw PaError.noAccess }
            arm(link, seconds:35)
            return packet
        } catch {
            close(link)
            return nil
        }
    }

    func receive(_ notice: Event, envelope: SessionSignal) {
        guard let peer = approved(notice.peer), !Task.isCancelled else { return }
        validate()
        guard seen.count < 640, seen[notice.id] == nil,
              let msg = try? FileSignal.read(notice,signal:envelope,me:me,peer:peer,identity:identity) else { return }
        seen[msg.id] = .now.advanced(by:.seconds(125))
        let route = FileRoute(peer:peer.id,tid:msg.tid,mid:msg.mid)
        if msg.t == "offer" {
            guard let src = sources[route.tid], src.route == route, approved(src.peer),
                  let offer = msg.sdp, let parsed = try? FileWire.Description(offer) else { return }
            _ = create(route,peer:peer,sid:msg.sid,offer:parsed)
            return
        }
        guard let link = links[msg.sid], active(link), link.route == route else { return }
        switch msg.t {
        case "end": close(link)
        case "answer":
            guard link.requester, link.answering == nil, let line = link.line,
                  let sdp = msg.sdp, let answer = try? FileWire.Description(sdp) else { return close(link) }
            link.answering = Task { [weak self,weak link] in
                guard let self, let link, active(link) else { return }
                do {
                    try await line.accept(answer.sdp)
                    guard active(link) else { return }
                    apply(link,mid:answer.mid)
                } catch { close(link) }
            }
        case "ice":
            guard !link.ready else { return }
            link.batches += 1
            guard link.batches <= 64 else { return close(link) }
            for ice in msg.candidates ?? [] where FileWire.safe(ice) {
                let key = (ice.sdpMid ?? "") + "\n" + ice.candidate
                if !link.candidates.insert(key).inserted { continue }
                guard link.candidates.count <= 64 else { return close(link) }
                if let mid = link.remoteMid {
                    if ice.sdpMid == mid { link.line?.add(ice) }
                } else { link.pending.append(ice) }
            }
        default: close(link)
        }
    }
    private func apply(_ link: Link, mid: String) {
        link.remoteMid = mid
        for candidate in link.pending where candidate.sdpMid == mid { link.line?.add(candidate) }
        link.pending.removeAll()
    }

    private func create(_ route: FileRoute, peer: Device, sid: String, offer: FileWire.Description?) -> Link? {
        guard links.count < 4, links[sid] == nil, seen[sid] == nil,
              !links.values.contains(where:{ $0.route.tid == route.tid }) else { return nil }
        let link = Link(route,peer:peer,sid:sid,requester:offer == nil)
        links[sid] = link
        seen[sid] = .now.advanced(by:.seconds(125))
        arm(link,seconds:8)
        link.opening = Task { [weak self,weak link] in
            guard let self, let link, active(link) else { return }
            do { try await open(link,offer:offer) }
            catch { close(link) }
        }
        return link
    }

    private func authorize(_ link: Link) async throws -> Source {
        guard !link.requester, active(link), let source = sources[link.route.tid] else { throw PaError.noAccess }
        let grant = try await api.fileGrant(link.route)
        try grant.validate(link.route,sender:me.id,bytes:source.file.size)
        guard active(link) else { throw PaError.noAccess }
        return source
    }

    private func open(_ link: Link, offer: FileWire.Description?) async throws {
        if offer == nil {
            // Check current bilateral consent before gathering or advertising
            // addresses. This request overlaps the first archive download.
            let fresh = try await api.devices()
            guard Set(fresh.map(\.id)).count == fresh.count,
                  let local = fresh.first(where:{ $0.id == me.id }),
                  local.user_id == me.user_id, local.public_key == me.public_key,
                  let current = fresh.first(where:{ $0.id == link.peer.id }),
                  current.public_key == link.peer.public_key,
                  current.user_id == link.peer.user_id,
                  FileWire.eligible(me:local,peer:current) else { throw PaError.noAccess }
        } else {
            _ = try await authorize(link)
        }
        guard active(link), !Task.isCancelled else { throw PaError.noAccess }
        let line = try factory(link.requester)
        link.line = line
        let sdp: String
        if let offer {
            sdp = try await line.answer(offer.sdp)
            guard active(link) else { throw PaError.noAccess }
            apply(link,mid:offer.mid)
        } else { sdp = try await line.offer() }
        let local = try FileWire.Description(sdp,sending:true)
        try await post(link, type:link.requester ? "offer" : "answer", sdp:local.sdp)
        var sentEnd = false
        while active(link), !link.ready {
            try await Task.sleep(for:.milliseconds(20))
            if !sentEnd, let batch = line.nextCandidates() {
                guard batch.values.count <= 16 else { throw PaError.mismatch }
                let safe = batch.values.filter { FileWire.safe($0) && $0.sdpMid == local.mid }
                if !safe.isEmpty || batch.complete {
                    try await post(link,type:"ice",ice:ICEBatch(values:safe,complete:batch.complete))
                }
                sentEnd = batch.complete
            }
        }
        guard active(link), link.ready, !Task.isCancelled else { throw PaError.disconnected }
        if !link.busy { arm(link,seconds:35) }
        if !link.requester {
            link.service = Task { [weak self,weak link] in
                guard let self, let link, active(link) else { return }
                do {
                    for try await frame in line.frames {
                        try Task.checkCancellation()
                        let index = try FileReader.requestedIndex(frame)
                        try await supply(link,index:index,line:line)
                    }
                } catch { /* Every failure ends this one link, preserving the archive. */ }
                close(link)
            }
        }
    }

    private func post(_ link: Link, type: String, sdp: String? = nil, ice: ICEBatch? = nil) async throws {
        guard active(link), link.sent < 66 else { throw PaError.noAccess }
        link.sent += 1
        let value = FileSignal(id:Wire.id(),from:me.id,to:link.peer.id,sid:link.sid,
                               tid:link.route.tid,mid:link.route.mid,t:type,sdp:sdp,
                               candidates:ice?.values,complete:ice?.complete)
        let encrypted = try identity.seal(value,peerKey:link.peer.public_key)
        try await api.sendFileSignal(value,encrypted:encrypted)
        guard active(link) else { throw PaError.noAccess }
    }

    private func supply(_ link: Link, index: Int, line: any FileTransport) async throws {
        guard active(link), link.ready, let source = sources[link.route.tid],
              index < source.file.chunks, link.served.insert(index).inserted else { throw PaError.noAccess }
        arm(link,seconds:18)
        let authorized = try await authorize(link)
        let files = store
        let packet = try await offload { try files.peerPacket(authorized.file,index:index) }
        try Task.checkCancellation()
        guard active(link), link.ready else { throw PaError.noAccess }
        try await FileReader.write(line,index:index,packet:packet)
        if active(link) { arm(link,seconds:35) }
    }
}
