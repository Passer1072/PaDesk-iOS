import SwiftUI

struct MemberQuotaView: View {
    @Environment(\.deskStyle) private var style
    let desk: Desk
    @State private var pool: MemberPool?
    @State private var editing: MemberQuota?
    @State private var notice = ""
    @State private var busy = false
    @State private var saved = false
    var body: some View {
        List {
            if !notice.isEmpty { StatusLine(message:notice) }
            if busy { ProgressView("读取容量…") }
            if let pool {
                Section("家庭云盘") {
                    LabeledContent("总容量", value:AllocationUnit.exact(pool.capacity_bytes))
                    LabeledContent("可分配", value:AllocationUnit.exact(pool.unassigned_bytes))
                    ProgressView(value:Double(pool.capacity_bytes - pool.unassigned_bytes),total:Double(pool.capacity_bytes))
                        .accessibilityLabel("已分配")
                }.listRowBackground(style.card)
                Section("账号配额") {
                    ForEach(pool.users) { member in
                        Button { editing = member } label: {
                            VStack(alignment:.leading,spacing:5) {
                                HStack {
                                    Text(verbatim:"@\(member.username)" + (member.id == desk.user.id ? " · 本人" : ""))
                                    Spacer()
                                    Text(verbatim:AllocationUnit.exact(member.quota_bytes)).monospacedDigit()
                                }
                                Text(verbatim:"\(member.custom_quota ? "自定义" : "默认") · 已用 \(sizeText(member.used_bytes)) · 上传预留 \(sizeText(member.reserved_bytes))")
                                    .font(.caption).foregroundStyle(style.muted)
                            }.padding(.vertical,4).contentShape(Rectangle())
                        }.buttonStyle(.plain).disabled(busy)
                    }
                }.listRowBackground(style.card)
            } else if !busy { Button("重试") { Task { await reload() } } }
        }.page(style,clear:true).navigationTitle("成员容量")
        .task { await reload() }.refreshable { await reload() }
        .sheet(item:$editing,onDismiss:{
            if saved {
                saved = false
                Task { await reload(success:true); await desk.refresh() }
            }
        }) { member in
            if let pool {
                NavigationStack {
                    MemberQuotaEditor(desk:desk,pool:pool,member:member) { saved = true }
                }
            }
        }
    }
    @MainActor private func reload(success: Bool = false) async {
        guard !busy, editing == nil else { return }
        busy = true
        defer { busy = false }
        notice = success ? "成员容量已更新" : ""
        do { pool = try await desk.api.memberCapacity(owner:desk.user) }
        catch { pool = nil; notice = (success ? "已保存，刷新失败。 " : "") + friendly(error) }
    }
}

private struct MemberQuotaEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.deskStyle) private var style
    let desk: Desk
    let pool: MemberPool
    let member: MemberQuota
    let saved: () -> Void
    @State private var unit = AllocationUnit.gb
    @State private var amount = ""
    @State private var reset = false
    @State private var confirm = false
    @State private var busy = false
    @State private var notice = ""
    private var range: ClosedRange<Int> { pool.range(member) }
    private var bytes: Int? { unit.parse(amount) }
    private var valid: Bool { bytes.map { range.contains($0) } == true }
    var body: some View {
        Form {
            Section {
                LabeledContent("当前额度",value:AllocationUnit.exact(member.quota_bytes))
                LabeledContent("已用",value:AllocationUnit.exact(member.used_bytes))
                if let chat = member.chat_bytes { LabeledContent("其中聊天记录",value:AllocationUnit.exact(chat)) }
                LabeledContent("上传预留",value:AllocationUnit.exact(member.reserved_bytes))
            }.listRowBackground(style.card)
            Section {
                TextField("新额度",text:$amount).keyboardType(.decimalPad).monospacedDigit()
                Picker("容量单位",selection:Binding(get:{ unit },set:{ next in
                    if let bytes { amount = next.format(bytes); unit = next }
                })) {
                    ForEach(AllocationUnit.allCases,id:\.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented).disabled(bytes == nil)
                Text(verbatim:"可设范围 \(AllocationUnit.exact(range.lowerBound)) – \(AllocationUnit.exact(range.upperBound))")
                    .font(.footnote).foregroundStyle(valid ? style.muted : style.warning)
                if let bytes, valid {
                    LabeledContent("调整后可分配",value:AllocationUnit.exact(range.upperBound - bytes))
                }
                Button("确认调整") { reset = false; confirm = true }
                    .disabled(!valid || (bytes == member.quota_bytes && member.custom_quota))
                Button("恢复默认（\(AllocationUnit.exact(member.default_bytes))）") { reset = true; confirm = true }
                    .disabled(!member.custom_quota || !range.contains(member.default_bytes))
            } footer: {
                Text("1 GB = 1,000 MB。调整不会删除文件。恢复默认后跟随 PaCore 的额度设置，聊天预留由服务器核对。")
            }.listRowBackground(style.card)
            if busy { ProgressView() }
            if !notice.isEmpty { StatusLine(message:notice) }
        }.page(style,clear:true).navigationTitle("@\(member.username)").navigationBarTitleDisplayMode(.inline)
        .onAppear { amount = unit.format(member.quota_bytes) }
        .toolbar { ToolbarItem(placement:.cancellationAction) { Button("关闭") { dismiss() } } }
        .disabled(busy).interactiveDismissDisabled(busy)
        .alert(reset ? "恢复默认额度？" : "调整此账号的容量？",isPresented:$confirm) {
            Button("取消",role:.cancel) {}
            Button("确认") { Task { await save() } }
        } message: {
            Text(verbatim:"@\(member.username)  \(AllocationUnit.exact(member.quota_bytes)) → \(AllocationUnit.exact(reset ? member.default_bytes : (bytes ?? 0)))")
        }
    }
    @MainActor private func save() async {
        guard !busy, let value = reset ? member.default_bytes : bytes else { return }
        busy = true
        defer { busy = false }
        do {
            try await desk.api.allocate(owner:desk.user,pool:pool,member:member,bytes:value,reset:reset)
            saved()
            dismiss()
        } catch PaError.api(_, "quota_exceeded") {
            notice = "可分配空间不足，或额度低于文件、上传预留和聊天记录所需空间。请刷新后调整。"
        } catch PaError.api(409, _) {
            notice = "额度发生变化，请关闭后下拉刷新再确认。"
        } catch { notice = friendly(error) }
    }
}
