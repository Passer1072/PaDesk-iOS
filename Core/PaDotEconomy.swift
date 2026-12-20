import Foundation
import Observation

extension DotTask {
    static func needsCostReview(status: String, result: String) -> Bool {
        status == "paused" && result.hasPrefix("等待费用确认")
    }
    var needsCostReview: Bool { Self.needsCostReview(status:status,result:result) }
}

/// All amounts stay in integer microdollars. Toggles must be JSON booleans, never 0/1.
enum DotSetting: Codable, Equatable {
    case number(Int), flag(Bool)
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let flag = try? c.decode(Bool.self) { self = .flag(flag) }
        else { self = .number(try c.decode(Int.self)) }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .number(let n): try c.encode(n)
        case .flag(let flag): try c.encode(flag)
        }
    }
}

struct DotEconomy: Decodable {
    struct Field: Decodable, Identifiable, Equatable {
        enum Kind: String, Decodable { case usd, int, bool }
        enum CodingKeys: String, CodingKey { case key,label,group,kind,min,max,initial = "default",help }
        let key, label, group: String
        let kind: Kind
        let min, max: Int
        let initial: DotSetting
        let help: String
        var id: String { key }
        func value(_ raw: String) -> DotSetting? {
            let text = raw.trimmingCharacters(in:.whitespacesAndNewlines)
            if kind == .bool {
                if text == "1" { return .flag(true) }
                if text == "0" { return .flag(false) }
                return nil
            }
            let n: Int?
            if kind == .usd { n = DotBudget.parse(text) }
            else {
                let digits = text.first == "-" && min < 0 ? text.dropFirst() : text[...]
                guard !digits.isEmpty, digits.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
                n = Int(text)
            }
            guard let n, min <= n, n <= max else { return nil }
            return .number(n)
        }
        func raw(_ item: DotSetting) -> String {
            switch item {
            case .flag(let v): return v ? "1" : "0"
            case .number(let n): return kind == .usd ? DotBudget.display(n) : String(n)
            }
        }
        func display(_ item: DotSetting) -> String {
            if case .flag(let v) = item { return v ? "开启" : "关闭" }
            return (kind == .usd ? "$" : "") + raw(item)
        }
        var rangeText: String { display(.number(min)) + " 至 " + display(.number(max)) }
        var guidance: String {
            let limits = kind == .bool ? "" : "\n范围 " + rangeText + (kind == .usd ? "，美元最多 6 位小数" : "，仅限整数")
            return help + limits + "\n默认值 " + display(initial)
        }
    }
    struct Usage: Decodable {
        let spent_micros, reserved_micros, today_micros, saved_micros: Int
        let calls, measured_calls, input_tokens, output_tokens, cached_tokens, write_tokens: Int
        var hitRate: Double? { input_tokens > 0 ? Double(cached_tokens) / Double(input_tokens) : nil }
    }
    struct Call: Decodable {
        let at: Int
        let model: String
        let spent_micros, input_tokens, output_tokens, cached_tokens, write_tokens, history_tokens, saved_micros: Int
    }
    struct Pending: Decodable, Identifiable, Equatable {
        let id, task_id, model: String
        let micros, expires: Int
        let reason: String
    }
    struct Change: Encodable, Equatable {
        let revision, profile_revision: Int
        let settings: [String:DotSetting]
    }
    let revision, profile_revision: Int
    let settings: [String:DotSetting]
    let fields: [Field]
    let usage: Usage
    let recent: [Call]
    let pending: [Pending]
    let semantic_ready: Bool

    func validate() throws {
        guard revision >= 0, profile_revision >= 0, !fields.isEmpty, fields.count <= 256,
              settings.count == fields.count, Set(fields.map(\.key)).count == fields.count,
              Set(pending.map(\.id)).count == pending.count else { throw PaError.mismatch }
        for f in fields {
            guard !f.key.isEmpty, !f.label.isEmpty, !f.group.isEmpty, f.min <= f.max,
                  f.kind != .usd || (f.min >= 0 && f.max <= 1_000_000_000_000),
                  f.kind != .bool || (f.min == 0 && f.max == 1),
                  let saved = settings[f.key], f.value(f.raw(saved)) == saved,
                  f.value(f.raw(f.initial)) == f.initial else { throw PaError.mismatch }
        }
        for p in pending {
            guard Wire.validID(p.id), Wire.validID(p.task_id), p.micros >= 0, !p.model.isEmpty else { throw PaError.mismatch }
        }
    }
    var groups: [String] {
        var seen: Set<String> = []
        return fields.map(\.group).filter { seen.insert($0).inserted }
    }
    var inputs: [String:String] {
        var values = [String:String]()
        for f in fields { if let v = settings[f.key] { values[f.key] = f.raw(v) } }
        return values
    }
    var available: Int? {
        guard case .number(let n) = settings["monthly_micros"] else { return nil }
        return max(0, max(0, max(0, n) - max(0,usage.spent_micros)) - max(0, usage.reserved_micros))
    }
    func change(_ inputs: [String:String]) throws -> Change {
        var updates = [String:DotSetting]()
        for f in fields {
            guard let raw = inputs[f.key], let value = f.value(raw) else {
                throw PaError.invalid("请检查「\(f.label)」的取值")
            }
            updates[f.key] = value
        }
        guard updates.count == inputs.count else { throw PaError.mismatch }
        let breaks: [Int] = (0..<4).compactMap { i in
            if case .number(let gap) = updates["gap\(i)"] { return gap }
            return nil
        }
        if breaks.count == 4 && !zip(breaks,breaks.dropFirst()).allSatisfy({ $0 < $1 }) {
            throw PaError.invalid("四个间隔必须从小到大排列，不能相等")
        }
        return Change(revision:revision,profile_revision:profile_revision,settings:updates)
    }
    func sameSettings(as other: Self) -> Bool {
        revision == other.revision && profile_revision == other.profile_revision
            && fields == other.fields && settings == other.settings
    }
}

