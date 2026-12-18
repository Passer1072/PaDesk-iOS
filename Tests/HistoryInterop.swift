import Foundation

@MainActor
func historyIntegration(_ root: URL, pipe: TestHarness,
                        a: Device, identityA: Identity, aAPI: API, drive: DriveKey,
                        b: Device, identityB: Identity, bAPI: API, reader: DriveKey,
                        friend: Account, identityC: Identity, cAPI: API) async throws -> DriveKey {
    let c = friend.device
    var pins = Pins()
    for device in try await cAPI.devices() { try pins.verify(device) }
    let broker = DriveBroker(api:cAPI,me:c,identity:identityC,pins:pins,unlock:friend.unlock)
    guard let (otherDrive,_) = try await broker.resolve(prior:nil) else { throw PaError.mismatch }
    try await cAPI.historyKey(otherDrive.history().target)
    try await aAPI.historyKey(drive.history().target)
    try await aAPI.heartbeat(fileDirect:true,historyDirect:true)
    try await bAPI.heartbeat(fileDirect:true,historyDirect:true)
    try await cAPI.heartbeat(fileDirect:true,historyDirect:true)
    try await aAPI.historyPeer(b.id)
    do { try await aAPI.historyPeer(c.id); throw CheckFailure(line:#line) }
    catch PaError.api(let status,_) where [403,404].contains(status) {}
    let roster = Dictionary(uniqueKeysWithValues:try await aAPI.devices().map { ($0.id,$0) })
    let me = try LocalVault(root:root,me:a,identity:identityA)
    let sibling = try LocalVault(root:root,me:b,identity:identityB)
    let sync = HistorySync(api:aAPI), viewer = HistorySync(api:bAPI)
    defer { sync.lock(); viewer.lock() }
    try await sync.enable(ChatContext(me:a,identity:identityA,roster:roster,drive:drive))
    try await viewer.enable(ChatContext(me:b,identity:identityB,roster:roster,drive:reader))
    try expect(sync.enabled && viewer.enabled)
    let initial = try await bAPI.historyUsage()
    try expect(initial.chat_quota_bytes == min(initial.quota_bytes/3,500_000_000))
    try expect(initial.file_quota_bytes + initial.chat_quota_bytes == initial.quota_bytes)
    let incoming = Payload(id:Wire.id(),from:c.id,to:a.id,kind:.text,text:"来自好友的加密历史")
    let ciphertext = try identityC.seal(incoming,peerKey:a.public_key)
    let ack = try await cAPI.deliver(.init(id:incoming.id,to:a.id,body:ciphertext,transfer_id:nil))
    let sent = await pipe.sends
    let count = await pipe.archives
    let draft = Draft(text:"never sent",reply:nil,quote:nil)
    try await me.save(draft,.drafts,c.id)
    sync.setActive(true)
    for _ in 0..<180 {
        if !sync.running, await pipe.archives >= count + 2 { break }
        try await Task.sleep(for:.milliseconds(40))
    }
    let after = await pipe.sends
    let retained = try await me.load(Draft.self,.drafts,c.id)
    try expect(after == sent && retained == draft && sync.issue == nil && sync.skipped == 0)
    let usage = try await bAPI.historyUsage()
    try expect(usage.chat_count >= 46 && usage.chat_bytes > initial.chat_bytes)
    let index = try await bAPI.historyIndex(peer:c.id)
    try expect(index.messages.contains { $0.id == incoming.id && $0.available && $0.archived && $0.to == b.id })
    let snapshot = try await bAPI.threads(history:true)
    try expect(snapshot.conversations.first { $0.id == c.id }?.unread == 1)
    let home = History(me:a,peer:c,api:aAPI,identity:identityA,vault:me,sync:sync)
    let remote = History(me:b,peer:c,api:bAPI,identity:identityB,vault:sibling,sync:viewer)
    let start = await pipe.historyFetches
    await home.load()
    await remote.load()
    try expect(home.rows.first?.body == incoming && remote.rows.first?.body == incoming)
    try expect(remote.rows.first?.projected == true && remote.rows.first?.message.to == b.id)
    try expect(remote.rows.first?.originalTo == a.id && remote.rows.first?.message.read_at == nil)
    let hydrated = await pipe.historyFetches
    try expect(hydrated == start + 2)
    await remote.load()
    let refresh = await pipe.historyFetches
    try expect(refresh == hydrated)
    remote.foreground(true)
    remote.setVisible([ack.id])
    try await Task.sleep(for:.milliseconds(600))
    remote.foreground(false)
    await home.load()
    try expect(home.rows.first?.message.read_at != nil)
    let plan = try await aAPI.historyClear(HistoryScope(ids:[ack.id]))
    try expect(plan.count == 1 && plan.bytes > 0)
    let checked = try await aAPI.historyUsage()
    try expect(checked.chat_count == usage.chat_count)
    try await aAPI.historyConfirm(plan,quota:false)
    await home.load()
    try expect(home.rows.first?.body == incoming && home.rows.first?.message.archived == false)
    let gaps = try await bAPI.historyIndex(peer:c.id).messages.filter { $0.id == ack.id }
    try expect(gaps.count == 1 && !gaps[0].available)
    let local = try await sibling.chats.preview()
    try await sibling.chats.clear(local)
    try await testHistoryChannel(a:a,identityA:identityA,aAPI:aAPI,aStore:me.chats,b:b,identityB:identityB,
                                 bAPI:bAPI,bStore:sibling.chats,index:gaps)
    let filled = try await sibling.chats.row(ack.id)
    try expect(filled?.body == incoming && filled?.message.read_at != nil)
    let cap = try await aAPI.historyQuota(bytes:0,reset:false)
    try expect(cap.chat_quota_bytes == 0 && cap.count == usage.chat_count - 1)
    try await aAPI.historyConfirm(cap,quota:true)
    let paused = try await bAPI.historyUsage()
    try expect(paused.chat_paused && paused.chat_count == 0 && paused.chat_quota_bytes == 0)
    let reset = try await bAPI.historyQuota(bytes:paused.chat_default_bytes,reset:true)
    try await bAPI.historyConfirm(reset,quota:true)
    let pending = try await aAPI.historyPending()
    try expect(!pending.messages.contains { $0.id == ack.id })
    let resumed = try await bAPI.historyUsage()
    try expect(!resumed.chat_custom && resumed.chat_quota_bytes == initial.chat_default_bytes)
    return otherDrive
}
