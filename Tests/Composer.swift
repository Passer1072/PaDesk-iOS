import Foundation

@MainActor
private final class ComposerFixture: ControlTransport, ArchiveTransport {
    let roster: [Device]
    init(_ roster: [Device]) { self.roster = roster }
    var uploadAttempts = 0
    var unexpected = false
    func exchange(_ request: ArchiveRequest, packet: Data?, expected: Int, fastFallback: Bool) async throws -> Data {
        unexpected = true
        throw PaError.mismatch
    }
    func send(method:String,path:String,token:String?,body:Data?) async throws -> (Int, Data) {
        switch (method,path) {
        case ("POST","/devices/heartbeat"): return (200,Data(#"{"ok":true}"#.utf8))
        case ("GET","/devices"): return (200, try JSONEncoder().encode(["devices":roster]))
        case ("GET","/drive/key"): return (200,Data(#"{"key_id":"\#(Wire.id())","missing":[]}"#.utf8))
        case ("GET","/conversations?compact=1"): return (200,Data(#"{"event_cursor":1,"conversations":[]}"#.utf8))
        case ("GET",_) where path.hasPrefix("/messages?"): return (200,Data(#"{"messages":[],"has_more":false}"#.utf8))
        case ("GET",_) where path.hasPrefix("/events?"):
            try await Task.sleep(for:.seconds(60))
            throw CancellationError()
        case ("POST","/transfers"):
            uploadAttempts += 1
            throw PaError.disconnected
        default: unexpected = true; throw PaError.mismatch
        }
    }
}

@MainActor
func testComposer(_ root: URL) async throws {
    let owner = Wire.id(), mine = try Identity.generate(), target = try Identity.generate()
    let me = testDevice(mine,user:owner), a = testDevice(target,user:Wire.id())
    let b = testDevice(try Identity.generate(),user:Wire.id())
    try expect(a.name == b.name && a.user_id != b.user_id)
    let session = Account(user:User(id:owner,username:me.username,role:"member",quota_bytes:5000,used_bytes:0),
                          device:me,token:nil,expires_at:Wire.now+300)
    let test = ComposerFixture([me,a,b])
    let vault = try LocalVault(root:root,me:me,identity:mine)
    let image = root.appendingPathComponent("拟发送图片.png")
    let folder = root.appendingPathComponent("same-name")
    try Paths.folder(folder)
    try Data("image fixture".utf8).write(to:image)
    try Data("sample".utf8).write(to:folder.appendingPathComponent("item.txt"))
    let drive = try DriveKey.create(owner:owner)
    let pausedFile = try vault.files.prepare(source:image,id:Wire.id())
    let pausedItem = DriveItem(id:pausedFile.id,kind:.image,attachment:pausedFile)
    let paused = Ticket(upload:true,sender:me.id,recipient:me.id,item:pausedItem,message:nil,entry:try drive.seal(pausedItem))
    try await vault.save(paused,.transfers,paused.id)
    let desk = Desk(account:session,api:API(test),identity:mine,vault:vault,link:test)
    defer { desk.shutdown() }
    desk.start()
    for _ in 0..<100 where !desk.ready { try await Task.sleep(for:.milliseconds(10)) }
    try expect(desk.ready)
    let queue = desk.queue
    try expect(queue.find(paused.id)?.phase == .paused)
    desk.select(a.id)
    let draft = Draft(text:"附言保留",reply:Wire.id(),quote:"本机引用")
    desk.changeDraft(a.id,draft)
    for file in [image,folder,image] {
        try await queue.stage(for:a) { store,id in try store.prepare(source:file,id:id) }
    }
    try expect(queue.drafts(for:a).map(\.item.kind) == [.image,.folder,.image])
    try expect(queue.drafts(for:b).isEmpty && queue.jobs.count == 1 && test.uploadAttempts == 0)
    let last = queue.drafts(for:a)[2]
    try await queue.discardDraft(last,peer:a)
    let batch = queue.drafts(for:a)
    try expect(batch.count == 2 && queue.drafts(for:a)[0].item.attachment.size == 13)
    desk.select(b.id)
    try await queue.stage(for:b) { store,id in try store.prepare(source:image,id:id) }
    let stashed = queue.drafts(for:b)
    do { try await desk.submit(draft,attachments:batch,to:a); throw CheckFailure(line:#line) } catch is PaError {}
    do { try await desk.submit(draft,attachments:batch,to:b); throw CheckFailure(line:#line) } catch is PaError {}
    do { try await queue.discardDraft(batch[0],peer:b); throw CheckFailure(line:#line) } catch is PaError {}
    try expect(test.uploadAttempts == 0 && desk.draft(a.id) == draft)
    desk.select(a.id)
    do { try await desk.submit(draft,attachments:batch,to:a); throw CheckFailure(line:#line) } catch is PaError {}
    try expect(queue.drafts(for:a) == batch && desk.draft(a.id) == draft)
    queue.drive = drive
    try await desk.submit(draft,attachments:batch,to:a)
    for _ in 0..<100 where test.uploadAttempts < 2 { try await Task.sleep(for:.milliseconds(10)) }
    try expect(test.uploadAttempts == 2 && queue.jobs.count == 3 && !test.unexpected)
    try expect(queue.drafts(for:a).isEmpty && queue.drafts(for:b) == stashed && desk.draft(a.id).empty)
    try expect(queue.find(paused.id)?.phase == .paused)
    for (i,file) in batch.enumerated() {
        guard let message = queue.find(file.id)?.ticket.message else { throw PaError.mismatch }
        let payload = try target.open(Payload.self,packet:message.body,peerKey:me.public_key)
        try expect(message.to == a.id && payload.text == (i == 0 ? draft.text : ""))
        try expect(payload.reply_to == (i == 0 ? draft.reply : nil) && payload.attachment == file.item.attachment)
    }
    do { try await desk.submit(draft,attachments:batch,to:a); throw CheckFailure(line:#line) } catch is PaError {}
    try expect(test.uploadAttempts == 2 && !test.unexpected)
    // Simulate an interruption between persistence of a transfer and removal of its draft.
    try await vault.save(batch[0],.staged,batch[0].id)
    desk.pause()
    let rebuilt = TransferQueue(me:me,identity:mine,api:API(test),vault:vault,link:test)
    try await rebuilt.restore()
    try expect(rebuilt.jobs.count == 3 && rebuilt.jobs.allSatisfy { $0.phase == .paused })
    try expect(rebuilt.drafts(for:b) == stashed && rebuilt.drafts(for:a).isEmpty)
    let meters = try vault.files.usage(rebuilt.jobs.map(\.ticket),drafts:rebuilt.staged)
    try expect(meters.pending > 0 && meters.files == 0 && meters.previewBytes == 0)
    try expect(try StorageModel.bytes("0.000001") == 1 && StorageModel.megabytes(65_536) == "0.065536")
    try reject { _ = try StorageModel.bytes("500.000001") }
    try reject { _ = try StorageModel.bytes("-1") }
    print("PASS encrypted composer drafts, explicit Send only, per-device isolation, remove, caption, restart and paused jobs")
}
