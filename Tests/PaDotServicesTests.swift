import Foundation

private actor ServicesFixture: ControlTransport {
    let token = String(repeating:"4",count:64)
    let other = Wire.id()
    var calls: [String] = []
    var listed = false, archived = false, mismatch = false, delayed = false
    var title = "第二会话"
    var revision = 1
    var paired = false
    var event = false
    func stale(_ flag: Bool) { mismatch = flag }
    func delay() { delayed = true }
    func externalArchive() { archived = true; event = true; revision += 1 }

    func send(method: String,path: String,token: String?,body: Data?) async throws -> (Int,Data) {
        try expect(token == self.token)
        let call = method + " " + path
        calls.append(call)
        func json(_ value: Any) throws -> (Int,Data) { (200,try JSONSerialization.data(withJSONObject:value)) }
        let input = try body.map { try JSONSerialization.jsonObject(with:$0) as? [String:Any] } ?? nil
        func thread(_ main: Bool) -> [String:Any] {
            ["id":main ? "default" : other,"title":main ? "默认" : title,"archived":!main && archived,
             "revision":main ? 1 : revision,"updated_at":123]
        }
        switch call {
        case "GET /padot/models": return try json(["configured":["openai"]])
        case "PUT /padot/credentials/openai":
            try expect(input?.count == 1 && input?["key"] as? String == "fixtureOnly")
        case "PUT /padot/credentials/deepseek": try expect(input?["key"] as? String == "")
        case "GET /padot/projects":
            let p: [String:Any] = ["id":"p","name":"示例","mode":"manual","share_summary":false]
            return try json(["projects":paired ? [p] : []])
        case "POST /padot/pair/preview":
            try expect(input?["code"] as? String == "001122334455aabb")
            return try json(["code":"001122334455aabb","name":"示例","expires_at":Wire.now+100,
                             "capabilities":["draft","summary"]] as [String:Any])
        case "POST /padot/pair/approve":
            try expect(input?["code"] as? String == "001122334455aabb")
            paired = true
            return try json(["id":"p"])
        case "DELETE /padot/projects/p": paired = false
        case "GET /padot/threads":
            return try json(["threads":listed ? [thread(true),thread(false)] : [thread(true)]])
        case "POST /padot/threads":
            try expect(input?["title"] as? String == title && Wire.validID(input?["client_id"] as? String ?? ""))
            listed = true
            return try json(thread(false))
        case "PATCH /padot/threads/" + other:
            try expect(input?["revision"] as? Int == revision)
            if let name = input?["title"] as? String { title = name }
            if let flag = input?["archived"] as? Bool { archived = flag }
            revision += 1
            return try json(thread(false))
        case "GET /padot/profile":
            return try json(["revision":1,"monthly_micros":0,"task_micros":0,"provider":"test","model":"x",
                "effort":"","preset":"","manual_model":"","manual_effort":"","presets":[]] as [String:Any])
        case "GET /padot/events?after=0":
            let events = event ? [["status":"threads","task_id":""]] : []
            event = false
            return try json(["cursor":0,"events":events] as [String:Any])
        case "GET /padot/messages?limit=40","GET /padot/messages?limit=40&thread_id=" + other:
            let room = path.hasSuffix(other) ? other : "default"
            if delayed && room == "default" {
                delayed = false
                try await Task.sleep(for:.milliseconds(150))
            }
            let task: [String:Any] = ["id":"t","status":"done","result":"","children":[],"artifacts":[]]
            let row: [String:Any] = ["id":room == other ? 7 : 2,"task_id":"t","task":task,"created_at":1,
                                      "role":"user","thread_id":mismatch ? "default" : room,"content":room]
            return try json(["messages":[row],"more":false,"thread_id":room] as [String:Any])
        case "POST /padot/messages":
            try expect(input?["thread_id"] as? String == other && input?["text"] as? String == "other")
            try expect(input?["reference"] == nil && input?["task_id"] == nil)
            return try json(["task_id":"t"])
        default: throw PaError.mismatch
        }
        return try json(["ok":true])
    }
}

@MainActor
func testDotServices() async throws {
    let fixture = ServicesFixture()
    let api = try API(fixture).authenticated(fixture.token)
    let model = DotSession(api:api)
    let keys = try await api.dotConfiguredKeys()
    try expect(keys == ["openai"])
    try expect(!DotKeyService.accepts("") && !DotKeyService.accepts("has spaces") && !DotKeyService.accepts("资料"))
    try await api.dotUpdateKey(.openai,key:"fixtureOnly")
    try await api.dotUpdateKey(.deepseek,key:nil)
    let pair = try await api.dotPairPreview(" 001122334455AABB ")
    try expect(pair.name == "示例" && pair.scope == "草稿、摘要")
    try reject { try pair.check(now:pair.expires_at) }
    let unpaired = await fixture.paired
    try expect(!unpaired)
    try await api.dotPairApprove(pair)
    try await model.reloadProjects()
    guard let project = model.projects.first else { throw PaError.mismatch }
    model.project = project
    try await api.dotUnbind(project)
    try await model.reloadProjects()
    try expect(model.projects.isEmpty && model.project == nil)
    try reject { _ = try DotThread.clean(String(repeating:"题",count:61)) }
    await model.refresh()
    try expect(model.messages.first?.content == "default")
    model.text = "保留"
    model.reference = try DotReference(name:"test.txt",data:Data([65]))
    await fixture.delay()
    let old = Task { await model.refresh() }
    try await Task.sleep(for:.milliseconds(30))
    try await model.createThread("第二会话")
    await old.value
    let other = fixture.other
    try expect(model.threadID == other && model.messages.map(\.id) == [7] && model.text.isEmpty && model.reference == nil)
    try await model.changeThread(model.currentThread,title:"已更名")
    try expect(model.currentThread.title == "已更名")
    model.text = "other"
    try await model.submit()
    model.text = "未发"
    try await model.changeThread(model.currentThread,archived:true)
    try expect(model.threadID == "default" && model.text == "保留" && model.reference?.name == "test.txt")
    guard let archive = model.threads.first(where:{ $0.id == other }) else { throw PaError.mismatch }
    do { try await model.selectThread(other); throw PaError.mismatch } catch PaError.invalid(_) {}
    try await model.changeThread(archive,archived:false)
    await fixture.stale(true)
    try await model.selectThread(other)
    try expect(model.notice != nil && model.messages.isEmpty && model.text == "未发")
    await fixture.stale(false)
    await model.refresh()
    await fixture.externalArchive()
    await model.refresh(force:false)
    try expect(model.threadID == "default" && model.text == "保留" && model.messages.map(\.id) == [2])
    print("PASS isolated service keys + preview before pairing + thread drafts, archive, events, late and mismatched pages")
}
