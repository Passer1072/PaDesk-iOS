import Foundation

func testRemoteReplies() throws {
    let a = Wire.id(), b = Wire.id(), c = Wire.id()
    var feed = RemoteReplies(cursor:53,host:a,viewer:b)
    func entry(_ seq: Int, _ peer: String, _ kind: String, to: String? = nil) -> Event {
        let id = Wire.id()
        return Event(seq:seq,type:"signal",id:id,peer:peer,signal:SessionSignal(
            id:id,from:peer,to:to ?? b,kind:kind,payload:"fixture",created_at:Wire.now))
    }
    let page = Events(events:[entry(55,a,"files"),entry(67,c,"remote"),
                              entry(88,a,"remote"),entry(90,a,"remote")],cursor:90)
    let responses = try feed.take(page)
    try expect(responses.map(\.seq) == [88,90] && feed.cursor == 90)
    try reject { _ = try feed.take(page) }
    try reject { _ = try feed.take(Events(events:[entry(91,a,"remote",to:c)],cursor:91)) }
    try reject { _ = try feed.take(Events(events:[entry(91,a,"remote")],cursor:99)) }
    try reject { _ = try feed.take(Events(events:[Event(seq:91,type:"signal",id:Wire.id(),peer:a)],cursor:91)) }
    try expect(feed.cursor == 90)
    try expect(try feed.take(Events(events:[],cursor:90)).isEmpty)
    let paths = ["turn:turn.cloudflare.com:3478?transport=udp":"udp3478",
                 "turn:[2001:db8::1]:443?transport=udp":"udp443",
                 "turns:192.0.2.1:443?transport=tcp":"tls443",
                 "turns:turn.cloudflare.com:5349":"tls5349"]
    for (url, name) in paths {
        try expect(RemoteICEReport.endpoint(url) == name)
        let code = RemoteICEReport.failure(url:url,code:701,relay:true)
        try expect(code == (name.hasPrefix("tls") ? "remote_turn_tls_unreachable" : "remote_turn_udp_unreachable"))
        try expect(DiagnosticEvent(code,30,4) != nil)
        try expect(DiagnosticEvent("remote_turn_\(name)_ok",30,5) != nil)
        let report = DiagnosticEvent("remote_turn_\(name)_code",701,6,run:"01a2b3cd")
        try expect(report?.line == "[01a2b3cd] iOS #6  remote_turn_\(name)_code  ·  701")
    }
    try expect(RemoteICEReport.endpoint("not-a-url") == "unknown")
    try expect(DiagnosticEvent("remote_turn_unknown_code",1000,8) == nil)
    try expect(DiagnosticEvent("remote_turn",3,8,run:"bad id") == nil)
    try expect(RemoteICEReport.failure(url:"",code:438,relay:true) == "remote_turn_rejected")
    try expect(RemoteICEReport.failure(url:"",code:508,relay:true) == "remote_turn_capacity")
    print("PASS remote reply cursor, unrelated peers, non-inline backlog, redacted TURN endpoints and status units")
}
