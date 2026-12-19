import Foundation

/// Tests exchange framed JSON with the parent process. Only the parent can contact its newly
/// launched loopback server. This target is intentionally excluded from the shipping app.
actor TestHarness: ControlTransport, SmallFileTransport {
    struct Query: Encodable { let method, path: String; let token: String?; let body: Data?; let sha: String? }
    struct Response: Decodable { let status: Int; let body: Data; let sha: String }

    private(set) var deviceReads = 0
    private(set) var threadReads = 0
    private(set) var grants = 0
    private(set) var signals = 0
    private(set) var historyFetches = 0
    private(set) var archives = 0
    private(set) var sends = 0
    private(set) var opaqueStarts = 0
    private(set) var fallbackCalls = 0
    private var loseOfferAck = false
    func loseNextOfferAck() { loseOfferAck = true }
    private var offline = false, denied = false
    // Inject only presence and a single denied grant. Do not alter the
    // server clock, authentication, filesystem or other offer fields.
    func reportOfflineOnce() { offline = true }
    func denyNextGrant() { denied = true }
    func smallFile(_ id:String,token:String,packet:Data?,digest:String) async throws -> (Int,Data,String) {
        fallbackCalls += 1
        let response = try exchange(Query(method:packet == nil ? "GET" : "PUT",
                                          path:"/transfers/\(Wire.checked(id))/fallback",
                                          token:token,body:packet,sha:digest))
        return (response.status,response.body,response.sha)
    }
    private func exchange(_ query: Query) throws -> Response {
        let data = try JSONEncoder().encode(query)
        FileHandle.standardOutput.write(data + Data([10]))
        guard let line = readLine() else { throw PaError.disconnected }
        return try JSONDecoder().decode(Response.self, from: Data(line.utf8))
    }
    func send(method: String, path: String, token: String?, body: Data?) async throws -> (Int, Data) {
        if path.hasPrefix("/auth/opaque/"), let body {
            guard let fields = try JSONSerialization.jsonObject(with:body) as? [String:Any],
                  fields.keys.allSatisfy({ !["password","new_password","state","key","old_key","legacy_salt"].contains($0) }) else {
                throw PaError.mismatch
            }
            if path.hasSuffix("/start") { opaqueStarts += 1 }
            if path.hasSuffix("/finish") {
                guard Set(fields.keys).isSubset(of:["id","proof","recovery"]) else { throw PaError.mismatch }
            }
        }
        if path == "/devices" { deviceReads += 1 }
        if path == "/conversations?compact=1" { threadReads += 1 }
        if path.hasPrefix("/transfers/"), path.contains("/direct?") {
            grants += 1
            if denied { denied = false; throw PaError.api(403,"test_permission_change") }
        }
        if path == "/sessions", method == "POST" { signals += 1 }
        if path == "/history/fetch" { historyFetches += 1 }
        if path == "/history/batch" { archives += 1 }
        if path == "/messages", method == "POST" { sends += 1 }
        let response = try exchange(Query(method: method, path: path, token: token, body: body, sha: nil))
        if path == "/messages", method == "POST", loseOfferAck, (200..<300).contains(response.status) {
            loseOfferAck = false
            throw PaError.disconnected
        }
        if offline, path.hasSuffix("/offer"), method == "GET", response.status == 200,
           var state = try JSONSerialization.jsonObject(with:response.body) as? [String:Any] {
            offline = false
            state["peer_online"] = false
            return (response.status,try JSONSerialization.data(withJSONObject:state))
        }
        return (response.status, response.body)
    }
    func chunk(_ header: ArchiveRequest, token: String, data: Data?) throws -> Response {
        try exchange(Query(method: header.op, path: header.path, token: token, body: data, sha: header.sha))
    }
}

actor TestArchive: ArchiveTransport {
    let pipe: TestHarness
    let token: String
    var dropFirstAck: Bool
    var puts = 0
    private(set) var gets = 0
    private let beforeFirstRead: (@Sendable () async throws -> Void)?
    init(_ pipe: TestHarness, _ token: String, drop: Bool = false,
         beforeFirstRead: (@Sendable () async throws -> Void)? = nil) {
        self.beforeFirstRead = beforeFirstRead
        self.pipe = pipe
        self.token = token
        dropFirstAck = drop
    }
    func exchange(_ request: ArchiveRequest, packet: Data?, expected: Int, fastFallback: Bool) async throws -> Data {
        if request.op == "GET" {
            gets += 1
            if gets == 1 { try await beforeFirstRead?() }
        }
        let response = try await pipe.chunk(request, token: token, data: packet)
        if request.op == "PUT" {
            puts += 1
            if dropFirstAck && response.status == 200 { dropFirstAck = false; throw PaError.disconnected }
        }
        var decoder = try ArchiveDecoder(expected: expected)
        let body = request.op == "GET" && response.status == 200 ? response.body : Data()
        let header = ArchiveResponse(status: response.status, size: body.count, sha: response.sha)
        if let done = try decoder.feed(JSONEncoder().encode(header), binary: false) { return done }
        for offset in stride(from: 0, to: body.count, by: Wire.frame) {
            let frame = body.dropFirst(offset).prefix(Wire.frame)
            if let done = try decoder.feed(frame, binary: true) { return done }
        }
        throw PaError.mismatch
    }
}

