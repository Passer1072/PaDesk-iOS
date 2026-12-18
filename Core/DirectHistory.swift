import Foundation

struct HistorySignal: Codable {
    var v = 1
    var kind = "history"
    let id, from, to, sid, t: String
    var at = Wire.now
    var sdp: String?
    var candidates: [ICE]?
    var complete: Bool?
    private var tid, mid: String?

    init(id: String, from: String, to: String, sid: String, t: String, sdp: String?, ice: ICEBatch?) {
        self.id = id; self.from = from; self.to = to; self.sid = sid; self.t = t
        self.sdp = sdp
        candidates = ice?.values
        complete = ice?.complete
    }
    static func read(_ event: Event, envelope: SessionSignal, me: Device, peer: Device, identity: Identity) throws -> Self {
        let fresh = (Wire.now - 45)...(Wire.now + 15)
        guard me.user_id == peer.user_id, me.id != peer.id, me.active, peer.active,
              me.public_key == identity.publicKey.base64EncodedString(),
              event.type == "signal", event.peer == peer.id, envelope.from == peer.id, envelope.to == me.id,
              envelope.kind == "history", event.id == envelope.id, Wire.validID(event.id),
              fresh.contains(envelope.created_at), envelope.payload.utf8.count <= 110_000 else { throw PaError.mismatch }
        let value = try identity.open(Self.self, packet: envelope.payload, peerKey: peer.public_key)
        guard value.v == 1, value.kind == "history", value.id == event.id, value.from == peer.id,
              value.to == me.id, fresh.contains(value.at), Wire.validID(value.sid), value.sid != value.id,
              value.mid == nil, value.tid == nil else { throw PaError.mismatch }
        switch value.t {
        case "offer", "answer":
            guard let sdp = value.sdp, sdp.utf8.count <= 65_536,
                  value.candidates == nil, value.complete == nil else { throw PaError.mismatch }
        case "ice":
            guard let ice = value.candidates, let end = value.complete, value.sdp == nil,
                  ice.count <= 16, end || !ice.isEmpty else { throw PaError.mismatch }
        case "end":
            guard value.sdp == nil, value.candidates == nil, value.complete == nil else { throw PaError.mismatch }
        default: throw PaError.mismatch
        }
        return value
    }
}

struct HistoryRequest: Codable {
    var v = 1
    let sid: String
    let ids: [String]
    func validate(_ session: String) throws {
        guard v == 1, sid == session, Wire.validID(sid), (1...40).contains(ids.count),
              Set(ids).count == ids.count, ids.allSatisfy(Wire.validID) else { throw PaError.mismatch }
    }
}

struct HistoryReader {
    private var partial = Data()
    private var bytes = 0
    private var requested: [String:IndexRow]
    private(set) var rows = [ChatRow]()
    private(set) var ended = false

    static func receive(_ line: any FileTransport, index: [IndexRow], me: Device,
                        roster: [String:Device]) async throws -> [ChatRow] {
        var result = try HistoryReader(index)
        for try await frame in line.frames {
            try Task.checkCancellation()
            try result.accept(frame, me:me, roster:roster)
            if result.ended { return result.rows }
        }
        throw PaError.disconnected
    }

    init(_ index: [IndexRow]) throws {
        guard (1...40).contains(index.count), Set(index.map(\.id)).count == index.count,
              index.allSatisfy({ Wire.validID($0.id) && !$0.retracted && !$0.available }) else { throw PaError.mismatch }
        requested = Dictionary(uniqueKeysWithValues:index.map { ($0.id,$0) })
    }

