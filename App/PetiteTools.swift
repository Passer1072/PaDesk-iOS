import SwiftUI

/// A new sheet captures a specific device, project and session. Never retarget
/// a late command response when the workspace has since changed.
struct PetiteTools: View {
    let model: PetiteClient
    let api: API
    enum Entry: String,Identifiable {
        case tools = "项目工具", usage = "上下文用量", fork = "从这里分叉"
        case files = "项目文件", changes = "变更与快照", search = "搜索项目会话"
        case notes = "项目备忘", workbench = "清单、提醒与自动化"
        var id: String { rawValue }
    }
    var entry: Entry = .tools
    var targetID: String? = nil
    var configure: Bool = false
    var onSession: () -> Void = {}
    @Environment(\.deskStyle) private var style
    @Environment(\.dismiss) private var dismiss
    @State private var bound = ""
    @State private var method = ""
    @State private var result: PetiteFields = [:]
    @State private var loading = false
    @State private var issue = ""
    @State private var heading = ""
    @State private var notes = ""
    @State private var query = ""
    @State private var noteID = ""
    @State private var path = ""
    @State private var selectedFile = ""
    @State private var selectedChange = ""
    @State private var provider = ""
    @State private var choice = ""
    @State private var effort = ""
    @State private var approval = false
    @State private var generation = 0
    private var host: PetiteWorkspace.Computer? { model.pc }
    @State private var lastRead: (method:String, params:PetiteFields)?
    @State private var running: Task<Void,Never>?
    @State private var notice = ""
    private var sessionID: String { targetID ?? model.session }
    private var thread: PetiteWorkspace.Thread? { model.current?.sessions.first { $0.id == sessionID } }
    private var lockedProvider: String? {
        guard let provider = thread?.provider, !provider.isEmpty else { return nil }
        return provider
    }
    private var canEditNote: Bool { host?.supports("notes.save") == true }
    private var levels: [String] {
        result.rows("models").first(where:{ $0.string("model") == choice })?.strings("levels") ?? []
    }
    private func start(_ selection:String) {
        generation += 1
        running?.cancel(); running = nil; lastRead = nil
        method = selection; result = [:]; issue = ""; loading = false; notice = ""
    }
    private func run(_ op:String,_ params:PetiteFields = [:]) {
        guard !loading else { return }
        start(op)
        let ticket = generation
        loading = true
        if PetiteCommand.reads.contains(op) { lastRead = (op,params) }
        running = Task {
            defer { if generation == ticket { loading = false } }
            do {
                guard let pc = host,bound == model.key else { throw PaError.invalid("项目已切换，请重新打开工具。") }
                try Task.checkCancellation()
                let request = try PetiteCommand(host:pc,project:model.project,session:sessionID,method:op,params:params)
                let response = try await api.performPetite(request)
                guard ticket == generation, model.key == bound else { return }
                result = response
                switch op {
                case "sessions.archive":
                    if model.session == request.session_id { model.choose(pc.id,model.project) }
                    dismiss()
                    await model.refresh(api)
                case "sessions.rename","sessions.pin":
                    await model.refresh(api)
                    dismiss()
                case "sessions.fork": openSession(response.string("id"))
                case "notes.save":
                    loading = false
                    run("notes.list")
                    notice = "备忘已保存"
                case "sessions.compact":
                    guard response.yes("compacted") else { throw PaError.mismatch }
                    loading = false; run("sessions.context")
                    notice = "已收到原机压缩回执"
                case "models.list":
                    if let selected = response.rows("models").first(where:{ $0.string("model") == choice }) {
                        if !selected.strings("levels").contains(effort) { effort = "" }
                    } else { choice = ""; effort = "" }
                default: break
                }
            } catch { if generation == ticket { issue = error.localizedDescription } }
        }
    }
    private func openSession(_ id:String) {
        guard !id.isEmpty,let pc = host,model.key == bound else { return }
        let project = model.project
        if model.session != id { model.choose(pc.id,project,id) }
        dismiss()
        Task {
            await model.refresh(api)
            if model.computer == pc.id && model.project == project && model.session == id { onSession() }
        }
    }
    private var pageTitle: String {
        if configure { return "本轮模型与思考强度" }
        switch method {
        case "sessions.context","sessions.compact": return Entry.usage.rawValue
        case "sessions.fork": return Entry.fork.rawValue
        case "sessions.search": return Entry.search.rawValue
        case "files.list","files.read": return Entry.files.rawValue
        case "changes.list","changes.preview": return Entry.changes.rawValue
        case "notes.list","notes.save": return Entry.notes.rawValue
        case "workbench.summary": return Entry.workbench.rawValue
        default: return Entry.tools.rawValue
        }
    }
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Label([host?.name,model.current?.name,thread?.title].compactMap{$0}.joined(separator:" · "),systemImage:"desktopcomputer")
                        .foregroundStyle(style.muted).font(.subheadline)
                    if loading { ProgressView("正在等待原机回执…") }
                    if !notice.isEmpty { Text(verbatim:notice).foregroundStyle(style.good) }
                    if !issue.isEmpty { Text(verbatim:issue).foregroundStyle(.red) }
                    if let read = lastRead, !loading, !configure {
                        Button(issue.isEmpty ? "刷新" : "重新读取",systemImage:"arrow.clockwise") {
                            run(read.method,read.params)
                        }
                    }
                }
                if configure { modelPanel }
                else if targetID != nil && thread == nil { Text("此会话已从项目移出。") }
                else if method.isEmpty { index }
                else if !loading { content }
            }.page(style).navigationTitle(pageTitle).navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement:.cancellationAction) { Button("关闭") { dismiss() } }
                    if !method.isEmpty && !configure && targetID == nil {
                        ToolbarItem(placement:.topBarTrailing) {
                            Button("全部工具") { start("") }.disabled(loading && lastRead == nil)
                        }
                    }
                }
                .onAppear {
                    guard bound.isEmpty else { return }
                    bound = model.key
                    provider = lockedProvider ?? model.turn.provider ?? ""
                    choice = model.turn.model ?? ""
                    effort = model.turn.effort ?? ""
                    switch entry {
                    case .tools: break
                    case .usage: run("sessions.context")
                    case .fork:
                        heading = String((thread?.title ?? "").prefix(110)) + " · 分支"
                        start("sessions.fork")
                    case .search: start("sessions.search")
                    case .files: directory("")
                    case .changes: run("changes.list")
                    case .notes: run("notes.list")
                    case .workbench: run("workbench.summary")
                    }
                }
                .onDisappear {
                    generation += 1
                    if lastRead != nil { running?.cancel() }
                    running = nil
                }
                .confirmationDialog(confirmationTitle,isPresented:$approval,titleVisibility:.visible) {
                    if method == "sessions.context" {
                        Button("开始压缩") { run("sessions.compact") }
                    } else {
                        Button("归档当前会话") { run("sessions.archive",["archived":.bool(true)]) }
                    }
                    Button("取消",role:.cancel) {}
                }
        }
    }
    private var confirmationTitle: String {
        method == "sessions.context" ? "压缩将使用原机 CLI 的订阅额度，保留已保存的历史。" : "将会话从活动列表移出？可以在原机恢复。"
    }
    @ViewBuilder private func action(_ op:String,_ title:String,_ icon:String,_ invoke:(() -> Void)? = nil) -> some View {
        if host?.supports(op) == true {
            Button(title,systemImage:icon) {
                if let invoke { invoke() } else { run(op) }
            }
        }
    }
    @ViewBuilder private var index: some View {
        if let thread {
            Section("当前会话") {
                action("sessions.context","上下文用量","gauge.with.dots.needle.33percent")
                action("sessions.pin",thread.pinned == true ? "取消置顶" : "置顶会话",thread.pinned == true ? "pin.slash" : "pin") {
                    run("sessions.pin",["pinned":.bool(thread.pinned != true)])
                }
                action("sessions.rename","重命名会话","pencil") { heading = thread.title; start("sessions.rename") }
                action("sessions.fork","从这里分叉","arrow.triangle.branch") {
                    heading = String(thread.title.prefix(110)) + " · 分支"; start("sessions.fork")
                }
                action("sessions.archive","归档会话","archivebox") { approval = true }
            }
        }
        Section("项目") {
            action("sessions.search","搜索项目会话","magnifyingglass") { start("sessions.search") }
            action("files.list","项目文件","folder") { directory("") }
            action("changes.list","变更与快照","arrow.triangle.2.circlepath")
            action("notes.list","项目备忘","note.text")
            action("workbench.summary","清单、提醒与自动化","clock")
            action("instructions.list","项目指令","book")
            action("plugins.list","技能与插件","puzzlepiece.extension")
        }
        Section("原机 CLI") {
            if host?.providers?.isEmpty != false { Text("原机尚未报告可用的 CLI。").font(.footnote) }
            ForEach(host?.providers ?? []) { item in
                VStack(alignment:.leading,spacing:4) {
                    Label(item.title,systemImage:item.available ? "checkmark.circle.fill" : "circle")
                    Text(verbatim:[item.version,item.status].filter{!$0.isEmpty}.joined(separator:" · "))
                        .font(.caption).foregroundStyle(style.muted)
                }
            }
            Text("登录、安装、权限调整以及快照还原请在项目所在电脑完成。").font(.footnote).foregroundStyle(style.muted)
        }
    }
    @ViewBuilder private var content: some View {
        switch method {
        case "sessions.search": search
        case "sessions.context": usage
        case "sessions.rename","sessions.fork":
            Section("会话名称") {
                TextField("会话名称",text:$heading)
                let name = heading.trimmingCharacters(in:.whitespacesAndNewlines)
                Button(method == "sessions.fork" ? "创建分支" : "保存名称") { run(method,["title":.string(name)]) }
                    .disabled(name.isEmpty || name.utf8.count > 512)
            }
        case "files.list","files.read": files
        case "changes.list","changes.preview": changes
        case "notes.list","notes.save": noteList
        case "workbench.summary": workbench
        case "instructions.list","plugins.list":
            sectionRows(method == "instructions.list" ? "项目指令" : "技能与插件","rows") { v in
                DisclosureGroup(v.string("title")) {
                    Text(verbatim:v.string("path")).font(.caption)
                    Text(verbatim:v.string("detail")).textSelection(.enabled)
                }
            }
        default: EmptyView()
        }
    }
    @ViewBuilder private func sectionRows<V:View>(_ title:String,_ key:String,@ViewBuilder render:@escaping (PetiteFields) -> V) -> some View {
        let rows = result.rows(key)
        Section {
            if rows.isEmpty && issue.isEmpty { Text("暂无内容").foregroundStyle(style.muted) }
            ForEach(rows.indices,id:\.self) { i in render(rows[i]) }
        } header: { Text(verbatim:title) }
    }
    private var search: some View {
        Section("搜索项目会话") {
            let text = query.trimmingCharacters(in:.whitespacesAndNewlines)
            TextField("关键词",text:$query).submitLabel(.search).onSubmit {
                if !text.isEmpty { run("sessions.search",["query":.string(text)]) }
            }
            Button("搜索") { run("sessions.search",["query":.string(text)]) }.disabled(text.isEmpty)
            let rows = result.rows("sessions")
            ForEach(rows.indices,id:\.self) { i in
                Button { openSession(rows[i].string("id")) } label: {
                    VStack(alignment:.leading) {
                        Text(verbatim:rows[i].string("title"))
                        Text(verbatim:rows[i].string("detail")).font(.caption).foregroundStyle(style.muted).lineLimit(3)
                    }
                }
            }
            if rows.isEmpty && result["sessions"] != nil { Text("没有找到会话") }
        }
    }
    private var usage: some View {
        Section("上下文用量") {
            let title = [result.string("model"),result.string("effort")].filter { !$0.isEmpty }.joined(separator:" · ")
            Text(verbatim:title.isEmpty ? "原机会话" : title)
            let total = result.number("total"), used = result.number("used")
            if result.yes("available"), total > 0 {
                ProgressView(value:min(max(used/total,0),1))
                Text(verbatim:used.formatted() + " / " + total.formatted() + " tokens").font(.subheadline.monospacedDigit())
                Text(verbatim:"已用 " + (used/total).formatted(.percent.precision(.fractionLength(1))) + " · " + result.string("source"))
                    .font(.caption).foregroundStyle(style.muted)
            } else { Text("原生工具尚未报告用量。").foregroundStyle(style.muted) }
            if result.yes("compactable") && host?.supports("sessions.compact") == true {
                Button("压缩上下文") { approval = true }
            }
        }
    }
    private func sizeLabel(_ bytes: Double) -> String {
        guard bytes.isFinite, bytes >= 0, bytes < Double(Int64.max) else { return "大小未知" }
        return ByteCountFormatter.string(fromByteCount:Int64(bytes),countStyle:.file)
    }
    private func directory(_ name:String) {
        path = name
        run("files.list",name.isEmpty ? [:] : ["path":.string(name)])
    }
    @ViewBuilder private var files: some View {
        if method == "files.list" {
            if !path.isEmpty {
                Button("返回上级",systemImage:"arrow.up") {
                    directory(path.split(separator:"/").dropLast().joined(separator:"/"))
                }
            }
            sectionRows(path.isEmpty ? "项目文件" : path,"files") { v in
                Button {
                    if v.yes("directory") { directory(v.string("path")) }
                    else {
                        selectedFile = v.string("path")
                        run("files.read",["path":.string(v.string("path"))])
                    }
                } label: {
                    HStack {
                        Label(v.string("name"),systemImage:v.yes("directory") ? "folder" : "doc.text")
                        Spacer()
                        if !v.yes("directory"), v["size"] != nil {
                            Text(verbatim:sizeLabel(v.number("size"))).font(.caption).foregroundStyle(style.muted)
                        }
                        if v.string("path") == selectedFile { Image(systemName:"checkmark") }
                    }
                }.disabled(!v.yes("directory") && host?.supports("files.read") != true)
            }
        } else {
            Button("返回文件夹",systemImage:"arrow.left") { directory(path) }
            if result["text"] != nil { Section(selectedFile) { code(result.string("text")) } }
        }
    }
    private func code(_ text:String) -> some View {
        VStack(alignment:.leading,spacing:10) {
            Button("复制内容",systemImage:"doc.on.doc") {
                UIPasteboard.general.setItems([["public.utf8-plain-text":text]],options:[.localOnly:true])
            }.buttonStyle(.borderless)
            ScrollView([.vertical,.horizontal]) {
                PetiteCodeText(text:text)
                    .frame(maxWidth:.infinity,alignment:.leading)
            }.frame(maxHeight:400)
        }
    }
    @ViewBuilder private var changes: some View {
        if method == "changes.list" {
            sectionRows("变更与快照","changes") { v in
                Button {
                    heading = v.string("path")
                    selectedChange = v.string("taskId") + "/" + v.string("path")
                    run("changes.preview",["taskId":.string(v.string("taskId")),"path":.string(v.string("path"))])
                } label: {
                    HStack {
                        Label(v.string("path"),systemImage:v.yes("restored") ? "checkmark.circle" : "doc.text")
                        Spacer()
                        Text(verbatim:v.yes("restored") ? "已恢复" : v.string("kind")).font(.caption).foregroundStyle(style.muted)
                        if selectedChange == v.string("taskId") + "/" + v.string("path") { Image(systemName:"checkmark") }
                    }
                }.disabled(host?.supports("changes.preview") != true)
            }
        } else {
            Button("返回变更列表",systemImage:"arrow.left") { run("changes.list") }
            Section(heading) {
                if result.yes("conflict") { Text("原件又有修改，请在原机检查。") }
                if result["beforeSize"] != nil && result["afterSize"] != nil {
                    Text(verbatim:sizeLabel(result.number("beforeSize")) + " → " + sizeLabel(result.number("afterSize")))
                }
                if result.yes("binary") { Text("二进制文件，请在原机查看。") }
                else {
                    if result["diff"] != nil { DisclosureGroup("差异") { code(result.string("diff")) } }
                    if result["before"] != nil { DisclosureGroup("修改前") { code(result.string("before")) } }
                    if result["after"] != nil { DisclosureGroup("修改后") { code(result.string("after")) } }
                    if result["current"] != nil { DisclosureGroup("现在") { code(result.string("current")) } }
                }
                Text("还原或另存快照请在项目电脑上操作。").font(.caption).foregroundStyle(style.muted)
            }
        }
    }
    @ViewBuilder private var noteList: some View {
        if method == "notes.list" {
            action("notes.save","新增备忘","square.and.pencil") { noteID = ""; heading = ""; notes = ""; start("notes.save") }
            sectionRows("项目备忘","notes") { v in
                Button {
                    noteID = v.string("id"); heading = v.string("title"); notes = v.string("text"); start("notes.save")
                } label: {
                    VStack(alignment:.leading,spacing:4) {
                        Text(verbatim:v.string("title")).font(.headline)
                        Text(verbatim:v.string("text")).font(.caption).foregroundStyle(style.muted).lineLimit(2)
                    }
                }
            }
        } else {
            Button("返回备忘列表",systemImage:"arrow.left") { run("notes.list") }
            Section("项目备忘") {
                if canEditNote {
                    let title = heading.trimmingCharacters(in:.whitespacesAndNewlines)
                    TextField("标题",text:$heading)
                    TextEditor(text:$notes).frame(minHeight:170)
                    action("notes.save","保存到原机","checkmark") {
                        var fields: PetiteFields = ["title":.string(title),"text":.string(notes)]
                        if !noteID.isEmpty { fields["id"] = .string(noteID) }
                        run("notes.save",fields)
                    }.disabled(title.isEmpty || notes.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                } else {
                    Text(verbatim:heading).font(.headline)
                    Text(verbatim:notes).textSelection(.enabled)
                }
            }
        }
    }
    @ViewBuilder private var workbench: some View {
        if !result.yes("shared") {
            Text("请先在原机开启该项目的工作台共享。")
        } else {
            sectionRows("清单与提醒","notes") { v in
                DisclosureGroup((v.yes("completed") ? "✓ " : "") + v.string("title")) {
                    Text(verbatim:v.string("text")).textSelection(.enabled)
                    if v.number("attachment_count") > 0 {
                        Text(verbatim:v.number("attachment_count").formatted() + " 个原机附件").font(.caption)
                    }
                    let items = v.rows("items")
                    ForEach(items.indices,id:\.self) { i in
                        Label(items[i].string("text"),systemImage:items[i].yes("done") ? "checkmark.square" : "square")
                    }
                    if v.number("remind_at") > 0 { Text(Date(timeIntervalSince1970:v.number("remind_at")),format:.dateTime) }
                }
            }
            sectionRows("自动化","flows") { v in
                VStack(alignment:.leading) {
                    Text(verbatim:v.string("name")).font(.headline)
                    Text(verbatim:(v.yes("enabled") ? "启用" : "暂停") + " · " + v.string("schedule") + " · " + v.string("status"))
                    Text(verbatim:v.rows("steps").map{$0.string("kind")}.joined(separator:" → ")).font(.caption)
                    if v.number("next_at") > 0 { Text(Date(timeIntervalSince1970:v.number("next_at")),format:.dateTime).font(.caption) }
                }
            }
            if result.yes("more") { Text("更多记录请在原机查看。") }
        }
    }
    private func clearChoice() {
        guard model.key == bound else { return }
        model.turn.resetModel()
        dismiss()
    }
    private var modelPanel: some View {
        Section("当前对话") {
            Picker("订阅 CLI",selection:$provider) {
                Text("跟随原机").tag("")
                let available = (host?.providers ?? []).filter(\.available)
                ForEach(available) { item in Text(verbatim:item.title).tag(item.id) }
                if !provider.isEmpty && !available.contains(where:{ $0.id == provider }) {
                    Text(verbatim:provider).tag(provider)
                }
            }.disabled(lockedProvider != nil || loading)
            .onChange(of:provider) { old,_ in
                if !old.isEmpty || !result.isEmpty { result = [:]; choice = ""; effort = ""; lastRead = nil }
            }
            Button("读取 CLI 模型") { run("models.list",["provider":.string(provider)]) }.disabled(provider.isEmpty || loading)
            Picker("模型",selection:$choice) {
                Text("默认模型").tag("")
                let rows = result.rows("models")
                ForEach(rows.indices,id:\.self) { i in
                    Text(verbatim:rows[i].string("displayName").isEmpty ? rows[i].string("model") : rows[i].string("displayName"))
                        .tag(rows[i].string("model"))
                }
                if !choice.isEmpty && !rows.contains(where:{ $0.string("model") == choice }) { Text(verbatim:choice).tag(choice) }
            }.onChange(of:choice) { old,_ in if !old.isEmpty { effort = "" } }
            Picker("思考强度",selection:$effort) {
                Text("默认强度").tag("")
                ForEach(levels,id:\.self) { level in Text(verbatim:level).tag(level) }
                if !effort.isEmpty && !levels.contains(effort) { Text(verbatim:effort).tag(effort) }
            }
            Button("恢复默认") { clearChoice() }.disabled(loading)
            Button("保存到当前对话") {
                guard model.key == bound else { return }
                if !sessionID.isEmpty {
                    run("sessions.configure",["model":.string(choice),"effort":.string(effort)])
                } else {
                    model.turn.provider = provider.isEmpty || lockedProvider != nil ? nil : provider
                    model.turn.model = choice.isEmpty ? nil : choice
                    model.turn.effort = effort.isEmpty ? nil : effort
                }
                dismiss()
            }.disabled(loading)
            Text("只改当前对话。新会话使用设置里的默认模型和思考。").font(.footnote).foregroundStyle(style.muted)
        }
    }
}
