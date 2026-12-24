import Foundation
import Observation

func dotID(_ value: String) throws -> String {
    guard (1...128).contains(value.utf8.count),
          value.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 })
    else { throw PaError.mismatch }
    return value
}

struct DotProfile: Decodable {
    struct Preset: Decodable, Identifiable {
        let id, name: String
        let model, effort: String?
    }
    let revision: Int
    let monthly_micros, task_micros: Int
    var concurrency: Int? = nil
    let provider, model, effort, preset, manual_model, manual_effort: String
    let presets: [Preset]
    var caption: String {
        let selected = presets.first { $0.id == preset }
        let current = [manual_model, selected?.model ?? "", model].first { !$0.isEmpty } ?? model
        return "\(selected?.name ?? "预设") · \(current)"
    }
}
struct DotChoices: Encodable {
    let revision: Int
    var preset, manual_model, manual_effort: String
    init(_ p: DotProfile) {
        revision = p.revision
        preset = p.preset
        manual_model = p.manual_model
        manual_effort = p.manual_effort
    }
    mutating func selectPreset(_ id: String) {
        guard id != preset else { return }
        preset = id
        manual_model = ""
        manual_effort = ""
    }
    func inherited(_ profile: DotProfile) -> String {
        guard let value = profile.presets.first(where:{ $0.id == preset })?.model, !value.isEmpty
        else { return profile.model }
        return value
    }
    func resolved(_ profile: DotProfile) -> String {
        manual_model.isEmpty ? inherited(profile) : manual_model
    }
}
struct DotModels: Decodable {
    struct Pricing: Decodable {
        let input, output, cached_input: Int?
        var caption: String {
            var values: [String] = []
            if let input, input >= 0 { values.append("输入 $" + DotBudget.display(input)) }
            if let cached_input, cached_input >= 0 { values.append("缓存输入 $" + DotBudget.display(cached_input)) }
            if let output, output >= 0 { values.append("输出 $" + DotBudget.display(output)) }
            return values.joined(separator:" · ")
        }
    }
    struct Model: Decodable, Identifiable {
        let id, provider: String
        let available: Bool?
        let reason: String?
        let pricing: Pricing?
        var selectable: Bool {
            // Older PaCore versions supplied only their approved, priced IDs.
            guard let available else { return true }
            return available && (pricing?.input ?? -1) >= 0 && (pricing?.output ?? -1) >= 0
        }
        var restriction: String? {
            if selectable { return nil }
            if let reason, !reason.isEmpty { return reason }
            return available == false ? "暂未适配" : "缺少完整价格"
        }
    }
    struct Source: Decodable {
        let provider, status: String
        let updated_at: Int?
        var label: String {
            switch status {
            case "live": return "已同步"
            case "cached": return "上次同步"
            case "stale": return "目录已过期"
            case "unconfigured": return "未配置密钥"
            case "error": return "同步失败"
            default: return "待更新"
            }
        }
    }
    let models: [Model]
    let sources: [Source]?
    let configured: [String]?
    func rows(_ provider:String, filter: String = "") -> [Model] {
        let term = filter.trimmingCharacters(in:.whitespacesAndNewlines)
        return models.filter {
            $0.provider == provider && (term.isEmpty || $0.id.localizedCaseInsensitiveContains(term))
        }
    }
    func row(_ provider: String, id: String) -> Model? {
        models.first { $0.provider == provider && $0.id == id }
    }
}
struct DotUsage: Decodable {
    let spent_micros, reserved_micros, monthly_micros, running, queued, concurrency: Int
    var available: Int {
        max(0, max(0, max(0, monthly_micros) - max(0, spent_micros)) - max(0, reserved_micros))
    }
}
struct DotBudget: Encodable, Equatable {
    let revision, monthly_micros, task_micros: Int
    var concurrency: Int? = nil
    // Use integer arithmetic. Reject grouping, signs, exponents and extra precision.
    static func parse(_ text: String, separator: String = Locale.current.decimalSeparator ?? ".") -> Int? {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...14).contains(value.utf8.count) else { return nil }
        if separator != "." && !separator.isEmpty {
            value = value.replacingOccurrences(of: separator, with: ".")
        }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), !parts[0].isEmpty,
              parts.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }),
              let dollars = Int(parts[0]), dollars <= 1_000_000 else { return nil }
        let fraction = parts.count == 2 ? String(parts[1]) : "0"
        guard (1...6).contains(fraction.count),
              let micros = Int(fraction + String(repeating: "0", count: 6 - fraction.count)) else { return nil }
        let total = dollars * 1_000_000 + micros
        return total <= 1_000_000_000_000 ? total : nil
    }
    static func display(_ micros: Int) -> String {
        var fraction = String(format:"%06d", micros % 1_000_000)
        while fraction.last == "0" { fraction.removeLast() }
        return String(micros / 1_000_000) + (fraction.isEmpty ? "" : (Locale.current.decimalSeparator ?? ".") + fraction)
    }
}
struct DotSchedule: Decodable, Identifiable {
    let id, text, timezone: String
    let next_at, interval_seconds: Int
    let enabled: Bool
}
struct DotProject: Decodable, Identifiable {
    let id, name, mode: String
    let share_summary: Bool
    var revision: Int? = nil
    var provider: String? = nil
    var device_id: String? = nil
    var caption: String {
        let policy = mode == "manual" ? "逐次审批" : mode == "auto" ? "自动审批" : "不审批"
        return name + " · " + policy + (share_summary ? " · 分享摘要" : "")
    }
}
struct DotArtifact: Decodable, Identifiable {
    let id, name: String
    let size: Int
    var previewable: Bool { name.lowercased().hasSuffix(".jpg") && (1...2_000_000).contains(size) }
}
struct DotApproval: Decodable { let id, summary: String }
struct DotReference: Encodable, Equatable {
    let name, text: String

