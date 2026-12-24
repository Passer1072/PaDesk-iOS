import Foundation

private actor DotSettingsFixture: ControlTransport {
    private(set) var sends: [String] = []
    func send(method:String,path:String,token:String?,body:Data?) async throws -> (Int,Data) {
        try expect(token != nil)
        let payload = try body.flatMap { try JSONSerialization.jsonObject(with:$0) as? [String:Any] }
        func json(_ value: Any) throws -> (Int,Data) { (200,try JSONSerialization.data(withJSONObject:value)) }
        switch method + " " + path {
        case "GET /padot/profile","PATCH /padot/profile":
            if method == "PATCH" {
                try expect(payload?.count == 2 && payload?["revision"] as? Int == 1 && payload?["tone"] as? String == "new")
            }
            let section:[String:Any] = ["id":"role","title":"Role","text":"original","source":"default","enabled":true,"version":1]
            let preset:[String:Any] = ["id":"pi-a","name":"Daily","sections":[section],"examples":[],"instructions":"",
                                       "model":"selected","effort":"low","params":["stream":true]]
            return try json(["revision":method == "PATCH" ? 2 : 1,"presets":[preset],"provider":"openai","api":"responses",
                             "tone":payload?["tone"] as? String ?? "","nickname":"","persona":"","mode":"manual","search":"auto",
                             "model":"selected","preset":"pi-a","effort":"","manual_model":"","manual_effort":"","memory":true,
                             "defaults":[section],"monthly_micros":0,"task_micros":0,"concurrency":2] as [String:Any])
        case "POST /padot/messages":
            guard let id = payload?["client_id"] as? String else { throw PaError.mismatch }
            sends.append(id)
            if sends.count == 1 { throw PaError.timedOut }
            return try json(["task_id":"receipt"])
        case "GET /padot/events?after=0": return try json(["cursor":0,"events":[]])
        case "GET /padot/projects": return try json(["projects":[]])
        case "GET /padot/threads": return (404,Data())
        case "GET /padot/messages?limit=40": return try json(["messages":[],"more":false])
        case "GET /padot/memory": return try json(["items":[["id":"mem","text":"note"]]])
        case "POST /padot/memory":
            try expect(payload?["text"] as? String == "note")
            return try json(["id":"mem"])
        case "PATCH /padot/memory/mem":
            try expect(payload?["text"] as? String == "edited")
        case "DELETE /padot/memory/mem": break
        case "PATCH /padot/projects/p/policy":
            try expect(payload?["revision"] as? Int == 3 && payload?["share_summary"] as? Bool == false)
            return try json(["id":"p","name":"p","revision":4,"provider":"openai","mode":"manual","share_summary":false])
        default: throw PaError.mismatch
        }
        return try json(["ok":true])
    }
}

@MainActor
func checkPaDotConfiguration() async throws {
    let fixture = DotSettingsFixture()
    let api = try API(fixture).authenticated(String(repeating:"a",count:64))
    let base = try await api.dotConfiguration()
    var local = base
    local.tone = "new"
    let saved = try await api.dotSaveConfiguration(local.patch(from:base))
    try expect(saved.revision == 2 && saved.tone == "new")
    local.presets[0].sections[0].text = "Mine"
    local.presets[0].sections[0].source = "custom"
    var remote = saved
    remote.presets[0].sections.append(.init(id:"new",title:"New",text:"Cloud"))
    var merged = try local.reconcile(base:base,cloud:remote,useLocal:false)
    try expect(merged.conflicts.isEmpty && merged.draft.presets[0].preview == "Mine\n\nCloud")
    remote.presets[0].sections[0].text = "Other"
    merged = try local.reconcile(base:base,cloud:remote,useLocal:true)
    try expect(merged.conflicts.count == 1 && merged.draft.presets[0].preview == "Mine\n\nCloud")
    let input = Data(#"{"personalization":{"rolePlay":"role","tone":"imported","userAddressing":"hello","apiKey":"secret"},"systemPrompt":{"presets":[{"id":"a","name":"A","content":"text","sections":[{"order":9,"text":"hidden","enabled":false},{"order":2,"text":"first"}],"append":"end","history":[{"user":"u","assistant":"a"}],"params":{"temperature":1},"model":"other"}]},"session":"secret"}"#.utf8)
    let rows = try DotImportEntry.preview(input,current:local)
    try expect(rows.count == 4)
    try DotImportEntry.apply(rows,selected:["pi-a","persona"],to:&local)
    try local.validate(from:base,catalog:nil)
    try expect(local.persona == "role" && local.tone == "new" && local.nickname.isEmpty)
    let picked = local.presets[0]
    try expect(picked.preview == "text\n\nfirst\n\nend" && picked.examples[0].user == "u" && picked.model == "selected")
    let wire = try JSONEncoder().encode(local.patch(from:base))
    try expect(!String(decoding:wire,as:UTF8.self).contains("secret"))
    try reject { _ = try DotImportEntry.preview(Data(#"{"credentials":"secret"}"#.utf8),current:base) }
    try reject { _ = try DotImportEntry.preview(Data(repeating:0,count:2*1024*1024+1),current:base) }
    let params = try DotParameters.updated(["temperature":"1.5","parallel_tool_calls":"false","text":"{\"verbosity\":\"low\"}"],original:picked.params)
    try expect(DotParameters.display(params)["stream"] == "true" && params["text"]?.map["verbosity"]?.value == "low")
    try reject { _ = try DotParameters.updated(["max_output_tokens":"1.5"],original:[:]) }
    try reject { _ = try DotParameters.updated(["apiKey":"x"],original:[:]) }
    try reject { _ = try DotParameters.updated(["temperature":"3"],original:[:]) }
    try await api.dotRemember(" note ")
    let memories = try await api.dotMemories()
    try expect(memories.first?.text == "note")
    try await api.dotRemember("edited",id:"mem")
    try await api.dotForget("mem")
    let old = DotProject(id:"p",name:"p",mode:"never",share_summary:true,revision:3)
    let updated = try await api.dotPolicy(old,mode:"manual",provider:"openai",share:false)
    try expect(updated.revision == 4 && !updated.share_summary)
    let budget = DotBudget(revision:1,monthly_micros:5,task_micros:1,concurrency:0)
    let values = try JSONSerialization.jsonObject(with:JSONEncoder().encode(budget)) as? [String:Int]
    try expect(values?["concurrency"] == 0)
    try expect(DotArtifact(id:"a",name:"file.JPG",size:1024).previewable)
    try expect(!DotArtifact(id:"a",name:"file.jpg",size:2_000_001).previewable)
    let room = DotSession(api:api)
    room.text = "first"
    let one = try room.beginPlain(visibleApproval:nil)
    room.text = "second"
    let two = try room.beginPlain(visibleApproval:nil)
    try expect(one != two && !room.sending && room.currentPosts.count == 2 && room.text.isEmpty)
    room.text = "another draft"
    await room.deliverPost(two)
    try expect(room.currentPosts.last?.failed == true)
    await room.deliverPost(one)
    try expect(room.currentPosts.count == 1 && room.currentPosts.first?.id == two)
    await room.deliverPost(two)
    let seen = await fixture.sends
    try expect(seen == [two,one,two] && room.currentPosts.isEmpty && room.text == "another draft")
    print("PASS PaDot account settings, merge conflicts, local import, parameters, memories, policy, parallel sends and preview limits")
}
