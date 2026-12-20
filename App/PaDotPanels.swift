import SwiftUI

struct DotPreferenceView: View {
    let model: DotSession
    @Environment(\.deskStyle) private var style
    @Environment(\.dismiss) private var dismiss
    @State private var profile: DotProfile?
    @State private var choices: DotChoices?
    @State private var models: [DotModels.Model] = []
    @State private var error: String?
    @State private var saving = false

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
                    Picker("模型",selection:Binding(get:{ selected.manual_model },set:{ choices?.manual_model = $0 })) {
                        Text("跟随预设").tag("")
                        ForEach(models) { model in Text(verbatim:model.id).tag(model.id) }
                        if !selected.manual_model.isEmpty && !models.contains(where:{ $0.id == selected.manual_model }) {
                            Text(verbatim:selected.manual_model).tag(selected.manual_model)
                        }
                    }
                    Picker("推理强度",selection:Binding(get:{ selected.manual_effort },set:{ choices?.manual_effort = $0 })) {
                        Text("跟随预设").tag("")
                        Text("关闭").tag("none")
                        Text("最低").tag("minimal")
                        Text("低").tag("low")
                        Text("中").tag("medium")
                        Text("高").tag("high")
                        Text("最高").tag("xhigh")
                    }
                } header: {
                    Text(verbatim:profile.provider)
                } footer: {
                    Text("切换预设会重置手动选择。补充任务沿用原任务的设置。")
                }.listRowBackground(style.card)
                Button("保存选择") {
                    saving = true
                    Task {
                        defer { saving = false }
                        do { try await model.save(selected); dismiss() }
                        catch PaError.api(409,_) {
                            self.choices = nil
                            self.error = "设置已在其他设备上更改，请重新加载后再选择。"
                        } catch { self.error = error.localizedDescription }
                    }
                }.buttonStyle(PrimaryAction()).listRowBackground(Color.clear)
            } else if error == nil { ProgressView() }
        }
        .disabled(saving).page(style).navigationTitle("模型与预设").task { await load() }
    }
    private func load() async {
        error = nil
        do {
            let p = try await model.api.dotProfile()
            let list = try await model.api.dotModels()
            profile = p
            choices = DotChoices(p)
            models = list.models.filter { $0.provider == p.provider }
        } catch { self.error = error.localizedDescription }
    }
}

struct DotUsageView: View {
    let api: API
    @Environment(\.deskStyle) private var style
    @State private var usage: DotUsage?
    @State private var error: String?

    var body: some View {
        List {
            if let error { StatusLine(message:error) { Task { await load() } } }
            if let u = usage {
                Section {
                    LabeledContent("本月已用",value:money(u.spent_micros))
                    LabeledContent("预留",value:money(u.reserved_micros))
                    LabeledContent("每月预算",value:money(u.monthly_micros))
                }.listRowBackground(style.card)
                Section {
                    LabeledContent("执行中",value:"\(u.running) / \(u.concurrency)")
                    LabeledContent("排队中",value:"\(u.queued)")
                }.listRowBackground(style.card)
            } else if error == nil { ProgressView() }
        }.page(style).navigationTitle("用量与并发").task { await load() }.refreshable { await load() }
    }
    private func money(_ value: Int) -> String {
        (Double(value) / 1_000_000).formatted(.currency(code:"USD").precision(.fractionLength(2...6)))
    }
    private func load() async {
        do { usage = try await api.dotUsage(); error = nil }
        catch { self.error = error.localizedDescription }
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
