import Foundation

// Non-routable documentation addresses only. These fixtures never open sockets.
let directICE = ICE(candidate:"candidate:1 1 udp 2122260223 192.0.2.25 42000 typ host",
                            sdpMid:"0",sdpMLineIndex:0)
let directFingerprint = Array(repeating:"AB",count:32).joined(separator:":")
let directDescription = [
    "v=0","o=- 6727102427142957563 2 IN IP4 127.0.0.1","s=-","t=0 0","a=group:BUNDLE 0",
    "m=application 9 UDP/DTLS/SCTP webrtc-datachannel","c=IN IP4 0.0.0.0",
    "a=ice-ufrag:aBcd","a=ice-pwd:abc1234567890abc1234567890",
    "a=ice-options:trickle","a=fingerprint:sha-256 " + directFingerprint,
    "a=setup:actpass","a=mid:0","a=sctp-port:5000","a=max-message-size:262144"
].joined(separator:"\r\n") + "\r\n"

func testFileProtocol() throws {
    let mine = try Identity.generate(), someone = try Identity.generate()
    let me = testDevice(mine,user:Wire.id())
    // A self-directed quota event advances the event cursor without any
    // signal object. The app ignores this notice in its chat + RTC loop.
    let eventPage = Data(#"{"cursor":9,"events":[{"seq":9,"type":"quota","id":"\#(me.id)","peer":"\#(me.id)"}]}"#.utf8)
    let quota = try Wire.decode(Events.self,eventPage)
    try expect(quota.cursor == 9 && quota.events.first?.peer == me.id && quota.events.first?.signal == nil)
    let peerID = Wire.id(), peerUser = Wire.id()
    func contact(_ user: String, approved: Bool = true, online: Bool = true, allow: Bool = true,
                 requested: Bool = true, feature: Bool = true) -> Device {
        Device(id:peerID,user_id:user,username:"fixture",name:"Peer",platform:"windows",
               public_key:someone.publicKey.base64EncodedString(),status:approved ? "active" : "pending",
               online:online,last_seen:Wire.now,capabilities:feature ? ["files-direct-v1"] : [],
               direct_allowed:allow,direct_requested:requested)
    }
    let peer = contact(peerUser)
    var legacy = peer
    legacy.direct_requested = nil
    try expect(FileWire.label == "padesk-files-v1" && FileWire.eligible(me:me,peer:peer))
    try expect(FileWire.eligible(me:me,peer:contact(me.user_id,requested:false)))
    for denied in [contact(peerUser,approved:false), contact(peerUser,online:false),
                   contact(peerUser,allow:false),contact(peerUser,requested:false),
                   contact(peerUser,feature:false),contact(me.user_id,approved:false),legacy,me] {
        try expect(!FileWire.eligible(me:me,peer:denied))
    }

    let route = FileRoute(peer:peer.id,tid:Wire.id(),mid:Wire.id())
    let approved = FileGrant(id:route.tid,message_id:route.mid,from:me.id,to:peer.id,size:542)
    try approved.validate(route,sender:me.id,bytes:542)
    try reject { try approved.validate(route,sender:peer.id,bytes:542) }
    try reject { try approved.validate(route,sender:me.id,bytes:543) }
    try reject { try approved.validate(FileRoute(peer:peer.id,tid:route.tid,mid:Wire.id()),sender:me.id,bytes:542) }

    let now = Wire.now
    let message = FileSignal(id:Wire.id(),from:peer.id,to:me.id,sid:Wire.id(),tid:route.tid,
                             mid:route.mid,t:"ice",at:now,candidates:[directICE],complete:true)
    let event = Event(seq:18,type:"signal",id:message.id,peer:peer.id)
    func read(_ value: FileSignal, id: String = "", time: Int? = nil) throws -> FileSignal {
        let body = try someone.seal(value,peerKey:me.public_key)
        let signal = SessionSignal(id:id.isEmpty ? message.id : id,from:peer.id,to:me.id,
                                   kind:"files",payload:body,created_at:time ?? now)
        return try FileSignal.read(event,signal:signal,me:me,peer:peer,identity:mine,now:now)
    }
    let opened = try read(message)
    try expect(opened.t == "ice" && opened.candidates == [directICE] && opened.complete == true)
    let json = try JSONSerialization.jsonObject(with:JSONEncoder().encode(opened)) as? [String:Any]
    try expect(Set(json?.keys.map { $0 } ?? []) == Set(["v","id","kind","from","to","sid","tid","mid","t","at","candidates","complete"]))
    let candidates = json?["candidates"] as? [[String:Any]]
    try expect(candidates?.first?["sdpMid"] as? String == "0" && candidates?.first?["sdpMLineIndex"] as? Int == 0)
    try reject { _ = try read(message,id:Wire.id()) }
    try reject { _ = try read(message,time:now-46) }
    var changed = message
    changed.at = now+16
    try reject { _ = try read(changed) }
    changed = message
    changed.kind = "remote"
    try reject { _ = try read(changed) }
    changed = message
    changed.candidates = Array(repeating:directICE,count:17)
    try reject { _ = try read(changed) }
    changed = message
    changed.sdp = directDescription
    try reject { _ = try read(changed) }

    let candidate = directICE.candidate
    try expect(FileWire.safe(directICE))
    try expect(FileWire.safeCandidate(candidate.replacingOccurrences(of:"192.0.2.25",with:"2001:db8::42")))
    for invalid in ["127.0.0.1","0.0.0.0","169.254.25.2","224.0.0.1","[::1]","::","::1",
                    "::ffff:7f00:1","fe80::1%eth0","ff02::1","example.local","padesk.invalid","1.2.3"] {
        try expect(!FileWire.safeCandidate(candidate.replacingOccurrences(of:"192.0.2.25",with:invalid)))
    }
    for (was,bad) in [("udp","TCP"),("42000","443"),("host","relay"),("host","host\r\na=candidate:1")] {
        try expect(!FileWire.safeCandidate(candidate.replacingOccurrences(of:was,with:bad)))
    }
    let mixed = directDescription + "a=\(candidate)\r\na=candidate:2 1 udp 45 masked.local 50000 typ host\r\na=end-of-candidates\r\n"
    let clean = try FileWire.Description(mixed)
    try expect(clean.mid == "0" && clean.sdp == directDescription + "a=\(candidate)\r\n")
    try expect(try FileWire.Description(mixed,sending:true).sdp == directDescription)
    for attack in [directDescription + "m=audio 9 RTP/AVP 99\r\n",directDescription + "a=mid:1\r\n",
                   directDescription.replacingOccurrences(of:"sha-256",with:"sha-1"),
                   directDescription.replacingOccurrences(of:directFingerprint,with:":" + directFingerprint.dropFirst(3)),
                   directDescription.replacingOccurrences(of:"a=sctp-port:5000",with:"a=sctp-port:0"),
                   directDescription.replacingOccurrences(of:"UDP/DTLS",with:"TCP/DTLS")] {
        try reject { _ = try FileWire.Description(attack) }
    }

    func text(_ value: String) -> FileFrame { FileFrame(data:Data(value.utf8),binary:false) }
    try expect(try FileReader.requestedIndex(text(#"{"get":1}"#)) == 1)
    for invalid in [#"{"get":-1}"#,#"{"get":0,"tid":5}"#,#"{"get":true}"#,#"{"index":0}"#] {
        try reject { _ = try FileReader.requestedIndex(text(invalid)) }
    }
    let packet = Data(repeating:0x52,count:Wire.frame+5)
    let header = text(#"{"index":3,"size":\#(packet.count),"sha":"\#(Crypto.digest(packet))"}"#)
    var decoder = try FileReader(index:3,bytes:packet.count-40)
    try expect(try decoder.feed(header) == nil)
    let body = FileFrame(data:packet.prefix(Wire.frame),binary:true)
    try expect(try decoder.feed(body) == nil)
    try expect(try decoder.feed(FileFrame(data:packet.suffix(5),binary:true)) == packet)
    try reject { _ = try decoder.feed(body) }
    var other = try FileReader(index:4,bytes:packet.count-40)
    try reject { _ = try other.feed(header) }
    var bad = try FileReader(index:3,bytes:packet.count-40)
    try reject { _ = try bad.feed(body) }
    _ = try bad.feed(header)
    try reject { _ = try bad.feed(FileFrame(data:packet,binary:true)) }
    _ = try bad.feed(body)
    try reject { _ = try bad.feed(FileFrame(data:Data(repeating:0,count:5),binary:true)) }
    try reject { _ = try FileReader(index:-1,bytes:1) }
    try reject { _ = try FileReader(index:0,bytes:Wire.chunk+1) }
}
