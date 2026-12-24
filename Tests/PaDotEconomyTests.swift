import Foundation

private actor EconomyFixture: ControlTransport {
    let token = String(repeating:"e",count:64)
    let costID = Wire.id()
    let taskID = Wire.id()
    var decisions: [Bool] = []
    var revision = 1
    var legacy = false
    var saved: [String:Any] = ["monthly_micros":2_000_000,"period":7,"ask":true]
    func bump() { revision += 1 }
    func oldVersion() { legacy = true }
    func send(method: String,path: String,token: String?,body: Data?) async throws -> (Int,Data) {
        try expect(token == self.token)
        func json(_ obj: Any) throws -> (Int,Data) { (200,try JSONSerialization.data(withJSONObject:obj)) }
        let obj = try body.map { try JSONSerialization.jsonObject(with:$0) as? [String:Any] } ?? nil
        switch method + " " + path {
        case "GET /padot/economy":
            if legacy { return (404,Data()) }
        case "PATCH /padot/economy":
            try expect(obj?.count == 3 && obj?["profile_revision"] as? Int == 5)
            guard obj?["revision"] as? Int == revision else { return (409,Data()) }
            guard let data = obj?["settings"] as? [String:Any] else { throw PaError.mismatch }
            try expect(data.count == 3 && data["monthly_micros"] as? Int == 500001)
            try expect(data["ask"] as? Bool == false && data["period"] as? Int == 7)
            saved = data
            revision += 1
        case "POST /padot/economy/approve":
            guard obj?.count == 2, obj?["id"] as? String == costID,
                  let allow = obj?["allow"] as? Bool else { throw PaError.mismatch }
            decisions.append(allow)
            return try json(["ok":true])
        case "GET /padot/profile":
            return try json(["revision":6,"provider":"test","model":"demo","effort":"","preset":"p",
                             "monthly_micros":500001,"task_micros":1,"manual_model":"","manual_effort":"","presets":[]] as [String:Any])
        default: throw PaError.mismatch
        }
        let fields: [[String:Any]] = [
            ["key":"monthly_micros","kind":"usd","default":0,"min":0,"max":1_000_000_000_000,
             "group":"费用","label":"每月","help":"美元"],
            ["key":"period","kind":"int","default":5,"min":3,"max":100,"group":"参数","label":"间隔","help":"分钟"],
            ["key":"ask","kind":"bool","default":true,"min":0,"max":1,"group":"费用","label":"确认","help":"询问"]]
        let usage = ["spent_micros":500_000,"reserved_micros":1,"today_micros":1,"saved_micros":123,"calls":3,
                     "measured_calls":1,"input_tokens":100,"output_tokens":40,"cached_tokens":60,"write_tokens":20]
        let recent: [String:Any] = ["at":Wire.now,"model":"demo","spent_micros":1,"input_tokens":100,
            "output_tokens":40,"cached_tokens":60,"write_tokens":20,"history_tokens":11,"saved_micros":123]
        let pending: [String:Any] = ["id":costID,"task_id":taskID,"micros":123000,"expires":Wire.now+175,
                                    "model":"demo","reason":"等待费用确认"]
        return try json(["revision":revision,"profile_revision":5,"settings":saved,"fields":fields,"usage":usage,
                         "semantic_ready":true,"recent":[recent],"pending":[pending]] as [String:Any])
    }
}

@MainActor
func testDotEconomy() async throws {
    if let example = ProcessInfo.processInfo.environment["PADOT_R7_FIXTURE"] {
        let raw = try Data(contentsOf:URL(fileURLWithPath:example))
        let page = try JSONDecoder().decode(DotEconomy.self,from:raw)
        try page.validate()
        try expect(try page.change(page.inputs).settings == page.settings)
        try expect(page.usage.hitRate == nil)
        var invalid = page.inputs
        invalid["gap2"] = invalid["gap1"]
        try reject { _ = try page.change(invalid) }
        print("PASS PaCore synthetic schema \(page.fields.count) fields")
    }
    let fixture = EconomyFixture()
    let api = try API(fixture).authenticated(fixture.token)
    let session = DotSession(api:api)
    let meter = DotMeter()
    await meter.load(session)
    guard let page = meter.base, let pending = page.pending.first else { throw PaError.mismatch }
    try expect(page.groups == ["费用","参数"] && page.usage.hitRate == 0.6)
    try expect(page.available == 1_499_999 && page.recent.first?.history_tokens == 11)
    try expect(page.pending.first?.task_id == fixture.taskID)
    for value in ["0.1234567","1e3","-1","1000001"] {
        meter.draft["monthly_micros"] = value
        try expect(meter.proposal == nil && meter.problem != nil)
    }
    meter.draft["monthly_micros"] = "0.500001"
    meter.draft["ask"] = "0"
    for value in ["-3","3.3","2","101"] {
        meter.draft["period"] = value
        try expect(meter.proposal == nil)
    }
    meter.draft["period"] = "7"
    guard let stale = meter.proposal else { throw PaError.mismatch }
    await fixture.bump()
    await meter.save(stale,session:session)
    try expect(meter.conflict && meter.dirty && meter.proposal == nil && meter.draft["ask"] == "0")
    meter.acceptLatest()
    meter.draft["monthly_micros"] = "0.500001"
    meter.draft["ask"] = "0"
    await meter.load(session)
    guard let valid = meter.proposal else { throw PaError.mismatch }
    await meter.save(valid,session:session)
    try expect(!meter.dirty && session.profile?.revision == 6 && meter.base?.available == 0)
    try expect(meter.base?.settings["ask"] == .flag(false))
    let changed = DotEconomy.Pending(id:pending.id,task_id:pending.task_id,model:"demo",micros:0,
                                     expires:pending.expires,reason:pending.reason)
    do {
        try await api.dotReviewCost(changed,allow:true,current:page)
        throw CheckFailure(line:#line)
    } catch PaError.invalid(_) {}
    let before = await fixture.decisions
    try expect(before.isEmpty)
    try await api.dotReviewCost(pending,allow:false,current:page)
    try await api.dotReviewCost(pending,allow:true,current:page)
    let after = await fixture.decisions
    try expect(after == [false,true])
    try expect(DotTask.needsCostReview(status:"paused",result:"等待费用确认 · 每次 $0.01"))
    try expect(!DotTask.needsCostReview(status:"paused",result:"普通暂停"))
    await fixture.oldVersion()
    await meter.load(session)
    try expect(meter.legacy && meter.issue != nil)
    print("PASS PaDot dynamic settings, USD micros, refresh, conflicts, scoped approval and R6 compatibility")
}
