import Foundation

// Use the real signed-in API decoder, state refresh, timeline cursors and
// history reconciliation. A slow task must not serialize its sibling's reply.
private actor ReplyServer: ControlTransport {
    var requested = Set<String>()
    var completed = false
    var delivered = false
    var startNew = false
    var slowRequests = 0

    func finish() { completed = true }
    func publish() { delivered = true }

    func send(method:String, path:String, token:String?, body:Data?) async throws -> (Int,Data) {
        func json(_ obj: Any) throws -> (Int,Data) { (200,try JSONSerialization.data(withJSONObject:obj)) }
        func task(_ id:String,thread:String) -> [String:Any] {
            ["id":id,"device_id":"pc","project_id":"tests","session_id":thread,
             "status":completed && id == "quick" ? "done":"executing","temporary":false,
             "question_id":"","text":id,"result":completed && id == "quick" ? "完成":"", "created_at":1]
        }
        let url = URLComponents(string:path)
        func value(_ name:String) -> String? { url?.queryItems?.first(where:{ $0.name == name })?.value }
        switch url?.path {
        case "/suite/state":
            let sessions = ["one","two","new"].map { ["id":$0,"title":$0] }
            let computer:[String:Any] = ["id":"pc","name":"Mac","platform":"linux","petite_v2":true,
                "online":true,"projects":[["id":"tests","name":"Test","sessions":sessions]]]
            var tasks = [task("slow",thread:"one"),task("quick",thread:"one"),task("other",thread:"two")]
            if startNew { tasks.append(task("created",thread:"new")) }
            return try json(["revision":1,"settings":[:],"tasks":tasks,"computers":[computer]])
        case "/suite/inbox": return try json(["pending":0,"items":[]])
        case "/suite/tasks":
            guard method == "POST" else { throw PaError.mismatch }
            startNew = true
            return try json(["task_id":"created"])
        case "/suite/timeline":
            guard let id = value("task_id") else { throw PaError.mismatch }
            requested.insert(id)
            if id == "slow" {
                slowRequests += 1
                // A suspended peer must be cancelled on conversation switch.
                try await Task.sleep(for:.seconds(8))
            }
            if value("after") == "0" {
                return try json(["events":[["id":1,"kind":"reply_start"],["id":4,"kind":"progress","title":"正在处理"],
                    ["id":6,"kind":"reply_delta","title":"0","text":"🌙"]],"more":true])
            }
            if value("after") == "6" {
                return try json(["events":[["id":9,"kind":"reply_delta","title":"2","text":"完成"]],"more":false])
            }
            return try json(["events":[],"more":false])
        case "/suite/history":
            if delivered && value("session_id") == "one" {
                return try json(["messages":[["id":1,"ref":"prompt-quick","text":"quick","role":"user"],
                    ["id":2,"ref":"reply-quick","text":"🌙完成","role":"assistant",
                     "trace":[["kind":"progress","title":"已执行"]]]],"more":false])
            }
            return try json(["messages":[],"more":false])
        default: throw PaError.mismatch
        }
    }
}

@MainActor func testPetiteClientFlow() async throws {
    let server = ReplyServer()
    let api = API(server)
    let model = PetiteClient()
    await model.refresh(api)
    model.choose("pc","tests","one")
    model.viewing = model.key
    let watcher = Task { await model.watchReplies(api) }
    defer { watcher.cancel() }
    func quick() -> PetiteReplies.Item? { model.feedRows.first { $0.id == "reply-quick" } }
    for _ in 0..<100 where quick()?.message.text != "🌙完成" { try await Task.sleep(for:.milliseconds(20)) }
    try expect(quick()?.message.text == "🌙完成" && quick()?.live == true)
    let requested = await server.requested
    try expect(requested == Set(["quick","slow"]))
    await server.finish()
    await model.refresh(api)
    try expect(quick()?.message.text == "🌙完成" && quick()?.message.trace?.count == 1)
    await server.publish()
    for _ in 0..<140 where quick()?.provisional != false { try await Task.sleep(for:.milliseconds(25)) }
    try expect(quick()?.provisional == false && quick()?.message.id == 2 && quick()?.message.trace?.first?.title == "已执行")
    try expect(model.feedRows.filter({ $0.id == "reply-quick" }).count == 1)
    model.choose("pc","tests","two")
    await watcher.value
    try expect(quick() == nil && model.feedRows.allSatisfy({ $0.id.hasSuffix("-other") }))
    let requests = await server.slowRequests
    try expect(requests == 1)
    model.choose("pc","tests")
    model.drafts[model.key] = "新任务"
    await model.send(api)
    try expect(model.session == "new" && model.feedRows.map(\.id) == ["prompt-created","reply-created"])
}
