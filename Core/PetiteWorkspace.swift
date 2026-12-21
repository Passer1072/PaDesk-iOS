import Foundation

struct PetiteWorkspace: Decodable {
    struct Thread: Identifiable, Decodable {
        let id, title: String
        let provider, model, effort: String?
        let history_rev: Int?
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
        let decision: PetiteDecision?
        let extras: PetiteHistoryExtras?
        let updated_at: Int?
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
    }
    struct Inbox: Decodable { let pending: Int; let items: [Notice] }
    let revision: Int
    let settings: [String:PetiteValue]
    let computers: [Computer]
    let tasks: [Job]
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
