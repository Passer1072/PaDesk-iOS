import Foundation

// This seam replaces only the Apple data channel. Production Swift code
// encrypts every signal and block. Real PaCore authorizes each session and GET.
// It does not model ICE, SCTP bandwidth, radio transitions or iOS suspension.
private enum DirectCase: String { case normal, interrupted, forged, revoked, localBlock, archiveDenied, suspended }

private final class TestPipe: FileTransport, @unchecked Sendable {
    private let lock = NSLock()
    private let requester: Bool
    private let test: DirectCase
    private let incoming, outgoing: AsyncThrowingStream<FileFrame,Error>.Continuation
    let frames: AsyncThrowingStream<FileFrame,Error>
    private var received = false, delivered = false, gathered = false, closed = false
    private var blocks = 0, parts = 0
    private var signs = [Int]()
    var open: Bool { lock.withLock { !closed && received && delivered && gathered } }
    var failed: Bool { lock.withLock { closed } }
    var sent: Int { lock.withLock { parts } }
    var headers: Int { lock.withLock { blocks } }
    var requested: [Int] { lock.withLock { signs } }

    typealias Stream = AsyncThrowingStream<FileFrame,Error>
    private init(_ requester: Bool, _ test: DirectCase, stream: Stream,
                 input: Stream.Continuation, output: Stream.Continuation) {
        self.requester = requester
        self.test = test
        frames = stream
        incoming = input
        outgoing = output
    }

    static func pair(_ test: DirectCase) -> (TestPipe,TestPipe) {
        let client = Stream.makeStream(bufferingPolicy:.bufferingOldest(260))
        let host = Stream.makeStream(bufferingPolicy:.bufferingOldest(2))
        return (TestPipe(false,test,stream:host.stream,input:host.continuation,output:client.continuation),
                TestPipe(true,test,stream:client.stream,input:client.continuation,output:host.continuation))
    }

    func offer() async throws -> String {
        guard requester else { throw PaError.mismatch }
        return directDescription
    }
    func answer(_ offer: String) async throws -> String {
        guard !requester, offer == directDescription else { throw PaError.mismatch }
        lock.withLock { received = true }
        return directDescription.replacingOccurrences(of:"actpass",with:"active")
    }
    func accept(_ answer: String) async throws {
        guard requester, answer == directDescription.replacingOccurrences(of:"actpass",with:"active")
        else { throw PaError.mismatch }
        lock.withLock { received = true }
    }
    func nextCandidates() -> ICEBatch? {
        lock.withLock {
            guard !gathered else { return nil }
            gathered = true
            let excluded = ICE(candidate:"candidate:2 1 udp 10 masked.local 55000 typ host",sdpMid:"0",sdpMLineIndex:0)
            return ICEBatch(values:[directICE,excluded],complete:true)
        }
    }
    func add(_ candidate: ICE) {
        lock.withLock { delivered = candidate == directICE && received }
    }
    func send(_ frame: FileFrame) async throws {
        guard open else { throw PaError.disconnected }
        var value = frame
        if requester && !frame.binary {
            let index = try FileReader.requestedIndex(frame)
            lock.withLock { signs.append(index) }
        } else if frame.binary {
            let count = lock.withLock { parts += 1; return parts }
            if test == .interrupted && count == 3 {
                close()
                throw PaError.disconnected
            }
            if test == .forged { value = FileFrame(data:Data(count:frame.data.count),binary:true) }
        } else {
            lock.withLock { blocks += 1 }
            if test == .forged {
                struct Block: Codable { let index, size: Int; var sha: String }
                var header = try Wire.decode(Block.self,frame.data)
                // Valid wire digest of invalid ciphertext, forcing AEAD validation.
                header.sha = Crypto.digest(Data(count:header.size))
                value = FileFrame(data:try JSONEncoder().encode(header),binary:false)
            }
        }
        guard case .enqueued = outgoing.yield(value) else { throw PaError.disconnected }
    }
    func close() {
        lock.withLock { closed = true }
        incoming.finish()
        outgoing.finish()
    }
}

