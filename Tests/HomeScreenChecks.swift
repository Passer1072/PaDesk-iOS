import Foundation

func testHomeScreen() throws {
    let phoneIdentity = try Identity.generate()
    let pcIdentity = try Identity.generate()
    let phone = testDevice(phoneIdentity,user:Wire.id())
    let pc = testDevice(pcIdentity,user:phone.user_id,platform:"windows")
    var handshake = try RemoteHandshake(me:phone,peer:pc,control:false,video:true)
    try expect(try handshake.request().home == true)
    try reject { _ = try handshake.selectHome() }
    let approval = RemoteSignal(id:Wire.id(),from:pc.id,to:phone.id,sid:handshake.sid,t:"accept",
                                control:false,format:"h264-rtp-v1",trickle:true,home:true)
    let ack = SessionSignal(id:approval.id, from:pc.id,to:phone.id,kind:"remote",
                            payload:try pcIdentity.seal(approval,peerKey:phone.public_key),created_at:Wire.now)
    _ = try handshake.receive(ack,event:Event(seq:1,type:"signal",id:approval.id,peer:pc.id),
                              identity:phoneIdentity)
    _ = try handshake.offer("v=0")
    let (switchMessage,route) = try handshake.selectHome()
    try expect(handshake.state == .viaHome && !handshake.granted && !handshake.trickle)
    try expect(switchMessage.grant == approval.id && switchMessage.key == route.key.base64EncodedString())
    let hello = try JSONSerialization.jsonObject(with:route.hello()) as? [String:Any]
    try expect(hello?.count == 5 && hello?["peer"] as? String == pc.id && hello?["key"] == nil)
    try reject { _ = try handshake.selectHome() }
    try handshake.activate()
    try reject { _ = try handshake.selectHome() }
    var incoming = HomePackets(route), outgoing = HomePackets(route)
    let ping = Data(#"{"t":"ping","n":1}"#.utf8)
    let local = try outgoing.send(ping,motion:false)
    try reject { _ = try incoming.receive(local) }
    let packet = try Crypto.encrypt(Data([1])+ping,key:route.key,context:route.aad(host:true,n:1))
    guard case .control(let bytes) = try incoming.receive(packet) else { throw CheckFailure(line:#line) }
    try expect(bytes == ping)
    try reject { _ = try incoming.receive(packet) }
    try reject { _ = try outgoing.send(Data(repeating:1,count:4097), motion:true) }
    try expect(try Crypto.decrypt(local,key:route.key,
        context:"padesk-home-v1:\(route.sid):\(route.grant):viewer:1") == Data([1])+ping)

    var assembler = HomeRegions()
    let data = Data([255,216])+Data(repeating:1,count:15_001)+Data([255,217])
    func fragment(_ n: Int, _ offset: Int, x: Int = 0, w: Int = 960) -> Data {
        var out = Data("PDT1".utf8)
        func append(_ value:Int,_ count:Int) {
            for i in (0..<count).reversed() { out.append(UInt8(truncatingIfNeeded:value >> (8*i))) }
        }
        append(n,4)
        for value in [960,540,x,0,w,540] { append(value,2) }
        append(data.count,4)
        append(offset,4)
        out.append(data.dropFirst(offset).prefix(15000))
        return out
    }
    try reject { _ = try assembler.ingest(fragment(1,15000)) }
    try reject { _ = try assembler.ingest(fragment(1,0,x:4,w:42)) }
    try expect(try assembler.ingest(fragment(1,0)) == nil)
    try reject { _ = try assembler.ingest(fragment(2,15000)) }
    try expect(try assembler.ingest(fragment(1,15000))?.frame.jpeg == data)
    try reject { _ = try assembler.ingest(fragment(1,0)) }
    try reject { _ = try assembler.ingest(fragment(2,0,x:921,w:42)) }
    try expect(try assembler.ingest(fragment(2,0,x:21,w:42)) == nil)
    let tile = try assembler.ingest(fragment(2,15000,x:21,w:42))
    try expect(tile?.frame.width == 42 && tile?.x == 21)
    var counters = VideoCounters()
    try expect(counters.measure(dropped:3,buffer:300,emitted:60) == .init(lost:3,wait:5))
    try expect(counters.measure(dropped:4,buffer:480,emitted:120) == .init(lost:1,wait:3))
    try expect(counters.measure(dropped:1,buffer:0,emitted:0) == .init(lost:0,wait:0))
    try expect(counters.measure(dropped:193,buffer:0,emitted:0).lost == 180)
    print("PASS approved home route, sealed direction/sequence, incremental rectangles and stats")
}

func testMessageThumbnail() throws {
    let entry = Entry(path:"image.jpg",size:3,sha256:String(repeating:"a",count:64),dir:false)
    let file = Manifest(id:Wire.id(),key:Crypto.randomKey().base64EncodedString(),
                        name:entry.path,size:entry.size,entries:[entry])
    var preview = file
    preview.thumb = Data([255,216,255,217]).base64EncodedString()
    let bytes = try JSONEncoder().encode(preview)
    let received = try Wire.decode(Manifest.self,bytes)
    try expect(received == file && received.thumb == preview.thumb)
    var json = try JSONSerialization.jsonObject(with:bytes) as! [String:Any]
    for invalid: Any in [false,17,[0],String(repeating:"z",count:21849)] {
        json["thumb"] = invalid
        let decoded = try Wire.decode(Manifest.self,JSONSerialization.data(withJSONObject:json))
        try expect(decoded == file && decoded.thumb == nil)
    }
    #if canImport(ImageIO) && canImport(UniformTypeIdentifiers)
    let pixel = Data(base64Encoded:"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!
    guard let encoded = InlinePhoto.encode(pixel), let jpg = Data(base64Encoded:encoded)
    else { throw CheckFailure(line:#line) }
    try expect(jpg.count <= 16384 && jpg.starts(with:[255,216,255]))
    try expect(InlinePhoto.encode(Data("bad".utf8)) == nil)
    #endif
    print("PASS optional inline photo and legacy manifest identity")
}
