import Foundation

private actor DotApprovalFixture: ControlTransport {
    private var notice = 12
    private var conflict = false
    private var posts: [Data] = []
    func changeNotice() { notice += 1 }
    func expire() { conflict = true }
    func sent() -> [Data] { posts }

    func send(method: String,path: String,token: String?,body: Data?) async throws -> (Int,Data) {
        try expect(token != nil)
        func json(_ value: Any) throws -> (Int,Data) {
            (200,try JSONSerialization.data(withJSONObject:value))
        }
        switch method + " " + path {
        case "GET /suite/state":
            let project = ["id":"local","name":"Demo"]
            return try json(["computers":[
                ["id":"pc1","name":"Main","platform":"windows","online":true,"projects":[project]],
                ["id":"pc2","name":"Second","platform":"linux","online":false,"projects":[project]]
            ]])
        case "GET /padot/threads": return (404,Data())
        case "GET /padot/projects": return try json(["projects":[]])
        case "GET /padot/events?after=0": return try json(["cursor":0,"events":[]])
        case "GET /padot/profile":
            return try json(["revision":1,"monthly_micros":0,"task_micros":0,"provider":"test","model":"a",
                             "effort":"low","preset":"p","manual_model":"","manual_effort":"","presets":[]])
        case "GET /padot/messages?limit=40":
            let task: [String:Any] = ["id":"notice","status":"waiting_answer","result":"","artifacts":[],"children":[],
                                      "decision_notice":true,"decision_id":"d\(notice)","decision_kind":"approval","can_approve":true]
            let row: [String:Any] = ["id":notice,"role":"assistant","task_id":"notice","created_at":1,"content":"是否执行？","task":task]
            return try json(["messages":[row],"more":false])
        case "POST /padot/messages":
            guard let body else { throw PaError.mismatch }
            posts.append(body)
            if conflict { return (409,Data()) }
            return try json(["task_id":"new"])
        default: throw PaError.mismatch
        }
    }
}

@MainActor
func checkPaDotApprovals() async throws {
    let fixture = DotApprovalFixture()
    let api = try API(fixture).authenticated(String(repeating:"a",count:64))
    let hosts = try await api.dotSuiteDirectory().computers
    try expect(hosts.count == 2 && hosts[0].online && !hosts[1].online)
    try expect(hosts[0].projects[0].name == "Demo" && hosts[0].id != hosts[1].id)
    let session = DotSession(api:api)
    await session.refresh()
    guard let notice = session.messages.last, let target = session.currentApproval else { throw PaError.mismatch }
    try expect(target.id == 12 && target.canApprove && target.decision == "d12")
    var task = notice.task
    task.decision_notice = false
    let source = DotMessage(id:11,created_at:1,task_id:"source",role:"user",content:"同意",task:task)
    try expect(source.replyDecision == nil && DotApprovalTarget([source]) == nil)
    try expect(DotApprovalTarget([source,notice]) == target)
    task.decision_id = "other"
    let other = DotMessage(id:10,created_at:1,task_id:"other",role:"assistant",content:"同意",task:task)
    try expect(DotApprovalTarget([other,notice]) == nil)
    task = DotTask(id:"answer",status:"done",result:"",artifacts:[],updated_at:1,approval:nil,reference_name:nil,children:[])
    var result = DotMessage(id:14,created_at:1,task_id:"answer",role:"assistant",content:"请回复同意",task:task)
    try expect(DotApprovalTarget([notice,result]) == nil)
    result.task.approval_followup = notice.id
    try expect(DotApprovalTarget([notice,result]) == target)
    var restricted = notice
    restricted.task.can_approve = false
    try expect(DotApprovalTarget([restricted])?.canApprove == false)
    restricted.task.decision_kind = "question"
    try expect(DotApprovalTarget([restricted]) == nil)
    restricted.task.decision_kind = "approval"
    restricted.task.decision_notice = nil
    try expect(DotApprovalTarget([restricted]) == nil)

    // Neither a programmatic draft nor typing out of sight grants authority.
    session.text = "同意"
    try expect(session.approvalAnchor(visible:target) == nil)
    session.text = ""
    session.edit("同",visibleApproval:nil)
    session.edit("同意",visibleApproval:target)
    try expect(session.approvalAnchor(visible:target) == nil)
    session.edit("",visibleApproval:target)
    session.edit("同意",visibleApproval:target)
    try expect(session.approvalAnchor(visible:nil) == nil)
    await fixture.changeNotice()
    await session.refresh()
    guard let current = session.currentApproval else { throw PaError.mismatch }
    try expect(session.approvalAnchor(visible:current) == nil)
    session.edit("",visibleApproval:current)
    session.edit("可以执行",visibleApproval:current)
    try await session.submit(visibleApproval:current)
    session.reply = session.messages.last
    session.edit("不同意",visibleApproval:current)
    try await session.submit(visibleApproval:current)
    let posts = try await fixture.sent().map { try JSONSerialization.jsonObject(with:$0) as? [String:Any] ?? [:] }
    try expect(posts.count == 2 && posts[0]["approval_anchor"] as? Int == 13 && posts[0]["reply_to"] == nil)
    try expect(posts[0]["text"] as? String == "可以执行" && posts[0]["allow"] == nil && posts[0]["project_id"] == nil)
    try expect(posts[1]["reply_to"] as? String == "d13" && posts[1]["approval_anchor"] == nil && posts[1]["quote_id"] == nil)
    await fixture.expire()
    session.edit("同意",visibleApproval:current)
    do { try await session.submit(visibleApproval:current); throw CheckFailure(line:#line) }
    catch PaError.invalid(_) {}
    try expect(session.approvalAnchor(visible:current) == nil && session.text == "同意")
}