@MainActor
func testHistoryChannel(a: Device, identityA: Identity, aAPI: API, aStore: ChatDatabase,
                        b: Device, identityB: Identity, bAPI: API, bStore: ChatDatabase, index: [IndexRow]) async throws {
    let (up,down) = TestPipe.pair(.normal)
    let server = DirectHistory(me:a,identity:identityA,api:aAPI,store:aStore) { requester in
        guard !requester else { throw PaError.mismatch }
        return up
    }
    let client = DirectHistory(me:b,identity:identityB,api:bAPI,store:bStore) { requester in
        guard requester else { throw PaError.mismatch }
        return down
    }
    server.update(Dictionary(uniqueKeysWithValues:try await aAPI.devices().map { ($0.id,$0) }))
    client.update(Dictionary(uniqueKeysWithValues:try await bAPI.devices().map { ($0.id,$0) }))
    try expect(server.eligible(b.id) && client.eligible(a.id))
    let peer = try index[0].packet.peer(b.id)
    try expect(!server.eligible(peer) && !client.eligible(peer))
    var left = try await aAPI.threads().event_cursor
    var right = try await bAPI.threads().event_cursor
    var pumped = Set<String>()
    var result: [ChatRow]?
    let reader = Task { result = try await client.fetch(index,peer:peer) }
    defer { reader.cancel(); server.disconnect(); client.disconnect() }
    for _ in 0..<150 where result == nil {
        for (api,cursor,target) in [(aAPI,left,server),(bAPI,right,client)] {
            let page = try await api.events(after:cursor,waitMS:0)
            for event in page.events where event.type == "signal" {
                let signal: SessionSignal
                if let inline = event.signal { signal = inline }
                else { signal = try await api.signal(event.id) }
                try expect(signal.kind == "history")
                pumped.insert(signal.id)
                target.receive(event,envelope:signal)
                target.receive(event,envelope:signal)
            }
            if target === server { left = page.cursor } else { right = page.cursor }
        }
        try await Task.sleep(for:.milliseconds(20))
    }
    guard let result else { throw PaError.timedOut }
    try expect(pumped.count >= 4 && Set(result.map(\.id)) == Set(index.map(\.id)))
    try expect(result.allSatisfy { $0.body != nil && $0.message.archived == false })
    _ = try await bStore.merge(result)
}

@MainActor
private final class TestDirectPump {
    let aAPI, bAPI: API
    let a, b: Device
    let identityA, identityB: Identity
    let aid, bid: DirectFiles
    let server, client: TestPipe
    private var cursorA = 0, cursorB = 0
    private var types = [String]()
    private(set) var directBytes = 0
    private let file: Manifest
    private let chat: Message

    init(_ aAPI: API,_ a: Device,_ identityA: Identity,_ source: ArchiveStore,
         _ bAPI: API,_ b: Device,_ identityB: Identity,_ target: ArchiveStore,
         file: Manifest, chat: Message, mode: DirectCase) {
        self.aAPI = aAPI
        self.bAPI = bAPI
        self.a = a
        self.b = b
        self.identityA = identityA
        self.identityB = identityB
        self.file = file
        self.chat = chat
        let (up,down) = TestPipe.pair(mode)
        server = up
        client = down
        aid = DirectFiles(me:a,identity:identityA,api:aAPI,store:source) { requester in
            guard !requester else { throw PaError.mismatch }
            return up
        }
        bid = DirectFiles(me:b,identity:identityB,api:bAPI,store:target) { requester in
            guard requester else { throw PaError.mismatch }
            return down
        }
    }
    func prepare() async throws {
        let left = try await aAPI.devices(), right = try await bAPI.devices()
        aid.update(Dictionary(uniqueKeysWithValues:left.map { ($0.id,$0) }))
        bid.update(Dictionary(uniqueKeysWithValues:right.map { ($0.id,$0) }))
        aid.setActive(true)
        bid.setActive(true)
        aid.remember(file,message:chat)
        cursorA = try await aAPI.threads().event_cursor
        cursorB = try await bAPI.threads().event_cursor
    }
    private func pump(_ left: Bool) async throws {
        let api = left ? aAPI : bAPI
        let page = try await api.events(after:left ? cursorA : cursorB,waitMS:0)
        for event in page.events where event.type == "signal" {
            let envelope: SessionSignal
            if let inline = event.signal { envelope = inline }
            else { envelope = try await api.signal(event.id) }
            let opened = try FileSignal.read(event,signal:envelope,me:left ? a : b,
                                             peer:left ? b : a,identity:left ? identityA : identityB)
            try expect(opened.tid == file.id && opened.mid == chat.id)
            if opened.t == "ice" { try expect(opened.candidates == [directICE] && opened.complete == true) }
            types.append(opened.t)
            let handler = left ? aid : bid
            handler.receive(event,envelope:envelope)
            // Duplicate delivery must neither recreate the peer nor reapply ICE.
            handler.receive(event,envelope:envelope)
        }
        if left { cursorA = page.cursor } else { cursorB = page.cursor }
    }
    func establish(_ mode: DirectCase) async throws {
        // Hold the test GET here only, so the protocol race is deterministic.
        // Production always starts its archive read without waiting for ICE.
        for _ in 0..<45 {
            try await Task.sleep(for:.milliseconds(25))
            try await pump(true)
            try await pump(false)
            if server.open && client.open { break }
        }
        try expect(server.open && client.open)
        try expect(types.sorted() == ["answer","ice","ice","offer"])
        switch mode {
        case .revoked:
            // Simulate delayed device notifications. The sender must discover
            // revoked consent independently via its per-block grant request.
            let allowed = try await bAPI.direct(a.id,allow:false)
            try expect(!allowed)
        case .archiveDenied:
            throw PaError.api(403,"fixture_denied")
        case .suspended:
            aid.setActive(false)
            try expect(!server.open && !aid.eligible(b.id))
        case .localBlock:
            bid.block(a.id)
            try expect(!client.open && !bid.eligible(a.id))
        default: break
        }
    }
    func progress(_ count: Int) { directBytes = count }
    func stop() {
        aid.setActive(false)
        bid.setActive(false)
    }
}

