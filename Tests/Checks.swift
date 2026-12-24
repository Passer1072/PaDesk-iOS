import Foundation

struct CheckFailure: Error { let line: Int }
func expect(_ condition: @autoclosure () throws -> Bool, line: Int = #line) throws {
    guard try condition() else { throw CheckFailure(line: line) }
}
func reject(_ block: () throws -> Void, line: Int = #line) throws {
    do { try block() } catch { return }
    throw CheckFailure(line: line)
}
func testDevice(_ identity: Identity, user: String, platform: String = "ios") -> Device {
    Device(id: Wire.id(), user_id: user, username: "fixture", name: "Offline test", platform: platform,
           public_key: identity.publicKey.base64EncodedString(), status: "active", online: true, last_seen: Wire.now,
           capabilities: ["remote-host-v1"], direct_allowed: true)
}

func fixture(_ root: URL) throws -> URL {
    let folder = root.appendingPathComponent("资料 λ", isDirectory: true)
    try Paths.folder(folder.appendingPathComponent("空目录"))
    try Data(repeating: 17, count: Wire.chunk - 37).write(to: folder.appendingPathComponent("a.dat"))
    try Data(repeating: 97, count: 179).write(to: folder.appendingPathComponent("b.dat"))
    try Data().write(to: folder.appendingPathComponent("零字节"))
    return folder
}

func testOrigins() throws {
    let main = try PaCoreOrigin("https://core.example.org")
    let same = try PaCoreOrigin("HTTPS://CORE.Example.ORG:443/")
    let other = try PaCoreOrigin("https://other.example.org")
    let port = try PaCoreOrigin("https://core.example.org:8443")
    try expect(main == same && same.address == "https://core.example.org")
    try expect(main.identityID("Ada") == same.identityID("ada"))
    try expect(main.identityID("Ada") != main.identityID("Max"))
    for different in [other, port] {
        try expect(main.storageID != different.storageID)
        try expect(main.sessionID != different.sessionID)
        try expect(main.identityID("Ada") != different.identityID("Ada"))
    }
    let events = "/events?after=1&limit=50&wait_ms=15000&inline=1"
    try expect(try port.endpoint(events).absoluteString == port.address + "/v1" + events)
    let transfer = "/transfers/" + Wire.id() + "/direct?message=" + Wire.id() + "&peer=" + Wire.id()
    try expect(try main.endpoint(transfer).absoluteString == main.address + "/v1" + transfer)
    for raw in ["", "https://", "core.example.org", "http://core.example.org", " https://core.example.org",
                "https://core.example.org ", "https://a.b\n", "https://a.b/x", "https://a.b//",
                "https://a.b?", "https://a.b?query", "https://a.b#fragment", "https://user@a.b",
                "https://user:pass@a.b", "https://a.b@c.d", "https://a.b\\@c.d", "https://a%2eb",
                "https://a..b", "https://a.b.", "https://-a.b", "https://a-.b", "https://a_b.c",
                "https://127.0.0.1", "https://[::1]", "https://a.b:", "https://a.b:0", "https://a.b:01",
                "https://a.b:65536", "https://a.b:80:443", "https://a.b:+443", "https://a.b/%2F",
                "https://" + String(repeating:"a",count:64) + ".org", "https://a.b\u{202e}c"] {
        try reject { _ = try PaCoreOrigin(raw) }
    }
    for path in ["", "//other.example.org", "/a/../b", "/a%2Fb", "/a#other", "/\\other", "/chunks/1"] {
        try reject { _ = try main.endpoint(path) }
    }
}