func integration(_ root: URL, extended: Bool) async throws {
    guard let code = readLine(), !code.isEmpty else { throw PaError.noAccess }
    let transport = TestHarness()
    let unauth = API(transport)
    let username = "fixture_one"
    let password = Wire.id()
    let a = try Identity.generate(), b = try Identity.generate()
    let memberIdentity = try Identity.generate(), memberSecret = Wire.id()
    let owner = try await unauth.signIn(username, password: password, name: "A", code: code, identity: a)
    let second = try await unauth.signIn(username, password: password, name: "B", code: nil, identity: b)
    try expect(owner.device.active && !second.device.active)
    let aAPI = try unauth.authenticated(owner.token!), bAPI = try unauth.authenticated(second.token!)
    do { _ = try await bAPI.devices(); throw PaError.mismatch } catch PaError.api(403, _) {}
    try await aAPI.heartbeat()
    try await aAPI.decide(second.device.id, .approve)
    let me = try await bAPI.me().device
    try expect(me.active)
    var pins = Pins()
    for device in try await aAPI.devices() { try pins.verify(device) }
    let store = try ArchiveStore(base: root.appendingPathComponent("a"))
    let other = try ArchiveStore(base: root.appendingPathComponent("b"))
    let file = try store.prepare(source: fixture(root), id: Wire.id())
    let sending = TestArchive(transport, owner.token!, drop: true)
    let receiving = TestArchive(transport, second.token!)
    let upload = TransferPipeline(api: aAPI, link: sending, store: store)
    do {
        try await upload.upload(file, sender: owner.device.id, to: me.id) { _ in }
        throw PaError.mismatch
    } catch PaError.disconnected {}
    try await upload.upload(file, sender: owner.device.id, to: me.id) { _ in }
    let puts = await sending.puts
    try expect(puts == file.chunks)
    let value = Payload(id: Wire.id(), from: owner.device.id, to: me.id, kind: .folder,
                        text: "archive", attachment: file)
    let out = API.Outbound(id: value.id, to: me.id, body: try a.seal(value, peerKey: me.public_key),
                           transfer_id: file.id)
    let sent = try await aAPI.deliver(out)
    let again = try await aAPI.deliver(out)
    try expect(sent == again)
    let received = try await bAPI.message(sent.id)
    let incoming = try b.read(received, me: me.id, peer: owner.device)
    try expect(incoming == value)
    let download = TransferPipeline(api: bAPI, link: receiving, store: other)
    try await download.download(incoming.attachment!, sender: owner.device.id, to: me.id) { _ in }
    let copy = try other.export(file)
    try expect(try Data(contentsOf: copy.appendingPathComponent("b.dat")) == Data(repeating: 97, count: 179))
    other.release(copy)
    if extended {
        let index = try await bAPI.threads()
        let page = try await bAPI.messages(peer: owner.device.id)
        try expect(index.event_cursor > 0 && page.messages.last?.id == sent.id)
        try await bAPI.markRead([sent.id])
        let aBroker = DriveBroker(api: aAPI, me: owner.device, identity: a, pins: pins, unlock:owner.unlock)
        let bBroker = DriveBroker(api: bAPI, me: me, identity: b, pins: pins)
        guard let (drive, _) = try await aBroker.resolve(prior: nil) else { throw PaError.mismatch }
        guard let (_, missing) = try await aBroker.resolve(prior: drive.fingerprint) else { throw PaError.mismatch }
        try await aBroker.provision(drive, missing: missing, devices: [me])
        guard let (reader, _) = try await bBroker.resolve(prior: nil) else { throw PaError.mismatch }
        try expect(reader == drive)
        let item = DriveItem(id: file.id, kind: .folder, attachment: file)
        let entry = try drive.seal(item)
        try await drive.publish(entry, api: aAPI)
        try await drive.publish(drive.seal(item), api: aAPI)
        let found = try await bAPI.driveEntry(file.id)
        try expect(try reader.open(found, expected: file.id) == item)
        let pageA = try await aAPI.drive(.chat)
        try expect(pageA.items.first?.id == file.id && pageA.used_bytes == file.size)
        try await checkHistory(root, sender: owner.device, origin: a, aAPI: aAPI,
                               receiver: me, identity: b, bAPI: bAPI)
        let c = memberIdentity
        let invite = try await aAPI.invite(member: true)
        let member = try await unauth.signIn("fixture_two", password: memberSecret, name: "C", code: invite.code, identity: c)
        let cAPI = try unauth.authenticated(member.token!)
        try await checkQuotaSync(root, pipe: transport, owner: owner, member: member,
                                 identity: c, api: cAPI)
        let contact = try await cAPI.invite(member: false)
        try await bAPI.accept(contact.code)
        try await bAPI.renameFriend(member.user.id, alias: "本地测试")
        let peers = try await bAPI.devices()
        try expect(peers.first(where: { $0.id == member.device.id })?.alias == "本地测试")
        try await aAPI.heartbeat(fileDirect:true)
        try await bAPI.heartbeat(fileDirect:true)
        guard let same = try await bAPI.devices().first(where:{ $0.id == owner.device.id }) else { throw PaError.mismatch }
        try expect(FileWire.eligible(me:me,peer:same))
        let route = FileRoute(peer:me.id,tid:file.id,mid:sent.id)
        let ownGrant = try await aAPI.fileGrant(route)
        try ownGrant.validate(route,sender:owner.device.id,bytes:file.size)
        try await testSameAccountDirect(root,pipe:transport,a:owner.device,identityA:a,aAPI:aAPI,store:store,
                                        b:me,identityB:b,bAPI:bAPI,token:second.token!,file:file,sent:sent)
        if owner.user.small_file_bytes == SmallFallback.maxBytes {
            try await fallbackIntegration(root,pipe:transport,from:owner.device.id,to:me.id,aAPI:aAPI,bAPI:bAPI)
        }
        if drive.supportsHistory {
            let memberDrive = try await historyIntegration(root,pipe:transport,a:owner.device,identityA:a,aAPI:aAPI,drive:drive,
                                         b:me,identityB:b,bAPI:bAPI,reader:reader,
                                         friend:member,identityC:c,cAPI:cAPI)
            if owner.user.transfer_offers == 1 {
                try await offerIntegration(root,pipe:transport,sender:member,key:c,api:cAPI,drive:memberDrive,
                                           receiver:owner,otherKey:a,otherAPI:aAPI,sibling:bAPI)
            }
        }
        try await testDirectIntegration(root,pipe:transport,
                                        a:me,identityA:b,aAPI:bAPI,tokenA:second.token!,
                                        b:member.device,identityB:c,bAPI:cAPI,tokenB:member.token!)
        try await bAPI.unfriend(member.user.id)
        try await cAPI.logout()
    }
    let signal = RemoteSignal(id: Wire.id(), from: owner.device.id, to: me.id, sid: Wire.id(), t: "end")
    try await aAPI.sendSignal(id: signal.id, peer: me.id, encrypted: a.seal(signal, peerKey: me.public_key))
    let otherSignal = try await bAPI.signal(signal.id)
    try expect(try b.open(RemoteSignal.self, packet: otherSignal.payload, peerKey: owner.device.public_key) == signal)
    try await aAPI.retract(sent.id)
    let withdrawn = try await bAPI.message(sent.id)
    try expect(withdrawn.retracted && withdrawn.body.isEmpty)
    if extended {
        let withdrawnRoute = FileRoute(peer:me.id,tid:file.id,mid:sent.id)
        do { _ = try await aAPI.fileGrant(withdrawnRoute); throw PaError.mismatch }
        catch PaError.api(let status,_) where [403,404].contains(status) {}
        let preview = try await aAPI.previewCleanup(.IDs([file.id]))
        try expect(preview.count == 1 && preview.bytes == file.size)
        let purged = try await aAPI.cleanup(preview)
        try expect(purged.count == 1)
    } else {
        try await aAPI.remove(file.id)
    }
    let library = try await aAPI.library()
    try expect(library.items.isEmpty)
    try await aAPI.decide(me.id, .revoke)
    do { _ = try await bAPI.me(); throw PaError.mismatch } catch PaError.api(let status, _) where [401,403].contains(status) {}
    if owner.unlock != nil && extended {
        try await accountIntegration(root,transport:transport,guest:unauth,owner:owner,old:password,
                                     identity:a,api:aAPI,secondary:b,secondaryID:me.id,
                                     first:memberIdentity,memberSecret:memberSecret)
    } else { try await aAPI.logout() }
}

