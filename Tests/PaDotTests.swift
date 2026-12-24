import Foundation

private actor DotFixture: ControlTransport {
    var calls: [String] = []
    var posts: [Data] = []
    var stage = 0
    let token = String(repeating:"a",count:64)
    func send(method: String,path: String,token: String?,body: Data?) async throws -> (Int,Data) {
        try expect(token == self.token && path.hasPrefix("/padot/"))
        calls.append(method + " " + path)
        func json(_ value: Any) throws -> (Int,Data) {
            (200,try JSONSerialization.data(withJSONObject:value))
        }
        func task(_ id: Int, status: String = "done") -> [String:Any] {
            ["id":"t\(id)","status":status,"result":"","children":[],"artifacts":[]]
        }
        func row(_ id: Int, status: String = "done") -> [String:Any] {
            ["id":id,"task_id":"t\(id)","role":"user","created_at":id,"content":"任务 \(id)","task":task(id,status:status)]
        }
        let data = try body.map { try JSONSerialization.jsonObject(with:$0) as? [String:Any] } ?? nil
        switch method + " " + path {
        case "GET /padot/models":
            return try json(["models":[["id":"legacy","provider":"test"]]])
        case "GET /padot/models?refresh=1":
            let rows: [[String:Any]] = [
                ["id":"available","provider":"test","available":true,
                    "pricing":["input":1_000_000,"cached_input":250_000,"output":4_250_000]],
                ["id":"available","provider":"other","available":false],
                ["id":"retired","provider":"test","available":false,"reason":"模型不支持对话"],
                ["id":"unpriced","provider":"test","available":true,"pricing":["input":1]],
                ["id":"known","provider":"test","available":true,"pricing":["input":0,"output":1]]]
            let sources: [[String:Any]] = [["provider":"test","status":"live","updated_at":42]]
            return try json(["models":rows,"sources":sources,"configured":["test"]] as [String:Any])
        case "GET /padot/projects":
            return try json(["projects":[["id":"p","name":"草稿","mode":"manual","share_summary":false]]])
        case "GET /padot/threads":
            return (404,Data())
        case "GET /padot/profile","PATCH /padot/profile":
            if method == "PATCH" && data?["monthly_micros"] != nil {
                try expect(data?.count == 3 && data?["revision"] as? Int == 2)
                try expect(data?["monthly_micros"] as? Int == 3_500_000 && data?["task_micros"] as? Int == 0)
            } else if method == "PATCH" {
                try expect(data?["revision"] as? Int == 1 && data?["manual_model"] as? String == "")
            }
            return try json(["revision":method == "PATCH" ? 2 : 1,"model":"a","effort":"low","provider":"test","preset":"p",
                             "monthly_micros":data?["monthly_micros"] ?? 0,"task_micros":0,
                             "manual_model":"override","manual_effort":"high","presets":[["id":"p","name":"日常"]]])
        case "GET /padot/events?after=0": return try json(["cursor":1,"events":[]])
        case "GET /padot/events?after=1": return try json(["cursor":2,"events":[["task_id":"t1","status":"cancelled"]]])
        case "GET /padot/events?after=2": return try json(["cursor":2,"events":[]])
        case "GET /padot/messages?limit=40":
            stage += 1
            return try json(["messages":stage == 1 ? [row(2),row(3)] : [row(3),row(4)],"more":true])
        case "GET /padot/messages?limit=40&before=2":
            var message = row(1,status:"running")
            var approval = task(1,status:"running")
            approval["updated_at"] = 99
            message["task"] = approval
            return try json(["messages":[message],"more":false])
        case "GET /padot/tasks/t1": return try json(task(1,status:"failed"))
        case "POST /padot/messages":
            try expect(data?["gmail_binding_id"] == nil)
            if posts.count < 2 {
                try expect(data?["quote_id"] as? Int == 3 && data?["project_id"] == nil)
                try expect(data?["task_id"] == nil && data?["reply_to"] == nil)
                try expect(data?["context"] as? [String:String] == ["app":"padesk"])
                try expect(data?["text"] as? String == "补充")
                try expect(data?["reference"] as? [String:String] == ["name":"资料.md","text":"一份参考\n"])
            } else {
                try expect(data?["project_id"] as? String == "p" && data?["task_id"] == nil)
                try expect(data?["reference"] == nil)
            }
            guard let body else { throw PaError.mismatch }
            posts.append(body)
            if posts.count == 1 { throw PaError.timedOut }
            return try json(["task_id":"t4"])
        case "POST /padot/approvals/a/decision":
            try expect(data?["allow"] as? Bool == false)
        case "GET /padot/artifacts/f": return try json(["name":"a.txt","data":"dGVzdA=="])
        case "POST /padot/schedules":
            try expect(data?["interval_seconds"] as? Int == 300 && data?["timezone"] != nil)
            try expect(data?["project_id"] as? String == "p")
            return try json(["id":"s"])
        case "PATCH /padot/schedules/s": try expect(data?["enabled"] as? Bool == false)
        case "POST /padot/tasks/t1/cancel","POST /padot/tasks/t1/resume","DELETE /padot/artifacts/f": break
        default: throw PaError.mismatch
        }
        return try json(["ok":true])
    }
}