@MainActor
func testSameAccountDirect(_ root: URL, pipe: TestHarness,
                           a: Device, identityA: Identity, aAPI: API, store: ArchiveStore,
                           b: Device, identityB: Identity, bAPI: API, token: String,
                           file: Manifest, sent: Message) async throws {
    let target = try ArchiveStore(base:root.appendingPathComponent("same-account"))
    let pair = TestDirectPump(aAPI,a,identityA,store,bAPI,b,identityB,target,file:file,chat:sent,mode:.normal)
    defer { pair.stop() }
    try await pair.prepare()
    let archive = TestArchive(pipe,token) { try await pair.establish(.normal) }
    let start = await pipe.grants
    let receiver = TransferPipeline(api:bAPI,link:archive,store:target)
    try await receiver.download(file,sender:a.id,to:b.id,message:sent.id,direct:pair.bid,
                                peerProgress:{ await pair.progress($0) }) { _ in }
    let gets = await archive.gets, checks = await pipe.grants - start
    try expect(gets == 1 && checks == 2 && pair.directBytes == 142 && pair.client.requested == [1])
    let copy = try target.export(file)
    try expect(try Data(contentsOf:copy.appendingPathComponent("b.dat")) == Data(repeating:97,count:179))
    target.release(copy)
}

private final class AttemptMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var attempts: Int { lock.withLock { count } }
    func reject() throws -> any FileTransport {
        lock.withLock { count += 1 }
        throw PaError.noAccess
    }
}