    init(name: String, data: Data) throws {
        guard name.utf8.count <= 180, Paths.safeName(name), !name.hasPrefix("."),
              name == name.trimmingCharacters(in:.whitespacesAndNewlines),
              [".txt",".md",".csv"].contains(where:{ name.lowercased().hasSuffix($0) }) else {
            throw PaError.invalid("请选择文件名不超过 180 字节的 .txt、.md 或 .csv 文件")
        }
        guard data.count <= 32_000 else { throw PaError.invalid("参考资料不能超过 32,000 字节") }
        let bytes = data.starts(with:[239,187,191]) ? data.dropFirst(3) : data
        guard let text = String(data:bytes,encoding:.utf8), !text.contains("\0"),
              !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else {
            throw PaError.invalid("请选择非空的 UTF-8 文本文件")
        }
        self.name = name
        self.text = text
    }

    static func load(_ url: URL) async throws -> DotReference {
        var result: DotReference?
        try Paths.walk(url) { name,file,size in
            guard let file else { throw PaError.noAccess }
            guard size <= 32_000 else { throw PaError.invalid("参考资料不能超过 32,000 字节") }
            var data = Data()
            while data.count < size, let part = try file.read(upToCount:size - data.count), !part.isEmpty {
                data.append(part)
            }
            guard data.count == size else { throw PaError.noAccess }
            result = try DotReference(name:name,data:data)
        }
        guard let result else { throw PaError.noAccess }
        return result
    }
}
struct DotTask: Decodable, Identifiable {
    struct Child: Decodable, Identifiable {
        let id, status, result: String
    }
    let id, status, result: String
    let artifacts: [DotArtifact]
    let updated_at: Int?
    let approval: DotApproval?
    let reference_name: String?
    var decision_id: String? = nil
    var decision_notice: Bool? = nil
    var decision_kind: String? = nil
    var can_approve: Bool? = nil
    var approval_followup: Int? = nil
    var lane: String? = nil
    var statusText: String {
        if needsCostReview { return "等待费用确认" }
        if !finished && children.contains(where:{ Self.needsCostReview(status:$0.status,result:$0.result) }) {
            return "子代理等待费用确认"
        }
        return lane == "foreground" && status == "running" ? "正在回复" : Self.label(status)
    }
    let children: [Child]
    var finished: Bool { ["done","cancelled","failed","partial","uncertain"].contains(status) }
    static func label(_ status: String) -> String {
        switch status {
        case "queued": return "后台待处理"
        case "offered": return "等待电脑接收"
        case "accepted": return "电脑已接收"
        case "answered": return "已答复"
        case "waiting_answer": return "等你决定"
        case "pc_active": return "电脑处理中"
        case "cancel_requested": return "正在取消"
        case "expired": return "已过期"
        case "running": return "执行中"
        case "executing": return "电脑执行中"
        case "waiting_children": return "等待子代理"
        case "waiting_approval": return "等待审批"
        case "waiting_device": return "等待设备"
        case "paused": return "已暂停"
        case "uncertain": return "执行结果待核实"
        case "done": return "已完成"
        case "cancelled": return "已取消"
        case "partial": return "部分完成"
        case "failed": return "执行失败"
        default: return "状态未知"
        }
    }
}
struct DotMessage: Decodable, Identifiable {
    let id, created_at: Int
    let task_id, role, content: String
    var task: DotTask
    var thread_id: String? = nil
}
struct DotPost: Encodable {
    var quote_id: Int? = nil
    var reply_to: String? = nil
    var approval_anchor: Int? = nil
    var context: [String:String]? = nil
    let client_id, text: String
    let task_id, project_id: String?
    let reference: DotReference?
    let gmail_binding_id: String?
    var thread_id: String? = nil
}

