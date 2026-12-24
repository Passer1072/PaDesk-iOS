import SwiftUI
import UniformTypeIdentifiers

struct StorageView: View {
    @State private var model: StorageModel
    @Environment(\.deskStyle) private var style
    @State private var picking = false
    @State private var amount = ""

    init(desk: Desk, cloud: Bool = false) {
        _model = State(initialValue:StorageModel(desk,cloud:cloud))
    }

    var body: some View {
        @Bindable var bind = model
        List {
            Picker("存储位置",selection:$bind.cloud) {
                Text("本机存储").tag(false)
                Text("云端存储").tag(true)
            }.pickerStyle(.segmented).listRowBackground(Color.clear).listRowInsets(EdgeInsets())
            if let notice = model.notice { Text(verbatim:notice).foregroundStyle(style.warning) }
            if model.busy { ProgressView().frame(maxWidth:.infinity) }
            if model.cloud { cloudContent } else { localContent }
        }
        .page(style).navigationTitle("存储管理").navigationBarTitleDisplayMode(.inline)
        .disabled(model.busy)
        .toolbar {
            ToolbarItem(placement:.topBarTrailing) {
                Help("存储管理",model.cloud ?
                     "同步预留默认为账号总容量的三分之一，最多 500 MB。额度用满时从最早的云端记录开始滚动。本机副本不受影响。聊天附件和独立文件使用文件额度。"
                     : "本机聊天记录加密长期保留。清理预览不删除其他内容。备份仅包含聊天记录和附件清单，不含文件原件、草稿或待发任务。")
            }
        }
        .task(id:model.cloud) {
            model.notice = nil
            await model.refresh()
            if let usage = model.usage { amount = StorageModel.megabytes(usage.chat_quota_bytes) }
        }
        .refreshable { await model.refresh() }
        .onChange(of:model.desk.historySync.running) { previous, active in
            if previous && !active && model.cloud { Task { await model.refresh() } }
        }
        .storageConfirmation(model) {
            if let usage = model.usage { amount = StorageModel.megabytes(usage.chat_quota_bytes) }
        }
        .fileImporter(isPresented:$picking,allowedContentTypes:[.data]) { result in
            do { model.confirm = .restore(try result.get()) }
            catch { if (error as NSError).code != NSUserCancelledError { model.notice = friendly(error) } }
        }
        .sheet(item:$bind.exported) { file in
            ExportDocument(url:file.url) { model.exported = nil }
        }
    }

    @ViewBuilder private var localContent: some View {
        if let local = model.local, let files = model.files {
            let components = [local.bytes,files.media,files.files,files.pending,files.previewBytes,files.backupBytes]
            Section {
                Text("本机内容 \(sizeText(components.reduce(0,+)))").font(.headline)
                UsageMeter(parts:components)
                NavigationLink {
                    StoredMessages(model:model)
                } label: {
                    UsageRow("聊天记录",local.bytes,index:0)
                }
                NavigationLink { TransfersView(desk:model.desk,filter:.media) } label: {
                    UsageRow("图片、视频与语音",files.media,index:1)
                }
                NavigationLink { TransfersView(desk:model.desk,filter:.files) } label: {
                    UsageRow("其他文件",files.files,index:2)
                }
                NavigationLink { TransfersView(desk:model.desk,filter:.unfinishedStorage) } label: {
                    UsageRow("待传输数据",files.pending,index:3)
                }
                UsageRow("预览缓存",files.previewBytes,index:4)
                UsageRow("加密备份",files.backupBytes,index:5)
                if files.previewBytes > 0 {
                    Button("清理预览缓存",role:.destructive) { model.confirm = .previews(files.previewBytes) }
                }
            }.listRowBackground(style.panel)
            Section("聊天记录备份") {
                Button("导出加密备份",systemImage:"square.and.arrow.up") { model.export() }
                    .disabled(model.desk.driveKey == nil || local.count == 0)
                Button("从「文件」导入",systemImage:"square.and.arrow.down") { picking = true }
                    .disabled(model.desk.driveKey == nil)
                ForEach(files.backups) { file in
                    HStack {
                        VStack(alignment:.leading) {
                            Text(verbatim:moment(file.created))
                            Text(verbatim:sizeText(file.bytes)).font(.caption).foregroundStyle(style.muted)
                        }
                        Spacer()
                        Button { model.exported = file } label: { Image(systemName:"square.and.arrow.up").frame(width:44,height:44) }
                            .accessibilityLabel("导出这份备份")
                        Button(role:.destructive) { model.confirm = .backup(file) } label: {
                            Image(systemName:"trash").frame(width:44,height:44)
                        }.accessibilityLabel("删除这份本机备份")
                    }.buttonStyle(.borderless)
                }
            }.listRowBackground(style.panel)
        } else if model.notice == nil { ProgressView() }
    }

