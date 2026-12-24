import SwiftUI

struct DotPreferenceView: View {
    let model: DotSession
    @Environment(\.deskStyle) private var style
    @Environment(\.dismiss) private var dismiss
    @State private var profile: DotProfile?
    @State private var choices: DotChoices?
    @State private var catalog: DotModels?
    @State private var error: String?
    @State private var saving = false
    @State private var childModel = ""
    @State private var childEffort = ""

    var body: some View {
        Form {
            if let error {
                StatusLine(message:error) { Task { await load() } }
            }
            if let profile, let selected = choices {
                Section {
                    Picker("预设",selection:Binding(get:{ selected.preset },set:{ choices?.selectPreset($0) })) {
                        ForEach(profile.presets) { item in Text(verbatim:item.name).tag(item.id) }
                    }
                    modelLink(profile,selected)
                    Picker("推理强度",selection:Binding(get:{ selected.manual_effort },set:{ choices?.manual_effort = $0 })) {
                        Text("跟随预设").tag("")
                        Text("关闭").tag("none")
                        Text("最低").tag("minimal")
                        Text("低").tag("low")
                        Text("中").tag("medium")
                        Text("高").tag("high")
                        Text("最高").tag("xhigh")
                    }
                    Picker("子代理模型",selection:$childModel) {
                        Text("跟随主模型").tag("")
                        if !selected.manual_model.isEmpty { Text(verbatim:selected.manual_model).tag(selected.manual_model) }
                    }
                    Picker("子代理思考",selection:$childEffort) {
                        Text("跟随主模型").tag("")
                        Text("关闭").tag("none")
                        Text("低").tag("low")
                        Text("中").tag("medium")
                        Text("高").tag("high")
                    }.disabled(childModel.isEmpty)
                } header: {
                    Text(verbatim:profile.provider)
                } footer: {
                    Text("只改当前对话。新会话使用 PaDot 设置里的默认模型和思考。")
                }.listRowBackground(style.card)
                Button("保存选择") {
                    saving = true
                    Task {
                        defer { saving = false }
                        do {
                            try await model.saveThread(model:selected.manual_model,effort:selected.manual_effort,
                                                       childModel:childModel,childEffort:childEffort)
                            dismiss()
                        }
                        catch PaError.api(409,_) {
                            self.choices = nil
                            self.error = "设置已在其他设备上更改，请重新加载后再选择。"
                        } catch { self.error = error.localizedDescription }
                    }
                }.buttonStyle(PrimaryAction()).listRowBackground(Color.clear)
                    .disabled(catalog?.row(profile.provider,id:selected.resolved(profile))?.selectable != true)
            } else if error == nil { ProgressView() }
        }
        .disabled(saving).page(style).navigationTitle("模型与预设")
        .task {
            if choices == nil { await load() }
            childModel = model.currentThread.child_model ?? ""
            childEffort = model.currentThread.child_effort ?? ""
        }
    }
    private func modelLink(_ p:DotProfile, _ selected:DotChoices) -> some View {
        let key = selected.resolved(p)
        let row = catalog?.row(p.provider,id:key)
        return NavigationLink {
            DotCatalogView(api:model.api,provider:p.provider,inherited:selected.inherited(p),
                           catalog:$catalog,choice:Binding(get:{ choices?.manual_model ?? "" },
                                                           set:{ choices?.manual_model = $0 }))
        } label: {
            VStack(alignment:.leading,spacing:5) {
                Text(selected.manual_model.isEmpty ? "模型 · 跟随预设" : "模型")
                    .font(.caption).foregroundStyle(style.muted)
                Text(verbatim:key).font(.body.bold())
                if let pricing = row?.pricing, !pricing.caption.isEmpty {
                    Text(verbatim:pricing.caption + " / 百万 token").font(.caption).foregroundStyle(style.muted)
                }
                if let reason = row?.restriction {
                    Text(verbatim:reason).font(.caption).foregroundStyle(style.warning)
                } else if row == nil {
                    Text("此模型不在当前目录中，请刷新或选择其他模型。").font(.caption).foregroundStyle(style.warning)
                }
            }.padding(.vertical,4)
        }
    }
    private func load() async {
        error = nil
        do {
            let p = try await model.api.dotProfile()
            let list = try await model.api.dotModels()
            profile = p
            var selected = DotChoices(p)
            if let chosen = model.currentThread.model, !chosen.isEmpty { selected.manual_model = chosen }
            if let chosen = model.currentThread.effort, !chosen.isEmpty { selected.manual_effort = chosen }
            choices = selected
            catalog = list
        } catch { self.error = error.localizedDescription }
    }
}

