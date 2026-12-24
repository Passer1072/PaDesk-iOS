import SwiftUI

struct DotConfigurationPage: View {
    let model: DotSession
    @State private var loaded: DotConfiguration?
    @State private var issue: String?

    var body: some View {
        Group {
            if let loaded { DotConfigurationForm(model:model,initial:loaded) }
            else if let issue { StatusLine(message:issue) { Task { await load() } } }
            else { ProgressView("正在读取账号设置…") }
        }.navigationTitle("PaDot 设置").task { if loaded == nil { await load() } }
    }
    private func load() async {
        issue = nil
        do { loaded = try await model.api.dotConfiguration() }
        catch { issue = error.localizedDescription }
    }
}

struct DotModePicker: View {
    @Binding var mode: String
    var body: some View {
        Picker("审批方式",selection:$mode) {
            Text("手动授权").tag("manual")
            Text("自动授权").tag("auto")
            Text("无需授权").tag("never")
        }
        Text(mode == "manual" ? "需要额外权限时，由你逐次决定。" :
             mode == "auto" ? "自动核对授权范围，仍需你决定的操作会发起询问。" : "跳过需要确认的操作，保留已完成的成果。")
            .font(.footnote).foregroundStyle(.secondary)
    }
}

struct DotEffortPicker: View {
    var label = "推理强度"
    var background = false
    @Binding var effort: String
    var body: some View {
        Picker(label,selection:$effort) {
            Text("跟随默认").tag("")
            if !background {
                Text("关闭").tag("none")
                Text("最低").tag("minimal")
            }
            Text("低").tag("low")
            Text("中").tag("medium")
            Text("高").tag("high")
            Text("最高").tag("xhigh")
        }
    }
}