extension API {
    private func dotPatch<P: Encodable, T: Decodable>(_ path: String, _ payload: P) async throws -> T {
        try await call("PATCH", "/padot/" + path, JSONEncoder().encode(payload))
    }
    func dotProfile() async throws -> DotProfile { try await call("GET","/padot/profile") }
    func dotModels(refresh: Bool = false) async throws -> DotModels {
        try await call("GET",refresh ? "/padot/models?refresh=1" : "/padot/models")
    }
    func dotUsage() async throws -> DotUsage { try await call("GET","/padot/usage") }
    func dotSave(_ value: DotChoices) async throws -> DotProfile { try await dotPatch("profile", value) }
    func dotSaveBudget(_ value: DotBudget) async throws -> DotProfile { try await dotPatch("profile", value) }

    func dotArtifact(_ item: DotArtifact) async throws -> Data {
        struct File: Decodable { let name, data: String }
        let file: File = try await call("GET","/padot/artifacts/\(dotID(item.id))")
        guard file.name == item.name, item.size > 0 else { throw PaError.mismatch }
        return try Wire.b64(file.data, length:item.size)
    }
    private func dotDelete(_ collection: String, _ id: String) async throws {
        let reply: ActionOK = try await call("DELETE","/padot/\(collection)/\(dotID(id))")
        guard reply.ok else { throw PaError.mismatch }
    }
    func dotRemove(_ item: DotArtifact) async throws { try await dotDelete("artifacts",item.id) }
    func dotRemove(_ item: DotSchedule) async throws { try await dotDelete("schedules",item.id) }
    func dotDecide(_ id: String, allow: Bool) async throws {
        try await action("/padot/approvals/\(dotID(id))/decision", ["allow":allow])
    }
    func dotRun(_ id: String, resume: Bool) async throws {
        try await action("/padot/tasks/\(dotID(id))/" + (resume ? "resume" : "cancel"), [String:String]())
    }
    func dotSchedules() async throws -> [DotSchedule] {
        struct List: Decodable { let schedules: [DotSchedule] }
        let list: List = try await call("GET","/padot/schedules")
        return list.schedules
    }
    func dotSchedule(text: String, at: Int, interval: Int, project: String? = nil) async throws {
        struct New: Encodable {
            let text, timezone: String
            let next_at, interval_seconds: Int
            let project_id: String?
        }
        let task = text.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !task.isEmpty, at > Wire.now, interval == 0 || interval >= 300 else {
            throw PaError.invalid("请填写任务和未来时间，重复间隔至少 5 分钟")
        }
        guard task.utf8.count <= 16000 else { throw PaError.invalid("任务内容超过 16000 字节，请分段发送") }
        struct Created: Decodable { let id: String }
        let created: Created = try await post("/padot/schedules", New(text:task,timezone:TimeZone.current.identifier,
                                                                   next_at:at,interval_seconds:interval,
                                                                   project_id:try project.map(dotID)))
        _ = try dotID(created.id)
    }
    func dotChange(_ id: String, enabled: Bool, at: Int? = nil) async throws {
        struct Change: Encodable { let enabled: Bool; let next_at: Int? }
        if let at, at <= Wire.now { throw PaError.invalid("请选择未来时间") }
        let reply: ActionOK = try await dotPatch("schedules/\(dotID(id))", Change(enabled:enabled,next_at:at))
        guard reply.ok else { throw PaError.mismatch }
    }
}

