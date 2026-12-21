import SwiftUI
import Observation
import UserNotifications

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
    var turnDrafts: [String:PetiteDraft] = [:]
    var selectedThread: Workspace.Thread? { current?.sessions.first { $0.id == session } }
    var turn: PetiteDraft {
        get { turnDrafts[key] ?? PetiteDraft() }
        set { turnDrafts[key] = newValue.empty ? nil : newValue }
    }
    var issue: String?
    var viewing: String?
    private var refreshGeneration = 0
    var messages: [Workspace.Message] = []
    var position: [String:Int] = [:]
    var more = false
    var requesting = false
    var openJob: String?
    private var revision = 0
    private var retries: [String:(String,String)] = [:]
    private var prior: [String:String] = [:]
    private var noticeInitialized = false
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
        messages = []; more = false; issue = nil; openJob = nil
    }
    func refresh(_ api: API) async {
        refreshGeneration += 1
        let ticket = refreshGeneration
        do {
            let data: Workspace = try await api.call("GET","/suite/state")
            try Task.checkCancellation()
            let feed: Workspace.Inbox = try await api.call("GET","/suite/inbox")
            try Task.checkCancellation()
            guard ticket == refreshGeneration else { return }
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
            let fingerprint: (Workspace.Job) -> String = { $0.status + ":" + $0.question_id }
            if noticeInitialized {
                for job in data.tasks where prior[job.id] != fingerprint(job) && (job.pending || job.finished) {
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
            prior = Dictionary(data.tasks.map { ($0.id,fingerprint($0)) },uniquingKeysWith:{ _,new in new })
            noticeInitialized = true
            guard ticket == refreshGeneration else { return }
            state = data
            if pc?.api_inference_v1 != true { apiMode = false }
            if pc == nil { choose(data.computers.first(where: \.online)?.id ?? data.computers.first?.id ?? "") }
            else if !project.isEmpty && current == nil { choose(computer) }
        } catch is CancellationError {} catch { if !Task.isCancelled { issue = error.localizedDescription } }
    }
    func history(_ api: API, earlier: Bool = false) async {
        guard !session.isEmpty else { return }
        revision += 1
        let version = revision
        let recent = messages.isEmpty ? position[key] : nil
        let before = earlier ? (messages.first?.id ?? 0) : (recent.map { $0 + 24 } ?? 0)
        var url = URLComponents()
        url.path = "/suite/history"
        url.queryItems = [URLQueryItem(name:"device_id",value:computer),URLQueryItem(name:"project_id",value:project),
                          URLQueryItem(name:"session_id",value:session),URLQueryItem(name:"before",value:String(before))]
        guard let path = url.string else { return }
        do {
            let page: Workspace.History = try await api.call("GET",path)
            guard revision == version else { return }
            if let recent,!earlier,!page.messages.contains(where:{ $0.id == recent }) {
                position[key] = nil
                await history(api)
                return
            }
            messages = page.messages + (earlier ? messages : [])
            more = page.more
        } catch { if revision == version { issue = error.localizedDescription } }
    }
    func send(_ api: API) async {
        struct Accepted: Decodable { let task_id: String }
        let draftKey = key, raw = drafts[draftKey,default:""].trimmingCharacters(in:.whitespacesAndNewlines)
        let draft = turn, body = raw.isEmpty ? "请查看附件" : raw
        guard !requesting, (!raw.isEmpty || !(draft.attachments ?? []).isEmpty), pc?.online == true, current != nil else { return }
        guard draft.empty || (pc?.petite_v2 == true && !apiMode) else { issue = "请选择支持附件和引用的原机 CLI。"; return }
        guard body.utf8.count <= 32000 else { issue = "请将本轮输入缩短至 32 KB 以内。"; return }
        requesting = true; issue = nil
        defer { requesting = false }
        let mode = apiMode && pc?.api_inference_v1 == true ? "api" : "cli"
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let fingerprint = mode + "|" + Crypto.digest(Data(body.utf8)) + "|" + Crypto.digest(try encoder.encode(draft))
            let client = retries[draftKey].flatMap { $0.0 == fingerprint ? $0.1 : nil } ?? Wire.id()
            retries[draftKey] = (fingerprint,client)
            let request = PetiteTask(client_id:client,device_id:computer,project_id:project,session_id:session,
                                     execution_mode:mode,text:body,extras:draft.empty ? nil : draft)
            let accepted: Accepted = try await api.post("/suite/tasks",request)
            retries[draftKey] = nil
            if drafts[draftKey]?.trimmingCharacters(in:.whitespacesAndNewlines) == raw { drafts[draftKey] = nil }
            if turnDrafts[draftKey] == draft { turnDrafts[draftKey] = nil }
            if draftKey == key { apiMode = false; openJob = accepted.task_id }
            await refresh(api)
        } catch { issue = error.localizedDescription }
    }
    func act(_ job: Workspace.Job, _ api: API, answer: String? = nil, answers: [String:String]? = nil) async {
        guard !requesting else { return }
        requesting = true; issue = nil
        defer { requesting = false }
        do {
            if let answer {
                let data = PetiteAnswer(task_id:job.id,question_id:job.question_id,text:answer,answers:answers)
                try await api.action("/suite/answer",data)
            } else { try await api.action("/suite/cancel",["task_id":job.id]) }
            await refresh(api)
        } catch { issue = error.localizedDescription }
    }
}