struct DotCatalogView: View {
    let api: API
    let provider: String
    let inherited: String
    @Binding var catalog: DotModels?
    @Binding var choice: String
    var inheritLabel = "跟随预设"
    @Environment(\.deskStyle) private var style
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @State private var query = ""
    @State private var loading = false
    @State private var issue: String?
    private var source: DotModels.Source? { catalog?.sources?.first { $0.provider == provider } }

    var body: some View {
        let rows = catalog?.rows(provider,filter:query) ?? []
        return List {
            if let issue { StatusLine(message:issue) { Task { await refresh() } } }
            Section {
                if let source {
                    HStack {
                        Text(verbatim:source.label)
                        Spacer()
                        if let stamp = source.updated_at, stamp > 0 {
                            Text(Date(timeIntervalSince1970:TimeInterval(stamp)),format:.dateTime.month().day().hour().minute())
                        }
                    }.font(.caption).foregroundStyle(style.muted)
                }
                if query.isEmpty && !inheritLabel.isEmpty {
                    Button { choice = ""; dismiss() } label: {
                        HStack {
                            Text(verbatim:inheritLabel)
                            Text(verbatim:inherited).font(.caption).foregroundStyle(style.muted)
                            Spacer()
                            if choice.isEmpty { Image(systemName:"checkmark").foregroundStyle(style.accent) }
                        }.frame(minHeight:40)
                    }.disabled((!inherited.isEmpty && catalog?.row(provider,id:inherited)?.selectable != true) || loading)
                }
            } header: { Text(verbatim:provider) }.listRowBackground(style.card)
            Section {
                ForEach(rows) { item in row(item) }
                if rows.isEmpty && !loading {
                    Text(query.isEmpty ? "尚无可列出的模型" : "没有匹配的模型").foregroundStyle(style.muted)
                }
            } header: { Text("每百万 token · 美元") }.listRowBackground(style.card)
        }
        .page(style)
        .searchable(text:$query,prompt:"搜索模型名称")
        .navigationTitle("选择模型")
        .task { if catalog == nil { await refresh(force:false) } }
        .refreshable { await refresh() }
        .onChange(of:scene) { _, phase in
            if phase == .active { Task { await refresh(force:false) } }
        }
        .toolbar {
            ToolbarItem(placement:.primaryAction) {
                if loading { ProgressView() }
                else { Button("刷新",systemImage:"arrow.clockwise") { Task { await refresh() } } }
            }
        }
    }
    private func row(_ item: DotModels.Model) -> some View {
        Button { choice = item.id; dismiss() } label: {
            HStack {
                VStack(alignment:.leading,spacing:5) {
                    Text(verbatim:item.id).font(.body).foregroundStyle(item.selectable ? style.ink : style.muted)
                    if let pricing = item.pricing, !pricing.caption.isEmpty {
                        Text(verbatim:pricing.caption).font(.caption).foregroundStyle(style.muted)
                    }
                    if let reason = item.restriction {
                        Text(verbatim:reason).font(.caption).foregroundStyle(style.warning)
                    }
                }
                Spacer()
                if !choice.isEmpty && choice == item.id { Image(systemName:"checkmark").foregroundStyle(style.accent) }
            }.frame(minHeight:44).padding(.vertical,3).contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(!item.selectable || loading)
    }
    private func refresh(force:Bool = true) async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        do {
            catalog = try await api.dotModels(refresh:force)
            issue = nil
        } catch {
            if !Task.isCancelled { issue = error.localizedDescription }
        }
    }
}

struct DotUsageView: View {
    let api: API
    @Environment(\.deskStyle) private var style
    @State private var usage: DotUsage?
    @State private var profile: DotProfile?
    @State private var monthly = ""
    @State private var taskLimit = ""
    @State private var concurrency = 0
    @State private var busy = false
    @State private var changed = false
    @State private var confirmation: DotBudget?
    @State private var error: String?
    private var proposal: DotBudget? {
        guard let profile, let m = DotBudget.parse(monthly), let t = DotBudget.parse(taskLimit) else { return nil }
        return DotBudget(revision:profile.revision, monthly_micros:m, task_micros:t, concurrency:profile.concurrency == nil ? nil : concurrency)
    }

