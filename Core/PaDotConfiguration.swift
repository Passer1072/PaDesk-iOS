import Foundation

// Editable account preferences. Budget, credentials, projects and saved
// memories have their own confirmations and are never in this patch.
struct DotConfiguration: Codable {
    struct Route: Codable {
        var mode = "auto", fast_model = "", background_model = "", background_effort = "high"
    }
    struct Part: Codable, Identifiable {
        var id = Wire.id(), title = "", text = "", source = "custom"
        var enabled = true
        var version = 1
    }
    struct Example: Codable {
        var user = "", assistant = ""
    }
    struct Preset: Codable, Identifiable {
        var id = Wire.id(), name = "新预设", model = "", effort = "", instructions = ""
        var sections: [Part] = []
        var examples: [Example] = []
        var params: [String:PetiteValue] = [:]
        var preview: String {
            (sections.filter(\.enabled).map { $0.text } + [instructions]).filter { !$0.isEmpty }.joined(separator:"\n\n")
        }
        var description: String {
            (sections.map { ($0.enabled ? "" : "［停用］") + $0.title + "\n" + $0.text } +
             [instructions] + examples.map { "问  " + $0.user + "\n答  " + $0.assistant })
            .filter { !$0.isEmpty }.joined(separator:"\n\n")
        }
    }
    var revision: Int
    var nickname, tone, persona, mode, search, provider, api, model, effort, preset, manual_model, manual_effort: String
    var memory: Bool
    var presets: [Preset]
    var defaults: [Part]
    var routing: Route?

    mutating func chooseProvider(_ next: String, catalog: DotModels?, base: Self) {
        guard next != provider else { return }
        provider = next
        if next == base.provider {
            api = base.api
            model = base.model
            manual_model = base.manual_model
            manual_effort = base.manual_effort
            routing = base.routing
        } else {
            api = next == "openai" ? "responses" : "chat"
            model = catalog?.rows(next).first(where:\.selectable)?.id ?? ""
            manual_model = ""
            manual_effort = ""
            routing = Route()
        }
    }

    func confirmChanges(from old: Self) -> String? {
        var messages: [String] = []
        if provider != old.provider {
            messages.append("新任务会将内容和已启用的偏好、记忆发给 \(provider)。")
        }
        if mode != old.mode || search != old.search || memory != old.memory {
            messages.append("修改权限、检索或记忆开关会停止进行中任务的后续步骤。")
        }
        return messages.isEmpty ? nil : messages.joined(separator:"\n")
    }

