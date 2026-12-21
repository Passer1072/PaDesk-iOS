import SwiftUI
import Observation
import UserNotifications

struct PetiteWorkspace: Decodable {
    struct Thread: Identifiable, Decodable { let id, title: String }
    struct Project: Identifiable, Decodable { let id, name: String; let sessions: [Thread] }
    struct Computer: Identifiable, Decodable {
        let id, name, platform: String
        let online: Bool
        let api_inference_v1: Bool?
        let projects: [Project]
    }
    struct Job: Identifiable, Decodable {
        let id, device_id, project_id, session_id, text, status, result, question_id: String
        let temporary: Bool
        var pending: Bool { status == "waiting_answer" }
        var finished: Bool { ["failed","done","cancelled","expired","uncertain"].contains(status) }
    }
    struct Message: Identifiable, Decodable { let id: Int; let role, text: String }
    struct History: Decodable { let messages: [Message]; let more: Bool }
    struct Notice: Decodable, Identifiable {
        let id, thread_id, decision_id, text, kind: String
    }
    struct Inbox: Decodable { let pending: Int; let items: [Notice] }
    let revision: Int
    let settings: [String:PetiteValue]
    let computers: [Computer]
    let tasks: [Job]
}

@MainActor @Observable final class PetiteClient {
    typealias Workspace = PetiteWorkspace
    var state: Workspace?
    var inbox: Workspace.Inbox?
    var apiMode = false
    var showSettings = false
    private var noticeIds: Set<String>?
    var computer = ""
    var project = ""
    var session = ""
    var drafts: [String:String] = [:]
    var issue: String?
    var messages: [Workspace.Message] = []
    var more = false
    var requesting = false
    var openJob: String?
    private var revision = 0
    private var retries: [String:(String,String)] = [:]
    private var prior: [String:String] = [:]
    var pc: Workspace.Computer? { state?.computers.first { $0.id == computer } }
    var current: Workspace.Project? { pc?.projects.first { $0.id == project } }
    var key: String { [computer,project,session].joined(separator:" ") }
    var context: [String:String] {
        var info = ["app":"petite"]
        if !computer.isEmpty { info["device_id"] = computer }
        if !project.isEmpty { info["project_id"] = project }
        if !session.isEmpty { info["session_id"] = session }
        return info
    }
    var count: Int { inbox?.pending ?? state?.tasks.filter(\.pending).count ?? 0 }
    func choose(_ device: String, _ proj: String = "", _ thread: String = "") {
        revision += 1
        apiMode = false; computer = device; project = proj; session = thread
        messages = []; more = false; issue = nil
    }
    func refresh(_ api: API) async {
        do {
            let data: Workspace = try await api.call("GET","/suite/state")
            try Task.checkCancellation()
            let feed: Workspace.Inbox = try await api.call("GET","/suite/inbox")
            try Task.checkCancellation()
            if let seen = noticeIds, feed.items.contains(where:{ !seen.contains($0.id) && $0.kind == "agent" }) {
                let center = UNUserNotificationCenter.current()
                if await center.notificationSettings().authorizationStatus == .authorized {
                    let content = UNMutableNotificationContent()
                    content.title = "PaDot"; content.body = "有新的任务结果或待决定事项"
                    try? await center.add(UNNotificationRequest(identifier:"padot-work", content:content, trigger:nil))
                }
            }
            noticeIds = Set(feed.items.map(\.id))
            inbox = feed
            if pc?.api_inference_v1 != true { apiMode = false }
            if !prior.isEmpty {
                for job in data.tasks where prior[job.id] != job.status && (job.pending || job.finished) {
                    if prior[job.id] == nil && job.finished { continue }
                    let center = UNUserNotificationCenter.current()
                    if await center.notificationSettings().authorizationStatus == .authorized {
                        let content = UNMutableNotificationContent()
                        content.title = "PaDot"
                        content.body = job.pending ? "有一项操作需要你决定" : "一项电脑任务已有结果"
                        try? await center.add(UNNotificationRequest(identifier:"petite-" + job.id,content:content,trigger:nil))
                    }
                }
            }
            prior = Dictionary(data.tasks.map { ($0.id,$0.status) },uniquingKeysWith:{ _,new in new })
            state = data
            if pc == nil { choose(data.computers.first(where: \.online)?.id ?? data.computers.first?.id ?? "") }
            else if !project.isEmpty && current == nil { choose(computer) }
        } catch is CancellationError {} catch { if !Task.isCancelled { issue = error.localizedDescription } }
    }
    func history(_ api: API, earlier: Bool = false) async {
        guard !session.isEmpty else { return }
        revision += 1
        let version = revision, before = earlier ? (messages.first?.id ?? 0) : 0
        var url = URLComponents()
        url.path = "/suite/history"
        url.queryItems = [URLQueryItem(name:"device_id",value:computer),URLQueryItem(name:"project_id",value:project),
                          URLQueryItem(name:"session_id",value:session),URLQueryItem(name:"before",value:String(before))]
        guard let path = url.string else { return }
        do {
            let page: Workspace.History = try await api.call("GET",path)
            guard revision == version else { return }
            messages = page.messages + (earlier ? messages : [])
            more = page.more
        } catch { if revision == version { issue = error.localizedDescription } }
    }
    func send(_ api: API) async {
        struct Accepted: Decodable { let task_id: String }
        let draftKey = key, body = drafts[draftKey,default:""].trimmingCharacters(in:.whitespacesAndNewlines)
        guard !requesting, !body.isEmpty, pc?.online == true, current != nil else { return }
        requesting = true; issue = nil
        defer { requesting = false }
        let mode = apiMode && pc?.api_inference_v1 == true ? "api" : "cli"
        let client = retries[draftKey].flatMap { $0.0 == mode + body ? $0.1 : nil } ?? Wire.id()
        retries[draftKey] = (mode + body,client)
        do {
            let accepted: Accepted = try await api.post("/suite/tasks",["client_id":client,"device_id":computer,
                "project_id":project,"session_id":session,"execution_mode":mode,"text":body])
            retries[draftKey] = nil
            if drafts[draftKey]?.trimmingCharacters(in:.whitespacesAndNewlines) == body { drafts[draftKey] = nil }
            if draftKey == key { apiMode = false }
            openJob = accepted.task_id
            await refresh(api)
        } catch { issue = error.localizedDescription }
    }
    func act(_ job: Workspace.Job, _ api: API, answer: String? = nil) async {
        guard !requesting else { return }
        requesting = true; issue = nil
        defer { requesting = false }
        do {
            var data = ["task_id":job.id]
            if let answer { data["question_id"] = job.question_id; data["text"] = answer }
            let _: ActionOK = try await api.post(answer == nil ? "/suite/cancel" : "/suite/answer",data)
            await refresh(api)
        } catch { issue = error.localizedDescription }
    }
}

