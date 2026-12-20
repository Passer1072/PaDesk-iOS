import SwiftUI

private func dollars(_ micros: Int) -> String { "$" + DotBudget.display(micros) }

struct DotEconomyView: View {
    private enum Tab: Hashable { case overview, settings, pending }
    private enum Review {
        case cost(DotEconomy.Pending,Bool), changes(DotEconomy.Change,String), reset
        var title: String {
            switch self {
            case .cost(_,let allow): return allow ? "允许这一次调用？" : "拒绝本次费用申请？"
            case .changes: return "同步这些账号设置？"
            case .reset: return "放弃未保存的修改？"
            }
        }
        var detail: String {
            switch self {
            case .cost(let p,let allow):
                let effect = allow ? "仅本次有效，每月、每日和单任务上限仍然生效。" : "本次请求不会获得额外费用许可。"
                return "任务 " + p.task_id + "\n" + p.model + " · " + dollars(p.micros) + "\n" + p.reason + "\n" + effect
            case .changes(_,let summary): return summary + "\n更改对本账号所有设备生效，已发出的调用仍可能产生费用。"
            case .reset: return "重新载入服务器上的参数。"
            }
        }
    }
    let model: DotSession
    let task: String?
    @State private var meter = DotMeter()
    @State private var tab: Tab
    @State private var review: Review?
    @State private var saving = false
    @Environment(\.deskStyle) private var style
    @Environment(\.scenePhase) private var phase

    init(model:DotSession,task: String?) {
        self.model = model
        self.task = task
        _tab = State(initialValue:task == nil ? .overview : .pending)
    }
    var body: some View {
        VStack(spacing:0) {
            if !meter.legacy {
                Picker("费用视图",selection:$tab) {
                    Text("用量").tag(Tab.overview)
                    Text("参数").tag(Tab.settings)
                    Text("待确认 \(meter.live?.pending.count ?? 0)").tag(Tab.pending)
                }.pickerStyle(.segmented).padding(.horizontal).padding(.top,6)
            }
            Form {
                if let issue = meter.issue {
                    Text(verbatim:issue).foregroundStyle(style.warning).listRowBackground(style.card)
                }
                if meter.legacy {
                    NavigationLink("用量与并发") { DotUsageView(api:model.api) }
                        .listRowBackground(style.card)
                } else if let page = meter.live {
                    switch tab {
                    case .overview: DotUsageSummary(page:page)
                    case .settings: if let base = meter.base { settings(base) }
                    case .pending: requests(page)
                    }
                } else if meter.busy { ProgressView().listRowBackground(style.card) }
            }.page(style).scrollDismissesKeyboard(.interactively)
        }
        .background(style.background)
        .navigationTitle("Token 与费用")
        .disabled(saving)
        .toolbar {
            ToolbarItem(placement:.topBarTrailing) {
                if meter.busy { ProgressView() }
                else {
                    Button { Task { await meter.load(model) } } label: {
                        Image(systemName:"arrow.clockwise").iconButton("刷新用量与费用")
                    }
                }
            }
        }
        .safeAreaInset(edge:.bottom) {
            if tab == .settings, !meter.legacy, meter.dirty { saveBar }
        }
        .task(id:phase) {
            guard phase == .active else { return }
            while !Task.isCancelled && model.active {
                if review == nil && !saving { await meter.load(model) }
                do { try await Task.sleep(for:.seconds(15)) } catch { return }
            }
        }
        .alert(review?.title ?? "确认操作",isPresented:Binding(get:{review != nil},set:{if !$0 {review = nil}}),
               presenting:review) { item in
            Button("取消",role:.cancel) {}
            switch item {
            case .cost(_,let allow):
                Button(allow ? "允许一次" : "确认拒绝",role:allow ? nil : .destructive) { perform(item) }
            case .changes: Button("确认保存") { perform(item) }
            case .reset: Button("重新载入",role:.destructive) { perform(item) }
            }
        } message: { item in Text(verbatim:item.detail) }
    }