    var body: some View {
        List {
            if let error { StatusLine(message:error) { Task { await load() } } }
            if let u = usage {
                Section {
                    LabeledContent("本月可用",value:money(u.available)).font(.headline)
                    LabeledContent("本月已用",value:money(u.spent_micros))
                    LabeledContent("预留",value:money(u.reserved_micros))
                    LabeledContent("每月预算",value:money(u.monthly_micros))
                }.listRowBackground(style.card)
                if let profile {
                    Section {
                        amount("每月",value:$monthly)
                        amount("单任务",value:$taskLimit)
                        if profile.concurrency != nil {
                            Stepper("子代理并发上限  \(concurrency)",value:$concurrency,in:0...32)
                            if concurrency == 0 { Text("将暂停派发新子代理").font(.footnote).foregroundStyle(style.warning) }
                        }
                        if let draft = proposal {
                            if draft.monthly_micros == 0 || draft.task_micros == 0 {
                                Text("任一项为 0 将暂停新付费请求").font(.caption).foregroundStyle(style.warning)
                            }
                            Button("保存预算与并发") { confirmation = draft }
                                .disabled(draft.monthly_micros == profile.monthly_micros && draft.task_micros == profile.task_micros && draft.concurrency == profile.concurrency)
                        } else {
                            Text("请输入 0 至 100 万的金额，最多 6 位小数。").font(.caption).foregroundStyle(style.warning)
                        }
                        if profile.monthly_micros > 0 && profile.task_micros > 0 {
                            Button("暂停新付费请求",role:.destructive) {
                                confirmation = DotBudget(revision:profile.revision,monthly_micros:0,task_micros:profile.task_micros)
                            }
                        }
                    } header: { Text("账号预算（美元）") }.listRowBackground(style.card)
                }
                Section {
                    LabeledContent("执行中",value:"\(u.running) / \(u.concurrency)")
                    LabeledContent("后台待处理",value:"\(u.queued)")
                }.listRowBackground(style.card)
            } else if error == nil { ProgressView() }
        }.page(style).navigationTitle("用量与并发").task { await load() }
        .scrollDismissesKeyboard(.interactively)
        .disabled(busy)
        .toolbar { ToolbarItem(placement:.primaryAction) {
            Button("刷新",systemImage:"arrow.clockwise") { Task { await load() } }.disabled(busy)
        }}
        .alert("确认更改账号预算与并发？",isPresented:Binding(get:{ confirmation != nil },set:{ if !$0 { confirmation = nil } }),
               presenting:confirmation) { value in
            Button("取消",role:.cancel) {}
            Button("确认") { Task { await save(value) } }
        } message: { value in
            Text("每月 \(money(value.monthly_micros))，单任务 \(money(value.task_micros))。" +
                 (value.concurrency.map { "子代理并发上限 \($0)。" } ?? "") + "设置会同步至其他设备，已发出的请求仍可能计费。")
        }
        .alert("预算已更新",isPresented:$changed) { Button("好",role:.cancel) {} }
    }
    private func amount(_ title:String, value: Binding<String>) -> some View {
        LabeledContent(title) {
            TextField("0",text:value).keyboardType(.decimalPad)
                .multilineTextAlignment(.trailing).accessibilityLabel(title + "预算（美元）")
        }
    }
    private func money(_ value: Int) -> String {
        (Double(value) / 1_000_000).formatted(.currency(code:"USD").precision(.fractionLength(2...6)))
    }
    private func adopt(_ p: DotProfile) {
        profile = p
        monthly = DotBudget.display(p.monthly_micros)
        taskLimit = DotBudget.display(p.task_micros)
        concurrency = p.concurrency ?? 0
    }
    private func load() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let p = try await api.dotProfile()
            usage = try await api.dotUsage()
            adopt(p)
            error = nil
        } catch { self.error = error.localizedDescription }
    }
    private func save(_ value: DotBudget) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let saved = try await api.dotSaveBudget(value)
            adopt(saved)
            changed = true
            usage = nil
            usage = try await api.dotUsage()
            error = nil
        } catch PaError.api(409,_) {
            profile = nil
            error = "其他设备已修改设置，请刷新后重新填写预算。"
        } catch { self.error = error.localizedDescription }
    }
}

