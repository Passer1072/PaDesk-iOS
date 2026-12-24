import SwiftUI
import UniformTypeIdentifiers

struct DotPresetEditor: View {
    let api: API
    let provider: String
    let defaults: [DotConfiguration.Part]
    @Binding var catalog: DotModels?
    @Binding var preset: DotConfiguration.Preset
    @Environment(\.deskStyle) private var style

    var body: some View {
        List {
            Section("名称与模型") {
                TextField("预设名称",text:$preset.name)
                DotModelLink(api:api,provider:provider,label:"绑定模型",fallback:"跟随账号",catalog:$catalog,value:$preset.model)
                DotEffortPicker(effort:$preset.effort)
                NavigationLink("高级模型参数") { DotParameterEditor(params:$preset.params) }
            }.listRowBackground(style.card)
            Section {
                ForEach($preset.sections) { $part in
                    NavigationLink {
                        DotPartEditor(part:$part,standard:defaults.first { $0.id == part.id })
                    } label: {
                        VStack(alignment:.leading,spacing:4) {
                            Text(verbatim:part.title.isEmpty ? "新分段" : part.title)
                            Text(verbatim:part.enabled ? part.text : "已停用").lineLimit(2).font(.caption).foregroundStyle(style.muted)
                        }
                    }
                }.onMove { preset.sections.move(fromOffsets:$0,toOffset:$1) }
                 .onDelete { preset.sections.remove(atOffsets:$0) }
                Button("添加分段",systemImage:"plus") {
                    preset.sections.append(.init(title:"新分段"))
                }.disabled(preset.sections.count >= 100)
            } header: { Text("提示词分段") } footer: { Text("编辑后可拖动排序，左滑移除。") }
                .listRowBackground(style.card)
            Section("补充指令") {
                TextField("可选",text:$preset.instructions,axis:.vertical).lineLimit(2...10)
                DisclosureGroup("预览已启用的正文") {
                    Text(verbatim:preset.preview).textSelection(.enabled)
                }
            }.listRowBackground(style.card)
            Section("参考问答") {
                ForEach(preset.examples.indices,id:\.self) { index in
                    VStack(alignment:.leading,spacing:8) {
                        TextField("用户问题",text:example(index,\.user),axis:.vertical).lineLimit(1...8)
                        TextField("示例回答",text:example(index,\.assistant),axis:.vertical).lineLimit(2...10)
                    }
                }.onDelete { preset.examples.remove(atOffsets:$0) }
                 .onMove { preset.examples.move(fromOffsets:$0,toOffset:$1) }
                Button("添加问答",systemImage:"plus") {
                    preset.examples.append(.init())
                }.disabled(preset.examples.count >= 100)
            }.listRowBackground(style.card)
        }
        .page(style).navigationTitle("编辑预设")
        .scrollDismissesKeyboard(.interactively)
        .toolbar { EditButton() }
    }
    private func example(_ index:Int,_ field: WritableKeyPath<DotConfiguration.Example,String>) -> Binding<String> {
        Binding(get:{ preset.examples.indices.contains(index) ? preset.examples[index][keyPath:field] : "" },set:{ value in
            if preset.examples.indices.contains(index) { preset.examples[index][keyPath:field] = value }
        })
    }
}

private struct DotPartEditor: View {
    @Binding var part: DotConfiguration.Part
    let standard: DotConfiguration.Part?
    @Environment(\.deskStyle) private var style

    private func editing(_ key:WritableKeyPath<DotConfiguration.Part,String>) -> Binding<String> {
        Binding(get:{ part[keyPath:key] },set:{ input in
            if input != part[keyPath:key] { part[keyPath:key] = input; part.source = "custom" }
        })
    }
    var body: some View {
        Form {
            Section {
                Toggle("启用这一段",isOn:$part.enabled)
                TextField("分段标题",text:editing(\.title))
                TextField("提示词正文",text:editing(\.text),axis:.vertical).lineLimit(5...24)
            } footer: {
                Text(part.source == "default" ? "跟随默认内容更新" : part.source == "imported" ? "从 Petite 导入" : "保留个人修改")
            }.listRowBackground(style.card)
            if let standard {
                Section("默认内容 · v\(standard.version)") {
                    Text(verbatim:standard.title).bold()
                    Text(verbatim:standard.text).textSelection(.enabled)
                    Button("恢复此段默认内容") {
                        let enabled = part.enabled
                        part = standard
                        part.enabled = enabled
                    }
                }.listRowBackground(style.card)
            }
        }.page(style).navigationTitle("提示词分段")
    }
}

