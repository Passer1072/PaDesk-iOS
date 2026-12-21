import SwiftUI

/// A new sheet captures a specific device, project and session. Never retarget
/// a late command response when the workspace has since changed.
struct PetiteTools: View {
    let model: PetiteClient
    let api: API
    var steer: String? = nil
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
    @State private var provider = ""
    @State private var choice = ""
    @State private var effort = ""
    @State private var approval = false
    @State private var generation = 0
    private var host: PetiteWorkspace.Computer? { model.pc }
    private var thread: PetiteWorkspace.Thread? { model.selectedThread }
    private var levels: [String] {
        result.rows("models").first(where:{ $0.string("model") == choice })?.strings("levels") ?? []
    }
    private func start(_ selection:String) {
        generation += 1
        method = selection; result = [:]; issue = ""; loading = false
    }
    private func run(_ op:String,_ params:PetiteFields = [:]) {
        guard !loading else { return }
        start(op)
        let ticket = generation
        loading = true
        Task {
            defer { if generation == ticket { loading = false } }
            do {
                guard let pc = host,bound == model.key else { throw PaError.invalid("项目已切换，请重新打开工具。") }
                let request = try PetiteCommand(host:pc,project:model.project,session:model.session,method:op,params:params)
                let response = try await api.performPetite(request)
                guard ticket == generation, model.key == bound else { return }
                result = response
                switch op {
                case "sessions.archive":
                    model.choose(pc.id,model.project); dismiss()
                    await model.refresh(api)
                case "sessions.rename":
                    await model.refresh(api)
                    dismiss()
                case "sessions.fork": openSession(response.string("id"))
                case "sessions.steer":
                    guard response.yes("accepted") else { throw PaError.mismatch }
                    dismiss()
                case "notes.save": loading = false; run("notes.list")
                case "sessions.compact":
                    guard response.yes("compacted") else { throw PaError.mismatch }
                    loading = false; run("sessions.context")
                case "models.list":
                    if !response.rows("models").contains(where:{ $0.string("model") == choice }) { choice = ""; effort = "" }
                default: break
                }
            } catch { if generation == ticket { issue = error.localizedDescription } }
        }
    }
    private func openSession(_ id:String) {
        guard !id.isEmpty,let pc = host,model.key == bound else { return }
        model.choose(pc.id,model.project,id)
        dismiss()
        Task {
            await model.refresh(api)
            if model.session == id { onSession() }
        }
    }
    private var pageTitle: String {
        if configure { return "本轮模型与思考强度" }
        if steer != nil { return "调整当前任务" }
        return "项目工具"
    }
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Label([host?.name,model.current?.name,thread?.title].compactMap{$0}.joined(separator:" · "),systemImage:"desktopcomputer")
                        .foregroundStyle(style.muted).font(.subheadline)
                    if loading { ProgressView("正在等待原机回执…") }
                    if !issue.isEmpty { Text(verbatim:issue).foregroundStyle(.red) }
                }
                if configure { modelPanel }
                else if let task = steer { steering(task) }
                else if method.isEmpty { index }
                else if !loading { content }
            }.page(style).navigationTitle(pageTitle).navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement:.cancellationAction) { Button("关闭") { dismiss() } }
                    if !method.isEmpty && !configure && steer == nil {
                        ToolbarItem(placement:.topBarTrailing) {
                            Button("全部工具") { start("") }
                        }
                    }
                }
                .onAppear {
                    bound = model.key
                    provider = thread?.provider ?? model.turn.provider ?? ""
                    choice = model.turn.model ?? ""
                    effort = model.turn.effort ?? ""
                }
                .onDisappear { generation += 1 }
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
                Button(method == "sessions.fork" ? "创建分支" : "保存名称") { run(method,["title":.string(heading)]) }
                    .disabled(heading.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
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
            TextField("关键词",text:$query)
            Button("搜索") { run("sessions.search",["query":.string(query)]) }.disabled(query.isEmpty)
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
            Text(verbatim:result.string("model") + " · " + result.string("effort"))
            let total = result.number("total"), used = result.number("used")
            if result.yes("available"), total > 0 {
                ProgressView(value:min(max(used/total,0),1))
                Text(verbatim:used.formatted() + " / " + total.formatted() + " tokens").font(.subheadline.monospacedDigit())
                Text(verbatim:result.string("source")).font(.caption)
            } else { Text("原生工具尚未报告用量。").foregroundStyle(style.muted) }
            if result.yes("compactable") && host?.supports("sessions.compact") == true {
                Button("压缩上下文") { approval = true }
            }
        }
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
                    else { heading = v.string("name"); run("files.read",["path":.string(v.string("path"))]) }
                } label: {
                    Label(v.string("name"),systemImage:v.yes("directory") ? "folder" : "doc.text")
                }.disabled(!v.yes("directory") && host?.supports("files.read") != true)
            }
        } else {
            Button("返回文件夹",systemImage:"arrow.left") { directory(path) }
            Section(heading) { code(result.string("text")) }
        }
    }
    private func code(_ text:String) -> some View {
        VStack(alignment:.leading,spacing:10) {
            Button("复制内容",systemImage:"doc.on.doc") { UIPasteboard.general.string = text }.buttonStyle(.borderless)
            ScrollView([.vertical,.horizontal]) {
                Text(verbatim:text).font(.system(.caption,design:.monospaced)).textSelection(.enabled)
                    .frame(maxWidth:.infinity,alignment:.leading)
            }.frame(maxHeight:400)
        }
    }
    @ViewBuilder private var changes: some View {
        if method == "changes.list" {
            sectionRows("变更与快照","changes") { v in
                Button {
                    heading = v.string("path")
                    run("changes.preview",["taskId":.string(v.string("taskId")),"path":.string(heading)])
                } label: {
                    Label(v.string("path"),systemImage:v.yes("restored") ? "checkmark.circle" : "doc.text")
                }.disabled(host?.supports("changes.preview") != true)
            }
        } else {
            Button("返回变更列表",systemImage:"arrow.left") { run("changes.list") }
            Section(heading) {
                if result.yes("conflict") { Text("原件又有修改，请在原机检查。") }
                if result.yes("binary") { Text("二进制文件，请在原机查看。") }
                else {
                    if result["diff"] != nil { DisclosureGroup("差异") { code(result.string("diff")) } }
                    DisclosureGroup("修改前") { code(result.string("before")) }
                    DisclosureGroup("修改后") { code(result.string("after")) }
                    DisclosureGroup("现在") { code(result.string("current")) }
                }
            }
        }
    }
    @ViewBuilder private var noteList: some View {
        if method == "notes.list" {
            action("notes.save","新增备忘","square.and.pencil") { noteID = ""; heading = ""; notes = ""; start("notes.save") }
            sectionRows("项目备忘","notes") { v in
                Button(v.string("title")) {
                    noteID = v.string("id"); heading = v.string("title"); notes = v.string("text"); start("notes.save")
                }
            }
        } else {
            Section("项目备忘") {
                TextField("标题",text:$heading)
                TextEditor(text:$notes).frame(minHeight:170)
                action("notes.save","保存到原机","checkmark") {
                    var fields: PetiteFields = ["title":.string(heading),"text":.string(notes)]
                    if !noteID.isEmpty { fields["id"] = .string(noteID) }
                    run("notes.save",fields)
                }.disabled(heading.isEmpty || notes.isEmpty)
            }
        }
    }
    @ViewBuilder private var workbench: some View {
        if !result.yes("shared") {
            Text("请先在原机开启该项目的工作台共享。")
        } else {
            sectionRows("清单与提醒","notes") { v in
                DisclosureGroup(v.string("title")) {
                    Text(verbatim:v.string("text"))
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
    private func steering(_ task:String) -> some View {
        Section("调整正在执行的任务") {
            TextField("输入新的方向",text:$notes,axis:.vertical).lineLimit(2...8)
            Button("发给原机会话") { run("sessions.steer",["taskId":.string(task),"text":.string(notes)]) }
                .disabled(notes.isEmpty || loading)
        }
    }
    private var modelPanel: some View {
        Section("仅此一轮") {
            Picker("订阅 CLI",selection:$provider) {
                Text("跟随原机").tag("")
                let available = (host?.providers ?? []).filter(\.available)
                ForEach(available) { item in Text(verbatim:item.title).tag(item.id) }
                if !provider.isEmpty && !available.contains(where:{ $0.id == provider }) {
                    Text(verbatim:provider).tag(provider)
                }
            }.disabled(thread?.provider != nil || loading)
            .onChange(of:provider) { old,_ in
                if !old.isEmpty { result = [:]; choice = ""; effort = "" }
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
            Button("应用到本轮") {
                guard model.key == bound else { return }
                model.turn.provider = provider.isEmpty || thread?.provider != nil ? nil : provider
                model.turn.model = choice.isEmpty ? nil : choice
                model.turn.effort = effort.isEmpty ? nil : effort
                dismiss()
            }.disabled(loading)
            Text("CLI 使用订阅额度，发送后恢复原有选择。").font(.footnote).foregroundStyle(style.muted)
        }
    }
}