@MainActor
private func checkQuotaSync(_ root: URL, pipe: TestHarness, owner: Account, member: Account,
                            identity: Identity, api: API) async throws {
    // Owner changes a synthetic member's quota through the real API.
    // Match the DriveView reload triggered by a change to Desk.cloudVersion.
    let vault = try LocalVault(root: root.appendingPathComponent("Quota"), me: member.device, identity: identity)
    let desk = Desk(account: member, api: api, identity: identity, vault: vault,
                    link: TestArchive(pipe, member.token!))
    defer { desk.shutdown() }
    let cloud = Cloud(desk)
    let initial = member.user.quota_bytes
    try expect(initial > 1)
    try await desk.refreshThreads()
    await cloud.open(.all)
    let fileBudget = initial - (member.user.history_sync == 1 ? min(initial/3,500_000_000) : 0)
    try expect(cloud.page?.available_bytes == fileBudget)
    let chats = await pipe.threadReads
    let version = desk.cloudVersion
    func setQuota(_ bytes: Int, from previous: Int, reset: Bool = false) async throws {
        let body = try JSONSerialization.data(withJSONObject: [
            "quota_bytes": bytes, "expected_quota_bytes": previous, "reset": reset
        ] as [String:Any])
        let (status, reply) = try await pipe.send(method: "POST", path: "/admin/users/\(member.user.id)/quota",
                                                  token: owner.token, body: body)
        try expect(status == 200 && Wire.decode(ActionOK.self, reply).ok)
    }
    try await setQuota(0, from: initial)
    try await desk.readEvents()
    try expect(desk.cloudVersion == version + 1)
    await cloud.open(cloud.scope)
    try expect(desk.user.quota_bytes == 0 && cloud.page?.available_bytes == 0)
    let path = root.appendingPathComponent("quota-byte")
    try Data([1]).write(to: path)
    let file = try vault.files.prepare(source: path, id: Wire.id())
    do { _ = try await api.reserve(file, to: member.device.id); throw PaError.mismatch }
    catch PaError.api(409, "quota_exceeded") {}
    // Two events in a single page must only invalidate one drive request.
    try await setQuota(1, from: 0)
    try await setQuota(initial, from: 1, reset: true)
    try await desk.readEvents()
    try expect(desk.cloudVersion == version + 2)
    await cloud.open(cloud.scope)
    try expect(desk.user.quota_bytes == initial && cloud.page?.available_bytes == fileBudget)
    let reserved = try await api.reserve(file, to: member.device.id)
    try expect(reserved.state == "uploading")
    await cloud.open(cloud.scope)
    try expect(cloud.page?.reserved_bytes == 1 && cloud.page?.available_bytes == fileBudget - 1)
    try await api.remove(file.id)
    let finalChats = await pipe.threadReads
    try expect(chats == finalChats)
}