private struct DotParameterEditor: View {
    @Binding var params: [String:PetiteValue]
    @State private var input: [String:String] = [:]
    @State private var initialized = false
    @State private var issue: String?
    @Environment(\.deskStyle) private var style
    @Environment(\.dismiss) private var dismiss
    private func field(_ key:String) -> Binding<String> {
        Binding(get:{ input[key] ?? "" },set:{ input[key] = $0 })
    }
    var body: some View {
        Form {
            Section {
                ForEach(DotParameters.numbers.indices,id:\.self) { index in
                    let item = DotParameters.numbers[index]
                    LabeledContent(item.title) {
                        TextField("跟随模型",text:field(item.key)).multilineTextAlignment(.trailing)
                            .keyboardType(.numbersAndPunctuation)
                    }
                }
            } header: { Text("采样与上限") } footer: { Text("留空跟随模型。服务商可能忽略或拒绝不支持的参数。") }
                .listRowBackground(style.card)
            Section("输出与工具") {
                ForEach(DotParameters.options.indices,id:\.self) { index in
                    let item = DotParameters.options[index]
                    Picker(item.title,selection:field(item.key)) {
                        Text("跟随模型").tag("")
                        ForEach(item.values,id:\.self) { value in
                            Text(verbatim:value == "true" ? "开启" : value == "false" ? "关闭" : value).tag(value)
                        }
                    }
                }
                TextField("停止序列",text:field("stop"))
            }.listRowBackground(style.card)
            Section("JSON 对象（可选）") {
                ForEach(DotParameters.objects,id:\.self) { key in
                    DisclosureGroup(key) {
                        TextField("{}",text:field(key),axis:.vertical).lineLimit(2...12).font(.system(.body,design:.monospaced))
                    }
                }
            }.listRowBackground(style.card)
        }
        .textInputAutocapitalization(.never).autocorrectionDisabled().scrollDismissesKeyboard(.interactively)
        .page(style).navigationTitle("高级模型参数")
        .onAppear { if !initialized { input = DotParameters.display(params); initialized = true } }
        .toolbar {
            ToolbarItem(placement:.confirmationAction) {
                Button("应用") {
                    do { params = try DotParameters.updated(input,original:params); dismiss() }
                    catch { issue = error.localizedDescription }
                }
            }
        }
        .alert("参数无效",isPresented:Binding(get:{ issue != nil },set:{ if !$0 { issue = nil } })) {
            Button("好") {}
        } message: { Text(verbatim:issue ?? "") }
    }
}

struct DotImportPage: View {
    @Binding var draft: DotConfiguration
    @State private var choosing = false
    @State private var entries: [DotImportEntry] = []
    @State private var selected = Set<String>()
    @State private var issue: String?
    @Environment(\.deskStyle) private var style
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            Section {
                Text("选择 Petite 提示词导出或设置 JSON，在本机预览。只导入勾选的个人偏好和预设，不含密钥、目录、授权或会话。")
                    .font(.footnote).foregroundStyle(style.muted)
                Button("选择 JSON 文件",systemImage:"folder") { choosing = true }
                if let issue { Text(verbatim:issue).foregroundStyle(style.warning) }
            }.listRowBackground(style.card)
            ForEach(entries) { row in
                Section {
                    Toggle(isOn:Binding(get:{ selected.contains(row.id) },set:{
                        if $0 { selected.insert(row.id) } else { selected.remove(row.id) }
                    })) { Text(verbatim:row.label) }
                    DisclosureGroup("对比修改") {
                        Text("当前").font(.caption).foregroundStyle(style.muted)
                        Text(verbatim:row.before.isEmpty ? "无" : row.before)
                        Text("导入后").font(.caption).foregroundStyle(style.muted)
                        Text(verbatim:row.after)
                    }
                }.listRowBackground(style.card)
            }
            if !entries.isEmpty {
                Section {
                    Button("加入草稿（\(selected.count)）") {
                        do { try DotImportEntry.apply(entries,selected:selected,to:&draft); dismiss() }
                        catch { issue = error.localizedDescription }
                    }.disabled(selected.isEmpty)
                } footer: { Text("返回 PaDot 设置后点击「保存」才会同步。已绑定的模型和采样参数将保留。") }
                    .listRowBackground(style.card)
            }
        }.page(style).navigationTitle("从 Petite 导入")
        .fileImporter(isPresented:$choosing,allowedContentTypes:[.json]) { result in
            do {
                let url = try result.get()
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                issue = nil; selected = []; entries = []
                entries = try DotImportEntry.load(url,current:draft)
            } catch { issue = error.localizedDescription }
        }
    }
}
