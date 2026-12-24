import Foundation

private actor MailFixture: ControlTransport {
    let token = String(repeating:"b",count:64)
    private(set) var calls: [String] = []
    private var connected = true
    private var binding = String(repeating:"a",count:64)
    func replaceBinding() { binding = String(repeating:"c",count:64) }
    func send(method: String,path: String,token: String?,body: Data?) async throws -> (Int,Data) {
        try expect(token == self.token)
        let call = method + " " + path
        calls.append(call)
        let fields = try body.map { try JSONDecoder().decode([String:String].self,from:$0) }
        func json(_ obj: Any) throws -> (Int,Data) { (200,try JSONSerialization.data(withJSONObject:obj)) }
        switch call {
        case "GET /padot/gmail/status":
            try expect(body == nil)
            return try json(["configured":true,"connected":connected,"binding_id":binding] as [String:Any])
        case "POST /padot/gmail/start":
            try expect(fields == [:])
            return try json(["url":"https://example.org","expires_at":1] as [String:Any])
        case "POST /padot/gmail/search":
            try expect(fields == ["q":"is:unread"])
            return try json(["messages":[["id":"a_1-X","subject":"**测试**","date":"today","from":"example.invalid"]]])
        case "POST /padot/gmail/reference":
            try expect(fields == ["id":"a_1-X"])
            return try json(["reference":["name":"Gmail.txt","text":"<b>合成邮件</b>"],"truncated":true,
                             "binding_id":binding] as [String:Any])
        case "DELETE /padot/gmail/connection":
            try expect(body == nil)
            connected = false
            return try json(["ok":true,"revoked":false])
        default: throw PaError.mismatch
        }
    }
}

@MainActor
func testDotMail() async throws {
    let core = try PaCoreOrigin("https://core.passer1072.com")
    let other = try PaCoreOrigin("https://example.org")
    let url = "https://accounts.google.com/o/oauth2/v2/auth?client_id=test-123.apps.googleusercontent.com" +
        "&scope=https%3A%2F%2Fwww.googleapis.com%2Fauth%2Fgmail.readonly" +
        "&redirect_uri=https%3A%2F%2Fdesk.passer1072.com%2Fv1%2Fpadot%2Fgmail%2Fcallback" +
        "&response_type=code&state=" + String(repeating:"x",count:43) +
        "&code_challenge=" + String(repeating:"y",count:43) +
        "&code_challenge_method=S256&access_type=offline&prompt=consent+select_account&include_granted_scopes=false"
    let start = DotMailStart(url:url,expires_at:601)
    let good = try start.validated(for:core,now:1)
    try expect(good.absoluteString == url)
    try reject { _ = try start.validated(for:other,now:1) }
    try reject { _ = try start.validated(for:core,now:601) }
    for (a,b) in [("accounts.google.com","accounts.google.com.example.org"),("https:","http:"),
                  ("desk.passer1072.com","elsewhere.example.org"),("callback","callback%3Fnext"),
                  ("S256","plain"),("gmail.readonly","gmail.modify"),("false","true"),("state=","state=a&state="),
                  ("state=","state=%20"),("code_challenge=","extra="),("false","false#fragment")] {
        let entry = DotMailStart(url:url.replacingOccurrences(of:a,with:b),expires_at:101)
        try reject { _ = try entry.validated(for:core,now:1) }
    }
    let server = MailFixture()
    let api = try API(server).authenticated(server.token)
    let session = DotSession(api:api)
    let stranger = DotSession(api:api)
    let auth = try await api.gmailStart()
    try reject { _ = try auth.validated(for:core,now:1) }
    let status = try await api.gmailStatus()
    try expect(status.usable)
    let count = await server.calls.count
    try expect(count == 2 && session.reference == nil)
    do { _ = try await api.gmailSearch(String(repeating:"测",count:129)); throw PaError.mismatch }
    catch PaError.invalid(_) {}
    let rows = try await api.gmailSearch(" is:unread ")
    guard let header = rows.first else { throw PaError.mismatch }
    try expect(header.title == "**测试**")
    let preview = try await api.gmailPreview(header)
    try expect(preview.reference.name == "Gmail.txt" && preview.reference.text == "<b>合成邮件</b>")
    try expect(preview.truncated && session.reference == nil)
    let payload = DotPost(client_id:Wire.id(),text:"test",task_id:nil,project_id:nil,reference:preview.reference,
                          gmail_binding_id:preview.bindingID)
    let fields = try JSONSerialization.jsonObject(with:JSONEncoder().encode(payload)) as? [String:Any]
    try expect(fields?["gmail_binding_id"] as? String == String(repeating:"a",count:64))
    try expect(fields?["project_id"] == nil && fields?["task_id"] == nil && fields?["id"] == nil)
    session.project = DotProject(id:"project",name:"隔离项目",mode:"manual",share_summary:false)
    try expect(session.mailDraft == nil)
    session.project = nil
    guard let draft = session.mailDraft else { throw PaError.mismatch }
    do { try await stranger.stageMail(preview,draft:draft); throw PaError.mismatch } catch PaError.invalid(_) {}
    session.text = "原有草稿"
    do { try await session.stageMail(preview,draft:draft); throw PaError.mismatch } catch PaError.invalid(_) {}
    guard let revised = session.mailDraft else { throw PaError.mismatch }
    try await session.stageMail(preview,draft:revised)
    try expect(session.mailStaged && session.reference == preview.reference && session.text == "原有草稿")
    try expect(session.mailDraft == nil && stranger.reference == nil)
    await server.replaceBinding()
    do { try await session.submit(); throw PaError.mismatch } catch PaError.invalid(_) {}
    try expect(session.reference == nil && !session.mailStaged)
    do { try await session.stageMail(preview,draft:revised); throw PaError.mismatch } catch PaError.api(409,_) {}
    let newPreview = try await api.gmailPreview(header)
    try await session.stageMail(newPreview,draft:revised)
    let revoked = try await api.gmailDisconnect()
    try expect(!revoked)
    do { try await session.submit(); throw PaError.mismatch } catch PaError.invalid(_) {}
    try expect(session.reference == nil && session.text == "原有草稿" && !session.mailStaged)
    session.invalidate()
    try expect(session.mailDraft == nil && session.text.isEmpty)
    let calls = await server.calls
    try expect(calls.count == 11 && calls.allSatisfy { $0.contains("/gmail/") })
    print("PASS Gmail OAuth constraints + isolated preview + explicit staging + revoked draft + no message submission")
}