    private func perform(_ item: Review) {
        guard model.active, !saving, !meter.busy else { return }
        saving = true
        Task { @MainActor in
            defer { saving = false }
            switch item {
            case .cost(let cost,let allowed): await meter.decide(cost,allow:allowed,session:model)
            case .changes(let patch,_): await meter.save(patch,session:model)
            case .reset: meter.acceptLatest()
            }
        }
    }
    @ViewBuilder private func settings(_ base: DotEconomy) -> some View {
        ForEach(base.groups,id:\.self) { group in
            Section {
                ForEach(base.fields.filter { $0.group == group }) { field in
                    DotMeterInput(field:field,text:Binding(
                        get:{ meter.draft[field.key] ?? "" },
                        set:{ meter.draft[field.key] = $0 }))
                }
            } header: { Text(verbatim:group) }.listRowBackground(style.card)
        }
    }
    private var saveBar: some View {
        VStack(alignment:.leading,spacing:4) {
            if meter.conflict {
                Text("账号设置已变化，请重新载入后核对。").foregroundStyle(style.warning)
            } else if let issue = meter.problem {
                Text(verbatim:issue).foregroundStyle(style.warning)
            }
            HStack {
                Button(meter.conflict ? "重新载入" : "撤销修改") { review = .reset }
                Spacer()
                Button("保存参数") {
                    guard let base = meter.base, let patch = meter.proposal else { return }
                    let summary = base.fields.compactMap { f -> String? in
                        guard let v = patch.settings[f.key], let old = base.settings[f.key], v != old else { return nil }
                        return f.label + "  " + f.display(old) + " → " + f.display(v)
                    }.joined(separator:"\n")
                    review = .changes(patch,summary)
                }.buttonStyle(.borderedProminent).disabled(meter.proposal == nil)
            }
        }.disabled(meter.busy || saving).padding(.horizontal).padding(.vertical,8).background(style.panel)
    }
    @ViewBuilder private func requests(_ page: DotEconomy) -> some View {
        if let task, !page.pending.contains(where: { $0.task_id == task }) {
            Text("这个任务当前没有待确认的费用。").listRowBackground(style.card)
        } else if page.pending.isEmpty {
            Text("暂无待确认费用").listRowBackground(style.card)
        }
        let target = page.pending.filter { $0.task_id == task }
        let others = page.pending.filter { $0.task_id != task }
        ForEach(target + others) { item in
            Section {
                VStack(alignment:.leading,spacing:6) {
                    if item.task_id == task { Text("当前任务").font(.caption).foregroundStyle(style.accent) }
                    Text(verbatim:dollars(item.micros)).font(.title2.bold()).monospacedDigit()
                    Text(verbatim:item.model)
                    Text(verbatim:item.reason).foregroundStyle(style.muted)
                    Text(verbatim:"任务 " + item.task_id).textSelection(.enabled).font(.caption)
                    Text(verbatim:moment(item.expires) + " 到期").font(.caption).foregroundStyle(style.muted)
                }.padding(.vertical,4)
                HStack {
                    Button("拒绝",role:.destructive) { review = .cost(item,false) }.buttonStyle(.bordered)
                    Spacer()
                    Button("允许一次") { review = .cost(item,true) }.buttonStyle(.borderedProminent)
                }.disabled(meter.busy || item.expires <= Wire.now)
            }.listRowBackground(style.card)
        }
    }
}