extension API {
    func dotEconomy(_ patch: DotEconomy.Change? = nil) async throws -> DotEconomy {
        let page: DotEconomy = try await call(patch == nil ? "GET" : "PATCH","/padot/economy",
                                               try patch.map { try JSONEncoder().encode($0) })
        try page.validate()
        return page
    }
    func dotReviewCost(_ item: DotEconomy.Pending, allow: Bool, current: DotEconomy) async throws {
        struct Decision: Encodable { let id: String; let allow: Bool }
        guard item.expires > Wire.now, current.pending.contains(item) else {
            throw PaError.invalid("此费用申请已变化或过期，请刷新核对")
        }
        let ok: ActionOK = try await post("/padot/economy/approve",Decision(id:try Wire.checked(item.id),allow:allow))
        guard ok.ok else { throw PaError.mismatch }
    }
}

/// Keep the editable snapshot separate from live totals. Refreshing while typing must not
/// overwrite edits, nor permit them to be saved against somebody else's revision.
@MainActor @Observable
final class DotMeter {
    private(set) var live: DotEconomy?
    private(set) var base: DotEconomy?
    private(set) var busy = false
    private(set) var conflict = false
    private(set) var issue: String?
    private(set) var legacy = false
    var draft = [String:String]()
    var dirty: Bool { base.map { draft != $0.inputs } ?? false }
    var problem: String? {
        guard let base else { return nil }
        do { _ = try base.change(draft); return nil }
        catch { return error.localizedDescription }
    }
    var proposal: DotEconomy.Change? {
        guard let base, !conflict, let change = try? base.change(draft),
              change.settings != base.settings else { return nil }
        return change
    }
    func acceptLatest() {
        guard let live else { return }
        base = live
        draft = live.inputs
        conflict = false
    }
    private func received(_ page: DotEconomy, reset: Bool) {
        live = page
        legacy = false
        if reset || !dirty { acceptLatest() }
        else if base?.sameSettings(as:page) != true { conflict = true }
    }
    func load(_ session: DotSession) async {
        guard !busy, session.active else { return }
        busy = true
        defer { busy = false }
        do {
            let page = try await session.api.dotEconomy()
            guard session.active, !Task.isCancelled else { return }
            received(page,reset:false)
            issue = nil
        } catch PaError.api(404,_) {
            legacy = true
            issue = "请更新 PaCore 后查看 Token 明细和费用审批。"
        } catch { if !Task.isCancelled { issue = error.localizedDescription } }
    }
    func save(_ patch: DotEconomy.Change, session: DotSession) async {
        guard session.active, !busy, !legacy, proposal == patch else { return }
        busy = true
        defer { busy = false }
        do {
            let page = try await session.api.dotEconomy(patch)
            guard session.active else { return }
            received(page,reset:true)
            issue = nil
            do { try await session.reloadBudgetProfile() }
            catch { issue = "参数已保存，账号配置暂未刷新" }
        } catch PaError.api(409,_) {
            conflict = true
            do {
                let page = try await session.api.dotEconomy()
                guard session.active else { return }
                received(page,reset:false)
                issue = nil
            } catch { issue = "请刷新后重新核对，原输入已保留" }
        } catch { issue = error.localizedDescription }
    }
    func decide(_ item: DotEconomy.Pending, allow: Bool, session: DotSession) async {
        guard !busy, !legacy, let live, session.active else { return }
        busy = true
        defer { busy = false }
        var failure: String?
        do {
            try await session.api.dotReviewCost(item,allow:allow,current:live)
        } catch PaError.api(409,_) { failure = "申请已处理或超出硬上限，请核对费用" }
        catch PaError.api(404,_) { failure = "申请已失效，请核对待确认列表" }
        catch { failure = error.localizedDescription }
        guard session.active else { return }
        do {
            let page = try await session.api.dotEconomy()
            guard session.active else { return }
            received(page,reset:false)
            issue = failure
        } catch { issue = failure ?? "审批已提交，请刷新确认最新状态" }
        await session.refresh()
    }
}