struct PetiteSections: View {
    let desk: Desk
    @Bindable var model: PetiteClient
    @Environment(\.deskStyle) private var style
    var body: some View {
        Section("我的电脑") {
            Button("Petite 设置",systemImage:"slider.horizontal.3") { model.showSettings = true }
                .disabled(model.state == nil)
                .sheet(isPresented:$model.showSettings) {
                    if let state = model.state {
                        PetiteSettings(api:desk.api,client:model,state:state,device:model.computer)
                    }
                }
            if model.state == nil { ProgressView() }
            else if model.state?.computers.isEmpty == true { Text("请先在电脑上登录 PaDesk 并添加项目。") }
            ScrollView(.horizontal,showsIndicators:false) {
                HStack {
                    ForEach(model.state?.computers ?? []) { host in
                        Button {
                            model.choose(host.id)
                        } label: {
                            VStack(alignment:.leading) {
                                Label(host.name,systemImage:model.computer == host.id ? "checkmark.circle.fill" : "desktopcomputer")
                                Text(host.platform + (host.online ? " · 可接单" : " · 离线")).font(.caption)
                            }.padding(.vertical,6)
                        }.buttonStyle(.bordered).tint(host.id == model.computer ? style.accent : style.muted)
                    }
                }
            }
            if let pc = model.pc {
                if !pc.online { Text("电脑离线，可查看已同步记录。新任务不会排队。").font(.footnote) }
                if pc.projects.isEmpty { Text("请在这台电脑的 Petite 中选择本机项目。").foregroundStyle(style.muted) }
                ForEach(pc.projects) { p in
                    Button { model.choose(pc.id,p.id) } label: {
                        Label(p.name,systemImage:p.id == model.project ? "folder.fill" : "folder")
                    }.buttonStyle(.plain)
                }
            }
        }
        if let p = model.current {
            Section(p.name) {
                Button("新会话",systemImage:"square.and.pencil") { model.choose(model.computer,p.id) }
                ForEach(p.sessions) { t in
                    Button {
                        model.choose(model.computer,p.id,t.id)
                        Task { await model.history(desk.api) }
                    } label: {
                        Label(t.title.isEmpty ? "未命名会话" : t.title,systemImage:model.session == t.id ? "checkmark.bubble.fill" : "bubble.left")
                    }.buttonStyle(.plain)
                }
                if model.more { Button("更早的消息") { Task { await model.history(desk.api,earlier:true) } } }
                ForEach(model.messages) { m in
                    VStack(alignment:.leading) {
                        Text(m.role == "user" ? "我" : "Petite").font(.caption).foregroundStyle(style.muted)
                        Text(verbatim:m.text).textSelection(.enabled)
                    }
                }
                if model.pc?.api_inference_v1 == true {
                    Toggle("本次使用账号 API", isOn:$model.apiMode)
                    if model.apiMode {
                        Text("仅提交本轮输入，计入账号 API 预算。结果保存到原电脑，不执行返回内容。").font(.footnote)
                    }
                }
                let key = model.key
                HStack {
                    TextField(model.session.isEmpty ? "交给这台电脑…" : "继续原会话…",text:Binding(get:{model.drafts[key] ?? ""},set:{model.drafts[key] = $0}),axis:.vertical)
                    Button { Task { await model.send(desk.api) } } label:{ Image(systemName:"arrow.up.circle.fill").font(.title) }
                        .accessibilityLabel("发送到项目所属电脑").buttonStyle(.borderless)
                        .disabled(model.pc?.online != true || model.requesting || model.drafts[key,default:""].isEmpty)
                }
            }
        }
        if let issue = model.issue { Text(verbatim:issue).foregroundStyle(.red) }
        Section("任务与待决策事项") {
            ForEach(model.state?.tasks.filter { $0.device_id == model.computer } ?? []) { job in
                PetiteJobRow(job:job,model:model,api:desk.api).id(job.id + job.question_id)
            }
        }
    }
}
private struct PetiteJobRow: View {
    let job: PetiteWorkspace.Job
    let model: PetiteClient
    let api: API
    @State private var response = ""
    @State private var stopping = false
    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            Text(job.text).font(.headline)
            Text(DotTask.label(job.status)).font(.caption).foregroundStyle(.secondary)
            if !job.result.isEmpty { Text(verbatim:job.result).textSelection(.enabled) }
            if job.temporary {
                Button("保留为长期会话") { Task {
                    do { try await api.action("/suite/keep",["task_id":job.id]); await model.refresh(api) }
                    catch { model.issue = error.localizedDescription }
                }}.buttonStyle(.borderless)
            }
            if job.pending {
                TextField("回复此问题",text:$response,axis:.vertical)
                HStack {
                    Button("回复") { Task { await model.act(job,api,answer:response) } }.disabled(response.isEmpty)
                    Button("允许本次") { Task { await model.act(job,api,answer:"allow") } }
                    Button("拒绝") { Task { await model.act(job,api,answer:"deny") } }
                }.buttonStyle(.bordered).disabled(model.requesting)
            } else if !job.finished {
                Button("取消任务",role:.destructive) { stopping = true }.buttonStyle(.borderless)
                    .confirmationDialog("取消这项任务？",isPresented:$stopping) {
                        Button("取消任务",role:.destructive) { Task { await model.act(job,api) } }
                    }
            }
        }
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
private struct PetiteSettings: View {
    let api: API
    let client: PetiteClient
    let state: PetiteWorkspace
    let device: String
    @Environment(\.dismiss) private var dismiss
    @State private var local = false
    @State private var hours = 24
    @State private var provider = "codex"
    @State private var name = ""
    @State private var effort = ""
    @State private var busy = false
    @State private var errorText = ""
    var scope: [String:PetiteValue] {
        var values = state.settings["defaults"]?.map ?? [:]
        if local { values.merge(state.settings["overrides"]?.map[device]?.map ?? [:],uniquingKeysWith:{_,new in new}) }
        return values
    }
    func reload() {
        let p = scope["preferredProvider"]?.value ?? "codex"
        provider = ["codex","antigravity","gemini"].contains(p) ? p : "codex"
        if case .number(let n) = scope["retentionHours"] ?? state.settings["temporary_hours"] ?? .number(24) {
            hours = Int(min(168,max(1,n)))
        }
        model()
    }
    func model() {
        let m = scope["models"]?.map[provider]?.map
        name = m?["model"]?.value ?? ""; effort = m?["effort"]?.value ?? ""
    }
    func save(reset:Bool = false) async {
        struct Update: Encodable { let settings:[String:PetiteValue]; let revision:Int }
        struct Ack: Decodable { let revision:Int }
        guard !busy else { return }
        busy = true
        defer { busy = false }
        var next = state.settings
        var overrides = next["overrides"]?.map ?? [:]
        var pref = (local ? overrides[device] : next["defaults"])?.map ?? [:]
        var models = pref["models"]?.map ?? [:]
        models[provider] = .object(["model":.string(name),"effort":.string(provider == "codex" ? effort : "")])
        pref["models"] = .object(models)
        pref["preferredProvider"] = .string(provider)
        pref["retentionHours"] = .number(Double(hours))
        if local {
            overrides[device] = reset ? nil : .object(pref)
            next["overrides"] = .object(overrides)
        } else {
            next["defaults"] = .object(pref)
            next["temporary_hours"] = .number(Double(hours))
        }
        do {
            let _:Ack = try await api.post("/suite/settings",Update(settings:next,revision:state.revision))
            await client.refresh(api); dismiss()
        } catch { errorText = error.localizedDescription }
    }
    var body: some View {
        NavigationStack {
            Form {
                Section("适用范围") {
                    Toggle("仅这台电脑", isOn:$local).disabled(device.isEmpty)
                    if local { Button("恢复账号默认值") { Task { await save(reset:true) } } }
                }
                Section("订阅 CLI") {
                    Picker("执行器",selection:$provider) {
                        Text("Codex").tag("codex")
                        Text("Antigravity").tag("antigravity")
                        Text("Gemini").tag("gemini")
                    }
                    TextField("模型，留空跟随 CLI",text:$name).textInputAutocapitalization(.never)
                    if provider == "codex" { TextField("推理强度",text:$effort).textInputAutocapitalization(.never) }
                }
                Section("临时会话") { Stepper("保留 \(hours) 小时",value:$hours,in:1...168) }
                Button("允许任务提醒") { Task {
                    _ = try? await UNUserNotificationCenter.current().requestAuthorization(options:[.alert,.sound,.badge])
                }}
                if !errorText.isEmpty { Text(errorText).foregroundStyle(.red) }
            }
            .onAppear { reload() }
            .onChange(of:local) { _,_ in reload() }
            .onChange(of:provider) { _,_ in model() }
            .navigationTitle("Petite 设置")
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement:.confirmationAction) { Button("保存") { Task { await save() } }.disabled(busy) }
            }
        }
    }
}
struct PetiteDecisionRow: View {
    let item: PetiteWorkspace.Notice
    let client: PetiteClient
    let api: API
    @State private var response = ""
    @State private var busy = false
    @State private var issue = ""
    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            Text(verbatim:item.text).textSelection(.enabled)
            TextField("由 PaDot 转达答复",text:$response,axis:.vertical)
            Button("答复") { Task {
                guard !busy else { return }
                busy = true
                defer { busy = false }
                struct Receipt: Decodable { let task_id:String }
                do {
                    let _: Receipt = try await api.post("/padot/messages",["client_id":Wire.id(),"text":response,
                        "reply_to":item.decision_id,"thread_id":item.thread_id])
                    await client.refresh(api)
                } catch { issue = error.localizedDescription }
            }}.buttonStyle(.bordered).disabled(busy || response.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
            if !issue.isEmpty { Text(issue).foregroundStyle(.red) }
        }
    }
}