private struct DotMeterInput: View {
    let field: DotEconomy.Field
    @Binding var text: String
    @Environment(\.deskStyle) private var style
    @Environment(\.dynamicTypeSize) private var type
    var body: some View {
        VStack(alignment:.leading,spacing:1) {
            HStack(spacing:4) {
                Text(verbatim:field.label).fixedSize(horizontal:false,vertical:true)
                Help(field.label,field.guidance).buttonStyle(.borderless)
                Spacer(minLength:0)
                if field.kind == .bool {
                    Toggle(field.label,isOn:Binding(get:{text == "1"},set:{text = $0 ? "1" : "0"})).labelsHidden()
                } else if !type.isAccessibilitySize { input }
            }
            if type.isAccessibilitySize && field.kind != .bool { input }
            if field.value(text) == nil {
                Text(verbatim:"请输入 " + field.rangeText).font(.caption).foregroundStyle(style.warning)
            }
        }
    }
    private var input: some View {
        HStack(spacing:3) {
            if field.kind == .usd { Text("$").foregroundStyle(style.muted) }
            TextField(field.raw(field.initial),text:$text)
                .keyboardType(field.kind == .usd ? .decimalPad : (field.min < 0 ? .numbersAndPunctuation : .numberPad))
                .monospacedDigit().multilineTextAlignment(.trailing).textFieldStyle(.roundedBorder)
                .accessibilityLabel(Text(verbatim:field.label + (field.kind == .usd ? "（美元）" : "")))
        }.frame(minWidth:84,maxWidth:type.isAccessibilitySize ? .infinity : 146)
    }
}

private struct DotUsageSummary: View {
    let page: DotEconomy
    @Environment(\.deskStyle) private var style
    var body: some View {
        let u = page.usage
        Group {
            Section("本月 · UTC · 美元") {
                VStack(alignment:.leading,spacing:4) {
                    Text("本月已用").font(.subheadline).foregroundStyle(style.muted)
                    Text(verbatim:dollars(u.spent_micros)).font(.largeTitle.bold()).monospacedDigit()
                        .foregroundStyle(style.accent).lineLimit(1).minimumScaleFactor(0.55)
                }.padding(.vertical,4)
                if let n = page.available { LabeledContent("本月可用",value:dollars(n)) }
                LabeledContent("调用预留",value:dollars(u.reserved_micros))
                LabeledContent("今日已用",value:dollars(u.today_micros))
                LabeledContent("缓存命中节省",value:dollars(u.saved_micros))
            }
            Section {
                LabeledContent("调用次数",value:u.calls.formatted())
                LabeledContent("有明细的调用",value:u.measured_calls.formatted())
                LabeledContent("输入",value:u.input_tokens.formatted())
                LabeledContent("输出",value:u.output_tokens.formatted())
                LabeledContent("缓存命中",value:u.cached_tokens.formatted())
                LabeledContent("缓存写入",value:u.write_tokens.formatted())
                LabeledContent("命中率",value:u.hitRate?.formatted(.percent.precision(.fractionLength(1))) ?? "—")
                LabeledContent("本地语义模型",value:page.semantic_ready ? "已就绪" : "未就绪")
            } header: {
                HStack {
                    Text("本月 Token")
                    Help("统计说明","历史结算可能没有 Token 明细。命中率为缓存命中数除以输入数。缓存节省未扣除写入溢价。历史 Token 为估计上界。").buttonStyle(.borderless)
                }
            }
            Section("最近调用") {
                if page.recent.isEmpty { Text("暂无调用明细").foregroundStyle(style.muted) }
                ForEach(page.recent.indices,id:\.self) { index in
                    call(page.recent[index])
                }
            }
        }.listRowBackground(style.card)
    }
    private func call(_ item: DotEconomy.Call) -> some View {
        DisclosureGroup {
            LabeledContent("输入",value:item.input_tokens.formatted())
            LabeledContent("输出",value:item.output_tokens.formatted())
            LabeledContent("缓存命中",value:item.cached_tokens.formatted())
            LabeledContent("缓存写入",value:item.write_tokens.formatted())
            LabeledContent("历史估计上限",value:item.history_tokens.formatted())
            LabeledContent("命中节省",value:dollars(item.saved_micros))
        } label: {
            VStack(alignment:.leading,spacing:4) {
                Text(verbatim:item.model).font(.headline)
                Text(verbatim:moment(item.at) + " · " + dollars(item.spent_micros))
                    .font(.subheadline).foregroundStyle(style.muted)
            }.padding(.vertical,4)
        }
    }
}
