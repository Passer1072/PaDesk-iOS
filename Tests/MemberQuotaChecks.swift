import Foundation

private actor TestQuotaTransport: ControlTransport {
    let id: String
    let account: String
    var writes = 0
    init(_ id: String, _ account: String) { self.id = id; self.account = account }
    func send(method:String, path:String, token:String?, body:Data?) async throws -> (Int,Data) {
        if method == "GET", path == "/admin/users" {
            return (200, Data("""
            {"capacity_bytes":10000000000,"unassigned_bytes":1000000000,"users":[
             {"id":"\(account)","username":"alice","role":"owner","quota_bytes":7000000000,
             "custom_quota":false,"used_bytes":1,"reserved_bytes":2,"default_bytes":7000000000},
             {"id":"\(id)","username":"bob","role":"member","quota_bytes":2000000000,
             "custom_quota":true,"used_bytes":12,"reserved_bytes":23,"default_bytes":1000000001}]}
            """.utf8))
        }
        guard method == "POST", path == "/admin/users/\(id)/quota", let body,
              let obj = try JSONSerialization.jsonObject(with:body) as? [String:Any],
              obj["quota_bytes"] as? Int == 1_000_000_001,
              obj["expected_quota_bytes"] as? Int == 2_000_000_000, obj["reset"] as? Bool == true
        else { throw PaError.mismatch }
        writes += 1
        return writes == 1 ? (200,Data("{\"ok\":true}".utf8)) : (409,Data())
    }
}

func checkMemberQuota() async throws {
    let origin = try PaCoreOrigin("https://first.example")
    let legacy = Data("""
    {"origin":"\(origin.address)","name":"alice","device":"\(Wire.id())","token":"\(String(repeating:"a",count:64))"}
    """.utf8)
    var ticket = try Wire.decode(TicketSession.self,legacy)
    try ticket.validate(on:origin)
    try expect(ticket.autoLogin && ticket.matches(" Alice ",on:origin))
    try expect(!ticket.matches("other",on:origin))
    try reject { try ticket.validate(on:PaCoreOrigin("https://second.example")) }
    ticket.automatic = false
    try expect(try !Wire.decode(TicketSession.self,JSONEncoder().encode(ticket)).autoLogin)
    for u in AllocationUnit.allCases {
        for n in [0,1,99_999,1_000_000_001,1<<50] { try expect(u.parse(u.format(n)) == n) }
        for bad in ["-1","1e9","2.0.0",".1","0.0000000001","3.","+1","99999999999999999999"] {
            try expect(u.parse(bad) == nil)
        }
    }
    try expect(AllocationUnit.gb.parse("1,000000001") == 1_000_000_001)
    let owner = User(id:Wire.id(),username:"alice",role:"owner",quota_bytes:7_000_000_000,used_bytes:1)
    let transport = TestQuotaTransport(Wire.id(),owner.id)
    let api = API(transport)
    let pool = try await api.memberCapacity(owner:owner)
    let member = pool.users[1]
    try expect(pool.range(member) == 35...3_000_000_000)
    let duplicate = MemberPool(capacity_bytes:11_000_000_000,unassigned_bytes:0,users:pool.users+[member])
    try reject { try duplicate.validate(owner:owner) }
    try reject { try pool.validate(owner:User(id:member.id,username:"bob",role:"member",quota_bytes:0,used_bytes:0)) }
    for n in [34,3_000_000_001] {
        do {
            try await api.allocate(owner:owner,pool:pool,member:member,bytes:n,reset:false)
            throw CheckFailure(line:#line)
        } catch PaError.mismatch {}
    }
    try await api.allocate(owner:owner,pool:pool,member:member,bytes:member.default_bytes,reset:true)
    do {
        try await api.allocate(owner:owner,pool:pool,member:member,bytes:member.default_bytes,reset:true)
        throw CheckFailure(line:#line)
    } catch PaError.api(409,_) {}
    let writes = await transport.writes
    try expect(writes == 2)
}
