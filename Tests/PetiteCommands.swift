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
    "projects":[{"id":"p","name":"One","sessions":[{"id":"s","title":"Draft","model":"example","history_rev":5}]}],
    "commands":["files.list","sessions.fork"]},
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
    print("PASS Petite origin, actions, legacy capability, attachment budget, question forms, history metadata")
}
