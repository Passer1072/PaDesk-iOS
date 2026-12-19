import Foundation

/// No sockets, real credentials, or account data. Exercise the same API
/// encoding, polling and local vault used by Desk, including interleaved taps.
@MainActor
private final class FriendFixture: ControlTransport, ArchiveTransport {
    var devices: [Device] = []
    var pinned: String?
    var notify = false
    var hold = true
    var writes: [String] = []
    var unexpected = false

    func exchange(_ request: ArchiveRequest, packet: Data?, expected: Int, fastFallback: Bool) async throws -> Data {
        unexpected = true
        throw PaError.mismatch
    }

    func send(method: String, path: String, token: String?, body: Data?) async throws -> (Int, Data) {
        func reply(_ json: String) -> (Int, Data) { (200, Data(json.utf8)) }
        switch (method, path) {
        case ("POST", "/devices/heartbeat"):
            return reply(#"{"ok":true}"#)
        case ("GET", "/devices"):
            return (200, try JSONEncoder().encode(["devices":devices]))
        case ("GET", "/drive/key"):
            return reply(#"{"key_id":"\#(Wire.id())","missing":[]}"#)
        case ("GET", "/conversations?compact=1"):
            guard let pinned else { return reply(#"{"event_cursor":1,"conversations":[]}"#) }
            return reply(#"{"event_cursor":2,"conversations":[{"device_id":"\#(pinned)","latest_seq":0,"latest_at":0,"unread":0,"pinned":true}]}"#)
        case ("GET", _) where path.hasPrefix("/messages?"):
            return reply(#"{"messages":[],"has_more":false}"#)
        case ("GET", _) where path.hasPrefix("/events?after=1&"):
            if !notify { try await Task.sleep(for: .seconds(15)) }
            return reply(#"{"cursor":2,"events":[{"seq":2,"type":"device","id":"\#(Wire.id())","peer":"\#(Wire.id())"}]}"#)
        case ("POST", _) where path.hasSuffix("/last-device"):
            let fields = try Wire.decode([String:String].self, body ?? Data())
            guard fields.count == 1, let id = fields["device_id"],
                  let d = devices.first(where: { $0.id == id }), d.account_friend == true,
                  path == "/friends/\(d.user_id)/last-device" else {
                unexpected = true
                throw PaError.mismatch
            }
            writes.append(id)
            while hold { try await Task.sleep(for: .milliseconds(5)) }
            return reply(#"{"ok":true}"#)
        default:
            unexpected = true
            throw PaError.mismatch
        }
    }
}

@MainActor
func testFriends(_ root: URL) async throws {
    let mine = try Identity.generate(), owner = Wire.id(), friend = Wire.id()
    var me = testDevice(mine, user: owner)
    me.account_friend = false
    let user = User(id: owner, username: me.username, role: "member", quota_bytes: 100, used_bytes: 0)
    func contact(_ online: Bool, preferred: Bool = false, id: String = Wire.id()) throws -> Device {
        Device(id: id, user_id: friend, username: "tester", name: "PC", platform: "windows",
               public_key: try Identity.generate().publicKey.base64EncodedString(), status: "active",
               online: online, last_seen: Wire.now, capabilities: [FileWire.capability,"remote-host-v1"],
               direct_allowed: false, direct_requested: false, account_friend: true, friend_last: preferred)
    }
    let a = try contact(false, preferred: true), b = try contact(true), c = try contact(true)
    let devices = [a.id:a, b.id:b, c.id:c]
    try expect(!b.canHost(for: me) && !FileWire.eligible(me: me, peer: b))
    try reject { _ = try RemoteHandshake(me: me, peer: b, control: true) }
    let latest = Conversation(device_id: a.id, latest_id: Wire.id(), latest_seq: 3, latest_at: 9, unread: 1, pinned: false)
    var targets = FriendTargets()
    try expect(targets.target(friend, group: [a,b], peers: devices, threads: []) == b)
    try expect(targets.target(friend, group: [b,a], peers: devices, threads: [latest]) == a)
    try expect(try targets.target(friend, group: [me,contact(true, id: a.id)], peers: devices, threads: [latest]) == nil)
    targets.remember(me, owner: owner)
    try expect(targets.saved.isEmpty)
    targets.update(devices, owner: owner)
    targets.remember(a, owner: owner)
    try expect(targets.pending.isEmpty)
    for success in [true, false] {
        targets.beginRead()
        targets.remember(b, owner: owner)
        targets.finish(friend, device: b.id, success: success)
        targets.update(devices, owner: owner) // Older roster still says A.
        try expect(targets.saved[friend] == b.id)
        targets.beginRead()
        targets.update(devices, owner: owner)
        try expect(targets.saved[friend] == a.id)
    }
    targets.remember(c, owner: owner)
    targets.beginRead()
    targets.update([b.id:b], owner: owner)
    targets.finish(friend, device: c.id, success: true)
    try expect(targets.saved.isEmpty && targets.pending.isEmpty)

    let core = FriendFixture()
    let vault = try LocalVault(root: root, me: me, identity: mine)
    let account = Account(user: user, device: me, token: nil, expires_at: Wire.now + 100)
    let desk = Desk(account: account, api: API(core), identity: mine, vault: vault, link: core)
    defer { desk.shutdown() }
    func wait(_ condition: () async throws -> Bool, line: Int = #line) async throws {
        for _ in 0..<500 {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw CheckFailure(line: line)
    }
    core.devices = [me,a,b,c]
    desk.start()
    try await wait { desk.ready }
    desk.pause()
    try expect(desk.friendSync && desk.friendTarget(friend, group: desk.friends) == a)
    desk.select(b.id)
    try await wait { core.writes == [b.id] }
    desk.select(a.id)
    desk.select(b.id)
    desk.select(c.id)
    try expect(desk.friendTarget(friend, group: desk.friends) == c)
    core.hold = false
    try await wait { core.writes == [b.id,c.id] }
    try await wait { try await vault.load([String:String].self, .friendTargets, owner)?[friend] == c.id }
    var updated = a
    updated.alias = "备注"
    core.devices = [me,updated,b,c]
    core.notify = true
    core.pinned = b.id
    try await desk.readEvents()
    try expect(desk.friendTarget(friend, group: desk.friends) == updated)
    try expect(desk.selectedPeer == c.id && desk.history?.peer.id == c.id)
    try expect(desk.threads.first?.id == b.id && desk.threads.first?.pinned == true)
    var legacyMe = me, legacy = b
    legacyMe.account_friend = nil
    legacy.account_friend = nil
    legacy.friend_last = nil
    core.devices = [legacyMe,legacy]
    try await desk.refreshDevices()
    try expect(!desk.friendSync && desk.selectedPeer == nil)
    desk.select(legacy.id)
    try await wait { try await vault.load([String:String].self, .friendTargets, owner)?[friend] == legacy.id }
    try expect(!core.unexpected && core.writes == [b.id,c.id])
}