    @ViewBuilder private var cloudContent: some View {
        let desk = model.desk
        if !desk.historySync.enabled {
            Section {
                Text(verbatim:desk.cloudIssue ?? "此服务器尚未启用聊天记录同步")
                Button("刷新") { Task { await desk.refresh(); await model.refresh() } }
            }.listRowBackground(style.panel)
        } else if let info = model.usage {
            Section {
                LabeledContent("账号用量",value:"\(sizeText(info.used_bytes)) / \(sizeText(info.quota_bytes))")
                UsageMeter(parts:[info.chat_bytes,info.chat_attachment_bytes,info.standalone_bytes,info.reserved_bytes],
                           capacity:info.quota_bytes)
                NavigationLink { StoredMessages(model:model) } label: { UsageRow("聊天记录",info.chat_bytes,index:0) }
                NavigationLink { DriveView(desk:desk,scope:.chat,showsStorage:false) } label: {
                    UsageRow("聊天附件",info.chat_attachment_bytes,index:1)
                }
                NavigationLink { DriveView(desk:desk,scope:.drive,showsStorage:false) } label: {
                    UsageRow("独立文件",info.standalone_bytes,index:2)
                }
                NavigationLink { DriveView(desk:desk,scope:.uploads,showsStorage:false) } label: {
                    UsageRow("上传预留",info.reserved_bytes,index:3)
                }
                LabeledContent("文件可用",value:sizeText(info.available_bytes))
            }.listRowBackground(style.panel)
            Section("聊天同步") {
                LabeledContent("\(info.chat_count) 条", value:"\(sizeText(info.chat_bytes)) / \(sizeText(info.chat_quota_bytes))")
                if desk.historySync.running { ProgressView("正在加密同步") }
                else if info.chat_paused || info.chat_quota_bytes == 0 {
                    Label("同步暂停，聊天仍可收发",systemImage:"icloud.slash").foregroundStyle(style.warning)
                } else if let problem = desk.historySync.issue { Text(verbatim:problem).foregroundStyle(style.warning) }
                else if desk.historySync.skipped > 0 { Text("部分旧记录尚未完成迁移").foregroundStyle(style.warning) }
                else { Label("已开启滚动同步",systemImage:"checkmark.icloud") }
                Button("立即重试") { desk.historySync.retry() }.disabled(desk.historySync.running)
            }.listRowBackground(style.panel)
            Section("调整聊天预留") {
                HStack {
                    TextField("0 至 \(StorageModel.megabytes(model.capacity))",text:$amount)
                        .keyboardType(.decimalPad).monospacedDigit()
                    Text("MB").foregroundStyle(style.muted)
                }
                Button("预览调整") { model.quota(amount,reset:false) }
                    .disabled((try? StorageModel.bytes(amount)) == info.chat_quota_bytes)
                if info.chat_custom {
                    Button("恢复默认 \(sizeText(info.chat_default_bytes))") { model.quota("",reset:true) }
                }
            }.listRowBackground(style.panel)
        } else if model.notice == nil { ProgressView() }
    }
}

private let segmentColors: [Color] = [.cyan,.indigo,.teal,.orange,.purple,.mint]

private struct UsageRow: View {
    let name: String
    let bytes, index: Int
    init(_ label:String,_ bytes:Int,index:Int) { self.name=label; self.bytes=bytes; self.index=index }
    var body: some View {
        LabeledContent {
            Text(verbatim:sizeText(bytes)).monospacedDigit()
        } label: {
            HStack(spacing:8) { Circle().fill(segmentColors[index]).frame(width:9,height:9); Text(verbatim:name) }
        }
    }
}