// A separate account timeline. No friend selection, receipts, history sync or signaling.
@MainActor @Observable
final class DotSession {
    var suiteContext = ["app":"padesk"]
    private struct Page: Decodable { let messages: [DotMessage]; let more: Bool; let thread_id: String? }
    private struct Changes: Decodable {
        struct Change: Decodable { let task_id, status: String }
        let cursor: Int
        let events: [Change]
    }
    let api: API
    private(set) var messages: [DotMessage] = [] {
        didSet { index = DotRoomIndex(messages) }
    }
    private(set) var index = DotRoomIndex([])
    private(set) var more = false
    private(set) var loaded = false
    private(set) var sending = false
    private(set) var loading = false
    private(set) var profile: DotProfile?
    private(set) var projects: [DotProject] = []
    private(set) var notice: String?
    struct Pending: Identifiable {
        let post: DotPost
        var id: String { post.client_id }
        var sending = false
        var failed = false
        var stale = false
    }
    private var pending: [Pending] = []
    var currentPosts: [Pending] { pending.filter { ($0.post.thread_id ?? "default") == threadID } }
    var plainTurn: Bool { reference == nil && !mailStaged && reply == nil && project == nil }
    var pollMilliseconds: Int {
        if notice != nil { return 8000 }
        if messages.contains(where:{ $0.task.lane == "foreground" && $0.task.status == "running" }) { return 360 }
        return messages.contains(where:{ !$0.task.finished }) ? 1100 : 2500
    }
    private var typedFor: DotApprovalTarget?
    var text = "" { didSet { typedFor = nil } }
    var reply: DotMessage? { didSet { typedFor = nil } }
    var project: DotProject? { didSet { typedFor = nil } }
    var reference: DotReference? { didSet { typedFor = nil; retry = nil; mailStaged = false; mailBinding = nil } }

    // A restored draft, re-edited request or result inserted by code cannot
    // acquire the approval that happens to be on screen later.
    func edit(_ input: String, visibleApproval: DotApprovalTarget?) {
        let started = text.isEmpty ? visibleApproval : typedFor
        text = input
        if !input.isEmpty, started == currentApproval { typedFor = started }
    }

    func releaseApproval() { typedFor = nil }

    var currentApproval: DotApprovalTarget? {
        guard active, !currentThread.archived, reply == nil, project == nil, reference == nil,
              !mailStaged, notice == nil else { return nil }
        guard let target = index.approval,
              !pending.contains(where:{ $0.post.approval_anchor == target.id && !$0.stale }) else { return nil }
        return target
    }