    func validate(from base: Self, catalog: DotModels?) throws {
        func valid(_ s: String, _ bytes: Int) -> Bool {
            !s.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty && s.utf8.count <= bytes
        }
        func available(_ id: String, _ original: String?) -> Bool {
            (provider == base.provider && id == original) || catalog?.row(provider,id:id)?.selectable == true
        }
        guard ["openai","deepseek"].contains(provider), ["responses","chat"].contains(api),
              valid(model,160), available(model,base.model) else {
            throw PaError.invalid("请从当前服务商选择可用的账号默认模型")
        }
        if let route = routing {
            guard route.fast_model.isEmpty || available(route.fast_model,base.routing?.fast_model),
                  route.background_model.isEmpty || available(route.background_model,base.routing?.background_model) else {
                throw PaError.invalid("请核对前台和后台使用的模型")
            }
        }
        guard (1...40).contains(presets.count), presets.contains(where:{ $0.id == preset }),
              Set(presets.map(\.id)).count == presets.count else { throw PaError.invalid("请保留当前预设，最多 40 套") }
        for item in presets {
            guard valid(item.id,100), valid(item.name,200), item.sections.count <= 100, item.examples.count <= 100,
                  Set(item.sections.map(\.id)).count == item.sections.count,
                  item.sections.allSatisfy({ valid($0.id,120) && valid($0.title,16000) }),
                  item.examples.allSatisfy({ valid($0.user,16000) && valid($0.assistant,16000) }) else {
                throw PaError.invalid("请核对「\(item.name)」的预设名、分段标题和示例问答")
            }
            if !item.model.isEmpty && !available(item.model,base.presets.first { $0.id == item.id }?.model) {
                throw PaError.invalid("请为「\(item.name)」选择可用的模型，或改为跟随账号")
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        guard try encoder.encode(self).count <= 192_000 else { throw PaError.invalid("设置过长，请缩短提示词或示例") }
    }

    private var values: [String:PetiteValue] {
        get throws { try JSONDecoder().decode([String:PetiteValue].self,from:JSONEncoder().encode(self)) }
    }
    func patch(from base: Self) throws -> [String:PetiteValue] {
        let old = try base.values
        var delta = try values.filter { $0.key != "defaults" && !Self.equal($0.value,old[$0.key]) }
        delta["revision"] = .number(Double(base.revision))
        return delta
    }

    private static func equal(_ a: PetiteValue?, _ b: PetiteValue?) -> Bool {
        switch (a,b) {
        case (nil,nil),(.null?,.null?): return true
        case let (.object(x)?,.object(y)?): return x.count == y.count && x.allSatisfy { equal($0.value,y[$0.key]) }
        case let (.array(x)?,.array(y)?): return x.count == y.count && zip(x,y).allSatisfy { equal($0.0,$0.1) }
        case let (.bool(x)?,.bool(y)?): return x == y
        case let (.string(x)?,.string(y)?): return x == y
        case let (.number(x)?,.number(y)?): return x == y
        default: return false
        }
    }

    // A second device may change another section during editing. Merge by
    // stable IDs, including deletion. Examples have no permanent ID.
    func reconcile(base: Self, cloud: Self, useLocal: Bool) throws -> (draft:Self,conflicts:[String]) {
        var conflicts: [String] = []
        func merge(_ a: PetiteValue?,_ b: PetiteValue?,_ c: PetiteValue?,_ path:String) -> PetiteValue? {
            if Self.equal(a,b) || Self.equal(b,c) { return c }
            if Self.equal(a,c) { return b }
            if case let .object(x) = a, case let .object(y) = b, case let .object(z) = c {
                var out: [String:PetiteValue] = [:]
                for key in Set(x.keys).union(y.keys).union(z.keys).sorted() {
                    out[key] = merge(x[key],y[key],z[key],path.isEmpty ? key : path + " / " + key)
                }
                return .object(out)
            }
            if case let .array(x) = a, case let .array(y) = b, case let .array(z) = c,
               (x+y+z).allSatisfy({ $0.map["id"]?.value.isEmpty == false }) {
                let ids: ([PetiteValue]) -> [String] = { $0.compactMap { $0.map["id"]?.value } }
                let original = ids(x), local = ids(y), remote = ids(z)
                let order = original == local ? remote : local
                var seen = Set<String>()
                var out: [PetiteValue] = []
                for key in order + local + remote where seen.insert(key).inserted {
                    let find: ([PetiteValue]) -> PetiteValue? = { $0.first { $0.map["id"]?.value == key } }
                    if let entry = merge(find(x),find(y),find(z),path + " / " + key) { out.append(entry) }
                }
                return .array(out)
            }
            conflicts.append(path)
            return useLocal ? b : c
        }
        guard let result = try merge(.object(base.values),.object(values),.object(cloud.values),"") else {
            throw PaError.mismatch
        }
        let draft = try JSONDecoder().decode(Self.self,from:JSONEncoder().encode(result))
        return (draft,conflicts)
    }
}

struct DotMemory: Decodable, Identifiable {
    let id, text: String
}

extension API {
    func dotConfiguration() async throws -> DotConfiguration { try await call("GET","/padot/profile") }
    func dotSaveConfiguration(_ patch: [String:PetiteValue]) async throws -> DotConfiguration {
        try await call("PATCH","/padot/profile",JSONEncoder().encode(patch))
    }
    func dotMemories() async throws -> [DotMemory] {
        struct Page: Decodable { let items: [DotMemory] }
        let page: Page = try await call("GET","/padot/memory")
        for item in page.items { _ = try dotID(item.id) }
        return page.items
    }
    func dotRemember(_ text: String, id: String? = nil) async throws {
        let value = text.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !value.isEmpty, value.utf8.count <= 4096 else {
            throw PaError.invalid("请输入 1 至 4096 字节的记忆")
        }
        if let id {
            let data = try JSONEncoder().encode(["text":value])
            let result: ActionOK = try await call("PATCH","/padot/memory/" + dotID(id),data)
            guard result.ok else { throw PaError.mismatch }
        } else {
            struct Added: Decodable { let id: String }
            let added: Added = try await post("/padot/memory",["text":value])
            _ = try dotID(added.id)
        }
    }
    func dotForget(_ id: String) async throws {
        let result: ActionOK = try await call("DELETE","/padot/memory/" + dotID(id))
        guard result.ok else { throw PaError.mismatch }
    }
    func dotPolicy(_ project: DotProject, mode:String, provider:String, share:Bool) async throws -> DotProject {
        struct Policy: Encodable {
            let revision:Int
            let mode,provider:String
            let share_summary:Bool
        }
        guard let revision = project.revision, ["manual","auto","never"].contains(mode),
              ["openai","deepseek"].contains(provider) else { throw PaError.mismatch }
        let policy = Policy(revision:revision,mode:mode,provider:provider,share_summary:share)
        let updated: DotProject = try await call("PATCH","/padot/projects/" + dotID(project.id) + "/policy",JSONEncoder().encode(policy))
        guard updated.id == project.id, updated.revision == revision+1 else { throw PaError.mismatch }
        return updated
    }
}
