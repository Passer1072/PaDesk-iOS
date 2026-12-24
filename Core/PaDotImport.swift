import Foundation

// Parse only the documented, portable subset of the Petite settings export.
// The raw document and any credentials never become part of a profile patch.
struct DotImportEntry: Identifiable {
    let id, label, before, after: String
    var preset: DotConfiguration.Preset?

    static func load(_ url: URL, current: DotConfiguration) throws -> [Self] {
        guard url.pathExtension.lowercased() == "json", url.isFileURL else { throw PaError.invalid("请选择 JSON 文件") }
        var bytes: Data?
        try Paths.walk(url) { _, handle, size in
            guard let handle, size <= 2*1024*1024 else { throw PaError.invalid("请选择不超过 2 MB 的 Petite JSON 文件") }
            var input = Data()
            while input.count < size, let part = try handle.read(upToCount:size-input.count), !part.isEmpty { input.append(part) }
            guard input.count == size else { throw PaError.noAccess }
            bytes = input
        }
        guard let bytes else { throw PaError.noAccess }
        return try preview(bytes,current:current)
    }

    static func preview(_ bytes: Data, current: DotConfiguration) throws -> [Self] {
        guard bytes.count <= 2*1024*1024,
              let source = try? JSONSerialization.jsonObject(with:bytes) as? [String:Any] else {
            throw PaError.invalid("请选择有效的 Petite JSON 文件，最大 2 MB")
        }
        var rows: [Self] = []
        if let person = source["personalization"] as? [String:Any] {
            for (from,to,label,old) in [("userAddressing","nickname","称呼",current.nickname),
                                        ("rolePlay","persona","角色与工作习惯",current.persona),
                                        ("tone","tone","表达风格",current.tone)] {
                if let value = person[from] as? String, !value.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
                    rows.append(Self(id:to,label:label,before:old,after:value))
                }
            }
        }
        var seen = Set<String>()
        let prompts = source["systemPrompt"] as? [String:Any] ?? source
        for p in prompts["presets"] as? [[String:Any]] ?? [] {
            guard let id = p["id"] as? String, (try? dotID(id)) != nil, id.utf8.count <= 97,
                  let title = p["name"] as? String, !title.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
                  seen.insert(id).inserted else { continue }
            let key = "pi-" + id
            let old = current.presets.first { $0.id == key }
            var result = DotConfiguration.Preset(id:key,name:title,model:old?.model ?? "",effort:old?.effort ?? "",
                                                 instructions:p["append"] as? String ?? "",params:old?.params ?? [:])
            func part(_ name: String,_ text: String?,_ enabled: Bool) {
                guard let text, !text.isEmpty else { return }
                let next = result.sections.count + 1
                let heading = name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty ? "分段 \(next)" : name
                result.sections.append(.init(id:"pi-\(next)",title:heading,text:text,source:"imported",enabled:enabled))
            }
            part("预设正文",p["content"] as? String,true)
            let sections = p["sections"] as? [[String:Any]] ?? []
            for s in sections.sorted(by:{ ($0["order"] as? Int ?? 0) < ($1["order"] as? Int ?? 0) }) {
                part(s["name"] as? String ?? "",s["text"] as? String,s["enabled"] as? Bool ?? true)
            }
            for pair in p["history"] as? [[String:Any]] ?? [] {
                guard let user = pair["user"] as? String, !user.isEmpty,
                      let assistant = pair["assistant"] as? String, !assistant.isEmpty else { continue }
                result.examples.append(.init(user:user,assistant:assistant))
            }
            guard !result.sections.isEmpty || !result.examples.isEmpty || !result.instructions.isEmpty else { continue }
            rows.append(Self(id:key,label:"预设 · " + title,before:old?.description ?? "",after:result.description,preset:result))
        }
        guard !rows.isEmpty else { throw PaError.invalid("未找到可导入的偏好或提示词预设") }
        return rows
    }

    static func apply(_ rows:[Self], selected:Set<String>, to draft:inout DotConfiguration) throws {
        var next = draft
        for row in rows where selected.contains(row.id) {
            switch row.id {
            case "nickname": next.nickname = row.after
            case "persona": next.persona = row.after
            case "tone": next.tone = row.after
            default:
                guard let item = row.preset else { throw PaError.mismatch }
                if let index = next.presets.firstIndex(where:{ $0.id == item.id }) { next.presets[index] = item }
                else { next.presets.append(item) }
            }
        }
        guard next.presets.count <= 40 else { throw PaError.invalid("导入后将超过 40 套预设，请减少选择") }
        draft = next
    }
}

enum DotParameters {
    static let numbers: [(key:String,title:String,min:Double,max:Double,integer:Bool)] = [
        ("temperature","采样温度",0,2,false),("top_p","核采样",0,1,false),
        ("max_output_tokens","输出令牌上限",1,1_000_000,true),
        ("max_completion_tokens","Chat 令牌上限",1,1_000_000,true),
        ("max_tool_calls","工具调用上限",1,1000,true),
        ("frequency_penalty","频率惩罚",-2,2,false),("presence_penalty","存在惩罚",-2,2,false),
        ("seed","随机种子",0,2_147_483_647,true),("top_logprobs","候选概率数量",0,20,true)
    ]
    static let options: [(key:String,title:String,values:[String])] = [
        ("verbosity","输出详略",["low","medium","high"]),("tool_choice","工具选择",["none","auto","required"]),
        ("reasoning_summary","推理摘要",["auto","concise","detailed"]),
        ("reasoning_effort","推理强度",["none","minimal","low","medium","high","xhigh"]),
        ("truncation","自动截断",["auto","disabled"]),("parallel_tool_calls","并行工具调用",["true","false"]),
        ("logprobs","返回令牌概率",["true","false"]),("stream","流式输出",["true","false"]),
        ("service_tier","服务档位",["auto","default","flex","priority"])
    ]
    static let objects = ["text","reasoning","response_format"]
    static func display(_ params:[String:PetiteValue]) -> [String:String] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys,.withoutEscapingSlashes]
        return params.mapValues { value in
            if case .string(let s) = value { return s }
            return (try? encoder.encode(value)).map { String(decoding:$0,as:UTF8.self) } ?? ""
        }
    }
    static func updated(_ input: [String:String], original:[String:PetiteValue]) throws -> [String:PetiteValue] {
        let baseline = display(original)
        var result = original
        for (key,raw) in input where raw != baseline[key] {
            let value = raw.trimmingCharacters(in:.whitespacesAndNewlines)
            if value.isEmpty { result[key] = nil; continue }
            if let item = numbers.first(where:{ $0.key == key }) {
                guard let n = Double(value.replacingOccurrences(of:",",with:".")), n.isFinite, n >= item.min,
                      n <= item.max, !item.integer || n.rounded() == n else { throw PaError.invalid("请核对「\(item.title)」的数值范围") }
                result[key] = .number(n)
            } else if let item = options.first(where:{ $0.key == key }) {
                guard item.values.contains(value) else { throw PaError.invalid("请核对「\(item.title)」") }
                result[key] = Bool(value).map(PetiteValue.bool) ?? .string(value)
            } else if key == "stop" {
                result[key] = .string(raw)
            } else if objects.contains(key), let object = try? JSONDecoder().decode([String:PetiteValue].self,from:Data(value.utf8)) {
                result[key] = .object(object)
            } else { throw PaError.invalid("请核对 \(key) 的 JSON 对象格式") }
        }
        return result
    }
}