@MainActor
func testPaDot(_ root: URL) async throws {
    try await testDotMail()
    try await testDotServices()
    try await testDotEconomy()
    let fixture = DotFixture()
    let api = try API(fixture).authenticated(fixture.token)
    let session = DotSession(api:api)
    await session.refresh()
    try expect(session.messages.map(\.id) == [2,3] && session.more)
    await session.refresh(earlier:true)
    try expect(!session.more && session.messages.map(\.id) == [1,2,3])
    await session.refresh(force:false)
    try expect(session.messages.map(\.id) == [1,2,3,4] && !session.more)
    try expect(session.messages[0].task.status == "failed")
    let beforeEdit = await fixture.calls.count
    try session.reedit("t1")
    try expect(session.text == "任务 1" && session.reply == nil && session.reference == nil)
    session.text = "草稿"
    try reject { try session.reedit("t1") }
    try expect(session.text == "草稿")
    session.text = ""
    session.project = session.projects.first
    try reject { try session.reedit("t1") }
    session.project = nil
    try reject { try session.reedit("t2") }
    let afterEdit = await fixture.calls.count
    try expect(beforeEdit == afterEdit)
    try testDotIndex()
    session.reply = session.messages[2]
    session.text = "补充"
    let fileURL = root.appendingPathComponent("资料.md")
    try Data("\u{FEFF}一份参考\n".utf8).write(to:fileURL)
    session.reference = try await DotReference.load(fileURL)
    try Data("后来的修改".utf8).write(to:fileURL)
    try expect(session.reference?.text == "一份参考\n")
    let link = root.appendingPathComponent("链接.txt")
    try FileManager.default.createSymbolicLink(at:link,withDestinationURL:fileURL)
    do { _ = try await DotReference.load(link); throw PaError.mismatch } catch PaError.noAccess {}
    let boundary = try DotReference(name:"样例.CSV",data:Data(repeating:65,count:32_000))
    try expect(boundary.text.utf8.count == 32_000)
    for name in ["../a.md","目录\\a.txt","图片.png",".隐私.txt"," 空格.md",String(repeating:"字",count:60)+".txt"] {
        try reject { _ = try DotReference(name:name,data:Data([65])) }
    }
    for data in [Data(),Data([32]),Data([0]),Data([0xFF]),Data(repeating:65,count:32_001)] {
        try reject { _ = try DotReference(name:"a.txt",data:data) }
    }
    do { try await session.submit(); throw PaError.mismatch } catch PaError.timedOut {}
    try expect(session.text == "补充" && session.reply?.task_id == "t3" && session.reference != nil)
    try await session.submit()
    let posts = await fixture.posts
    let ids = try posts.map { (try JSONSerialization.jsonObject(with:$0) as? [String:Any])?["client_id"] as? String ?? "" }
    try expect(ids.count == 2 && Wire.validID(ids[0]) && ids[0] == ids[1])
    try expect(session.text.isEmpty && session.reply == nil && session.notice == nil && session.reference == nil)
    session.project = session.projects.first
    try expect(session.project?.caption == "草稿 · 逐次审批")
    session.text = "项目任务"
    try await session.submit()
    try expect(session.project == nil && session.text.isEmpty)
    guard let profile = session.profile else { throw PaError.mismatch }
    try expect(profile.caption == "日常 · override")
    var choices = DotChoices(profile)
    let oldCatalog = try await api.dotModels()
    try expect(oldCatalog.models.first?.selectable == true && oldCatalog.sources == nil)
    let catalog = try await api.dotModels(refresh:true)
    try expect(catalog.rows("test",filter:" AVAIL ").map(\.id) == ["available"])
    try expect(catalog.row("test",id:"retired")?.restriction == "模型不支持对话")
    try expect(catalog.row("test",id:"unpriced")?.selectable == false)
    try expect(catalog.row("test",id:"known")?.selectable == true)
    try expect(catalog.row("other",id:"available")?.selectable == false)
    try expect(catalog.sources?.first?.updated_at == 42 && catalog.sources?.first?.label == "已同步")
    let money = catalog.row("test",id:"available")?.pricing?.caption
    try expect(money == "输入 $1 · 缓存输入 $" + DotBudget.display(250_000) + " · 输出 $" + DotBudget.display(4_250_000))
    try expect(choices.resolved(profile) == "override" && choices.inherited(profile) == "a")
    choices.selectPreset("other")
    try expect(choices.resolved(profile) == "a")
    try expect(choices.manual_effort.isEmpty && choices.manual_model.isEmpty)
    try await session.save(choices)
    try expect(session.profile?.revision == 2)
    for n in [0, 1, 51_102, 10_000_000, 999_999_999_999, 1_000_000_000_000] {
        try expect(DotBudget.parse(DotBudget.display(n)) == n)
    }
    try expect(DotBudget.parse("3,50",separator:",") == 3_500_000)
    for value in ["1.2222222","-2","1.2.3","12,000","1000000.000001","1e2","+",".","",String(repeating:"9",count:80)] {
        try expect(DotBudget.parse(value,separator:".") == nil)
    }
    let budget = DotBudget(revision:2,monthly_micros:3_500_000,task_micros:0)
    let changed = try await api.dotSaveBudget(budget)
    try expect(changed.monthly_micros == 3_500_000 && changed.task_micros == 0)
    let used = DotUsage(spent_micros:9,reserved_micros:3,monthly_micros:10,running:1,queued:0,concurrency:1)
    try expect(used.available == 0)
    try await api.dotDecide("a",allow:false)
    try await api.dotRun("t1",resume:true)
    try await api.dotRun("t1",resume:false)
    try await api.dotSchedule(text:"定时",at:Wire.now+600,interval:300,project:"p")
    try await api.dotChange("s",enabled:false)
    let file = DotArtifact(id:"f",name:"a.txt",size:4)
    let bytes = try await api.dotArtifact(file)
    try expect(bytes == Data("test".utf8))
    try await api.dotRemove(file)
    let count = await fixture.calls.count
    do { try await api.dotRun("../tasks/t1",resume:true); throw PaError.disconnected } catch PaError.mismatch {}
    let after = await fixture.calls.count
    try expect(after == count)
    print("PASS PaDot paging + references + retries + profile + live/legacy catalogs + price units + controls + schedules + artifacts")
}

