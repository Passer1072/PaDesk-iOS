import Foundation

func testChatStorage(_ root: URL) async throws {
    let vector = try HistoryKey(owner: "11111111-1111-4111-8111-111111111111",
                                id: "22222222-2222-4222-8222-222222222222", drive: Data(0..<32))
    try expect(vector.target.public_key == "JcZAc8SgI2r3CEi6KBX4Zyqxx9AIzkFeXYj50V67uVA=")
    let owner = Wire.id(), friend = Wire.id()
    let a = try Identity.generate(), b = try Identity.generate(), c = try Identity.generate()
    let me = testDevice(a, user: owner), peer = testDevice(b, user: friend), sibling = testDevice(c, user: owner)
    let roster = [me.id: me, peer.id: peer, sibling.id: sibling]
    let drive = try DriveKey.create(owner: owner), key = try drive.history()
    let other = try DriveKey.create(owner: friend)
    var values: [ChatRow] = []
    for i in 1...45 {
        let body = Payload(id: Wire.id(), from: peer.id, to: me.id, kind: .text, text: "绝密短句 \(i)")
        let encrypted = try b.seal(body, peerKey: me.public_key)
        let packet = Message(id: body.id, seq: i * 3, from: peer.id, to: me.id, body: encrypted, transfer_id: nil,
                             created_at: Wire.now, read_at: nil, retracted: false, archived: i > 6,
                             targets: [key.target, try other.history().target])
        let entries = try key.entries(for: packet, me: me, identity: a, roster: roster)
        try expect(entries.count == 1 && entries.first?.owner == owner)
        let envelope = HistoryEnvelope(key_id: key.target.key_id, author: me.id, from: peer.id,
                                       to: me.id, public_key: me.public_key)
        let projected = Message(id: body.id, seq: i * 3, from: peer.id, to: sibling.id, body: entries[0].body,
                                transfer_id: nil, created_at: packet.created_at, read_at: nil, retracted: false,
                                archived: true, history: envelope)
        try expect(try key.open(projected, me: sibling, peer: peer, roster: roster) == body)
        try reject { _ = try key.open(projected, me: sibling, peer: peer, roster: [peer.id:peer]) }
        try reject { _ = try other.history().open(projected, me: sibling, peer: peer, roster: roster) }
        values.append(ChatRow(message: packet.metadata(), body: body))
    }
    let vault = try LocalVault(root: root, me: me, identity: a), db = vault.chats
    let source = values[2]
    let unavailable = IndexRow(id:source.id,seq:source.message.seq,from:peer.id,to:sibling.id,
                               created_at:source.message.created_at,transfer_id:nil,read_at:nil,
                               retracted:false,archived:false,available:false,original_from:peer.id,original_to:me.id)
    let record = ChatRecord(message:source.message,payload:source.body)
    let wire = try JSONEncoder().encode(record)
    let start = FileFrame(data:Data([1])+wire.prefix(6),binary:true)
    let end = FileFrame(data:Data([2])+wire.dropFirst(6),binary:true)
    let done = FileFrame(data:Data([3]),binary:true)
    var receiver = try HistoryReader([unavailable])
    try receiver.accept(start,me:sibling,roster:roster)
    try reject { try receiver.accept(done,me:sibling,roster:roster) }
    try receiver.accept(end,me:sibling,roster:roster)
    try receiver.accept(done,me:sibling,roster:roster)
    try expect(receiver.ended && receiver.rows.first?.body == source.body)
    try reject { try receiver.accept(done,me:sibling,roster:roster) }
    var wrong = unavailable
    wrong.original_to = Wire.id()
    var invalid = try HistoryReader([wrong])
    try reject { try invalid.accept(FileFrame(data:Data([2])+wire,binary:true),me:sibling,roster:roster) }
    try reject { _ = try HistoryReader([unavailable,unavailable]) }
    try reject { try HistoryRequest(sid:me.id,ids:[me.id,me.id]).validate(me.id) }
    try reject { try HistoryRequest(sid:me.id,ids:[peer.id]).validate(sibling.id) }
    try reject { try HistoryRequest(sid:me.id,ids:(0..<41).map { _ in Wire.id() }).validate(me.id) }
    try reject { try HistoryRequest(sid:me.id,ids:["../file"]).validate(me.id) }
    let signal = HistorySignal(id:Wire.id(),from:me.id,to:sibling.id,sid:Wire.id(),t:"end",sdp:nil,ice:nil)
    let sealed = try a.seal(signal,peerKey:sibling.public_key)
    let channel = SessionSignal(id:signal.id,from:me.id,to:sibling.id,kind:"history",payload:sealed,created_at:Wire.now)
    let stale = SessionSignal(id:signal.id,from:me.id,to:sibling.id,kind:"history",payload:sealed,created_at:Wire.now-90)
    let event = Event(seq:1,type:"signal",id:signal.id,peer:me.id)
    try expect(try HistorySignal.read(event,envelope:channel,me:sibling,peer:me,identity:c).sid == signal.sid)
    try reject { _ = try HistorySignal.read(event,envelope:stale,me:sibling,peer:me,identity:c) }
    try reject { _ = try HistorySignal.read(event,envelope:channel,me:sibling,peer:peer,identity:c) }
    let saved = try await db.merge(values)
    try expect(saved == values)
    var expired = source.message
    expired.targets = [key.target]
    expired.delivery_expired = true
    try expect(try key.entries(for:expired,me:me,identity:a,roster:roster,local:source).count == 1)
    try reject { _ = try key.entries(for:expired,me:me,identity:a,roster:roster) }
    try reject { _ = try key.entries(for:expired,me:me,identity:a,roster:roster,local:values[0]) }
    var importedRow = source
    importedRow.imported = true
    try reject { _ = try key.entries(for:expired,me:me,identity:a,roster:roster,local:importedRow) }
    let damaged = Message(id:source.id,seq:source.message.seq,from:peer.id,to:me.id,body:"AAAA",
                          transfer_id:nil,created_at:source.message.created_at,read_at:nil,retracted:false,
                          targets:[key.target],delivery_expired:true)
    try reject { _ = try key.entries(for:damaged,me:me,identity:a,roster:roster,local:source) }
    let freshVault = try LocalVault(root: root, me: me, identity: a)
    let latest = try await freshVault.chats.page(peer: peer.id)
    let earlier = try await db.page(peer: peer.id, before: latest.rows[0].message.seq)
    let found = try await db.page(peer: peer.id, query: "绝密短句 43")
    try expect(latest.hasMore && !earlier.hasMore && earlier.rows + latest.rows == values && found.rows.count == 1)
    for state in ["pending","archived","rolled","cleared"] {
        try await db.applyResults([API.HistoryResult(id:source.id,owner:owner,status:state)])
        let value = try await db.row(source.id)
        try expect(value?.message.archived == (state == "archived") && value?.body == source.body)
    }
    let bytes = try Data(contentsOf: db.file)
    try expect(bytes.range(of: Data("绝密".utf8)) == nil && bytes.range(of: Data(peer.id.utf8)) == nil)
    let backup = root.appendingPathComponent("account.padesk-backup")
    let count = try await db.export(to: backup, drive: drive)
    let lines = try Data(contentsOf: backup).split(separator: 10).map { Data($0) }
    try expect(count == 45 && lines.count == 47)
    let second = try LocalVault(root: root, me: sibling, identity: c).chats
    for invalid in [Array(lines.dropLast()), [lines[0], lines[2], lines[1]] + lines.dropFirst(3), lines + [lines[2]]] {
        let path = root.appendingPathComponent(Wire.id())
        try Data(invalid.joined(separator: [10])).write(to: path)
        do { _ = try await second.restore(from: path, drive: drive, me: sibling, roster: roster); throw CheckFailure(line: #line) }
        catch is PaError {}
        let empty = try await second.preview()
        try expect(empty.summary.count == 0)
    }
    let n = try await second.restore(from: backup, drive: drive, me: sibling, roster: roster)
    let n2 = try await second.restore(from: backup, drive: drive, me: sibling, roster: roster)
    let copy = try await second.row(values[0].id)
    try expect(n == count && n2 == 0 && copy?.projected == true && copy?.message.to == sibling.id)
    let before = try await db.preview()
    try expect(before.summary.count == count && before.summary.localOnly == 6)
    let m = values[0].message
    let tombstone = IndexRow(id: m.id, seq: m.seq, from: m.from, to: m.to, created_at: m.created_at,
                             transfer_id: nil, read_at: nil, retracted: true, archived: false, available: false)
    let erased = ChatRecord(message:tombstone.packet,payload:nil)
    let projected = try erased.project(me:sibling,roster:roster)
    let reexported = ChatRecord(message:projected.message,payload:projected.body)
    let data = try JSONEncoder().encode(reexported)
    let fields = try JSONSerialization.jsonObject(with:data) as? [String:Any]
    try expect(fields?["message"] is NSNull && fields?["transfer_id"] is NSNull && fields?["read_at"] is NSNull)
    try expect(reexported.from == m.from && reexported.to == m.to && projected.message.to == sibling.id)
    _ = try await db.reconcile([tombstone], expected: 0)
    do { try await db.clear(before); throw CheckFailure(line: #line) } catch is PaError {}
    let candidate = try await db.preview()
    try await db.clear(candidate)
    let imported = try await db.restore(from: backup, drive: drive, me: me, roster: roster)
    let withdrawn = try await db.row(m.id)
    try expect(imported == count - 1 && withdrawn?.message.retracted == true && withdrawn?.body == nil)
    let side = Payload(id:Wire.id(),from:sibling.id,to:me.id,kind:.text,text:"另一个设备")
    let sideRow = ChatRow(message:Message(id:side.id,seq:1,from:sibling.id,to:me.id,body:"",transfer_id:nil,
        created_at:Wire.now,read_at:nil,retracted:false),body:side)
    _ = try await db.merge([sideRow])
    try await vault.save(Draft(text:"仍在编辑"),.drafts,peer.id)
    try await vault.save("pending",.outbox,peer.id)
    try await vault.save("paused",.transfers,peer.id)
    let snapshot = try await db.preview(LocalSelection(peer:peer.id))
    try expect(snapshot.summary.count == count - 1 && snapshot.summary.localOnly > 0)
    do { try await db.clear(snapshot,conversation:sibling.id); throw CheckFailure(line:#line) } catch is PaError {}
    let prior = await db.generation
    try await db.clear(snapshot,conversation:peer.id)
    do { _ = try await db.merge(values,expected:prior); throw CheckFailure(line:#line) } catch is CancellationError {}
    let reopened = try LocalVault(root:root,me:me,identity:a)
    let restarted = reopened.chats
    let boundary = try await restarted.clearedThrough(peer.id)
    let replay = try await restarted.merge(values)
    let visible = try await restarted.page(peer:peer.id)
    let untouched = try await restarted.page(peer:sibling.id)
    let siblingLimit = try await second.clearedThrough(peer.id)
    let otherUser = try LocalVault(root:root,me:peer,identity:b)
    let accountLimit = try await otherUser.chats.clearedThrough(me.id)
    let keptDraft = try await reopened.load(Draft.self,.drafts,peer.id)
    let keptTask = try await reopened.load(String.self,.outbox,peer.id)
    let keptTransfer = try await reopened.load(String.self,.transfers,peer.id)
    try expect(boundary == values.last?.message.seq && replay.isEmpty && visible.rows.isEmpty)
    try expect(untouched.rows == [sideRow] && siblingLimit == 0 && accountLimit == 0)
    try expect(keptDraft?.text == "仍在编辑" && keptTask == "pending" && keptTransfer == "paused")
    let later = Payload(id:Wire.id(),from:peer.id,to:me.id,kind:.text,text:"新消息")
    let next = ChatRow(message:Message(id:later.id,seq:boundary+1,from:peer.id,to:me.id,body:"",transfer_id:nil,
        created_at:Wire.now,read_at:nil,retracted:false),body:later)
    let received = try await restarted.merge([next])
    try expect(received == [next])
    try await restarted.allowCloudRestore(peer.id)
    let restored = try await restarted.merge([values[0],values[1]])
    try expect(restored.first?.message.retracted == true && restored.last?.body == values[1].body)
    print("PASS local conversation cleanup + restart + isolation + drafts + pending + replay fence + explicit restore")
    print("PASS libsodium history vector + projection + encrypted SQLite paging/search + atomic backup + tombstone")
}