    func approvalAnchor(visible: DotApprovalTarget?) -> Int? {
        guard let typedFor, typedFor == visible, typedFor == currentApproval else { return nil }
        return typedFor.id
    }
    private var mailBinding: String?
    private(set) var mailStaged = false
    private(set) var active = true
    private let owner = UUID()
    private var cursor = 0
    private var retry: DotPost?
    private var requested = false
    private struct Draft {
        let text: String
        let reply: DotMessage?
        let project: DotProject?
        var reference: DotReference?
        var mail: Bool
        var binding: String?
        var retry: DotPost?
    }
    private var drafts: [String:Draft] = [:]
    private(set) var threads: [DotThread] = [.main]
    private(set) var threadID = "default"
    private(set) var roomID = UUID()
    private var threadRequest = UUID()
    private var creation: (title:String,id:String)?
    private let threadStorageKey: String?
    private(set) var legacyThreads = false
    var currentThread: DotThread { threads.first { $0.id == threadID } ?? .main }

    init(api: API, storageKey: String? = nil) {
        self.api = api
        self.threadStorageKey = storageKey
        if let key = storageKey,
           let saved = UserDefaults.standard.string(forKey: key),
           (try? Wire.checked(saved)) != nil {
            self.threadID = saved
        }
    }

    private func activate(_ id: String) {
        guard id != threadID, active, !sending else { return }
        if !text.isEmpty || reply != nil || project != nil || reference != nil || retry != nil {
            drafts[threadID] = Draft(text:text,reply:reply,project:project,reference:reference,
                                     mail:mailStaged,binding:mailBinding,retry:retry)
        }
        let saved = drafts.removeValue(forKey:id)
        threadID = id
        if let key = threadStorageKey {
            UserDefaults.standard.set(id, forKey: key)
        }
        roomID = UUID()
        messages = []
        loaded = false
        more = false
        notice = nil
        reply = saved?.reply
        text = saved?.text ?? ""
        project = saved?.project.flatMap { p in projects.first { $0.id == p.id } }
        reference = saved?.reference
        mailBinding = saved?.binding
        mailStaged = saved?.mail ?? false
        retry = saved?.retry
        loading = false
        requested = false
    }
    func selectThread(_ id: String) async throws {
        guard active, !sending, threads.contains(where:{ $0.id == id && !$0.archived }) else {
            throw PaError.invalid("发送期间无法切换，已归档会话请先恢复")
        }
        activate(id)
        await refresh()
    }
    func reloadThreads() async throws {
        let ticket = UUID()
        threadRequest = ticket
        let list: [DotThread]
        do { list = try await api.dotThreads() }
        catch PaError.api(404,_) {
            if threadRequest == ticket {
                legacyThreads = true
                if threadID != "default" {
                    activate("default")
                    await refresh()
                }
            }
            return
        }
        guard active, ticket == threadRequest else { return }
        legacyThreads = false
        threads = list
        if !sending && !list.contains(where:{ $0.id == threadID && !$0.archived }) {
            activate("default")
            await refresh()
        }
    }
    func createThread(_ input: String) async throws {
        guard active, !sending else { throw PaError.noAccess }
        let title = try DotThread.clean(input)
        if creation?.title != title { creation = (title,Wire.id()) }
        guard let creation else { throw PaError.mismatch }
        let row = try await api.dotCreateThread(title:title,request:creation.id)
        guard active else { throw CancellationError() }
        self.creation = nil
        threadRequest = UUID()
        threads.removeAll { $0.id == row.id }
        threads.insert(row,at:0)
        try await selectThread(row.id)
    }
    func changeThread(_ row: DotThread,title: String? = nil,archived: Bool? = nil) async throws {
        guard active, !sending else { throw PaError.noAccess }
        let changed = try await api.dotChangeThread(row,title:title,archived:archived)
        guard active else { throw CancellationError() }
        threadRequest = UUID()
        threads = threads.map { $0.id == changed.id && $0.revision <= changed.revision ? changed : $0 }
        if changed.id == threadID && changed.archived { try await selectThread("default") }
    }

