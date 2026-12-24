import SwiftUI
import UserNotifications

struct PetiteSections: View {
    let desk: Desk
    @Bindable var model: PetiteClient
    var search = ""
    private var term: String { search.trimmingCharacters(in:.whitespacesAndNewlines) }
    private func matches(_ host: PetiteWorkspace.Computer) -> Bool {
        term.isEmpty || host.name.localizedCaseInsensitiveContains(term) || host.platform.localizedCaseInsensitiveContains(term)
    }
    private func projects(_ host: PetiteWorkspace.Computer) -> [PetiteWorkspace.Project] {
        if matches(host) { return host.projects }
        return host.projects.filter { $0.name.localizedCaseInsensitiveContains(term) }
    }
    private var available: [PetiteWorkspace.Computer] {
        (model.state?.computers ?? []).filter { matches($0) || !projects($0).isEmpty }
    }
    @State private var chat = false
    @State private var tools = false
    @State private var activity = false
    @State private var filter: PetiteWorkspace.TaskFilter = .all
    @State private var query = ""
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
            Button("PaDot · 任务动态",systemImage:"tray.full") { activity = true }
                .sheet(isPresented:$activity) { PetiteActivity(api:desk.api,model:model) }
            if model.state == nil { ProgressView() }
            else if model.state?.computers.isEmpty == true { Text("请先在电脑上登录 PaDesk 并添加项目。") }
            if !term.isEmpty && available.isEmpty { Text("没有匹配的电脑或项目").foregroundStyle(style.muted) }
            ScrollView(.horizontal,showsIndicators:false) {
                HStack {
                    ForEach(available) { host in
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
                ForEach(projects(pc)) { p in
                    Button { model.choose(pc.id,p.id) } label: {
                        Label(p.name,systemImage:p.id == model.project ? "folder.fill" : "folder")
                    }.buttonStyle(.plain)
                }
            }
        }
        .sheet(isPresented:$chat) { PetiteRoom(desk:desk,model:model) }
        if let p = model.current, let pc = model.pc, projects(pc).contains(where:{ $0.id == p.id }) {
            Section(p.name) {
                Button("新会话",systemImage:"square.and.pencil") { model.choose(model.computer,p.id); chat = true }
                if p.sessions.count > 4 || !query.isEmpty {
                    TextField("筛选会话名称",text:$query).autocorrectionDisabled()
                }
                if model.pc?.petite_v2 == true && model.pc?.online == true {
                    Button("项目工具",systemImage:"slider.horizontal.below.rectangle") { tools = true }
                        .sheet(isPresented:$tools) {
                            PetiteTools(model:model,api:desk.api,onSession:{ chat = true })
                        }
                }
                let matching = p.sessions.filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) }
                let ordered = matching.filter { $0.pinned == true } + matching.filter { $0.pinned != true }
                if !query.isEmpty && matching.isEmpty { Text("没有匹配的会话").foregroundStyle(style.muted) }
                ForEach(ordered) { t in
                    PetiteThreadRow(model:model,api:desk.api,host:pc,project:p.id,thread:t) {
                        chat = true
                    }.id([pc.id,p.id,t.id])
                }
            }
        }
        if let issue = model.issue { Text(verbatim:issue).foregroundStyle(.red) }
        Section("任务与待决策事项") {
            PetiteTaskList(api:desk.api,model:model,project:"",filter:$filter) { chat = true }
        }
        .onChange(of:[model.computer,model.project]) { _,_ in query = ""; filter = .all }
    }
}
struct PetiteJobRow: View {
    let job: PetiteWorkspace.Job
    let model: PetiteClient
    let api: API
    var inline: PetiteWorkspace.Message? = nil
    var opened: (() -> Void)? = nil
    private var host: PetiteWorkspace.Computer? { model.state?.computers.first { $0.id == job.device_id } }
    private var projectName: String? { host?.projects.first { $0.id == job.project_id }?.name }
    private var target: PetiteWorkspace.Thread? { model.state?.target(of:job) }
    private var canSteer: Bool { job.canSteer && target != nil && host?.supports("sessions.steer") == true }
    @State private var preserving = false
    private var hasSteps: Bool {
        inline?.trace?.contains(where:PetiteReplies.isStep) == true
    }
    private var showResult: Bool {
        guard !job.result.isEmpty else { return false }
        guard let inline else { return true }
        if job.status == "done" { return false }
        if job.status != "executing" { return inline.text != job.result }
        return inline.text.isEmpty && inline.trace?.contains(where:{ $0.text == job.result }) != true
    }
    @State private var stopping = false
    @State private var showTrace = false
    @State private var steer = false
    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            if inline == nil {
                let source = [host?.name,projectName,target?.title,job.execution_mode == "api" ? "账号 API" : nil,
                              job.temporary ? "临时会话" : nil].compactMap { $0 }.filter { !$0.isEmpty }
                Text(verbatim:source.joined(separator:" · ")).font(.caption).foregroundStyle(.secondary)
                Text(verbatim:job.text).font(.headline).textSelection(.enabled)
                if let quote = job.extras?.quote {
                    Text(verbatim:quote.text).font(.footnote).lineLimit(3).foregroundStyle(.secondary)
                        .padding(.leading,8).overlay(alignment:.leading) { Capsule().fill(.secondary).frame(width:2) }
                }
                if let stamp = job.updated_at {
                    Text(Date(timeIntervalSince1970:Double(stamp)),format:.dateTime.month().day().hour().minute()).font(.caption2)
                }
            }
            Text(DotTask.label(job.status)).font(.caption).foregroundStyle(.secondary)
            if showResult {
                if job.status == "done" { DotAnswerView(job.result) }
                else { Text(verbatim:job.result).textSelection(.enabled) }
            }
            if inline == nil, let files = job.extras?.attachments { PetiteAttachments(files:files) }
            if inline == nil, let opened, target != nil {
                Button("打开会话",systemImage:"bubble.left") {
                    guard model.state?.target(of:job) != nil else { return }
                    if model.computer != job.device_id || model.project != job.project_id || model.session != job.session_id {
                        model.choose(job.device_id,job.project_id,job.session_id)
                    }
                    opened()
                }.buttonStyle(.borderless)
            }
            if host?.petite_v2 == true {
                HStack {
                    if !hasSteps {
                        Button("工作过程",systemImage:"list.bullet") { showTrace = true }
                    }
                    if canSteer {
                        Button("调整方向") { steer = true }
                            .sheet(isPresented:$steer) { PetiteSteering(model:model,api:api,task:job) }
                    }
                }.buttonStyle(.borderless)
                    .sheet(isPresented:$showTrace) { PetiteTimeline(api:api,model:model,id:job.id) }
            }
            if job.temporary {
                Button("保留为长期会话") {
                    preserving = true
                    Task {
                        defer { preserving = false }
                        do { try await api.action("/suite/keep",["task_id":job.id]); await model.refresh(api) }
                        catch { model.issue = error.localizedDescription }
                    }
                }.buttonStyle(.borderless).disabled(preserving)
            }
            if job.pending {
                PetiteAnswerForm(form:job.decision,detail:job.result,legacyApproval:true) { text, answers in
                    await model.act(job,api,answer:text,answers:answers)
                }.id(job.question_id).disabled(model.requesting)
            }
            if job.cancellable {
                Button("取消任务",role:.destructive) { stopping = true }.buttonStyle(.borderless)
                    .disabled(model.requesting)
                    .confirmationDialog("取消这项任务？",isPresented:$stopping,titleVisibility:.visible) {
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
    @State private var models: PetiteFields = [:]
    @State private var revision: Int?
    @State private var resetRequested = false
    @State private var catalog: [PetiteFields] = []
    @State private var loadingModels = false
    @State private var modelTicket = 0
    @State private var busy = false
    @State private var errorText = ""
    private var scope: PetiteFields { state.preferences(for:local ? device : nil) }
    private var computer: PetiteWorkspace.Computer? { client.state?.computers.first { $0.id == device } }
    private var choice: PetiteFields { (models[provider] ?? scope["models"]?.map[provider])?.map ?? [:] }
    private func field(_ key: String) -> Binding<String> {
        Binding(get:{ choice.string(key) },set:{ value in
            var row = choice
            row[key] = .string(value)
            if key == "model" { row["effort"] = .string("") }
            models[provider] = .object(row)
        })
    }
    func reload() {
        models = [:]; catalog = []; modelTicket += 1; loadingModels = false
        revision = state.revision; errorText = ""
        let limits = (local ? state.settings["overrides"]?.map[device] : state.settings["defaults"])?.map ?? [:]
        monthly = PetiteAllowance.display(limits["apiMonthlyMicros"])
        perTask = PetiteAllowance.display(limits["apiTaskMicros"])
        let p = scope["preferredProvider"]?.value ?? "codex"
        provider = ["codex","antigravity","gemini"].contains(p) ? p : "codex"
        if case .number(let n) = scope["retentionHours"] ?? state.settings["temporary_hours"] ?? .number(24) {
            hours = Int(min(168,max(1,n)))
        }
    }
    private func fetchModels() {
        guard !loadingModels, let computer, client.computer == device else { return }
        let selected = provider, project = client.project
        modelTicket += 1
        let ticket = modelTicket
        loadingModels = true; errorText = ""
        Task {
            defer { if ticket == modelTicket { loadingModels = false } }
            do {
                let request = try PetiteCommand(host:computer,project:project,session:"",method:"models.list",
                                                params:["provider":.string(selected)])
                let result = try await api.performPetite(request)
                guard ticket == modelTicket, selected == provider, client.computer == device, client.project == project else { return }
                catalog = result.rows("models")
                if catalog.isEmpty { errorText = "原机尚未报告模型，可以手动填写。" }
            } catch { if ticket == modelTicket { errorText = error.localizedDescription } }
        }
    }
    @ViewBuilder private var modelFields: some View {
        if let computer, computer.supports("models.list"), !client.project.isEmpty,
           computer.providers?.contains(where:{ $0.id == provider && $0.available }) == true {
            Button("从「" + computer.name + "」读取可用模型",systemImage:"arrow.clockwise") { fetchModels() }
                .disabled(loadingModels)
            if loadingModels { ProgressView() }
        }
        if !catalog.isEmpty {
            Menu("选择模型") {
                ForEach(catalog.indices,id:\.self) { index in
                    let row = catalog[index]
                    Button(row.string("displayName").isEmpty ? row.string("model") : row.string("displayName")) {
                        field("model").wrappedValue = row.string("model")
                    }
                }
            }
        }
        TextField("模型，留空跟随 CLI",text:field("model")).textInputAutocapitalization(.never).autocorrectionDisabled()
        if provider == "codex" {
            if let levels = catalog.first(where:{ $0.string("model") == choice.string("model") })?.strings("levels"), !levels.isEmpty {
                Menu("选择思考强度") {
                    ForEach(levels,id:\.self) { level in Button(level) { field("effort").wrappedValue = level } }
                }
            }
            TextField("推理强度，留空跟随 CLI",text:field("effort")).textInputAutocapitalization(.never).autocorrectionDisabled()
        }
    }
    func save(reset:Bool = false) async {
        struct Update: Encodable { let settings:[String:PetiteValue]; let revision:Int }
        struct Ack: Decodable { let revision:Int }
        guard !busy else { return }
        guard revision == state.revision, client.state?.revision == revision else {
            errorText = "其他设备已更新设置，请重新载入。"
            return
        }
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
        var nextModels = pref["models"]?.map ?? [:]
        if !reset {
            for (id,entry) in models {
                var value = entry.map
                for key in ["model","effort"] {
                    let raw = value.string(key).trimmingCharacters(in:.whitespacesAndNewlines)
                    guard raw.utf8.count <= 256, raw.rangeOfCharacter(from:.controlCharacters) == nil else {
                        errorText = "模型或思考强度格式不正确。"; return
                    }
                    value[key] = .string(id == "codex" || key == "model" ? raw : "")
                }
                nextModels[id] = .object(value)
            }
        }
        if !nextModels.isEmpty { pref["models"] = .object(nextModels) }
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
                    if local {
                        Text(verbatim:computer?.name ?? device)
                        if state.settings["overrides"]?.map[device] != nil {
                            Button("恢复账号默认值") { resetRequested = true }
                                .confirmationDialog("清除此电脑的独立设置，恢复账号默认值？",isPresented:$resetRequested,titleVisibility:.visible) {
                                    Button("恢复默认值") { Task { await save(reset:true) } }
                                    Button("取消",role:.cancel) {}
                                }
                        }
                    }
                }
                Section("新会话默认") {
                    Text("这里只决定新会话。已有对话在会话里单独保存模型和思考。")
                        .font(.footnote)
                }
                Section("订阅 CLI") {
                    Picker("执行器",selection:$provider) {
                        Text("Codex").tag("codex")
                        Text("Antigravity").tag("antigravity")
                        Text("Gemini").tag("gemini")
                    }
                    modelFields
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
                PetiteNotificationSettings()
                if revision != nil && revision != state.revision {
                    Button("载入其他设备的新设置") { reload() }
                }
                if !errorText.isEmpty { Text(errorText).foregroundStyle(.red) }
            }
            .disabled(busy)
            .onAppear { if revision == nil { reload() } }
            .onChange(of:local) { _,_ in reload() }
            .onChange(of:provider) { _,_ in catalog = []; modelTicket += 1; loadingModels = false }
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
    @State private var lastReply = ""
    @State private var lastAnswers: [String:String]?
    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            Text(verbatim:item.text).textSelection(.enabled)
            PetiteAnswerForm(form:item.decision,detail:item.text,legacyApproval:item.kind == "petite") { text,answers in
                struct Receipt: Decodable { let task_id:String }
                do {
                    if text != lastReply || answers != lastAnswers {
                        clientID = Wire.id()
                        lastReply = text
                        lastAnswers = answers
                    }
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