private struct UsageMeter: View {
    let parts: [Int]
    var capacity: Int? = nil
    var body: some View {
        GeometryReader { geo in
            let total = max(1,capacity ?? parts.reduce(0,+))
            HStack(spacing:0) {
                ForEach(parts.indices,id:\.self) { index in
                    segmentColors[index].frame(width:geo.size.width * CGFloat(max(0,parts[index])) / CGFloat(total))
                }
            }.frame(width:geo.size.width,alignment:.leading)
                .background(Color.secondary.opacity(0.16)).clipShape(Capsule())
        }.frame(height:10).accessibilityHidden(true)
    }
}

private struct StoredMessages: View {
    @Environment(\.deskStyle) private var style
    @State private var model: StorageModel
    @State private var rows = [StoredRow]()
    @State private var peer = ""
    @State private var byDate = false
    @State private var day = Date()
    @State private var kind = ""
    @State private var size = 0
    @State private var search = ""
    @State private var loadedFilter: String?
    @State private var selected = Set<String>()
    @State private var loading = false
    @State private var earlier = true
    @State private var cursor = 0
    @State private var version = 0
    init(model:StorageModel) {
        _model = State(initialValue:StorageModel(model.desk,cloud:model.cloud))
    }
    private var scope: LocalSelection {
        let start = Calendar.current.startOfDay(for:day)
        let end = Calendar.current.date(byAdding:.day,value:1,to:start) ?? start
        return LocalSelection(peer:peer.isEmpty ? nil : peer,
                              since:byDate ? Int(start.timeIntervalSince1970) : nil,
                              until:byDate ? Int(end.timeIntervalSince1970) : nil,
                              kind:Kind(rawValue:kind),minBytes:size,query:search.trimmingCharacters(in:.whitespacesAndNewlines))
    }
    private var filterID: String { "\(peer)-\(byDate)-\(day.timeIntervalSince1970)-\(kind)-\(size)-\(search)" }
    private var chosen: LocalSelection {
        var query = scope
        if !selected.isEmpty { query.ids = selected }
        return query
    }
    private var canAct: Bool { !loading && !rows.isEmpty && filterID == loadedFilter }
    private var explicitCloud: Bool { model.cloud && scope.requiresExplicitCloudSelection }
    var body: some View {
        @Bindable var bind = model
        List {
            Section {
                DisclosureGroup("筛选") { filters }
                if explicitCloud {
                    Text("文字和附件类型仅在本机有副本时可检索。清理时请勾选具体记录。")
                        .font(.caption).foregroundStyle(style.muted)
                }
                if !selected.isEmpty {
                    Button("取消选择 \(selected.count) 项") { selected.removeAll() }
                }
                if !rows.isEmpty && rows.count <= 40 && selected.count != rows.count {
                    Button("勾选已加载的 \(rows.count) 条") { selected = Set(rows.map(\.id)) }.disabled(!canAct)
                }
                if !model.cloud {
                    Button(selected.isEmpty ? "加密导出筛选范围内的记录" : "加密导出已选 \(selected.count) 项") {
                        model.export(selection:chosen)
                    }.disabled(!canAct || model.desk.driveKey == nil)
                }
                Button(selected.isEmpty ? (explicitCloud ? "请勾选要清理的记录" : "清理筛选范围内的记录") :
                        "清理已选 \(selected.count) 项",role:.destructive) {
                    guard canAct else { return }
                    model.preview(chosen)
                }.disabled(!canAct || (selected.isEmpty && explicitCloud))
            }.listRowBackground(style.panel)
            if let text = model.notice { Text(verbatim:text).foregroundStyle(style.warning) }
            Section {
                ForEach(rows) { row in rowButton(row) }
                if loading || model.busy { ProgressView() }
                else if earlier { Button("加载更早记录") { Task { await load(reset:false) } } }
                else if rows.isEmpty { Text("没有符合条件的记录").foregroundStyle(style.muted) }
            }.listRowBackground(style.panel)
        }
        .disabled(model.busy).page(style)
        .navigationTitle(model.cloud ? "云端聊天记录" : "本机聊天记录")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text:$search,prompt:model.cloud ? "搜索本机已有副本的内容" : "搜索正文、引用或附件名")
        .task(id:filterID) {
            if !search.isEmpty {
                do { try await Task.sleep(for:.milliseconds(250)) } catch { return }
            }
            await load(reset:true)
        }
        .storageConfirmation(model) { await load(reset:true) }
        .sheet(item:$bind.exported) { file in
            ExportDocument(url:file.url) { model.exported = nil }
        }
    }
    @ViewBuilder private var filters: some View {
        Picker("账号与设备",selection:$peer) {
            Text("全部").tag("")
            ForEach(model.desk.ordered) { item in Text(verbatim:model.desk.target(item)).tag(item.id) }
        }
        Toggle("按日期",isOn:$byDate)
        if byDate { DatePicker("日期",selection:$day,displayedComponents:.date) }
        Picker("类型",selection:$kind) {
            Text("全部").tag("")
            ForEach([Kind.text,.image,.video,.voice,.file,.folder],id:\.rawValue) { value in
                Text(verbatim:value.title).tag(value.rawValue)
            }
        }
        Picker("记录大小",selection:$size) {
            Text("不限").tag(0)
            Text("至少 1 KB").tag(1000)
            Text("至少 10 KB").tag(10_000)
            Text("至少 100 KB").tag(100_000)
        }
    }
    private func rowButton(_ row: StoredRow) -> some View {
        Button {
            if !selected.insert(row.id).inserted { selected.remove(row.id) }
        } label: {
            HStack {
                Image(systemName:selected.contains(row.id) ? "checkmark.circle.fill" : "circle").foregroundStyle(style.accent)
                VStack(alignment:.leading,spacing:5) {
                    Text(verbatim:model.desk.peers[row.peer].map { model.desk.target($0) } ?? String(row.peer.suffix(8)))
                        .font(.subheadline.bold()).lineLimit(2)
                    Text(verbatim:row.summary).lineLimit(2)
                    Text(verbatim:moment(row.created) + (row.bytes.map { " · \(sizeText($0))" } ?? ""))
                        .font(.caption).foregroundStyle(style.muted)
                }
                Spacer(minLength:2)
                if row.archived {
                    Image(systemName:"checkmark.icloud").foregroundStyle(style.muted).accessibilityLabel("云端已同步")
                }
            }.contentShape(Rectangle()).frame(minHeight:48)
        }.buttonStyle(.plain)
        .disabled(!selected.contains(row.id) && selected.count >= 40)
        .accessibilityAddTraits(selected.contains(row.id) ? .isSelected : [])
    }
    private func load(reset:Bool) async {
        if reset {
            version += 1
            rows.removeAll(); selected.removeAll()
            cursor = 0; earlier = true; model.notice = nil
        } else if loading || filterID != loadedFilter { return }
        let mark = version, query = scope, desk = model.desk, requestFilter = filterID
        loading = true
        defer { if mark == version { loading = false } }
        do {
            var page = [StoredRow]()
            if model.cloud {
                let index = try await desk.api.historyIndex(peer:query.peer,before:cursor,cloud:true)
                guard version == mark, !Task.isCancelled else { return }
                try index.validate(peer:query.peer,me:desk.me.id,before:cursor)
                page = try await desk.vault.chats.storageRows(index,me:desk.me.id,filter:query)
                guard version == mark, requestFilter == filterID, !Task.isCancelled else { return }
                cursor = index.messages.first?.seq ?? 0
                earlier = index.has_more
            } else {
                let local = try await desk.vault.chats.page(before:cursor,filter:query)
                guard version == mark, !Task.isCancelled else { return }
                for item in local.rows.reversed() where !item.message.retracted {
                    page.append(StoredRow(id:item.id,peer:try item.message.peer(desk.me.id),seq:item.message.seq,
                                          created:item.message.created_at,summary:String(item.summary.prefix(120)),
                                          archived:item.message.archived == true,bytes:local.recordBytes[item.id]))
                }
                cursor = local.rows.first?.message.seq ?? 0
                earlier = local.hasMore
            }
            loadedFilter = requestFilter
            rows.append(contentsOf:page)
        } catch {
            if !Task.isCancelled, version == mark { model.notice = friendly(error); desk.handle(error,visible:false) }
        }
    }
}

@MainActor private extension View {
    func storageConfirmation(_ model:StorageModel,reload:@escaping () async -> Void) -> some View {
        alert("确认操作", isPresented:Binding(get:{model.confirm != nil},set:{ if !$0 {model.confirm = nil} }),
              presenting:model.confirm) { action in
            Button("取消",role:.cancel) {}
            Button(action.button,role:.destructive) { model.execute(action,reload:reload) }
        } message: { action in Text(verbatim:action.detail) }
    }
}