struct PetiteSections: View {
    let desk: Desk
    @Bindable var model: PetiteClient
    @State private var chat = false
    @State private var tools = false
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
                Button("新会话",systemImage:"square.and.pencil") { model.choose(model.computer,p.id); chat = true }
                    .sheet(isPresented:$chat) { PetiteRoom(desk:desk,model:model) }
                if model.pc?.petite_v2 == true && model.pc?.online == true {
                    Button("项目工具",systemImage:"slider.horizontal.below.rectangle") { tools = true }
                        .sheet(isPresented:$tools) {
                            PetiteTools(model:model,api:desk.api,onSession:{ chat = true })
                        }
                }
                ForEach(p.sessions) { t in
                    Button {
                        model.choose(model.computer,p.id,t.id)
                        chat = true
                    } label: {
                        Label(t.title.isEmpty ? "未命名会话" : t.title,systemImage:model.session == t.id ? "checkmark.bubble.fill" : "bubble.left")
                    }.buttonStyle(.plain)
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
struct PetiteJobRow: View {
    let job: PetiteWorkspace.Job
    let model: PetiteClient
    let api: API
    @State private var stopping = false
    @State private var showTrace = false
    @State private var steer = false
    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            Text(job.text).font(.headline)
            Text(DotTask.label(job.status)).font(.caption).foregroundStyle(.secondary)
            if !job.result.isEmpty { Text(verbatim:job.result).textSelection(.enabled) }
            if let files = job.extras?.attachments { PetiteAttachments(files:files) }
            if model.state?.computers.first(where:{ $0.id == job.device_id })?.petite_v2 == true {
                HStack {
                    Button("工作过程",systemImage:"list.bullet") { showTrace = true }
                        .sheet(isPresented:$showTrace) { PetiteTimeline(api:api,model:model,id:job.id) }
                    if job.status == "executing" && !job.session_id.isEmpty && model.session == job.session_id &&
                        model.project == job.project_id && model.computer == job.device_id && model.pc?.supports("sessions.steer") == true {
                        Button("调整方向") { steer = true }
                            .sheet(isPresented:$steer) { PetiteTools(model:model,api:api,steer:job.id) }
                    }
                }.buttonStyle(.borderless)
            }
            if job.temporary {
                Button("保留为长期会话") { Task {
                    do { try await api.action("/suite/keep",["task_id":job.id]); await model.refresh(api) }
                    catch { model.issue = error.localizedDescription }
                }}.buttonStyle(.borderless)
            }
            if job.pending {
                PetiteAnswerForm(form:job.decision,detail:job.result,legacyApproval:true) { text, answers in
                    await model.act(job,api,answer:text,answers:answers)
                }.disabled(model.requesting)
            } else if !job.finished {
                Button("取消任务",role:.destructive) { stopping = true }.buttonStyle(.borderless)
                    .confirmationDialog("取消这项任务？",isPresented:$stopping) {
                        Button("取消任务",role:.destructive) { Task { await model.act(job,api) } }
                    }
            }
        }
    }
}

private struct PetiteSettings: View {
    let api: API
    let client: PetiteClient
    let state: PetiteWorkspace
    let device: String
    @Environment(\.dismiss) private var dismiss
    @State private var local = false
    @State private var hours = 24
    @State private var monthly = ""
    @State private var perTask = ""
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
        let limits = (local ? state.settings["overrides"]?.map[device] : state.settings["defaults"])?.map ?? [:]
        monthly = PetiteAllowance.display(limits["apiMonthlyMicros"])
        perTask = PetiteAllowance.display(limits["apiTaskMicros"])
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
        if !reset {
            do {
                pref["apiMonthlyMicros"] = try PetiteAllowance.parse(monthly)
                pref["apiTaskMicros"] = try PetiteAllowance.parse(perTask)
            } catch { errorText = error.localizedDescription; return }
        }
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
                Section {
                    LabeledContent("每月上限") {
                        TextField("跟随默认",text:$monthly).keyboardType(.decimalPad).multilineTextAlignment(.trailing)
                    }
                    LabeledContent("单次上限") {
                        TextField("跟随默认",text:$perTask).keyboardType(.decimalPad).multilineTextAlignment(.trailing)
                    }
                } header: { Text("每台电脑的 API 预算（美元）") }
                  footer: { Text("留空跟随上级，0 停用 API。仍受账号总预算限制。订阅 CLI 不计入。") }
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
    var didSend: () -> Void = {}
    @State private var issue = ""
    @State private var clientID = Wire.id()
    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            Text(verbatim:item.text).textSelection(.enabled)
            PetiteAnswerForm(form:item.decision,detail:item.text,legacyApproval:item.kind == "petite") { text,answers in
                struct Receipt: Decodable { let task_id:String }
                do {
                    let payload = PetiteDotAnswer(client_id:clientID,thread_id:item.thread_id,reply_to:item.decision_id,text:text,answers:answers)
                    let _: Receipt = try await api.post("/padot/messages",payload)
                    await client.refresh(api)
                    didSend()
                } catch { issue = error.localizedDescription }
            }
            if !issue.isEmpty { Text(issue).foregroundStyle(.red) }
        }
    }
}
