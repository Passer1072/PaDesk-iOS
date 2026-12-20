import Foundation

private let turnURL = "turns:turn.cloudflare.com:443?transport=tcp"
private let fixtureSDP = "v=0\r\nm=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\na=candidate:1 1 UDP 22 192.0.2.8 41000 typ "

private struct RelayFixture: ControlTransport {
    let expected: [String:String]
    func send(method: String, path: String, token: String?, body: Data?) async throws -> (Int,Data) {
        guard method == "POST", path == "/sessions/turn", token != nil, let body,
              try Wire.decode([String:String].self,body) == expected else { throw CheckFailure(line:#line) }
        let t = Wire.now
        return (200,try JSONSerialization.data(withJSONObject:[
            "urls":[turnURL], "username":"fixture", "credential":"fixture",
            "issued_at":t,"expires_at":t + 86_400]))
    }
}

private actor BridgeFixture: ControlTransport {
    enum Mode { case normal, early, denied, wrongSession }
    let mode: Mode
    private let sid = String(repeating:"3",count:64)
    private(set) var requests = 0
    init(_ mode: Mode) { self.mode = mode }
    func send(method: String, path: String, token: String?, body: Data?) async throws -> (Int,Data) {
        guard method == "POST", path == "/rtc/offer", let body,
              let data = try JSONSerialization.jsonObject(with:body) as? [String:Any] else {
            throw CheckFailure(line:#line)
        }
        requests += 1
        if requests == 1 {
            try expect(data["type"] as? String == "offer" && data["trickle"] as? Bool == true)
            return (200,try JSONSerialization.data(withJSONObject:["type":"answer","sid":sid,"sdp":"answer"]))
        }
        try expect(requests == 2 && mode != .early)
        try expect(data["type"] as? String == "ice" && data["sid"] as? String == sid)
        try expect(data["sdp"] as? String == "gathered")
        if mode == .denied { return (403, Data()) }
        let items: [[String:Any]] = (1...17).map { index in
            ["candidate":"candidate:\(index) 1 UDP 33 192.0.2.1 45555 typ srflx","sdpMLineIndex":0]
        }
        return (200,try JSONSerialization.data(withJSONObject:[
            "type":"ice","sid":mode == .wrongSession ? "" : sid,"complete":true,"candidates":items]))
    }
}

private func testBridgeContinuation() async throws {
    let (opened,signal) = AsyncStream<Int>.makeStream()
    let slow = BridgeFixture(.normal)
    try await BridgeICE.connect(API(slow),sdp:"offer",open:{ answer in
        try expect(answer == "answer")
        var total = 0
        for await n in opened { total += n }
        try expect(total == 17)
    },gather:{ "gathered" },accept:{ batch in
        try batch.validate()
        signal.yield(batch.values.count)
        if batch.complete { signal.finish() }
    },progress:{ _ in })
    let posts = await slow.requests
    try expect(posts == 2)
    let lan = BridgeFixture(.early)
    try await BridgeICE.connect(API(lan),sdp:"offer",open:{ _ in },gather:{
        try await Task.sleep(for:.seconds(10))
        return "gathered"
    },accept:{ _ in throw CheckFailure(line:#line) },progress:{ _ in })
    let earlyPosts = await lan.requests
    try expect(earlyPosts == 1)
    for mode in [BridgeFixture.Mode.denied,.wrongSession] {
        do {
            try await BridgeICE.connect(API(BridgeFixture(mode)),sdp:"offer",open:{ _ in
                try await Task.sleep(for:.seconds(10))
            },gather:{ "gathered" },accept:{ _ in throw CheckFailure(line:#line) },progress:{ _ in })
            throw CheckFailure(line:#line)
        } catch PaError.api(403,_) where mode == .denied {
        } catch PaError.mismatch where mode == .wrongSession {}
    }
}

func testRemoteFallbacks() async throws {
    try testRemoteAuthorization()
    try testRemoteReplies()
    try testRemoteHeartbeat()
    var timing = ICEOfferTiming()
    try expect(!timing.ready(elapsed:0, usable:false))
    try expect(!timing.ready(elapsed:100, usable:true))
    try expect(!timing.ready(elapsed:449, usable:true))
    try expect(timing.ready(elapsed:450, usable:true))
    try expect(!timing.ready(elapsed:999, usable:false))
    for code in ["remote_heartbeat_lost", "remote_turn_relay", "remote_display", "remote_first_piece",
                 "remote_first_frame", "remote_pong_late", "remote_auth_timeout", "remote_channel_lost"] {
        try expect(DiagnosticEvent(code, 983, 1)?.ms == 983)
    }
    try expect(DiagnosticEvent("filename.txt", 42, 1) == nil)
    try expect(DiagnosticEvent("remote_offer", 0, 0) == nil)
    try expect(DiagnosticEvent("archive_connected", Int.max, 1)?.ms == 900_000)
    try expect(DiagnosticEvent("probe_bridge_ok", -1, 1)?.ms == 0)
    try await testBridgeContinuation()
    let phoneKey = try Identity.generate(), pcKey = try Identity.generate()
    let phone = testDevice(phoneKey,user:Wire.id())
    let pc = testDevice(pcKey,user:phone.user_id,platform:"windows")
    var attempt = try RemoteHandshake(me:phone,peer:pc,control:false)
    let sid = attempt.sid, grant = Wire.id()
    func inbound(_ message: RemoteSignal) throws -> RemoteSignal? {
        let event = Event(seq:1,type:"signal",id:message.id,peer:pc.id)
        let data = try pcKey.seal(message,peerKey:phone.public_key)
        let envelope = SessionSignal(id:message.id,from:pc.id,to:phone.id,kind:"remote",
                                     payload:data,created_at:Wire.now)
        return try attempt.receive(envelope,event:event,identity:phoneKey)
    }
    let offer = fixtureSDP + "relay\r\n"
    let answer = fixtureSDP + "srflx\r\n"
    try expect(RemoteRouteTiming.afterAnswer(now:8553,directDeadline:11083,canRelay:true) == 12553)
    try expect(RemoteRouteTiming.afterAnswer(now:1000,directDeadline:11083,canRelay:true) == 5500)
    try expect(!RemoteRouteTiming.stalledBridge(elapsed:7499,leaseReady:true,answered:false))
    try expect(!RemoteRouteTiming.stalledBridge(elapsed:7500,leaseReady:false,answered:false))
    try expect(!RemoteRouteTiming.stalledBridge(elapsed:7500,leaseReady:true,answered:true))
    try expect(RemoteRouteTiming.stalledBridge(elapsed:7500,leaseReady:true,answered:false))
    try reject { _ = try attempt.selectHome() }
    try expect(try attempt.request().turn == true)
    try expect(try attempt.request().diagnosticSeconds == nil)
    try expect(try attempt.request(diagnosticSeconds:900).diagnosticSeconds == 900)
    try expect(try attempt.request(diagnosticSeconds:901).diagnosticSeconds == nil)
    try expect(try attempt.request(diagnosticSeconds:-1).diagnosticSeconds == nil)
    try reject { _ = try attempt.selectTURN(offer) }
    _ = try inbound(RemoteSignal(id:grant,from:pc.id,to:phone.id,sid:sid,t:"accept",
                                 control:false,format:"jpeg-v1",trickle:true,home:true,turn:true))
    // A one-shot relay test still requires the same acceptance + encrypted
    // handoff. It sends no direct SDP or home media before that handoff.
    var relayTest = attempt
    try reject { _ = try relayTest.selectTURN(offer) }
    let handoff = try relayTest.selectHome().0
    try expect(handoff.t == "home" && handoff.grant == grant && handoff.sid == sid)
    let relayOffer = try relayTest.selectTURN(offer)
    try expect(relayOffer.t == "turn" && relayOffer.grant == grant && relayOffer.sid == sid)
    try reject { _ = try relayTest.selectTURN(offer) }
    _ = try attempt.offer("v=0")
    try reject { _ = try attempt.selectTURN(offer) }
    _ = try attempt.selectHome()
    let api = try API(RelayFixture(expected:["peer":pc.id,"grant":grant,"sid":sid]))
        .authenticated(String(repeating:"a",count:64))
    let auth = try await attempt.relayCredentials(api)
    let t = auth.issued_at
    try expect(try auth.lifetime(now:t) == 86_395)
    try expect(try auth.lifetime(now:t - 3) == 86_395)
    try expect(try auth.lifetime(now:t + 3) == 86_392)
    try reject { _ = try auth.lifetime(now:t - 46) }
    try reject { _ = try auth.lifetime(now:t + 46) }
    func lease(_ seconds: Int) -> RemoteTURN {
        RemoteTURN(username:"a",credential:"b",urls:[turnURL],issued_at:t,expires_at:t + seconds)
    }
    try expect(try lease(3600).lifetime(now:t) == 3595)
    try reject { _ = try lease(86_401).lifetime(now:t) }
    try reject { _ = try lease(20).lifetime(now:t + 20) }
    try reject { _ = try lease(20).lifetime(now:t + 21) }
    try reject { _ = try lease(20).lifetime(now:t + 15) }
    try reject { _ = try lease(-1).lifetime(now:t) }
    let missing = try JSONSerialization.data(withJSONObject:[
        "urls":[turnURL],"username":"a","credential":"b","expires_at":t + 120])
    try reject { _ = try Wire.decode(RemoteTURN.self,missing) }
    try reject { _ = try RemoteTURN(username:"a",credential:"b",urls:["turn:example.org:3478"],
                                    issued_at:t,expires_at:t + 120).lifetime(now:t) }
    try reject { _ = try attempt.selectTURN(answer) }
    let message = try attempt.selectTURN(offer)
    try expect(message.t == "turn" && message.grant == grant && message.key == nil)
    try reject { _ = try attempt.selectTURN(offer) }
    try expect(try inbound(RemoteSignal(id:Wire.id(),from:pc.id,to:phone.id,sid:sid,t:"answer",sdp:answer)) == nil)
    var reply = RemoteSignal(id:Wire.id(),from:pc.id,to:phone.id,sid:sid,t:"turn-answer",sdp:answer,grant:Wire.id())
    try reject { _ = try inbound(reply) }
    reply.grant = grant
    reply.sdp = offer
    try reject { _ = try inbound(reply) }
    reply.sdp = answer
    try expect(try inbound(reply) == reply)
    try attempt.activate()
    try expect(attempt.state == .active && !attempt.granted && !attempt.video && attempt.turnGrant == nil)
    try expect(try inbound(reply) == nil)
    try reject { _ = try attempt.selectTURN(offer) }
    print("PASS bridge early open, one ICE continuation, errors, TURN grant, URL policy, expiry and late answers")
}