    mutating func accept(_ frame: FileFrame, me: Device, roster: [String:Device]) throws {
        guard !ended, frame.binary, frame.data.count <= Wire.frame, let marker = frame.data.first else {
            throw PaError.mismatch
        }
        if marker == 3 {
            guard partial.isEmpty, frame.data.count == 1 else { throw PaError.mismatch }
            ended = true
            return
        }
        guard marker == 1 || marker == 2, frame.data.count > 1 else { throw PaError.mismatch }
        bytes += frame.data.count - 1
        guard bytes <= 2 * BackupStream.maxRecord, partial.count + frame.data.count - 1 <= BackupStream.maxRecord
        else { throw PaError.mismatch }
        partial.append(frame.data.dropFirst())
        if marker == 2 {
            let record = try Wire.decode(ChatRecord.self, partial)
            let row = try record.project(me: me, roster: roster)
            guard let expected = requested.removeValue(forKey: record.id), expected.original(row),
                  expected.retracted == row.message.retracted else { throw PaError.mismatch }
            rows.append(ChatRow(message:expected.packet,body:row.body))
            partial.removeAll(keepingCapacity:true)
        }
    }
}

/// Shares the bounded WebRTC transport, SDP parser and ICE rules with file transfer. Uses a
/// different label, a separate session and a fresh server-side grant check in each direction.
@MainActor
final class DirectHistory {
    nonisolated static let label = "padesk-history-v1"
    nonisolated static let capability = "history-direct-v1"
    private final class Link {
        let sid: String
        let peer: Device
        let requester: Bool
        var line: (any FileTransport)?
        var mid: String?
        var candidates = Set<String>()
        var buffered: [ICE] = []
        var sent = 0, received = 0
        var timeout, service, answer: Task<Void,Never>?
        init(_ peer: Device, sid: String, requester: Bool) {
            self.peer = peer; self.sid = sid; self.requester = requester
        }
    }
    private let api: API
    private let me: Device
    private let identity: Identity
    private let store: ChatDatabase
    private let factory: FileTransportFactory
    private var roster = [String:Device]()
    private var links = [String:Link]()
    private var seen = [String:Int]()
    private var cooldown = [String:Int]()
    var onError: ((Error) -> Void)?

    init(me: Device, identity: Identity, api: API, store: ChatDatabase, factory: @escaping FileTransportFactory) {
        self.api = api; self.me = me; self.identity = identity; self.store = store; self.factory = factory
    }
    nonisolated static func eligible(_ peer: Device, me: Device) -> Bool {
        peer.id != me.id && peer.active && me.active && peer.user_id == me.user_id &&
        peer.online && peer.capabilities.contains(capability)
    }
    func update(_ devices: [String:Device]) {
        guard let local = devices[me.id], local.active, local.user_id == me.user_id,
              local.public_key == me.public_key else { disconnect(); return }
        let online = Set(devices.values.filter { Self.eligible($0, me: me) }.map(\.id))
        if online != Set(roster.values.filter { Self.eligible($0, me: me) }.map(\.id)) { cooldown.removeAll() }
        roster = devices
        for link in Array(links.values) where !active(link) { close(link) }
    }
    func disconnect() {
        roster.removeAll()
        for link in Array(links.values) { close(link) }
    }
    func block(_ peer: String) {
        roster.removeValue(forKey: peer)
        for link in Array(links.values) where link.peer.id == peer { close(link) }
    }
    func eligible(_ id: String) -> Bool { roster[id].map { Self.eligible($0, me: me) } ?? false }
    private func active(_ link: Link) -> Bool {
        links[link.sid] === link && eligible(link.peer.id) && roster[link.peer.id]?.public_key == link.peer.public_key &&
        link.line?.failed != true
    }
    private func create(_ peer: Device, sid: String, requester: Bool) throws -> Link {
        guard eligible(peer.id), links[sid] == nil, links.count < 3,
              !links.values.contains(where: { $0.peer.id == peer.id && $0.requester == requester })
        else { throw PaError.noAccess }
        let link = Link(peer,sid:sid,requester:requester)
        links[sid] = link
        link.timeout = Task { [weak self,weak link] in
            do { try await Task.sleep(for:.seconds(35)) } catch { return }
            if let self, let link { close(link) }
        }
        return link
    }
    private func close(_ link: Link) {
        guard links[link.sid] === link else { return }
        links.removeValue(forKey:link.sid)
        link.service?.cancel(); link.timeout?.cancel(); link.answer?.cancel()
        link.line?.close()
    }