struct DotModelLink: View {
    let api: API
    let provider, label, fallback: String
    @Binding var catalog: DotModels?
    @Binding var value: String
    var body: some View {
        NavigationLink {
            DotCatalogView(api:api,provider:provider,inherited:"",catalog:$catalog,choice:$value,inheritLabel:fallback)
        } label: {
            VStack(alignment:.leading,spacing:4) {
                Text(verbatim:label).font(.footnote).foregroundStyle(.secondary)
                Text(verbatim:value.isEmpty ? (fallback.isEmpty ? "请选择可用的模型" : fallback) : value)
                if !value.isEmpty, let pricing = catalog?.row(provider,id:value)?.pricing, !pricing.caption.isEmpty {
                    Text(verbatim:pricing.caption + " / 百万 token").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

private struct DotConfigurationForm: View {
    let model: DotSession
    @Environment(\.deskStyle) private var style
    @Environment(\.dismiss) private var dismiss
    @State private var base: DotConfiguration
    @State private var draft: DotConfiguration
    @State private var catalog: DotModels?
    @State private var saving = false
    @State private var confirm = false
    @State private var issue: String?
    @State private var conflict: DotConfiguration?
    @State private var differences = ""
    @State private var deleting: DotConfiguration.Preset?

    init(model: DotSession, initial: DotConfiguration) {
        self.model = model
        _base = State(initialValue:initial)
        _draft = State(initialValue:initial)
    }

    var body: some View {
        Form {
            Section {
                NavigationLink("偏好与审批") { preferences }
                NavigationLink("服务商与默认模型") { models }
                NavigationLink("提示词预设") { presets }
                NavigationLink("从 Petite 导入") { DotImportPage(draft:$draft) }
            } header: { Text("当前账号") } footer: {
                Text("修改后点右上角「保存」同步到其他设备。服务密钥请在「服务授权」中单独管理。")
            }.listRowBackground(style.card)
            Section {
                NavigationLink("管理长期记忆") { DotMemoryPage(model:model) }
                NavigationLink("Petite 项目") { DotSuiteProjects(model:model) }
            } footer: {
                Text("记忆与项目授权单独保存。")
            }.listRowBackground(style.card)
        }
        .page(style).disabled(saving).privacySensitive()
        .toolbar {
            ToolbarItem(placement:.confirmationAction) {
                if saving { ProgressView() }
                else {
                    Button("保存") {
                        if draft.confirmChanges(from:base) != nil { confirm = true }
                        else { save() }
                    }
                }
            }
        }
        .task { if catalog == nil { catalog = try? await model.api.dotModels() } }
        .alert("确认同步账号设置？",isPresented:$confirm) {
            Button("保存") { save() }
            Button("取消",role:.cancel) {}
        } message: { Text(verbatim:draft.confirmChanges(from:base) ?? "") }
        .alert("设置有冲突",isPresented:Binding(get:{ conflict != nil },set:{ if !$0 { conflict = nil } }),
               presenting:conflict) { remote in
            Button("保留本机冲突项") { resolve(remote,local:true) }
            Button("采用云端冲突项") { resolve(remote,local:false) }
            Button("取消",role:.cancel) {}
        } message: { _ in Text(verbatim:differences + "\n其他更改会自动合并，核对后请再次保存。") }
        .alert("PaDot 设置",isPresented:Binding(get:{ issue != nil },set:{ if !$0 { issue = nil } })) {
            Button("好",role:.cancel) {}
        } message: { Text(verbatim:issue ?? "") }
    }

    private var preferences: some View {
        Form {
            Section("个人偏好") {
                TextField("希望 PaDot 怎么称呼你",text:$draft.nickname)
                TextField("表达风格",text:$draft.tone,axis:.vertical).lineLimit(1...4)
                TextField("角色与工作习惯",text:$draft.persona,axis:.vertical).lineLimit(3...12)
            }.listRowBackground(style.card)
            Section("能力与权限") {
                Picker("网络检索",selection:$draft.search) {
                    Text("关闭").tag("off")
                    Text("自动判断").tag("auto")
                    Text("要求联网").tag("on")
                }
                DotModePicker(mode:$draft.mode)
                Toggle("使用我的记忆",isOn:$draft.memory)
                Text("关闭后保留原有记忆，新任务不再使用。").font(.footnote).foregroundStyle(style.muted)
            }.listRowBackground(style.card)
        }.page(style).navigationTitle("偏好与审批").scrollDismissesKeyboard(.interactively)
    }

    private var models: some View {
        Form {
            Section("服务商与接口") {
                Picker("服务商",selection:Binding(get:{ draft.provider },set:{ draft.chooseProvider($0,catalog:catalog,base:base) })) {
                    Text("OpenAI").tag("openai")
                    Text("DeepSeek").tag("deepseek")
                }
                Picker("接口",selection:$draft.api) {
                    Text("Responses").tag("responses")
                    Text("Chat Completions").tag("chat")
                }.disabled(draft.provider != "openai")
                DotModelLink(api:model.api,provider:draft.provider,label:"新会话默认模型",fallback:"",catalog:$catalog,value:$draft.model)
                DotEffortPicker(effort:$draft.effort)
            }.listRowBackground(style.card)
            if let route = Binding($draft.routing) {
                Section {
                    Picker("调度",selection:route.mode) {
                        Text("智能选择").tag("auto")
                        Text("固定模型").tag("fixed")
                    }
                    if route.wrappedValue.mode == "auto" {
                        DotModelLink(api:model.api,provider:draft.provider,label:"前台快速响应",fallback:"自动选择",
                                     catalog:$catalog,value:route.fast_model)
                        DotModelLink(api:model.api,provider:draft.provider,label:"后台复杂任务",fallback:"自动选择",
                                     catalog:$catalog,value:route.background_model)
                        DotEffortPicker(label:"后台默认推理强度",background:true,effort:route.background_effort)
                    }
                } header: { Text("前台与后台") } footer: {
                    Text("手动选择或预设绑定的模型优先。切换服务商后请核对各预设的模型。")
                }.listRowBackground(style.card)
            }
        }.page(style).navigationTitle("默认模型")
    }

    private var presets: some View {
        List {
            Section {
                Picker("启用预设",selection:Binding(get:{ draft.preset },set:{ value in
                    if draft.preset != value { draft.preset = value; draft.manual_model = ""; draft.manual_effort = "" }
                })) {
                    ForEach(draft.presets) { Text(verbatim:$0.name).tag($0.id) }
                }
            } footer: { Text("切换预设将重置之前手动选择的模型与推理强度。") }.listRowBackground(style.card)
            Section("编辑预设") {
                ForEach($draft.presets) { $item in
                    NavigationLink {
                        DotPresetEditor(api:model.api,provider:draft.provider,defaults:draft.defaults,catalog:$catalog,preset:$item)
                    } label: {
                        VStack(alignment:.leading) {
                            Text(verbatim:item.name.isEmpty ? "未命名" : item.name)
                            Text(verbatim:item.model.isEmpty ? "跟随账号" : item.model).font(.caption).foregroundStyle(style.muted)
                        }
                    }.swipeActions {
                        if item.id != draft.preset {
                            Button("移除",role:.destructive) { deleting = item }
                        }
                    }
                }
                Button("新建预设",systemImage:"plus") {
                    let parts = draft.defaults
                    draft.presets.append(.init(sections:parts))
                }.disabled(draft.presets.count >= 40)
            }.listRowBackground(style.card)
        }.page(style).navigationTitle("提示词预设")
        .alert("移除预设？",isPresented:Binding(get:{ deleting != nil },set:{ if !$0 { deleting = nil } }),presenting:deleting) { item in
            Button("移除",role:.destructive) { if item.id != draft.preset { draft.presets.removeAll { $0.id == item.id } } }
            Button("取消",role:.cancel) {}
        } message: { item in Text(verbatim:item.name) }
    }

    private func resolve(_ remote: DotConfiguration,local: Bool) {
        do {
            draft = try draft.reconcile(base:base,cloud:remote,useLocal:local).draft
            base = remote
        } catch { issue = error.localizedDescription }
    }

    private func save() {
        guard !saving, model.active else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                try draft.validate(from:base,catalog:catalog)
                let changes = try draft.patch(from:base)
                guard changes.count > 1 else { dismiss(); return }
                do {
                    _ = try await model.api.dotSaveConfiguration(changes)
                    await model.refresh()
                    dismiss()
                } catch PaError.api(409,_) {
                    let fresh = try await model.api.dotConfiguration()
                    let merged = try draft.reconcile(base:base,cloud:fresh,useLocal:false)
                    if merged.conflicts.isEmpty {
                        base = fresh
                        draft = merged.draft
                        issue = "已合并其他设备的更改，请核对后再保存。"
                    } else {
                        differences = merged.conflicts.joined(separator:"\n")
                        conflict = fresh
                    }
                }
            } catch { issue = error.localizedDescription }
        }
    }
}