@MainActor
func testDirectIntegration(_ root: URL, pipe: TestHarness,
                           a: Device, identityA: Identity, aAPI: API, tokenA: String,
                           b: Device, identityB: Identity, bAPI: API, tokenB: String) async throws {
    try await aAPI.heartbeat(fileDirect:true)
    try await bAPI.heartbeat(fileDirect:true)
    let url = root.appendingPathComponent("direct-sample.bin")
    let bytes = Data(repeating:0x57,count:2*Wire.chunk+135)
    try bytes.write(to:url)
    let source = try ArchiveStore(base:root.appendingPathComponent("source"))
    let file = try source.prepare(source:url,id:Wire.id())
    let sender = TransferPipeline(api:aAPI,link:TestArchive(pipe,tokenA),store:source)
    try await sender.upload(file,sender:a.id,to:b.id) { _ in }
    let value = Payload(id:Wire.id(),from:a.id,to:b.id,kind:.file,text:"",attachment:file)
    let body = try identityA.seal(value,peerKey:b.public_key)
    let sent = try await aAPI.deliver(API.Outbound(id:value.id,to:b.id,body:body,transfer_id:file.id))
    let chat = try await bAPI.message(sent.id)
    let incoming = try identityB.read(chat,me:b.id,peer:a)
    try expect(incoming == value)
    let item = DriveItem(id:file.id,kind:.file,attachment:file)
    let legacy = Ticket(upload:false,sender:a.id,recipient:b.id,item:item,message:nil,entry:nil)
    let encodedLegacy = try JSONEncoder().encode(legacy)
    try expect(!String(decoding:encodedLegacy,as:UTF8.self).contains("sourceMessage"))
    var restored = try Wire.decode(Ticket.self,encodedLegacy)
    try restored.validate(me:b)
    try expect(restored.sourceMessage == nil)
    restored.sourceMessage = chat.id
    try restored.validate(me:b)
    try reject { try restored.validate(me:a) }
    restored.sourceMessage = "../other"
    try reject { try restored.validate(me:b) }
    let route = FileRoute(peer:b.id,tid:file.id,mid:sent.id)
    let remote = try await bAPI.transfer(file.id)
    try expect(remote.message_id == sent.id && remote.state == "committed")
    try expect(try source.peerPacket(file,index:1) != source.packet(file,index:1))
    let oneWay = try await aAPI.direct(b.id,allow:true)
    try expect(!oneWay)
    let unapproved = try ArchiveStore(base:root.appendingPathComponent("unapproved"))
    let closed = TestDirectPump(aAPI,a,identityA,source,bAPI,b,identityB,unapproved,file:file,chat:sent,mode:.normal)
    try await closed.prepare()
    try expect(!closed.aid.eligible(b.id) && !closed.bid.eligible(a.id))
    try expect(closed.bid.begin(file,message:sent.id,remote:remote) == nil)
    do { _ = try await aAPI.fileGrant(route); throw PaError.mismatch }
    catch PaError.api(let status,_) where [403,404].contains(status) {}
    closed.stop()
    let mutual = try await bAPI.direct(a.id,allow:true)
    try expect(mutual)
    let grant = try await aAPI.fileGrant(route)
    try grant.validate(route,sender:a.id,bytes:file.size)
    let wrong = FileRoute(peer:b.id,tid:file.id,mid:Wire.id())
    do { _ = try await aAPI.fileGrant(wrong); throw PaError.mismatch }
    catch PaError.api(let status,_) where [403,404].contains(status) {}

    let cached = try await bAPI.devices()
    for mode in [DirectCase.normal,.interrupted,.forged,.localBlock,.archiveDenied,.suspended,.revoked] {
        let target = try ArchiveStore(base:root.appendingPathComponent(mode.rawValue))
        let pair = TestDirectPump(aAPI,a,identityA,source,bAPI,b,identityB,target,file:file,chat:sent,mode:mode)
        defer { pair.stop() }
        try await pair.prepare()
        try expect(pair.aid.eligible(b.id) && pair.bid.eligible(a.id))
        try expect(pair.bid.begin(file,message:Wire.id(),remote:remote) == nil)
        let start = await pipe.grants, sessions = await pipe.signals
        let archive = TestArchive(pipe,tokenB) { try await pair.establish(mode) }
        let receiver = TransferPipeline(api:bAPI,link:archive,store:target)
        do {
            try await receiver.download(file,sender:a.id,to:b.id,message:sent.id,direct:pair.bid,
                                        peerProgress:{ await pair.progress($0) }) { _ in }
            try expect(mode != .archiveDenied)
        } catch PaError.api(403,"fixture_denied") where mode == .archiveDenied {
            let checks = await pipe.grants - start
            try expect(pair.client.requested.isEmpty && pair.server.sent == 0 && checks == 1)
            try expect((0..<file.chunks).allSatisfy { !target.hasPacket(file,index:$0) })
            continue
        }
        let archiveReads = await archive.gets
        let checks = await pipe.grants - start, sentSignals = await pipe.signals - sessions
        try expect(sentSignals == 4)
        if mode == .normal {
            try expect(archiveReads == 1 && checks == 3 && pair.directBytes == Wire.chunk+135)
            try expect(pair.client.requested == [1,2] && pair.server.headers == 2 && pair.server.sent == 258)
            try expect(try target.packet(file,index:1) != source.packet(file,index:1))
        } else {
            try expect(archiveReads == 3 && pair.directBytes == 0)
            try expect(try target.packet(file,index:1) == source.packet(file,index:1))
            if mode == .localBlock {
                try expect(pair.client.requested.isEmpty && checks == 1 && pair.server.sent == 0)
            } else if mode == .suspended {
                try expect(checks == 1 && pair.server.sent == 0)
            } else {
                try expect(pair.client.requested == [1] && checks == 2)
                if mode == .revoked { try expect(pair.server.sent == 0 && pair.server.headers == 0) }
                if mode == .interrupted { try expect(pair.server.sent == 3) }
                if mode == .forged { try expect(pair.server.sent == 257) }
            }
        }
        let copy = try target.export(file)
        try expect(try Data(contentsOf:copy) == bytes)
        target.release(copy)
    }
    // Cached permission alone must never trigger STUN or a session POST.
    // Wait until the transaction is released, not for an arbitrary delay.
    let monitor = AttemptMonitor()
    let stale = DirectFiles(me:b,identity:identityB,api:bAPI,store:unapproved) { _ in try monitor.reject() }
    stale.update(Dictionary(uniqueKeysWithValues:cached.map { ($0.id,$0) }))
    stale.setActive(true)
    let before = await pipe.signals, reads = await pipe.deviceReads
    try expect(stale.begin(file,message:sent.id,remote:remote) != nil)
    var released = false
    for _ in 0..<100 {
        try await Task.sleep(for:.milliseconds(10))
        if let next = stale.begin(file,message:sent.id,remote:remote) {
            stale.stop(next)
            released = true
            break
        }
    }
    let after = await pipe.signals, checked = await pipe.deviceReads
    try expect(released && checked == reads+1 && monitor.attempts == 0 && before == after)
    stale.setActive(false)
    try await aAPI.remove(file.id)
}