    var mailDraft: DotMailDraft? {
        guard active, !sending, retry == nil, reference == nil, reply == nil, project == nil else { return nil }
        return DotMailDraft(owner:owner,thread:roomID,text:text,reply:reply?.id,project:project?.id)
    }
    func invalidate() {
        active = false
        roomID = UUID()
        drafts.removeAll()
        pending.removeAll()
        messages = []
        reference = nil
        text = ""
        reply = nil
        project = nil
    }
    func clearMail() {
        if mailStaged { reference = nil }
        for id in Array(drafts.keys) where drafts[id]?.mail == true {
            drafts[id]?.reference = nil
            drafts[id]?.binding = nil
            drafts[id]?.mail = false
            drafts[id]?.retry = nil
        }
    }
    func currentMail(_ status: DotMailStatus) -> Bool {
        !mailStaged || (status.usable && status.binding_id == mailBinding)
    }
    func stageMail(_ preview: DotMailPreview, draft: DotMailDraft) async throws {
        let busy = PaError.invalid("草稿已更改或存在待发资料，请处理后重新选择")
        guard mailDraft == draft else { throw busy }
        let status = try await api.gmailStatus()
        guard mailDraft == draft else { throw busy }
        guard status.usable, status.binding_id == preview.bindingID else { throw PaError.api(409,"gmail") }
        reference = preview.reference
        mailStaged = true
        mailBinding = preview.bindingID
    }

    // Copy only the user's text to a fresh draft. Never replay metadata, files or a failed post.
    func reedit(_ task: String) throws {
        guard !sending, retry == nil, text.isEmpty, reply == nil, project == nil, reference == nil else {
            throw PaError.invalid("请先处理输入框中的草稿或附件")
        }
        guard let prompt = index.prompts[task] else { throw PaError.invalid("这项任务已更新，请刷新后查看") }
        text = prompt
    }

    // Capture an immutable request synchronously on tap. A slow HTTP receipt
    // must not block another turn or clear its draft after a thread switch.
    func beginPlain(visibleApproval: DotApprovalTarget?) throws -> String {
        let body = text.trimmingCharacters(in:.whitespacesAndNewlines)
        guard active, !sending, plainTurn, currentThread.id == threadID, !currentThread.archived,
              !body.isEmpty else { throw PaError.invalid("请核对当前会话和待发内容") }
        guard body.utf8.count <= 16000 else { throw PaError.invalid("任务内容超过 16000 字节，请分段发送") }
        let post = DotPost(approval_anchor:approvalAnchor(visible:visibleApproval),context:suiteContext,
                           client_id:Wire.id(),text:body,task_id:nil,project_id:nil,reference:nil,
                           gmail_binding_id:nil,thread_id:threadID == "default" ? nil : threadID)
        pending.append(Pending(post:post))
        text = ""
        retry = nil
        return post.client_id
    }
    func dropPost(_ id: String) {
        pending.removeAll { $0.id == id && $0.failed && !$0.sending }
    }
    func deliverPost(_ id: String) async {
        struct Receipt: Decodable { let task_id:String }
        guard active, let index = pending.firstIndex(where:{ $0.id == id }),
              !pending[index].sending, !pending[index].stale else { return }
        let post = pending[index].post
        pending[index].sending = true
        pending[index].failed = false
        do {
            let result: Receipt = try await api.post("/padot/messages",post)
            _ = try dotID(result.task_id)
            pending.removeAll { $0.id == id }
        } catch {
            guard active, let i = pending.firstIndex(where:{ $0.id == id }) else { return }
            pending[i].sending = false
            pending[i].failed = true
            if case PaError.api(let status,_) = error, post.approval_anchor != nil, status == 409 || status == 404 {
                pending[i].stale = true
            } else { return }
        }
        if active && (post.thread_id ?? "default") == threadID { await refresh() }
    }