struct DotScheduleView: View {
    let api: API
    let projects: [DotProject]
    @Environment(\.deskStyle) private var style
    @State private var items: [DotSchedule] = []
    @State private var editing: DotSchedule?
    @State private var removing: DotSchedule?
    @State private var date = Date.now.addingTimeInterval(600)
    @State private var text = ""
    @State private var minutes = "0"
    @State private var project = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        List {
            if let error { StatusLine(message:error) { Task { await reload() } } }
            Section(editing == nil ? "新建定时任务" : "调整时间") {
                if let editing { Text(verbatim:editing.text) }
                else {
                    TextField("任务内容",text:$text,axis:.vertical).lineLimit(2...6)
                    if !projects.isEmpty {
                        Picker("关联项目",selection:$project) {
                            Text("不关联").tag("")
                            ForEach(projects) { p in Text(verbatim:p.caption).tag(p.id) }
                        }
                    }
                    HStack {
                        Text("重复间隔（分钟）")
                        TextField("0",text:$minutes).keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing).frame(minWidth:65)
                    }
                    Text("填 0 只执行一次，重复执行时至少间隔 5 分钟。").font(.caption).foregroundStyle(style.muted)
                }
                DatePicker("执行时间",selection:$date,in:Date.now...)
                    .datePickerStyle(.compact)
                Text(verbatim:TimeZone.current.identifier).font(.caption).foregroundStyle(style.muted)
                Button(editing == nil ? "创建定时任务" : "保存并启用") { save() }.frame(minHeight:44)
                if editing != nil { Button("取消调整") { edit(nil) } }
            }.listRowBackground(style.card)
            Section("已有计划") {
                ForEach(items) { item in schedule(item) }
                if items.isEmpty && !busy { Text("没有定时任务").foregroundStyle(style.muted) }
            }.listRowBackground(style.card)
        }
        .scrollDismissesKeyboard(.interactively)
        .alert("删除定时任务？",isPresented:Binding(get:{ removing != nil },set:{ if !$0 { removing = nil } }),
               presenting:removing) { item in
            Button("取消",role:.cancel) {}
            Button("删除",role:.destructive) {
                perform {
                    try await api.dotRemove(item)
                    if editing?.id == item.id { edit(nil) }
                }
            }
        } message: { item in Text(verbatim:item.text) }
        .disabled(busy).page(style).navigationTitle("定时任务")
        .task { await reload() }.refreshable { await reload() }
    }
    private func schedule(_ item: DotSchedule) -> some View {
        let date = Date(timeIntervalSince1970:TimeInterval(item.next_at))
        let seconds = item.interval_seconds
        let cadence = seconds == 0 ? "仅一次" : (seconds % 60 == 0 ? "每 \(seconds / 60) 分钟" : "每 \(seconds) 秒")
        return VStack(alignment:.leading,spacing:6) {
            Text(verbatim:item.text).lineLimit(4)
            Text(verbatim:"\(item.enabled ? "已启用" : "已停用") · \(cadence)").font(.caption).foregroundStyle(style.accent)
            Text(verbatim:date.formatted(date:.abbreviated,time:.shortened) + " · 本地时间")
                .font(.caption).foregroundStyle(style.muted)
            HStack {
                Button("调整时间") { edit(item) }.frame(minHeight:44)
                Button(item.enabled ? "暂停" : "启用") {
                    if !item.enabled && item.next_at <= Wire.now { edit(item) }
                    else { perform { try await api.dotChange(item.id,enabled:!item.enabled) } }
                }.frame(minHeight:44)
                Spacer()
                Button(role:.destructive) { removing = item } label: { Image(systemName:"trash").iconButton("删除计划") }
            }.buttonStyle(.borderless)
        }
    }
    private func edit(_ item: DotSchedule?) {
        editing = item
        date = Date(timeIntervalSince1970:TimeInterval(max(Wire.now+600,item?.next_at ?? 0)))
    }
    private func save() {
        let at = Int(date.timeIntervalSince1970)
        if let editing {
            perform {
                try await api.dotChange(editing.id,enabled:true,at:at)
                edit(nil)
            }
        } else {
            guard let n = Int(minutes), (0...527040).contains(n), n == 0 || n >= 5 else {
                error = "重复间隔请填 0 或 5 至 527040 分钟"; return
            }
            perform {
                try await api.dotSchedule(text:text,at:at,interval:n*60,project:project.isEmpty ? nil : project)
                project = ""
                text = ""
                minutes = "0"
                edit(nil)
            }
        }
    }
    private func perform(_ action: @escaping () async throws -> Void) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do { try await action(); await reload() }
            catch { self.error = error.localizedDescription }
        }
    }
    private func reload() async {
        do { items = try await api.dotSchedules(); error = nil }
        catch { self.error = error.localizedDescription }
    }
}
