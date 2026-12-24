import Foundation

enum PetiteSyntax {
    enum Kind { case plain, comment, quoted, keyword, number }
    struct Token { let kind:Kind; let text:String }
    static let expression = try? NSRegularExpression(pattern: #"(//[^\n]*|#[^\n]*|/\*[\s\S]*?\*/)|("(?:[^"\\\n]|\\.)*"|'(?:[^'\\\n]|\\.)*'|\x60(?:[^\x60\\\n]|\\.)*\x60)|(\b(?:class|struct|enum|use|impl|let|as|pub|private|public|static|interface|function|fn|func|def|var|val|const|break|case|default|switch|return|import|export|type|package|from|if|else|elif|for|in|of|while|do|try|catch|except|throw|throws|async|await|new|void|int|bool|self|this|true|false|null|nil|True|False|None)\b)|(\b(?:\d+(?:\.\d+)?|0x[\da-fA-F]+)\b)"#)
    static func tokens(_ text:String) -> [Token] {
        guard text.utf8.count <= 32768,let expression else { return [Token(kind:.plain,text:text)] }
        let source = text as NSString
        var start = 0
        var result:[Token] = []
        for m in expression.matches(in:text,range:NSRange(location:0,length:source.length)).prefix(900) {
            if m.range.location > start {
                result.append(Token(kind:.plain,text:source.substring(with:NSRange(location:start,length:m.range.location-start))))
            }
            let type: Kind = m.range(at:1).location != NSNotFound ? .comment :
                m.range(at:2).location != NSNotFound ? .quoted :
                m.range(at:3).location != NSNotFound ? .keyword : .number
            result.append(Token(kind:type,text:source.substring(with:m.range)))
            start = NSMaxRange(m.range)
        }
        if start < source.length { result.append(Token(kind:.plain,text:source.substring(from:start))) }
        return result
    }
}

enum PetiteAllowance {
    static func display(_ setting: PetiteValue?) -> String {
        guard case .number(let n) = setting, n >= 0, n <= 1_000_000_000_000 else { return "" }
        return NSDecimalNumber(decimal: Decimal(Int64(n)) / 1_000_000).stringValue
    }
    static func parse(_ text: String) throws -> PetiteValue? {
        let v = text.trimmingCharacters(in:.whitespacesAndNewlines).replacingOccurrences(of:",",with:".")
        if v.isEmpty { return nil }
        guard v.range(of:"^[0-9]{1,7}(\\.[0-9]{1,6})?$",options:.regularExpression) != nil,
              let value = Decimal(string:v,locale:Locale(identifier:"en_US_POSIX")), value <= 1_000_000 else {
            throw PaError.invalid("请输入 0 至 1,000,000 美元，最多 6 位小数，或留空跟随默认设置。")
        }
        return .number(NSDecimalNumber(decimal:value * 1_000_000).doubleValue)
    }
}

struct PetiteProvider: Decodable, Identifiable {
    let id, title, version, status: String
    let available: Bool
}
struct PetiteQuote: Codable, Equatable {
    let id: String?
    let role: String?
    let text: String
    init(_ m: PetiteWorkspace.Message) {
        id = m.ref ?? String(m.id)
        role = m.role
        var end = m.text.endIndex
        if m.text.utf8.count > 8192 {
            end = m.text.startIndex
            var remaining = 8188
            while end < m.text.endIndex {
                remaining -= m.text[end].utf8.count
                if remaining < 0 { break }
                end = m.text.index(after:end)
            }
        }
        text = String(m.text[..<end]) + (end == m.text.endIndex ? "" : "…")
    }
    enum Keys: CodingKey { case id, role, text }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy:Keys.self)
        if let number = try? c.decode(Int.self, forKey:.id) { id = String(number) }
        else { id = try c.decodeIfPresent(String.self, forKey:.id) }
        role = try c.decodeIfPresent(String.self,forKey:.role)
        text = try c.decode(String.self,forKey:.text)
    }
}
struct PetiteAttachment: Decodable {
    let name: String
    let mime: String?
    let size: Int64
    let preview: Data?
}
struct PetiteHistoryExtras: Decodable {
    let attachments: [PetiteAttachment]?
    let quote: PetiteQuote?
}
struct PetiteTrace: Decodable {
    let id, created_at: Int?
    let kind: String
    let title, text, status: String?
}
struct PetiteTracePage: Decodable {
    let events: [PetiteTrace]
    let more: Bool
}
struct PetiteDecision: Decodable {
    struct Question: Decodable, Identifiable {
        struct Option: Decodable { let label: String; let description: String? }
        let id, question: String
        let header: String?
        let options: [Option]?
        let isOther: Bool?
    }
    let kind: String
    let canApprove: Bool?
    let questions: [Question]?
    func validate(_ values: [String:String]) -> Bool {
        guard kind == "question", let questions, !questions.isEmpty, values.count == questions.count,
              let raw = try? JSONEncoder().encode(values), raw.count <= 16000 else { return false }
        return questions.allSatisfy { q in
            guard let v = values[q.id], !v.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { return false }
            return q.isOther == true || (q.options ?? []).isEmpty || q.options?.contains(where:{ $0.label == v }) == true
        }
    }
}
struct PetiteUpload: Encodable, Equatable {
    let name, mime: String
    let data: Data
}
struct PetiteDraft: Encodable, Equatable {
    var provider, model, effort: String?
    var quote: PetiteQuote?
    var attachments: [PetiteUpload]?
    var empty: Bool { provider == nil && model == nil && effort == nil && quote == nil && (attachments ?? []).isEmpty }
    mutating func resetModel() {
        provider = nil; model = nil; effort = nil
    }
    mutating func append(_ pending: [PetiteUpload]) throws {
        let files = (attachments ?? []) + pending
        guard files.count <= 8, files.reduce(0,{ $0 + $1.data.count }) <= 2_000_000 else {
            throw PaError.invalid("每轮最多 8 个附件，合计最多 2 MB。较大文件请在项目电脑上添加。")
        }
        guard files.allSatisfy({ !$0.data.isEmpty && !$0.name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty &&
            ![".",".."].contains($0.name) && $0.name.utf8.count <= 512 && $0.mime.utf8.count <= 160 &&
            $0.mime.rangeOfCharacter(from:.controlCharacters) == nil &&
            $0.name.rangeOfCharacter(from:CharacterSet(charactersIn:"/\\:").union(.controlCharacters)) == nil }) else {
            throw PaError.invalid("文件为空或文件名无效。")
        }
        attachments = files
    }
    mutating func remove(at i: Int) {
        guard attachments?.indices.contains(i) == true else { return }
        attachments?.remove(at:i)
        if attachments?.isEmpty == true { attachments = nil }
    }
}
struct PetiteTask: Encodable {
    let client_id, device_id, project_id, session_id, execution_mode, text: String
    let extras: PetiteDraft?
}
struct PetiteAnswer: Encodable {
    let task_id, question_id, text: String
    let answers: [String:String]?
}
struct PetiteDotAnswer: Encodable {
    let client_id, thread_id, reply_to, text: String
    let answers: [String:String]?
}
struct PetiteCommand: Encodable {
    let device_id, project_id, session_id, method, client_id: String
    let params: [String:PetiteValue]