    func submit(visibleApproval: DotApprovalTarget? = nil) async throws {
        struct Reply: Decodable { let task_id: String }
        let body = text.trimmingCharacters(in:.whitespacesAndNewlines)
        guard active, !sending, !body.isEmpty else { return }
        guard body.utf8.count <= 16000 else { throw PaError.invalid("任务内容超过 16000 字节，请分段发送") }
        guard currentThread.id == threadID, !currentThread.archived else {
            throw PaError.invalid("请先恢复会话")
        }
        sending = true
        defer {
            sending = false
            if active && (currentThread.id != threadID || currentThread.archived) {
                activate("default")
                Task { await refresh() }
            }
        }
        let task = try reply.map { try dotID($0.task_id) }
        let projectID = try task == nil ? project.map { try dotID($0.id) } : nil
        if mailStaged {
            guard task == nil, projectID == nil else { throw PaError.invalid("邮件仅可用于独立的新任务") }
            let selected = reference
            let status = try await api.gmailStatus()
            guard currentMail(status) else {
                clearMail()
                throw PaError.invalid("Gmail 授权已变更，任务未发送，请重新选择邮件")
            }
            guard active, mailStaged, reference == selected, reply?.task_id == task, project?.id == projectID,
                  text.trimmingCharacters(in:.whitespacesAndNewlines) == body else {
                throw PaError.invalid("草稿已更改，任务未发送")
            }
        }
        let decision = reply?.replyDecision
        if decision != nil && reference != nil { throw PaError.invalid("请先移除参考资料再答复待办") }
        let anchor = approvalAnchor(visible:visibleApproval)
        let quote = decision == nil ? reply?.id : nil
        if retry?.text != body || retry?.quote_id != quote || retry?.reply_to != decision ||
            retry?.approval_anchor != anchor || retry?.context != suiteContext || retry?.project_id != projectID {
            retry = DotPost(quote_id:quote,reply_to:decision,approval_anchor:anchor,context:suiteContext,
                            client_id:Wire.id(),text:body,task_id:nil,project_id:projectID,reference:reference,
                            gmail_binding_id:mailStaged ? mailBinding : nil,
                            thread_id:threadID == "default" ? nil : threadID)
        }
        guard let post = retry else { return }
        let replyID: Reply
        do { replyID = try await api.post("/padot/messages", post) }
        catch PaError.api(let status,_) where (status == 409 || status == 404) && (anchor != nil || decision != nil) {
            retry = nil
            typedFor = nil
            reply = nil
            await refresh()
            throw PaError.invalid("待办已变化，请核对最新通知后重新答复")
        }
        catch PaError.api(409,_) where mailStaged {
            clearMail()
            throw PaError.invalid("授权或任务状态已变更，请刷新并重新选择邮件")
        }
        _ = try dotID(replyID.task_id)
        reference = nil
        if text.trimmingCharacters(in:.whitespacesAndNewlines) == body && reply?.task_id == task && project?.id == projectID {
            text = ""
            reply = nil
            project = nil
        }
        await refresh()
    }

