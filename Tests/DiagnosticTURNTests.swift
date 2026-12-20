import Foundation

/// In-memory control replies only. The test never requests a TURN credential.
@MainActor
private final class DiagnosticTURNFixture: ControlTransport, ArchiveTransport {
    var devices: [Device] = []
    func exchange(_ request: ArchiveRequest, packet: Data?, expected: Int, fastFallback: Bool) async throws -> Data {
        throw PaError.mismatch
    }
    func send(method: String, path: String, token: String?, body: Data?) async throws -> (Int,Data) {
        switch (method,path) {
        case ("POST","/devices/heartbeat"), ("GET","/health"), ("GET","/rtc/health"):
            return (200, Data(#"{"ok":true,"remote_home":1}"#.utf8))
        case ("GET","/devices"):
            return (200, try JSONEncoder().encode(["devices":devices]))
        case ("GET","/drive/key"):
            return (200, Data(#"{"key_id":"\#(Wire.id())","missing":[]}"#.utf8))
        case ("GET","/conversations?compact=1"):
            return (200, Data(#"{"event_cursor":1,"conversations":[]}"#.utf8))
        case ("GET",_) where path.hasPrefix("/events?"):
            try await Task.sleep(for:.seconds(60))
            throw CancellationError()
        default: throw PaError.mismatch
        }
    }
}

@MainActor
func testDiagnosticTURN(_ root: URL) async throws {
    let owner = Wire.id(), identity = try Identity.generate()
    let me = testDevice(identity,user:owner)
    let pc = testDevice(try Identity.generate(),user:owner,platform:"windows")
    let second = testDevice(try Identity.generate(),user:owner,platform:"windows")
    let other = testDevice(try Identity.generate(),user:Wire.id(),platform:"windows")
    let fixture = DiagnosticTURNFixture()
    fixture.devices = [me,pc,second,other]
    let user = User(id:owner,username:me.username,role:"member",quota_bytes:5000,used_bytes:0)
    let account = Account(user:user,device:me,token:nil,expires_at:Wire.now + 300)
    let vault = try LocalVault(root:root,me:me,identity:identity)
    let desk = Desk(account:account,api:API(fixture),identity:identity,vault:vault,link:fixture)
    defer { desk.shutdown() }
    desk.start()
    for _ in 0..<200 where !desk.ready { try await Task.sleep(for:.milliseconds(10)) }
    try expect(desk.online)
    let mode = desk.diagnostics
    mode.start(desk,pc:other)
    try expect(mode.destination == nil && !mode.consumeTURNTest(peer:other.id))
    mode.start(desk,pc:pc)
    guard let until = mode.until else { throw CheckFailure(line:#line) }
    try expect(!mode.consumeTURNTest(peer:pc.id))
    mode.setTURNTest(true,peer:pc.id,until:until.addingTimeInterval(-900))
    try expect(!mode.turnTestPending)
    mode.setTURNTest(true,peer:pc.id,until:until)
    try expect(mode.testPath == .tls443)
    mode.setTestPath(.udp,peer:second.id,until:until)
    mode.setTestPath(.udp,peer:pc.id,until:until.addingTimeInterval(-900))
    try expect(mode.testPath == .tls443)
    mode.setTestPath(.udp,peer:pc.id,until:until)
    try expect(mode.testPath == .udp)
    try expect(mode.consumeTURNTest(peer:pc.id))
    try expect(mode.testPath == .tls443)
    try expect(!mode.consumeTURNTest(peer:pc.id))
    mode.setTURNTest(true,peer:pc.id,until:until)
    mode.setTURNTest(false,peer:pc.id,until:until)
    try expect(!mode.consumeTURNTest(peer:pc.id))
    mode.setTURNTest(true,peer:pc.id,until:until)
    try expect(!mode.consumeTURNTest(peer:second.id) && !mode.turnTestPending)
    let history = mode.last
    mode.setTURNTest(true,peer:pc.id,until:until)
    mode.cancelTURNTest()
    try expect(!mode.consumeTURNTest(peer:pc.id) && mode.destination == pc && mode.until == until)
    try expect(!history.isEmpty && mode.last == history)
    mode.setTURNTest(true,peer:pc.id,until:until)
    mode.stop()
    mode.start(desk,pc:second)
    mode.setTURNTest(true,peer:pc.id,until:until)
    try expect(!mode.turnTestPending)
    guard let next = mode.until else { throw CheckFailure(line:#line) }
    mode.setTURNTest(true,peer:second.id,until:next)
    try expect(mode.turnTestPending)
    fixture.devices = [me,pc]
    try await desk.refreshDevices()
    try expect(!mode.consumeTURNTest(peer:second.id))
    mode.stop()
    mode.start(desk,pc:pc)
    guard let lastDeadline = mode.until else { throw CheckFailure(line:#line) }
    mode.setTURNTest(true,peer:pc.id,until:lastDeadline)
    try expect(mode.turnTestPending)
    desk.pause()
    try expect(mode.destination == nil && !mode.turnTestPending && !mode.consumeTURNTest(peer:pc.id))
    let udp = "turn:turn.cloudflare.com:3478?transport=udp"
    let tls = "turns:turn.cloudflare.com:443?transport=tcp"
    let otherTLS = "turns:turn.cloudflare.com:5349?transport=tcp"
    let now = Wire.now
    func lease(_ endpoints: [String]) -> RemoteTURN {
        RemoteTURN(username:"test",credential:"test",urls:endpoints,issued_at:now,expires_at:now+300)
    }
    let all = lease([udp,tls,otherTLS])
    try expect(try TURNProbePath.automatic.selecting(all)?.urls == all.urls)
    try expect(try TURNProbePath.tls443.selecting(all)?.urls == [tls])
    try expect(try TURNProbePath.udp.selecting(all)?.urls == [udp])
    try expect(try TURNProbePath.tls443.selecting(lease([otherTLS,udp])) == nil)
    try expect(try TURNProbePath.udp.selecting(lease([tls])) == nil)
    try reject { _ = try TURNProbePath.tls443.selecting(lease([tls, "turn:invalid:3478"])) }
    try expect(DiagnosticEvent("remote_display_count",1,1)?.line.hasSuffix("·  1") == true)
    print("PASS single-use TURN test, target isolation, stale toggles, disconnect and background reset")
}
