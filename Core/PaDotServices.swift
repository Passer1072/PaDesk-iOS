import Foundation

enum DotKeyService: String, CaseIterable, Identifiable {
    case openai, deepseek
    var id: String { rawValue }
    var title: String { self == .openai ? "OpenAI" : "DeepSeek" }
    static func accepts(_ key: String) -> Bool {
        (8...1024).contains(key.utf8.count) && key.utf8.allSatisfy { (33...126).contains($0) }
    }
}

struct DotPairPreview: Decodable {
    let name: String
    let capabilities: [String]
    let expires_at: Int
    fileprivate let code: String
    private static let labels = ["draft":"草稿","summary":"摘要","outline":"提纲","markdown":"Markdown"]
    var scope: String { capabilities.compactMap { Self.labels[$0] }.joined(separator:"、") }
    func check(expected: String? = nil,now: Int = Wire.now) throws {
        guard expires_at > now, Double(expires_at) - Double(now) <= 360,
              expected == nil || code == expected, Self.valid(code),
              (1...120).contains(name.utf8.count), name.rangeOfCharacter(from:.controlCharacters) == nil,
              !name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              (1...4).contains(capabilities.count), Set(capabilities).count == capabilities.count,
              capabilities.allSatisfy({ Self.labels[$0] != nil }) else {
            throw PaError.invalid("配对码已过期或项目信息异常，请在 Petite 重新生成")
        }
    }
    fileprivate static func valid(_ code: String) -> Bool {
        code.utf8.count == 16 && code.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

// A suite project belongs to a specific PC. Never treat its id as a legacy
// /padot/projects grant or copy its path or conversations into PaDot.
struct DotSuiteDirectory: Decodable {
    struct Computer: Identifiable, Decodable {
        struct Project: Identifiable, Decodable { let id, name: String }
        let id, name, platform: String
        let online: Bool
        let projects: [Project]
    }
    let computers: [Computer]
}

extension API {
    func dotSuiteDirectory() async throws -> DotSuiteDirectory { try await call("GET","/suite/state") }

    func dotConfiguredKeys() async throws -> Set<String> {
        struct Summary: Decodable { let configured: [String] }
        let summary: Summary = try await call("GET","/padot/models")
        return Set(summary.configured)
    }
    func dotUpdateKey(_ service: DotKeyService,key: String?) async throws {
        if let key, !DotKeyService.accepts(key) { throw PaError.invalid("请检查密钥格式") }
        let payload = try JSONEncoder().encode(["key":key ?? ""])
        let result: ActionOK = try await call("PUT","/padot/credentials/" + service.rawValue,payload)
        guard result.ok else { throw PaError.mismatch }
    }
    func dotProjects() async throws -> [DotProject] {
        struct Projects: Decodable { let projects: [DotProject] }
        let data: Projects = try await call("GET","/padot/projects")
        for p in data.projects { _ = try dotID(p.id) }
        return data.projects
    }
    func dotPairPreview(_ input: String) async throws -> DotPairPreview {
        let code = input.trimmingCharacters(in:.whitespacesAndNewlines).lowercased()
        guard DotPairPreview.valid(code) else { throw PaError.invalid("请输入 Petite 生成的 16 位配对码") }
        let info: DotPairPreview = try await post("/padot/pair/preview",["code":code])
        try info.check(expected:code)
        return info
    }
    func dotPairApprove(_ preview: DotPairPreview) async throws {
        struct Approved: Decodable { let id: String }
        try preview.check()
        let result: Approved = try await post("/padot/pair/approve",["code":preview.code])
        _ = try dotID(result.id)
    }
    func dotUnbind(_ project: DotProject) async throws {
        let result: ActionOK = try await call("DELETE","/padot/projects/\(dotID(project.id))")
        guard result.ok else { throw PaError.mismatch }
    }
}