    func save(_ value: DotChoices) async throws {
        let updated = try await api.dotSave(value)
        adopt(updated)
    }
    func saveThread(model: String, effort: String, childModel: String, childEffort: String) async throws {
        let updated = try await api.dotConfigureThread(currentThread,model:model,effort:effort,childModel:childModel,childEffort:childEffort)
        threads = threads.map { $0.id == updated.id && $0.revision <= updated.revision ? updated : $0 }
    }
    func reloadProjects() async throws {
        guard active else { throw CancellationError() }
        let values = try await api.dotProjects()
        guard active else { throw CancellationError() }
        projects = values
        if let project {
            self.project = values.first { $0.id == project.id }
        }
    }
    private func adopt(_ p: DotProfile) {
        if p.revision >= (profile?.revision ?? 0) { profile = p }
    }
    func reloadBudgetProfile() async throws {
        guard active else { throw CancellationError() }
        let p = try await api.dotProfile()
        guard active else { throw CancellationError() }
        adopt(p)
    }
    private func page(before: Int? = nil) async throws -> Page {
        let requestedRoom = roomID
        let suffix = threadID == "default" ? "" : "&thread_id=" + (try Wire.checked(threadID))
        let path = "/padot/messages?limit=40" + suffix + (before.map { "&before=\($0)" } ?? "")
        let p: Page = try await api.call("GET",path)
        guard requestedRoom == roomID else { throw CancellationError() }
        guard (p.thread_id ?? "default") == threadID else { throw PaError.mismatch }
        var previous = 0
        for m in p.messages {
            guard (m.thread_id ?? "default") == threadID, m.id > previous, m.id < (before ?? .max), m.task_id == m.task.id,
                  m.role == "user" || m.role == "assistant" else { throw PaError.mismatch }
            previous = m.id
        }
        guard !p.more || !p.messages.isEmpty else { throw PaError.mismatch }
        return p
    }
    func refresh(force: Bool = true, earlier: Bool = false) async {
        guard active else { return }
        guard !loading else { requested = requested || force; return }
        let generation = roomID
        loading = true
        defer { if generation == roomID { loading = false } }
        do {
            if earlier, more, let first = messages.first?.id {
                let p = try await page(before:first)
                messages.insert(contentsOf:p.messages, at:0)
                more = p.more
            } else {
                try await update(force:force || !loaded || notice != nil)
            }
            while requested && generation == roomID {
                requested = false
                try await update(force:true)
            }
            if generation == roomID { notice = nil }
        } catch {
            if !Task.isCancelled && generation == roomID { notice = error.localizedDescription }
        }
    }
    private func update(force: Bool) async throws {
        let generation = roomID
        let changes: Changes = try await api.call("GET","/padot/events?after=\(cursor)")
        guard generation == roomID else { throw CancellationError() }
        if force || changes.events.contains(where:{ $0.status == "threads" }) {
            try await reloadThreads()
        }
        guard generation == roomID else { throw CancellationError() }
        if force || changes.events.contains(where: { $0.status == "projects" }) {
            try await reloadProjects()
        }
        if force || changes.events.contains(where: { $0.status == "profile" }) {
            adopt(try await api.dotProfile())
        }
        let changed = Set(changes.events.map(\.task_id).filter { !$0.isEmpty })
        guard generation == roomID else { throw CancellationError() }
        if force || !changed.isEmpty {
            var p = try await page()
            var latest = p.messages
            while let last = messages.last, p.more, let first = latest.first, first.id > last.id {
                p = try await page(before:first.id)
                latest.insert(contentsOf:p.messages,at:0)
            }
            var tasks = Dictionary(latest.map { ($0.task_id,$0.task) }, uniquingKeysWith:{ _, new in new })
            var retained = Array(messages.prefix { $0.id < (latest.first?.id ?? 0) })
            for i in retained.indices {
                let task = retained[i].task
                if let current = tasks[task.id] { retained[i].task = current; continue }
                guard changed.contains(task.id) || (!task.finished &&
                      (force || task.children.contains { changed.contains($0.id) })) else { continue }
                let current: DotTask = try await api.call("GET","/padot/tasks/\(dotID(task.id))")
                guard current.id == task.id else { throw PaError.mismatch }
                tasks[task.id] = current
                retained[i].task = current
            }
            guard generation == roomID else { throw CancellationError() }
            if retained.isEmpty { more = p.more }
            messages = retained + latest
            loaded = true
        }
        cursor = changes.cursor
    }
}
