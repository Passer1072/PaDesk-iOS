import Foundation

struct PetiteWorkspace: Decodable {
    struct Thread: Identifiable, Decodable {
        let id, title: String
        let provider, model, effort: String?
        let history_rev: Int?
        let pinned: Bool?
    }
    struct Project: Identifiable, Decodable { let id, name: String; let sessions: [Thread] }
    struct Computer: Identifiable, Decodable {
        let id, name, platform: String
        let online: Bool
        let api_inference_v1, petite_v2: Bool?
        let providers: [PetiteProvider]?
        let commands: [String]?
        func supports(_ method: String) -> Bool { online && petite_v2 == true && commands?.contains(method) == true }
        let projects: [Project]
    }
    struct Job: Identifiable, Decodable {
        let id, device_id, project_id, session_id, text, status, result, question_id: String
        let temporary: Bool
        let promoted: Bool?
        let execution_mode: String?
        var cancellable: Bool { ["offered","accepted","executing","waiting_answer","answered"].contains(status) }
        var canSteer: Bool { status == "executing" && execution_mode != "api" && !session_id.isEmpty }
        let decision: PetiteDecision?
        let extras: PetiteHistoryExtras?
        let updated_at, created_at: Int?
        var pending: Bool { status == "waiting_answer" }
        var finished: Bool { ["failed","done","cancelled","expired","uncertain"].contains(status) }
    }
    struct Message: Identifiable, Decodable {
        let id: Int
        let role, text: String
        let ref: String?
        let created_at: Int?
        let quote: PetiteQuote?
        let attachments: [PetiteAttachment]?
        let trace: [PetiteTrace]?
    }
    struct History: Decodable { let messages: [Message]; let more: Bool }
    struct Notice: Decodable, Identifiable {
        let id, thread_id, decision_id, text, kind: String
        let decision: PetiteDecision?
        let task_id: String?
        let created_at: Int?
        let status: String?
    }
    struct Inbox: Decodable { let pending: Int; let items: [Notice] }
    let revision: Int
    let settings: [String:PetiteValue]
    let computers: [Computer]
    let tasks: [Job]

    enum TaskFilter: String, CaseIterable {
        case all = "全部", waiting = "等我决定", running = "进行中", ended = "已结束"
        func includes(_ job: Job) -> Bool {
            switch self {
            case .all: return true
            case .waiting: return job.pending
            case .running: return !job.pending && !job.finished
            case .ended: return job.finished
            }
        }
    }

    func jobs(device: String, project: String = "", filter: TaskFilter) -> [Job] {
        tasks.filter { job in
            job.device_id == device && (project.isEmpty || job.project_id == project) && filter.includes(job)
        }
    }

    // Session ids are only unique within their project on the owning host.
    func target(of job: Job) -> Thread? {
        guard !job.temporary, !job.session_id.isEmpty else { return nil }
        return computers.first { $0.id == job.device_id }?.projects.first { $0.id == job.project_id }?
            .sessions.first { $0.id == job.session_id }
    }

    func steering(_ job: Job, text: String) throws -> PetiteCommand {
        guard let active = tasks.first(where:{ $0.id == job.id }),
              active.device_id == job.device_id, active.project_id == job.project_id,
              active.session_id == job.session_id, active.canSteer, target(of:active) != nil,
              let host = computers.first(where:{ $0.id == job.device_id }) else {
            throw PaError.invalid("该任务已结束或原机会话已变更。")
        }
        return try PetiteCommand(host:host,project:job.project_id,session:job.session_id,
                                 method:"sessions.steer",params:["taskId":.string(job.id),"text":.string(text)])
    }

    func preferences(for device: String?) -> PetiteFields {
        var result = settings["defaults"]?.map ?? [:]
        if let hours = settings["temporary_hours"] { result["retentionHours"] = hours }
        if let device, let custom = settings["overrides"]?.map[device]?.map {
            var models = result["models"]?.map ?? [:]
            models.merge(custom["models"]?.map ?? [:],uniquingKeysWith:{ _,override in override })
            result.merge(custom,uniquingKeysWith:{ _,override in override })
            result["models"] = .object(models)
        }
        return result
    }
}

// Preserve unknown and per-PC fields across settings edits.
enum PetiteValue: Codable {
    case object([String:PetiteValue]), array([PetiteValue]), string(String), number(Double), bool(Bool), null
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode([PetiteValue].self) { self = .array(v) }
        else { self = .object(try c.decode([String:PetiteValue].self)) }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .object(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }
    var map: [String:PetiteValue] { if case .object(let v) = self { return v }; return [:] }
    var value: String { if case .string(let v) = self { return v }; return "" }
}