    func fetch(_ index: [IndexRow], peer: String) async throws -> [ChatRow] {
        guard (1...40).contains(index.count), index.allSatisfy({ (try? $0.packet.peer(me.id)) == peer }) else {
            throw PaError.mismatch
        }
        var needed = index.filter { !$0.available && !$0.retracted }
        var results = [ChatRow]()
        let siblings = roster.values.filter { Self.eligible($0, me: me) }.sorted { $0.last_seen > $1.last_seen }
        for sibling in siblings.prefix(3) where cooldown[sibling.id] ?? 0 <= Wire.now {
            try Task.checkCancellation()
            if needed.isEmpty { break }
            do {
                let link = try create(sibling,sid:Wire.id(),requester:true)
                defer { close(link) }
                let recovered = try await withTaskCancellationHandler {
                    try await request(needed, link: link)
                } onCancel: { Task { @MainActor [weak self, weak link] in if let link { self?.close(link) } } }
                let received = Set(recovered.map(\.id))
                results.append(contentsOf:recovered)
                needed.removeAll { received.contains($0.id) }
            } catch {
                try Task.checkCancellation()
                if case PaError.api(401, _) = error { onError?(error); throw error }
                cooldown[sibling.id] = Wire.now + 45
            }
        }
        return results
    }
    private func request(_ index: [IndexRow], link: Link) async throws -> [ChatRow] {
        let line = try await open(link, offer:nil)
        let query = HistoryRequest(sid:link.sid,ids:index.map(\.id))
        try query.validate(link.sid)
        try await line.send(FileFrame(data:JSONEncoder().encode(query),binary:true))
        let rows = try await HistoryReader.receive(line,index:index,me:me,roster:roster)
        try await api.historyPeer(link.peer.id)
        guard links[link.sid] === link, eligible(link.peer.id) else { throw PaError.noAccess }
        return rows
    }
    private func serve(_ link: Link, offer: FileWire.Description) async throws {
        let line = try await open(link, offer:offer)
        var stream = line.frames.makeAsyncIterator()
        guard let frame = try await stream.next(), frame.binary, frame.data.count <= 4096 else { throw PaError.mismatch }
        let query = try Wire.decode(HistoryRequest.self, frame.data)
        try query.validate(link.sid)
        try await api.historyPeer(link.peer.id)
        var total = 0
        for id in query.ids {
            try Task.checkCancellation()
            guard active(link) else { throw PaError.noAccess }
            guard let row = try await store.row(id), !row.message.retracted,
                  let originalPeer = try? row.message.peer(me.id), roster[originalPeer]?.active == true else { continue }
            let data = try await offload { try JSONEncoder().encode(ChatRecord(message:row.message,payload:row.body)) }
            guard data.count <= BackupStream.maxRecord, total + data.count <= BackupStream.maxRecord * 2 else { continue }
            total += data.count
            var offset = 0
            while offset < data.count {
                guard active(link) else { throw PaError.noAccess }
                let end = min(offset + Wire.frame - 1, data.count)
                var payload = Data([end == data.count ? 2 : 1])
                payload.append(data[offset..<end])
                try await line.send(FileFrame(data:payload,binary:true))
                offset = end
            }
        }
        guard active(link) else { throw PaError.noAccess }
        try await line.send(FileFrame(data: Data([3]), binary:true))
        // Leave time for reliable delivery. The requester closes as soon as it sees the terminator.
        _ = try await stream.next()
    }
    func receive(_ event: Event, envelope: SessionSignal) {
        seen = seen.filter { $0.value > Wire.now }
        guard let peer = roster[event.peer], eligible(peer.id), seen.count < 640, seen[event.id] == nil,
              let msg = try? HistorySignal.read(event,envelope:envelope,me:me,peer:peer,identity:identity) else { return }
        seen[msg.id] = Wire.now + 125
        if msg.t == "offer" {
            guard seen[msg.sid] == nil, let sdp = msg.sdp, let offer = try? FileWire.Description(sdp),
                  let link = try? create(peer,sid:msg.sid,requester:false) else { return }
            seen[msg.sid] = Wire.now + 125
            link.service = Task { [weak self,weak link] in
                guard let self, let link else { return }
                defer { close(link) }
                do { try await serve(link,offer:offer) }
                catch { if case PaError.api(401, _) = error { onError?(error) } }
            }
            return
        }
        guard let link = links[msg.sid], active(link), link.peer.id == peer.id else { return }
        link.received += 1
        guard link.received <= 66 else { close(link); return }
        switch msg.t {
        case "answer":
            guard link.requester, link.answer == nil, let line = link.line, let sdp = msg.sdp,
                  let answer = try? FileWire.Description(sdp) else { close(link); return }
            link.answer = Task { [weak self,weak link] in
                guard let self, let link, active(link) else { return }
                do { try await line.accept(answer.sdp); apply(link,mid:answer.mid) }
                catch { close(link) }
            }
        case "ice":
            for ice in msg.candidates ?? [] where FileWire.safe(ice) {
                guard link.candidates.insert(ice.candidate).inserted else { continue }
                guard link.candidates.count <= 64 else { close(link); return }
                if let mid = link.mid {
                    if mid == ice.sdpMid { link.line?.add(ice) }
                } else { link.buffered.append(ice) }
            }
        default: close(link)
        }
    }
    private func apply(_ link: Link, mid: String) {
        guard active(link) else { return }
        link.mid = mid
        for candidate in link.buffered where candidate.sdpMid == mid { link.line?.add(candidate) }
        link.buffered.removeAll()
    }
    private func post(_ link: Link, t: String, sdp: String? = nil, ice: ICEBatch? = nil) async throws {
        guard active(link), link.sent < 66 else { throw PaError.noAccess }
        link.sent += 1
        let value = HistorySignal(id:Wire.id(),from:me.id,to:link.peer.id,sid:link.sid,t:t,sdp:sdp,ice:ice)
        let encrypted = try identity.seal(value,peerKey:link.peer.public_key)
        try await api.historySignal(id:value.id,to:value.to,encrypted:encrypted)
    }
    private func open(_ link: Link, offer: FileWire.Description?) async throws -> any FileTransport {
        try await api.historyPeer(link.peer.id)
        guard active(link) else { throw PaError.noAccess }
        let line = try factory(link.requester)
        link.line = line
        let sdp: String
        if let offer { sdp = try await line.answer(offer.sdp); apply(link, mid:offer.mid) }
        else { sdp = try await line.offer() }
        let local = try FileWire.Description(sdp, sending:true)
        try await post(link,t:link.requester ? "offer" : "answer",sdp:local.sdp)
        let deadline = ContinuousClock.now.advanced(by:.seconds(11))
        var complete = false
        while active(link), !line.open || link.mid == nil {
            guard ContinuousClock.now < deadline else { throw PaError.timedOut }
            try await Task.sleep(for:.milliseconds(20))
            if !complete, let batch = line.nextCandidates() {
                guard batch.values.count <= 16 else { throw PaError.mismatch }
                let safe = batch.values.filter { FileWire.safe($0) && $0.sdpMid == local.mid }
                if !safe.isEmpty || batch.complete {
                    try await post(link,t:"ice",ice:ICEBatch(values:safe,complete:batch.complete))
                }
                complete = batch.complete
            }
        }
        guard active(link), line.open else { throw PaError.disconnected }
        return line
    }
}