private func testDotIndex() throws {
    let marked = "## 主题\n\n正文**中文**紧邻[1]\n- 使用`API`\n> 注意\n1. [说明](https://example.org)\n```swift\n**原样**\n```"
    let rendered = DotMarkdown(marked)
    try expect(rendered.blocks.map(\.kind) == [.title,.paragraph,.bullet,.quote,.ordered("1"),.code])
    try expect(rendered.blocks[1].runs.map(\.style) == [.plain,.strong,.plain,.citation])
    try expect(rendered.blocks[2].runs.last?.style == .code)
    try expect(rendered.blocks[5].runs.first?.text == "**原样**")
    try expect(rendered.summary == "主题 正文中文紧邻 使用API 注意 说明 **原样**")
    try expect(DotMarkdown("![替代文字](https://example.org/a.jpg)").summary == "替代文字")
    try expect(DotMarkdown("<b>保留原文</b>").summary == "<b>保留原文</b>")
    try expect(DotMarkdown("正文**不完整").summary == "正文**不完整")
    print("PASS PaDot text-only formatting + CJK emphasis + list + quotes + passive resource labels")
    let trailer = "**答复**\n\n资料来源\n[1] https://example.org"
    let answer = DotAnswer(trailer)
    try expect(answer.body == "**答复**" && answer.sources == "[1] https://example.org")
    for text in ["单一正文", "介绍\n\n资料来源\n下一章", "参考\n\n资料来源\n[] 空编号"] {
        try expect(DotAnswer(text).body == text && DotAnswer(text).sources == nil)
    }
    var calendar = Calendar(identifier:.gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT:0)!
    let file = DotArtifact(id:"picture",name:"example.jpg",size:4)
    let a = DotTask(id:"a",status:"failed",result:trailer,artifacts:[file],updated_at:90_000,
                    approval:nil,reference_name:nil,children:[])
    let b = DotTask(id:"b",status:"failed",result:"",artifacts:[],updated_at:nil,
                    approval:nil,reference_name:"a.txt",children:[])
    func msg(_ id: Int,_ time: Int,_ task: DotTask,_ body: String,_ role: String = "user") -> DotMessage {
        DotMessage(id:id,created_at:time,task_id:task.id,role:role,content:body,task:task)
    }
    let index = DotRoomIndex([msg(1,85_000,a,"原问题"),msg(2,85_900,a,"补充"),
                              msg(3,86_000,a,trailer,"assistant"),msg(4,86_400,b,"资料")],calendar:calendar)
    try expect(index.moments == [1,2,4] && index.latest == [3,4])
    try expect(index.activity.first?.rows.map(\.id) == ["a","b"])
    let first = index.activity.first?.rows.first
    try expect(first?.first.id == 1 && first?.title == "原问题" && first?.detail == "答复")
    try expect(index.prompts == ["a":"补充"] && index.files.count == 1 && index.files.first?.rows.count == 1)
    print("PASS PaDot R4 activity + chronology + source folding + file deduplication + draft-only re-edit")
}