@MainActor
private func checkHistory(_ root: URL, sender: Device, origin: Identity, aAPI: API,
                          receiver: Device, identity: Identity, bAPI: API) async throws {
    let vault = try LocalVault(root: root.appendingPathComponent("History"), me: receiver, identity: identity)
    let draft = Draft(text:"仅发给设备 A",reply:Wire.id(),quote:"本地引用")
    try await vault.save(draft,.drafts,sender.id)
    let reloaded = try await vault.load(Draft.self,.drafts,sender.id)
    try expect(reloaded == draft)
    let key = try await vault.load(Draft.self,.drafts,Wire.id())
    try expect(key == nil)
    let history = History(me: receiver, peer: sender, api: bAPI, identity: identity, vault: vault)
    for index in 0..<44 {
        let text = Payload(id: Wire.id(), from: sender.id, to: receiver.id, kind:.text, text:"page-\(index)")
        let packet = try origin.seal(text, peerKey: receiver.public_key)
        _ = try await aAPI.deliver(API.Outbound(id:text.id,to:receiver.id,body:packet,transfer_id:nil))
    }
    await history.load()
    try expect(history.rows.count == 40 && history.hasEarlier)
    try expect(history.rows.first?.body?.text == "page-4" && history.rows.last?.body?.text == "page-43")
    await history.load(older:true)
    try expect(history.rows.count == 45 && !history.hasEarlier)
    guard let row = history.rows.last else { throw PaError.mismatch }
    try await history.removeLocal(row.id)
    await history.load()
    try expect(history.rows.count == 44 && !history.rows.contains(where: { $0.id == row.id }))
    history.query = "page-42"
    try expect(history.filtered.count == 1)
    history.foreground(true)
    history.setVisible(Set(history.filtered.map(\.id)))
    try await Task.sleep(for:.milliseconds(650))
    history.foreground(false)
    let read = try await aAPI.message(history.filtered[0].id)
    let hidden = try await aAPI.message(row.id)
    try expect(read.read_at != nil && hidden.read_at == nil)
}