    // Safe to repeat on demand. Never replay a write or compact/steer command.
    static let reads: Set<String> = ["files.list","files.read","changes.list","changes.preview",
        "sessions.search","sessions.context","models.list","notes.list","instructions.list",
        "plugins.list","workbench.summary"]
    static let writes: Set<String> = ["sessions.rename","sessions.pin","sessions.archive","sessions.compact",
                                       "sessions.fork","sessions.steer","sessions.configure","notes.save"]

    static func check(_ method: String, params: PetiteFields) throws {
        func require(_ key: String,_ limit: Int) throws {
            let value = params.string(key)
            if value.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty || value.utf8.count > limit || value.contains("\0") {
                throw PaError.invalid("请填写有效内容，长度不能超过 \(limit) 字节。")
            }
        }
        switch method {
        case "sessions.rename","sessions.fork":
            if method == "sessions.rename" || params["title"] != nil { try require("title",512) }
        case "sessions.search": try require("query",1024)
        case "sessions.steer":
            try require("taskId",128)
            try require("text",32000)
        case "sessions.pin":
            guard case .bool = params["pinned"] else { throw PaError.invalid("缺少置顶状态。") }
        case "sessions.archive":
            guard params.yes("archived") else { throw PaError.invalid("请在原机恢复归档会话。") }
        case "sessions.configure":
            let model = params.string("model"), effort = params.string("effort")
            guard model.utf8.count <= 255, effort.utf8.count <= 63, !model.contains("\0"), !effort.contains("\0"),
                  effort.isEmpty || !model.isEmpty else { throw PaError.invalid("请选择模型后再设置思考强度。") }
        case "models.list": try require("provider",128)
        case "notes.save":
            try require("title",512)
            try require("text",65536)
        case "files.list","files.read","changes.preview":
            if method == "changes.preview" { try require("taskId",128) }
            let path = params.string("path")
            if method == "files.list" && path.isEmpty { break }
            try require("path",2048)
            guard !path.contains("\\"), !path.contains(":"),
                  !path.split(separator:"/",omittingEmptySubsequences:false).contains(where:{ $0.isEmpty || $0 == "." || $0 == ".." })
            else { throw PaError.invalid("请选择项目目录中的文件。") }
        default: break
        }
    }
    init(host: PetiteWorkspace.Computer, project: String, session: String, method: String, params: [String:PetiteValue]) throws {
        let inSession = method.hasPrefix("sessions.") && method != "sessions.search"
        guard Self.reads.contains(method) || Self.writes.contains(method),
              host.supports(method), let p = host.projects.first(where: { $0.id == project }),
              !inSession || p.sessions.contains(where: { $0.id == session }),
              params["sessionId"] == nil, params["projectId"] == nil else {
            throw PaError.invalid("当前原机、项目或会话不支持这项操作。")
        }
        try Self.check(method,params:params)
        device_id = host.id
        project_id = project
        session_id = inSession ? session : ""
        client_id = Wire.id()
        self.method = method
        self.params = params
    }
}
typealias PetiteFields = [String:PetiteValue]
extension Dictionary where Key == String, Value == PetiteValue {
    func string(_ k: String) -> String { self[k]?.value ?? "" }
    func yes(_ k: String) -> Bool { if case .bool(true) = self[k] { return true }; return false }
    func number(_ k: String) -> Double { if case .number(let n) = self[k] { return n }; return 0 }
    func rows(_ k: String) -> [PetiteFields] { if case .array(let values) = self[k] { return values.map(\.map) }; return [] }
    func strings(_ k: String) -> [String] { if case .array(let values) = self[k] { return values.map(\.value) }; return [] }
}
extension API {
    func performPetite(_ request: PetiteCommand) async throws -> PetiteFields {
        struct Start: Decodable { let id: String }
        struct Reply: Decodable { let id, status: String; let result: PetiteFields?; let error: String? }
        let start: Start = try await post("/suite/commands",request)
        guard UUID(uuidString:start.id) != nil else { throw PaError.mismatch }
        var accepted = false
        for step in 0..<265 {
            try await Task.sleep(for:.milliseconds(step < 5 ? 500 : (step < 25 ? 1000 : 2500)))
            let reply: Reply = try await call("GET","/suite/commands?id=" + start.id)
            guard start.id == reply.id else { throw PaError.mismatch }
            switch reply.status {
            case "offered": continue
            case "accepted": accepted = true
            case "done":
                guard let result = reply.result else { throw PaError.mismatch }
                return result
            case "failed": throw PaError.invalid(reply.error ?? "原机未完成操作")
            case "expired": throw PaError.invalid("此次操作已过期，请在原机核实后再试。")
            default: throw PaError.invalid("操作结果待核实，请先检查原机。")
            }
        }
        throw PaError.invalid(accepted ? "原机已接收，请到原机核实结果。" : "未收到原机回执。")
    }
}