func testCrypto() throws {
    try expect(Crypto.digest(Data("abc".utf8)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    // libsodium reference ciphertext computed independently with the C API and a fixed nonce.
    let reference = try Wire.b64("AAECAwQFBgcICQoLDA0ODxAREhMUFRYXe0yQmytkrdpWN1LuO80kb2SEePNqq8OtDKIRuuj3HQg=")
    let key = Data(0..<32)
    let context = "f20f4d3c-6a86-47d8-8881-80e7be807bd5:6"
    try expect(try Crypto.decrypt(reference, key: key, context: context) == Data("原件 test 🌇".utf8))
    try reject { _ = try Crypto.decrypt(reference, key: key, context: context + "0") }
    var tampered = reference
    tampered[24] ^= 1
    try reject { _ = try Crypto.decrypt(tampered, key: key, context: context) }
    let a = try Identity.generate(), b = try Identity.generate(), c = try Identity.generate()
    let sender = testDevice(a, user: Wire.id()), peer = testDevice(b, user: sender.user_id)
    let outsider = testDevice(c, user: Wire.id())
    let value = Payload(id: Wire.id(), from: sender.id, to: peer.id, kind: .text, text: "原件 / hello 🌇")
    let packet = try a.seal(value, peerKey: peer.public_key)
    try expect(try a.seal(value, peerKey: peer.public_key) != packet)
    let message = Message(id: value.id, seq: 1, from: sender.id, to: peer.id, body: packet, transfer_id: nil,
                          created_at: Wire.now, read_at: nil, retracted: false)
    try expect(try b.read(message, me: peer.id, peer: sender) == value)
    try expect(try a.read(message, me: sender.id, peer: peer) == value)
    try reject { _ = try c.read(message, me: peer.id, peer: sender) }
    try reject { _ = try b.read(message, me: outsider.id, peer: sender) }
    let misrouted = Message(id: Wire.id(), seq: 2, from: sender.id, to: peer.id, body: packet, transfer_id: nil,
                            created_at: Wire.now, read_at: nil, retracted: false)
    try reject { _ = try b.read(misrouted, me: peer.id, peer: sender) }
    var pins = Pins()
    try pins.verify(sender)
    try pins.verify(peer)
    try reject { _ = try pins.historicalPublicKey(sender.id, owner: sender.user_id, hint: outsider.public_key, user: sender.user_id) }
    let drive = try DriveKey.create(owner: sender.user_id)
    let grant = try drive.wrap(from: sender, to: peer, identity: a)
    let envelope = DriveStatus.Envelope(from: sender.id, to: peer.id, body: grant.body,
                                        from_public_key: sender.public_key, from_user_id: sender.user_id)
    let status = DriveStatus(key_id: drive.id, envelope: envelope, missing: [])
    try expect(try DriveKey.unwrap(status, me: peer, pins: pins, identity: b, prior: drive.fingerprint) == drive)
    try reject { _ = try drive.wrap(from: sender, to: outsider, identity: a) }
    try reject { _ = try DriveKey.unwrap(status, me: peer, pins: pins, identity: b, prior: DriveKey.create(owner: sender.user_id).fingerprint) }
}

func testFiles(_ root: URL) throws {
    let source = try fixture(root)
    let store = try ArchiveStore(base: root.appendingPathComponent("Archive"))
    let file = try store.prepare(source: source, id: Wire.id())
    try expect(file.isFolder && file.chunks == 2 && file.entries.count == 5)
    try expect(file.size == Wire.chunk + 142)
    try store.verify(file)
    let output = try store.export(file)
    try expect(try Data(contentsOf: output.appendingPathComponent("b.dat")) == Data(repeating: 97, count: 179))
    try expect(FileManager.default.fileExists(atPath: output.appendingPathComponent("空目录").path))
    store.release(output)
    try expect(!FileManager.default.fileExists(atPath: output.path))
    let copy = try store.duplicate(file, id: Wire.id())
    try expect(copy.id != file.id && copy.key != file.key && copy.entries == file.entries)
    let original = try store.packet(file, index: 1)
    try expect(original.count == 182)
    try reject { try store.receive(original, manifest: copy, index: 1) }
    let drive = try DriveKey.create(owner: Wire.id())
    let item = DriveItem(id: file.id, kind: .folder, attachment: file)
    let entry = try drive.seal(item)
    try expect(try drive.open(entry, expected: file.id) == item)
    try reject { _ = try drive.open(entry, expected: copy.id) }
    let empty = try store.prepare(source: source.appendingPathComponent("零字节"), id: Wire.id())
    try expect(empty.size == 0 && empty.chunks == 0)
    try store.verify(empty)
    let sha = Crypto.digest(Data())
    for path in ["root/../bad","root/","root//bad","root/CON.txt","root/LPT1","root/aux","root/\\x",
                 "root/evil\u{202e}.jpg","root/ab/c:File","root/ok.","other/no","/root/other"] {
        let bad = Manifest(id: Wire.id(), key: file.key, name: "root", size: 0, entries: [
            Entry(path: "root", size: 0, sha256: "", dir: true), Entry(path: path, size: 0, sha256: sha, dir: false)])
        try reject { try bad.validate() }
    }
    for paths in [["a", "A"],["File", "file/leaf"],["FILE/leaf","file"],["e\u{301}","é"]] {
        let bad = Manifest(id: Wire.id(), key: file.key, name: "root", size: 0, entries:
            paths.map { Entry(path: "root/" + $0, size: 0, sha256: sha, dir: false) })
        try reject { try bad.validate() }
    }
    let link = source.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source.appendingPathComponent("a.dat"))
    try reject { _ = try store.prepare(source: source, id: Wire.id()) }
    let header = ArchiveResponse(status: 200, size: original.count, sha: Crypto.digest(original))
    var decoder = try ArchiveDecoder(expected: original.count)
    try expect(try decoder.feed(JSONEncoder().encode(header), binary: false) == nil)
    try expect(try decoder.feed(original.prefix(10), binary: true) == nil)
    try expect(try decoder.feed(original.dropFirst(10), binary: true) == original)
    try reject { _ = try decoder.feed(original, binary: true) }
    var malformed = try ArchiveDecoder(expected: original.count)
    try reject { _ = try malformed.feed(original, binary: true) }
    try reject { _ = try ArchiveRequest(id: "../bogus", index: 0, packet: nil) }
    try reject { _ = try ArchiveDecoder(expected: Wire.chunk + Wire.overhead + 1) }
}

func testRemote() throws {
    let a = try Identity.generate(), b = try Identity.generate()
    let viewer = testDevice(a, user: Wire.id())
    let host = testDevice(b, user: viewer.user_id, platform: "windows")
    try reject { _ = try RemoteHandshake(me: viewer, peer: testDevice(b, user: Wire.id(), platform: "windows"), control: false) }
    var session = try RemoteHandshake(me: viewer, peer: host, control: false)
    try reject { _ = try session.offer("v=0") }
    func acceptance(_ control: Bool) throws -> (SessionSignal, Event) {
        let sig = RemoteSignal(id: Wire.id(), from: host.id, to: viewer.id, sid: session.sid, t: "accept",
                               control: control, format: "jpeg-v1")
        let envelope = SessionSignal(id: sig.id, from: host.id, to: viewer.id, kind: "remote",
                                     payload: try b.seal(sig, peerKey: viewer.public_key), created_at: Wire.now)
        return (envelope, Event(seq: 1, type: "signal", id: sig.id, peer: host.id))
    }
    let refused = try acceptance(true)
    try reject { _ = try session.receive(refused.0, event: refused.1, identity: a) }
    try expect(!session.granted && session.state == .requesting)
    let accepted = try acceptance(false)
    _ = try session.receive(accepted.0, event: accepted.1, identity: a)
    try expect(try session.receive(accepted.0, event: accepted.1, identity: a) == nil)
    _ = try session.offer("v=0")
    try expect(!session.granted && session.state == .offered)
    let text = "你好 hello 🌇🌇"
    let events = try RemoteInput.textEvents(text)
    try expect(events.joined() == text && events.allSatisfy { $0.utf16.count <= 8 })
    var frames = FrameAssembler()
    func packet(_ index: Int) -> Data {
        let jpeg = Data([255,216]) + Data(repeating: 3, count: 18_000) + Data([255,217])
        var header = Data([80,68,74,49, 0,0,0,1, 0,0,0,0, 0,2, 0,1, 0,UInt8(index), 0,2, 0,0,70,84])
        header.append(jpeg.dropFirst(index * FrameAssembler.fragment).prefix(FrameAssembler.fragment))
        return header
    }
    try expect(frames.ingest(packet(1), now: 15) == nil)
    try expect(frames.ingest(packet(1), now: 16) == nil)
    try expect(frames.ingest(packet(0), now: 17)?.jpeg.count == 18_004)
    try expect(frames.ingest(packet(0), now: 18) == nil)
}

@main
struct Checks {
    static func main() async {
        do {
            let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(Wire.id())
            try Paths.folder(root)
            defer { try? FileManager.default.removeItem(at: root) }
            if CommandLine.arguments.contains("--integration") {
                if CommandLine.arguments.contains("--migration") { try await migrationIntegration() }
                else { try await integration(root, extended: CommandLine.arguments.contains("--v11")) }
                print("OK integration")
            } else {
                try testOrigins()
                print("PASS canonical HTTPS origins + scoped sessions, identities and storage")
                try testCrypto()
                try await testChatStorage(root)
                try await testComposer(root)
                try await testSmallFallback(root)
                try await testFriends(root)
                try await testPaDot(root)
                try testPetiteCommands()
                try testPetiteReplies()
                try await testPetiteClientFlow()
                try checkPaDotTables()
                try await checkPaDotApprovals()
                try checkViewerProfiles()
                try testMessagingParity()
                print("PASS remote profiles, adaptive quality, chat files, drive and storage filters")
                try await checkMemberQuota()
                print("PASS origin-bound login options and owner quota precision, validation and concurrent edits")
                try await checkPaDotConfiguration()
                print("PASS Petite streaming history and Markdown tables")
                print("PASS account friends + stale replies + coalesced selections + device events + legacy local targets")
                let chat = CleanupSelection.scope(.chat).confirmationText(count: 4, bytes: 1048581)
                try expect(chat.contains("单独上传的文件保留") && chat.contains("1048581 字节") && chat.contains("4 项"))
                let all = CleanupSelection.scope(.all).confirmationText(count: 1, bytes: 0)
                try expect(!all.contains("文件保留") && all.contains("所有云盘文件") && all.contains("0 字节"))
                try expect(CleanupSelection.IDs([Wire.id()]).confirmationText(count: 1, bytes: 1024).contains("已勾选"))
                try testFiles(root)
                try testRemote()
                try testHomeScreen()
                try await testRemoteFallbacks()
                try await testDiagnosticTURN(root)
                try testMessageThumbnail()
                try testFileProtocol()
                print("PASS files-direct-v1 signal binding + permissions + ICE/SDP filters + framing")
                print("PASS crypto + routing + approvals + drive keys + folder integrity + archive framing + remote state")
            }
        } catch {
            let detail: String
            if let failure = error as? CheckFailure { detail = "assertion \(failure.line)" }
            else if let failure = error as? PaError { detail = failure.localizedDescription }
            else { detail = String(describing: type(of: error)) }
            FileHandle.standardError.write(Data("FAIL \(detail)\n".utf8))
            exit(1)
        }
    }
}
