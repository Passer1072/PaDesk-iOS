import Foundation

private func mailURLToken(_ text: String) -> Bool {
    !text.isEmpty && text.utf8.allSatisfy {
        (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
    }
}

struct DotMailStatus: Decodable, Equatable {
    let configured, connected: Bool
    let binding_id: String?
    var usable: Bool { configured && connected }
}

struct DotMailStart: Decodable {
    let url: String
    let expires_at: Int

    // Validate the exact web flow emitted by PaCore, not arbitrary links from messages.
    func validated(for origin: PaCoreOrigin, now: Int = Wire.now) throws -> URL {
        let invalid = PaError.invalid("Gmail 授权地址无效或已过期，请刷新后重试")
        guard expires_at > now, Double(expires_at) - Double(now) <= 660,
              url.utf8.count <= 3072, url.utf8.allSatisfy({ (33...126).contains($0) }),
              url.hasPrefix("https://accounts.google.com/o/oauth2/v2/auth?"),
              let parsed = URLComponents(string:url), parsed.host == "accounts.google.com",
              parsed.scheme == "https", parsed.port == nil, parsed.user == nil, parsed.password == nil,
              parsed.fragment == nil, parsed.path == "/o/oauth2/v2/auth", let target = parsed.url,
              target.absoluteString == url, let items = parsed.queryItems, items.count == 10 else { throw invalid }
        var fields: [String:String] = [:]
        for item in items {
            guard let value = item.value, !value.isEmpty, fields[item.name] == nil else { throw invalid }
            fields[item.name] = value
        }
        let callback = "/v1/padot/gmail/callback"
        let sameHost = fields["redirect_uri"] == origin.address + callback
        let paired = origin.address == "https://core.passer1072.com" &&
            fields["redirect_uri"] == "https://desk.passer1072.com" + callback
        let suffix = ".apps.googleusercontent.com"
        guard sameHost || paired, let client = fields["client_id"], client.utf8.count <= 300,
              client.hasSuffix(suffix), mailURLToken(String(client.dropLast(suffix.count))),
              fields["scope"] == "https://www.googleapis.com/auth/gmail.readonly",
              fields["response_type"] == "code", fields["code_challenge_method"] == "S256",
              fields["access_type"] == "offline", fields["include_granted_scopes"] == "false",
              ["consent+select_account","consent select_account"].contains(fields["prompt"] ?? ""),
              let state = fields["state"], state.utf8.count == 43, mailURLToken(state),
              let challenge = fields["code_challenge"], challenge.utf8.count == 43,
              mailURLToken(challenge) else { throw invalid }
        return target
    }
}

struct DotMailHeader: Decodable, Identifiable {
    let id, subject, from, date: String
    var title: String { subject.isEmpty ? "（无主题）" : subject }
}

struct DotMailPreview {
    let reference: DotReference
    let truncated: Bool
    let bindingID: String?
}

extension API {
    func gmailStatus() async throws -> DotMailStatus {
        let status: DotMailStatus = try await call("GET","/padot/gmail/status")
        if let id = status.binding_id, !Wire.isDigest(id) { throw PaError.mismatch }
        return status
    }
    func gmailStart() async throws -> DotMailStart {
        try await post("/padot/gmail/start",[String:String]())
    }
    func gmailDisconnect() async throws -> Bool {
        struct Result: Decodable { let ok, revoked: Bool }
        let result: Result = try await call("DELETE","/padot/gmail/connection")
        guard result.ok else { throw PaError.mismatch }
        return result.revoked
    }
    func gmailSearch(_ value: String) async throws -> [DotMailHeader] {
        struct Result: Decodable { let messages: [DotMailHeader] }
        let query = value.trimmingCharacters(in:.whitespacesAndNewlines)
        guard query.utf8.count <= 384, query.rangeOfCharacter(from:.controlCharacters) == nil
        else { throw PaError.invalid("筛选条件不能换行或超过 384 字节") }
        let data: Result = try await post("/padot/gmail/search",["q":query])
        guard data.messages.count <= 10, Set(data.messages.map(\.id)).count == data.messages.count,
              data.messages.allSatisfy({ mailURLToken($0.id) && $0.id.utf8.count <= 512 &&
                  max($0.from.count,$0.date.count,$0.subject.count) <= 256 }) else { throw PaError.mismatch }
        return data.messages
    }
    func gmailPreview(_ mail: DotMailHeader) async throws -> DotMailPreview {
        struct Result: Decodable {
            struct File: Decodable { let name, text: String }
            let reference: File
            let truncated: Bool
            let binding_id: String?
        }
        guard mailURLToken(mail.id), mail.id.utf8.count <= 512 else { throw PaError.mismatch }
        let item: Result = try await post("/padot/gmail/reference",["id":mail.id])
        guard item.reference.name == "Gmail.txt" else { throw PaError.mismatch }
        let ref = try DotReference(name:item.reference.name,data:Data(item.reference.text.utf8))
        if let id = item.binding_id, !Wire.isDigest(id) { throw PaError.mismatch }
        return DotMailPreview(reference:ref,truncated:item.truncated,bindingID:item.binding_id)
    }
}

// Scope a selection to the current authenticated client and the draft that opened the picker.
struct DotMailDraft: Equatable {
    let owner: UUID
    let thread: UUID
    let text: String
    let reply: Int?
    let project: String?
}

enum DotMailIssue {
    static func label(_ error: Error) -> String {
        switch error {
        case PaError.api(400,_): return "筛选条件有误或选取凭据已失效，请重新搜索"
        case PaError.api(401,_): return "PaDesk 登录已失效，请重新登录"
        case PaError.api(403,_): return "当前设备无权读取邮件"
        case PaError.api(404,_): return "选取已过期或服务不可用，请刷新后重新搜索"
        case PaError.api(409,_): return "授权已变更或过期，请刷新状态。如仍显示已连接，请先断开再授权"
        case PaError.api(413,_): return "邮件过大，请选择较小的邮件"
        case PaError.api(429,_): return "请求太频繁，请稍后重试"
        case PaError.api(502,_): return "暂时无法连接 Gmail"
        case PaError.api(503,_): return "请检查 PaCore 的 Gmail 配置或稍后重试"
        case PaError.invalid(let reason): return reason
        default: return "未能读取 Gmail，请刷新后重试"
        }
    }
}
