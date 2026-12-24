import SwiftUI

struct DotMemoryPage: View {
    let model: DotSession
    @State private var items: [DotMemory] = []
    @State private var edit: DotMemory?
    @State private var text = ""
    @State private var busy = false
    @State private var issue: String?
    @State private var review: Change?
    @Environment(\.deskStyle) private var style
    @FocusState private var focused: Bool

    private enum Change {
        case edit(DotMemory,String)
        case remove(DotMemory)
        var deleting: Bool { if case .remove = self { return true }; return false }
    }

    var body: some View {
        Form {
            if let issue { Text(verbatim:issue).foregroundStyle(style.warning) }
            Section {
                TextField("希望 PaDot 长期记住什么",text:$text,axis:.vertical).lineLimit(2...10).focused($focused)
                HStack {
                    Button(edit == nil ? "添加记忆" : "保存修改") {
                        let input = text
                        if let edit { review = .edit(edit,input) }
                        else { run { try await model.api.dotRemember(input); reset() } }
                    }.disabled(text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty ||
                               text.utf8.count > 4096 || (edit == nil && items.count >= 128))
                    if edit != nil { Button("取消编辑",role:.cancel) { reset() } }
                }.buttonStyle(.borderless)
            } header: { Text("\(items.count) / 128 条 · \(text.utf8.count) / 4096 字节") } footer: {
                Text("单独同步到当前账号。在偏好中开启记忆后，新任务可使用已保存的内容。")
            }.listRowBackground(style.card)
            Section("我的记忆") {
                ForEach(items) { row in
                    VStack(alignment:.leading,spacing:8) {
                        Text(verbatim:row.text).textSelection(.enabled)
                        HStack {
                            Button("编辑") { edit = row; text = row.text; focused = true }
                            Spacer()
                            Button("删除",role:.destructive) { review = .remove(row) }
                        }.buttonStyle(.borderless)
                    }
                }
                if items.isEmpty && !busy { Text("暂无记忆").foregroundStyle(style.muted) }
            }.listRowBackground(style.card)
        }
        .page(style).navigationTitle("长期记忆").disabled(busy).privacySensitive()
        .toolbar {
            ToolbarItem(placement:.primaryAction) {
                if busy { ProgressView() }
                else { Button("刷新",systemImage:"arrow.clockwise") { run {} } }
            }
        }
        .alert(review?.deleting == true ? "删除记忆？" : "更新记忆？",
               isPresented:Binding(get:{ review != nil },set:{ if !$0 { review = nil } }),presenting:review) { item in
            Button("取消",role:.cancel) {}
            Button("确认",role:item.deleting ? .destructive : nil) {
                run {
                    switch item {
                    case .edit(let row,let input):
                        try await verify(row)
                        try await model.api.dotRemember(input,id:row.id)
                        reset()
                    case .remove(let row):
                        try await verify(row)
                        try await model.api.dotForget(row.id)
                        if edit?.id == row.id { reset() }
                    }
                }
            }
        } message: { _ in Text("修改或删除会同步到其他设备，停止进行中任务的后续步骤，并重置历史摘要。") }
        .onAppear { run {} }
    }
    private func verify(_ row:DotMemory) async throws {
        items = try await model.api.dotMemories()
        guard items.first(where:{ $0.id == row.id })?.text == row.text else {
            throw PaError.invalid("其他设备已修改这条记忆，请核对最新内容")
        }
    }
    private func reset() { focused = false; text = ""; edit = nil }
    private func run(_ action:@escaping @MainActor () async throws -> Void) {
        guard model.active, !busy else { return }
        busy = true
        issue = nil
        Task {
            defer { busy = false }
            do {
                try await action()
                if model.active { items = try await model.api.dotMemories() }
            } catch { issue = error.localizedDescription }
        }
    }
}

struct DotPolicyEditor: View {
    let model: DotSession
    let project: DotProject
    @Environment(\.deskStyle) private var style
    @Environment(\.dismiss) private var dismiss
    @State private var mode: String
    @State private var share: Bool
    @State private var provider: String
    @State private var confirm = false
    @State private var busy = false
    @State private var issue: String?

    init(model: DotSession, project: DotProject) {
        self.model = model
        self.project = project
        _mode = State(initialValue:project.mode)
        _share = State(initialValue:project.share_summary)
        _provider = State(initialValue:project.provider ?? model.profile?.provider ?? "openai")
    }
    var body: some View {
        Form {
            Section {
                Text(verbatim:project.name)
                DotModePicker(mode:$mode)
                Toggle("共享任务摘要",isOn:$share)
                if share {
                    Picker("仅授权此服务商",selection:$provider) {
                        Text("OpenAI").tag("openai")
                        Text("DeepSeek").tag("deepseek")
                    }
                }
            } footer: { Text("仅适用于此独立版项目，不授予其他资料的访问权限。") }.listRowBackground(style.card)
            if let issue { Text(verbatim:issue).foregroundStyle(style.warning) }
            Button("保存项目授权") { confirm = true }.disabled(busy)
        }.page(style).navigationTitle("项目授权")
        .alert("更新项目授权？",isPresented:$confirm) {
            Button("取消",role:.cancel) {}
            Button("保存") { save() }
        } message: {
            Text("待执行步骤会取消。" + (share ? "允许 \(provider) 读取项目摘要，已共享的内容可能无法追回。" : "不共享项目摘要。"))
        }
    }
    private func save() {
        guard !busy, model.active else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                _ = try await model.api.dotPolicy(project,mode:mode,provider:provider,share:share)
                try await model.reloadProjects()
                dismiss()
            } catch PaError.api(409,_) {
                try? await model.reloadProjects()
                issue = "项目授权已变更，请返回项目列表重新打开。"
            } catch { issue = error.localizedDescription }
        }
    }
}
