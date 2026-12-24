import Foundation

func testPetiteCommands() throws {
    let sample = "let heading = \"标题🙂\" // 保留\nlet value = 42\n"
    let parts = PetiteSyntax.tokens(sample)
    try expect(parts.map(\.text).joined() == sample)
    try expect(parts.filter { $0.kind == .keyword }.count == 2)
    try expect(parts.contains { $0.kind == .number && $0.text == "42" })
    try expect(PetiteSyntax.tokens(String(repeating:sample,count:1500)).count == 1)
    let limit = try PetiteAllowance.parse("0.000001")
    try expect(PetiteAllowance.display(limit) == "0.000001")
    let zero = try PetiteAllowance.parse("0")
    try expect(PetiteAllowance.display(zero) == "0")
    let empty = try PetiteAllowance.parse(" ")
    try expect(PetiteAllowance.display(empty) == "")
    try reject { _ = try PetiteAllowance.parse("1.0000001") }
    try reject { _ = try PetiteAllowance.parse("-1") }
    try reject { _ = try PetiteAllowance.parse("1000001") }
    let raw = """
    {"revision":1,"settings":{"unknown":{"from":"desktop"}},"tasks":[],"computers":[
    {"id":"pc","name":"工作机","platform":"windows","online":true,"petite_v2":true,
    "projects":[{"id":"p","name":"One","sessions":[{"id":"s","title":"Draft","model":"example","history_rev":5},{"id":"b","title":"Other","pinned":true}]}],
    "commands":["files.list","sessions.fork","sessions.pin"]},
    {"id":"old","name":"另一台","platform":"linux","online":true,"projects":[]}]}
    """
    let state = try JSONDecoder().decode(PetiteWorkspace.self,from:Data(raw.utf8))
    let pc = state.computers[0]
    try expect(pc.projects.first?.sessions.first?.history_rev == 5)
    try expect(pc.supports("sessions.fork") && !state.computers[1].supports("sessions.fork"))
    try expect(state.settings["unknown"]?.map.string("from") == "desktop")
    let project = try PetiteCommand(host:pc,project:"p",session:"s",method:"files.list",params:[:])
    try expect(project.session_id.isEmpty && project.device_id == "pc")
    let session = try PetiteCommand(host:pc,project:"p",session:"s",method:"sessions.fork",params:["title":.string("检查")])
    try expect(session.session_id == "s" && session.client_id != project.client_id)
    try expect(pc.projects.first?.sessions.last?.pinned == true)
    let unpin = try PetiteCommand(host:pc,project:"p",session:"b",method:"sessions.pin",params:["pinned":.bool(false)])
    try expect(unpin.session_id == "b" && unpin.device_id == "pc" && unpin.project_id == "p")
    try reject { _ = try PetiteCommand(host:pc,project:"p",session:"other",method:"sessions.pin",params:[:]) }
    try reject { _ = try PetiteCommand(host:pc,project:"p",session:"other",method:"sessions.fork",params:[:]) }
    try reject { _ = try PetiteCommand(host:pc,project:"p",session:"s",method:"files.list",params:["projectId":.string("new")]) }
    try reject { _ = try PetiteCommand(host:pc,project:"p",session:"s",method:"unavailable",params:[:]) }
    var draft = PetiteDraft()
    let file = PetiteUpload(name:"example.txt",mime:"text/plain",data:Data("synthetic".utf8))
    try draft.append([file])
    try reject { try draft.append(Array(repeating:file,count:8)) }
    try reject { try draft.append([PetiteUpload(name:"oversize",mime:"text/plain",data:Data(count:2_000_000))]) }
    try expect(draft.attachments?.count == 1)
    draft.remove(at:0)
    try expect(draft.empty)
    let source = #"{"id":9,"ref":"stable-id","text":"a","role":"assistant","quote":{"id":8,"text":"quoted"},"trace":[{"kind":"tool","title":"check"}]}"#
    let m = try JSONDecoder().decode(PetiteWorkspace.Message.self,from:Data(source.utf8))
    try expect(PetiteQuote(m).id == "stable-id" && m.quote?.id == "8" && m.trace?.first?.title == "check")
    let packet = #"{"kind":"question","questions":[{"id":"a","question":"A","options":[{"label":"Y"}]},{"id":"b","question":"B","isOther":true}]}"#
    let decision = try JSONDecoder().decode(PetiteDecision.self,from:Data(packet.utf8))
    try expect(decision.validate(["a":"Y","b":"custom"]))
    try expect(!decision.validate(["a":"Y"]) && !decision.validate(["a":"X","b":"ok"]))
    let navigationSample = """
    {"revision":7,"settings":{
        "defaults":{"models":{"codex":{"model":"default"},"gemini":{"model":"other"}},"apiTaskMicros":2000000},
        "temporary_hours":26,"overrides":{"a":{"models":{"codex":{"model":"local"}},"apiTaskMicros":0}}
    },"computers":[
        {"id":"a","name":"A","platform":"windows","online":true,"petite_v2":true,"commands":["sessions.steer","sessions.pin"],
        "projects":[{"id":"p","name":"A1","sessions":[{"id":"s","title":"First"}]},
                    {"id":"q","name":"A2","sessions":[{"id":"s","title":"Other"}]}]},
        {"id":"b","name":"B","platform":"linux","online":false,"projects":[{"id":"p","name":"B1","sessions":[{"id":"s","title":"Linux"}]}]}
    ],"tasks":[
        {"id":"1","device_id":"a","project_id":"q","session_id":"s","text":"x","status":"executing","result":"","question_id":"","temporary":false},
        {"id":"2","device_id":"a","project_id":"p","session_id":"s","text":"x","status":"waiting_answer","result":"?","question_id":"event","temporary":false},
        {"id":"3","device_id":"a","project_id":"p","session_id":"s","text":"x","status":"cancel_requested","result":"","question_id":"","temporary":false},
        {"id":"4","device_id":"b","project_id":"p","session_id":"s","text":"x","status":"done","result":"ok","question_id":"","temporary":false},
        {"id":"5","device_id":"a","project_id":"p","session_id":"s","text":"x","status":"executing","result":"","question_id":"","temporary":true},
        {"id":"6","device_id":"a","project_id":"p","session_id":"s","text":"x","status":"executing","result":"","question_id":"","temporary":false,"execution_mode":"api"}
    ]}
    """
    let catalog = try JSONDecoder().decode(PetiteWorkspace.self,from:Data(navigationSample.utf8))
    try expect(catalog.preferences(for:"a")["models"]?.map["codex"]?.map.string("model") == "local")
    try expect(catalog.preferences(for:"a")["models"]?.map["gemini"]?.map.string("model") == "other")
    try expect(catalog.preferences(for:"a").number("apiTaskMicros") == 0 && catalog.preferences(for:"b").number("apiTaskMicros") == 2_000_000)
    try expect(catalog.preferences(for:nil).number("retentionHours") == 26)
    try expect(catalog.jobs(device:"a",project:"p",filter:.waiting).map(\.id) == ["2"])
    try expect(catalog.jobs(device:"b",filter:.ended).map(\.id) == ["4"])
    try expect(catalog.jobs(device:"a",project:"q",filter:.running).map(\.id) == ["1"])
    let emptyFeed = PetiteWorkspace.Inbox(pending:0,items:[])
    try expect(TaskNoticeDelta(previous:nil,inbox:nil,current:catalog,feed:emptyFeed).empty)
    try expect(TaskNoticeDelta(previous:catalog,inbox:emptyFeed,current:catalog,feed:emptyFeed).empty)
    let updated = try Wire.decode(PetiteWorkspace.self,Data(navigationSample
        .replacingOccurrences(of:"executing",with:"done").replacingOccurrences(of:"event",with:"question-2").utf8))
    let alert = TaskNoticeDelta(previous:catalog,inbox:emptyFeed,current:updated,feed:emptyFeed)
    try expect(alert.decision && alert.result)
    let jobs = catalog.tasks
    try expect(catalog.target(of:jobs[0])?.title == "Other" && catalog.target(of:jobs[3])?.title == "Linux")
    try expect(catalog.target(of:jobs[4]) == nil && jobs[1].cancellable && !jobs[2].cancellable)
    let steering = try catalog.steering(jobs[0],text:"Continue")
    try expect(steering.device_id == "a" && steering.project_id == "q" && steering.session_id == "s" && steering.params.string("taskId") == "1")
    for task in jobs.dropFirst() { try reject { _ = try catalog.steering(task,text:"Continue") } }
    try reject { _ = try catalog.steering(jobs[0],text:"   ") }
    let supported: [String:PetiteFields] = [
        "files.list":[:],"files.read":["path":.string("Sources/A.swift")],"changes.list":[:],
        "changes.preview":["path":.string("a"),"taskId":.string("test")],
        "sessions.search":["query":.string("a")],"sessions.rename":["title":.string("b")],
        "sessions.pin":["pinned":.bool(true)],"sessions.archive":["archived":.bool(true)],
        "sessions.context":[:],"sessions.compact":[:],"sessions.fork":["title":.string("c")],
        "sessions.steer":["taskId":.string("test"),"text":.string("Continue")],
        "sessions.configure":["model":.string("gpt"),"effort":.string("high")],
        "models.list":["provider":.string("codex")],"notes.list":[:],
        "notes.save":["title":.string("A"),"text":.string("B")],
        "instructions.list":[:],"plugins.list":[:],"workbench.summary":[:]
    ]
    try expect(Set(supported.keys) == PetiteCommand.reads.union(PetiteCommand.writes))
    try expect(PetiteCommand.reads.isDisjoint(with:PetiteCommand.writes))
    for (method,params) in supported { try PetiteCommand.check(method,params:params) }
    try reject { try PetiteCommand.check("files.read",params:["path":.string("../file")]) }
    try reject { try PetiteCommand.check("sessions.archive",params:["archived":.bool(false)]) }
    try reject { try PetiteCommand.check("sessions.pin",params:[:]) }
    try reject { try PetiteCommand.check("notes.save",params:["title":.string("A"),"text":.string(" ")]) }
    draft.provider = "codex"; draft.model = "testing"; draft.effort = "high"
    try draft.append([file])
    draft.resetModel()
    try expect(draft.attachments?.count == 1 && draft.provider == nil && draft.model == nil && draft.effort == nil)
    print("PASS Petite remote commands 18, task targeting, navigation, settings inheritance and model reset")
    print("PASS Petite origin, actions, legacy capability, attachment budget, question forms, history metadata")
}
