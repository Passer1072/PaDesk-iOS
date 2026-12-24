import SwiftUI

struct DriveView: View {
    let desk: Desk
    let showsStorage: Bool
    @Environment(\.deskStyle) private var style
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var model: Cloud
    @State private var selecting = false
    @State private var details: AttachmentRef?
    @State private var query = ""
    @State private var searching = false
    private var filtering: Bool { searching || !query.isEmpty }
    private var noSpace: Bool {
        guard let page = model.page else { return true }
        return page.quota_bytes == 0 || page.available_bytes == 0
    }
    init(desk:Desk, scope: DriveScope = .all, showsStorage: Bool = true) {
        self.desk = desk
        self.showsStorage = showsStorage
        _model = State(initialValue:Cloud(desk,scope:scope))
    }

    var body: some View {
        let rows = query.isEmpty ? model.rows : model.rows.filter(matches)
        let visibleIDs = selecting ? Set(rows.map(\.id)) : Set<String>()
        List {
            if let page = model.page, !selecting, !filtering {
                Section {
                    VStack(alignment:.leading,spacing:10) {
                        ViewThatFits(in:.horizontal) {
                            HStack {
                                Text("已用 \(sizeText(page.used_bytes))").font(.headline).fixedSize()
                                Spacer(minLength:6)
                                Text(verbatim:"共 \(sizeText(page.quota_bytes))").foregroundStyle(style.muted).fixedSize()
                            }
                            VStack(alignment:.leading,spacing:4) {
                                Text("已用 \(sizeText(page.used_bytes))").font(.headline)
                                Text(verbatim:"共 \(sizeText(page.quota_bytes))").foregroundStyle(style.muted)
                            }
                        }
                        ProgressView(value:Double(min(page.quota_bytes,page.used_bytes + page.reserved_bytes)),
                                     total:Double(max(1,page.quota_bytes)))
                            .tint(page.quota_bytes > 0 && page.available_bytes == 0 ? style.bad : style.accent)
                        if page.reserved_bytes > 0 { Text("上传占用 \(sizeText(page.reserved_bytes))") }
                        if let cap = page.chat_quota_bytes, let used = page.chat_bytes {
                            LabeledContent("聊天记录",value:"\(sizeText(used)) / \(sizeText(cap))")
                            LabeledContent("文件可用",value:sizeText(page.available_bytes))
                        }
                        if page.quota_bytes == 0 {
                            Text("未分配容量").foregroundStyle(style.muted)
                        } else if page.available_bytes == 0 {
                            Label("文件空间已满",systemImage:"exclamationmark.circle").foregroundStyle(style.bad)
                        } else if page.available_bytes < (page.file_quota_bytes ?? page.quota_bytes) / 10 {
                            Label("文件可用空间不足 10%",systemImage:"exclamationmark.circle").foregroundStyle(style.warning)
                        }
                        if page.quota_bytes > 0 || page.used_bytes > 0 || page.reserved_bytes > 0 || !model.rows.isEmpty {
                            Menu {
                                ForEach([DriveScope.chat,.drive,.uploads,.all],id:\.self) { type in
                                    let target = CleanupSelection.scope(type)
                                    Button(target.title,role:.destructive) { Task { await model.preview(target) } }
                                }
                            } label: { Label("预览云盘清理",systemImage:"trash") }
                            .buttonStyle(.bordered).disabled(model.cleaning || model.busy)
                        }
                    }.padding(.vertical,4)
                    if showsStorage {
                        NavigationLink { StorageView(desk:desk,cloud:true) } label: {
                            Label("存储管理",systemImage:"internaldrive")
                        }
                    }
                }.listRowBackground(style.card)
            }
            if let issue = desk.cloudIssue { StatusLine(message:issue) { Task { await desk.refresh() } } }
            if let notice = model.notice { Text(verbatim:notice).foregroundStyle(style.warning) }
            Section {
                if filtering {
                    HStack {
                        scopePicker.pickerStyle(.menu).labelsHidden()
                        Spacer(minLength:4)
                        selectionButton
                    }.buttonStyle(.borderless)
                } else if textSize >= .xxLarge {
                    scopePicker.pickerStyle(.menu)
                } else {
                    scopePicker.pickerStyle(.segmented).listRowInsets(EdgeInsets())
                }
            }.listRowBackground(Color.clear).disabled(model.cleaning)

            Section {
                ForEach(rows) { file in row(file) }
                if !query.isEmpty && !model.busy {
                    if model.hasPendingMetadata { ProgressView("正在搜索已加载文件") }
                    else if rows.isEmpty { Text("已加载文件中没有匹配项").foregroundStyle(style.muted) }
                }
                if model.busy { ProgressView().frame(maxWidth:.infinity) }
                else if model.page?.has_more == true {
                    Button("加载更多") { Task { await model.more() } }.frame(minHeight:44)
                } else if model.rows.isEmpty && query.isEmpty {
                    ContentUnavailableView("暂无归档",systemImage:"externaldrive")
                }
            }.listRowBackground(style.card)
        }
        .page(style, clear: true)
        .navigationTitle("云盘").navigationBarTitleDisplayMode(.inline)
        .searchable(text:$query,isPresented:$searching,prompt:"搜索文件名、类型、用户或设备")
        .task(id:query.isEmpty) {
            if !query.isEmpty {
                do { try await Task.sleep(for:.milliseconds(250)) } catch { return }
            }
            model.searchLoaded(!query.isEmpty)
        }
        .onDisappear { model.searchLoaded(false) }
        .scrollDismissesKeyboard(.immediately)
        .toolbar {
            ToolbarItem(placement:.topBarLeading) {
                if !filtering { selectionButton }
            }
            ToolbarItemGroup(placement:.topBarTrailing) {
                ImportMenu(desk:desk,target:.cloud)
                    .disabled(selecting || model.cleaning || noSpace)
                Help("云盘","云盘和发出的聊天附件共用账号配额。全选只包括当前筛选中已加载的文件，最多 500 项。清理聊天附件会保留独立上传的文件。永久删除后，其他设备不能再下载，已保存的副本仍可用。")
            }
        }
        .safeAreaInset(edge:.bottom) {
            if selecting {
                selectionBar(visibleIDs)
            }
        }
        .onChange(of:visibleIDs) { _,ids in model.selection.formIntersection(ids) }
        .task(id:desk.cloudVersion) { if desk.ready { await model.open(model.scope) } }
        .onChange(of:desk.ready) { _,ready in if ready { Task { await model.open(model.scope) } } }
        .onChange(of:desk.driveKey) { _,_ in model.pump() }
        .refreshable { await model.open(model.scope) }
        .sheet(item:$details) { AttachmentView(desk:desk,file:$0) }
        .alert(model.confirmation?.selection.title ?? "清理归档",
               isPresented:Binding(get:{ model.confirmation != nil },set:{ if !$0 { model.confirmation = nil } }),
               presenting:model.confirmation) { plan in
            Button("取消",role:.cancel) {}
            Button("永久删除",role:.destructive) {
                confirm(plan)
            }
        } message: { plan in
            Text(verbatim:plan.selection.confirmationText(count:plan.snapshot.count,bytes:plan.snapshot.bytes))
        }
    }

    private func confirm(_ plan:Cloud.Confirmation) {
        // The query or page may have changed while the server prepared its snapshot.
        switch plan.selection {
        case .IDs(let ids):
            guard ids.isSubset(of:Set(model.rows.filter(matches).map(\.id))),
                  !selecting || ids == model.selection else {
                model.notice = "选择已变化，请重新确认"
                return
            }
        case .scope:
            guard !selecting && !filtering else {
                model.notice = "筛选已变化，请重新确认"
                return
            }
        }
        selecting = false
        Task { await model.confirm(plan) }
    }

    private var selectionButton: some View {
        Button(selecting ? "取消" : "选择") { selecting.toggle(); model.selection.removeAll() }
            .frame(minHeight:44).disabled(model.cleaning)
            .accessibilityLabel(Text(selecting ? "取消选择" : "选择文件"))
    }

    private var scopePicker: some View {
        Picker("类型",selection:Binding(get:{ model.scope },set:{ selected in
            model.selection.removeAll()
            Task { await model.open(selected) }
        })) {
            ForEach(DriveScope.allCases,id:\.self) { type in Text(type.title).tag(type) }
        }
    }

    private func selectionBar(_ ids:Set<String>) -> some View {
        let chosen = model.selection.intersection(ids)
        let all = !ids.isEmpty && chosen == ids
        return HStack(spacing:8) {
            Button {
                if all { model.selection.removeAll() }
                else if ids.count <= 500 { model.selection = ids }
                else { model.notice = "一次最多勾选 500 项，请缩小筛选范围" }
            } label: {
                ViewThatFits(in:.horizontal) {
                    Text(all ? "取消全选" : "全选已加载").fixedSize()
                    Image(systemName:all ? "minus.circle" : "checkmark.circle")
                        .iconButton(all ? "取消全选" : "全选已加载")
                }.frame(minWidth:44,minHeight:44).contentShape(Rectangle())
            }.disabled(ids.isEmpty)
            Spacer(minLength:0)
            Button(role:.destructive) {
                Task { await model.preview(.IDs(chosen)) }
            } label: {
                ViewThatFits(in:.horizontal) {
                    Text("删除 \(chosen.count) 项").fixedSize()
                    Label("\(chosen.count)",systemImage:"trash").monospacedDigit()
                }.frame(minWidth:44,minHeight:44).contentShape(Rectangle())
            }.disabled(chosen.isEmpty).accessibilityLabel(Text("删除 \(chosen.count) 项"))
        }
        .frame(minHeight:44).padding(.horizontal,16).padding(.vertical,4)
        .background(.regularMaterial).disabled(model.cleaning)
    }

    private func matches(_ row:Transfer) -> Bool {
        guard !query.isEmpty else { return true }
        let devices = Set([row.from,row.to]).compactMap { device($0) }.flatMap {
            [desk.target($0), $0.username]
        }
        return FileSearch.matches(query,item:model.localOrCloud(row),devices:devices,
                                  status:row.state == "uploading" ? "未完成" : "已归档")
    }
    private func device(_ id:String) -> Device? {
        id == desk.me.id ? desk.me : desk.peers[id]
    }
    private func row(_ file:Transfer) -> some View {
        let item = model.localOrCloud(file)
        let selected = model.selection.contains(file.id)
        return Button {
            if selecting {
                if selected { model.selection.remove(file.id) }
                else if model.selection.count < 500 { model.selection.insert(file.id) }
                else { model.notice = "一次最多勾选 500 项" }
            } else if let item {
                details = AttachmentRef(item,from:file.from,to:file.to)
            } else if model.failures[file.id] != nil {
                model.retry(file.id)
            } else if file.has_entry != true {
                Task {
                    do {
                        try await model.download(file)
                        if let resolved = model.localOrCloud(file) {
                            details = AttachmentRef(resolved,from:file.from,to:file.to)
                        }
                    } catch { model.notice = friendly(error) }
                }
            }
        } label: {
            HStack(spacing:8) {
                if selecting {
                    Image(systemName:selected ? "checkmark.circle.fill" : "circle").font(.title3)
                        .foregroundStyle(style.accent)
                } else if textSize < .xxLarge {
                    Image(systemName:item?.kind.symbol ?? "lock.doc").font(.title2)
                        .foregroundStyle(style.accent).frame(width:30)
                }
                VStack(alignment:.leading,spacing:5) {
                    Text(verbatim:item?.attachment.name ?? model.failures[file.id] ?? placeholder(file))
                        .font(.headline).lineLimit(textSize.isAccessibilitySize ? 3 : 2).truncationMode(.middle)
                    let scope = file.standalone == true ? "云盘" : "聊天附件"
                    Text(verbatim:"\(scope) · \(sizeText(file.size)) · \(moment(file.created_at))")
                        .font(.subheadline).foregroundStyle(style.muted).lineLimit(2)
                    if let peer = device(file.to) {
                        Text(verbatim:desk.target(peer)).font(.caption).foregroundStyle(style.muted).lineLimit(1)
                    }
                }.frame(maxWidth:.infinity,alignment:.leading)
                if !selecting {
                    if file.state == "uploading" { Image(systemName:"clock").accessibilityLabel("未完成") }
                    else if desk.queue.find(file.id)?.phase == .done { Image(systemName:"checkmark.circle").accessibilityLabel("已下载") }
                }
            }.frame(minHeight:56).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.cleaning)
        .accessibilityAddTraits(selecting && selected ? .isSelected : [])
        .onAppear { model.show(file.id,active:true) }
        .onDisappear { model.show(file.id,active:false) }
        .swipeActions(edge:.trailing,allowsFullSwipe:false) {
            if !selecting && !model.cleaning {
                Button("删除",role:.destructive) { Task { await model.preview(.IDs([file.id])) } }
            }
        }
    }
    private func placeholder(_ file: Transfer) -> String {
        if file.state == "uploading" { return "未完成 · \(file.id.suffix(6))" }
        if file.has_entry != true { return "旧归档 · \(file.id.suffix(6))" }
        return desk.driveKey == nil ? "等待密钥" : "正在解密"
    }
}

struct TransfersView: View {
    let desk: Desk
    @Environment(\.deskStyle) private var style
    @State private var selected: TransferJob?
    @State private var filter: TransferFilter
    @State private var query = ""
    @State private var cloud: Cloud

    init(desk: Desk, filter: TransferFilter = .all) {
        self.desk = desk
        _filter = State(initialValue:filter)
        _cloud = State(initialValue:Cloud(desk))
    }

    private func matches(_ job: TransferJob) -> Bool {
        guard filter.includes(job.ticket,removed:job.archiveRemoved,backgroundCopy:job.backgroundCopy),
              filter != .pending || job.phase != .closed else { return false }
        return FileSearch.matches(query,item:job.ticket.item,devices:labels(job.ticket.endpoint),status:job.label)
    }

    private func labels(_ target: String) -> [String] {
        if target == desk.me.id { return ["我的云盘",desk.me.name] }
        guard let peer = desk.peers[target] else { return ["归档"] }
        return [desk.target(peer),peer.username]
    }

    var body: some View {
        let jobs = desk.queue.jobs.filter(matches)
        let active = jobs.filter { $0.phase != .done && $0.phase != .closed && !$0.backgroundCopy }
        let backups = jobs.filter(\.backgroundCopy)
        let complete = jobs.filter { $0.phase == .done }
        let closed = jobs.filter { $0.phase == .closed }
        let drafts = desk.queue.staged.filter {
            filter == .unfinishedStorage && FileSearch.matches(query,item:$0.item,devices:labels($0.peer))
        }
        List {
            Picker("显示",selection:$filter) {
                ForEach(TransferFilter.allCases,id:\.self) { type in Text(type.rawValue).tag(type) }
            }.listRowBackground(style.card)
            if let notice = cloud.notice { Text(verbatim:notice).foregroundStyle(style.muted) }
            if desk.queue.preparing > 0 { ProgressView("正在加密 \(desk.queue.preparing) 项") }
            if !active.isEmpty {
                Section("进行中") { ForEach(active) { task($0) } }
            }
            if !backups.isEmpty {
                Section {
                    DisclosureGroup("后台云端副本 · \(backups.count)") {
                        ForEach(backups) { task($0) }
                    }
                }
            }
            if !complete.isEmpty {
                Section("本机副本") { ForEach(complete) { task($0) } }
            }
            if !closed.isEmpty {
                Section("已结束") { ForEach(closed) { task($0) } }
            }
            if !drafts.isEmpty {
                Section("仅保存在本机，请在原会话中管理待发送附件") {
                    ForEach(drafts) { draft in
                        VStack(alignment:.leading) {
                            Text(verbatim:draft.item.attachment.name).lineLimit(2).truncationMode(.middle)
                            Text(verbatim:"\(labels(draft.peer).first ?? "") · \(sizeText(draft.item.attachment.size))")
                                .font(.caption).foregroundStyle(style.muted)
                        }
                    }
                }.listRowBackground(style.card)
            }
            if jobs.isEmpty && drafts.isEmpty && desk.queue.preparing == 0 {
                ContentUnavailableView(query.isEmpty ? "暂无传输" : "没有匹配的传输",systemImage:"arrow.up.arrow.down")
            }
        }
        .page(style, clear: true).navigationTitle("传输")
        .searchable(text:$query,prompt:"搜索文件、类型、设备或状态")
        .archiveConfirmation(desk,cloud:cloud,valid:matches)
        .toolbar { ToolbarItem(placement:.topBarTrailing) {
            Help("传输",desk.queue.transferOffers
                ? "保持前台。对方离线或直连失败时自动改走加密云端。双方在线时可点「立即发送」提前归档。对方仍需点接收。重启后请手动继续接收和已暂停的任务。"
                : "请在前台完成传输。切换网络或断线后可重试，服务器已确认的分块会保留。切到后台会暂停直连，回到前台后继续。重启后可手动恢复。")
        }}
        .sheet(item:$selected) { job in
            AttachmentView(desk:desk,file:AttachmentRef(job.ticket.item,from:job.ticket.sender,to:job.ticket.recipient))
        }
    }
    private func task(_ job:TransferJob) -> some View {
        let label = labels(job.ticket.endpoint).first ?? "归档"
        return VStack(alignment:.leading,spacing:8) {
            Button { selected = job } label: {
                VStack(alignment:.leading,spacing:5) {
                    Label { Text(verbatim:label) }
                        icon: { Image(systemName:job.ticket.upload ? "arrow.up" : "arrow.down") }
                        .foregroundStyle(style.muted)
                    FileCard(desk:desk,item:job.ticket.item)
                }
            }.buttonStyle(.plain)
            if job.phase != .done { TaskControls(queue:desk.queue,job:job) }
        }.listRowBackground(style.card)
        .swipeActions(edge:.trailing,allowsFullSwipe:false) {
            if job.canRemoveArchive(sender:desk.me.id) && !cloud.cleaning {
                Button("删除云端副本",role:.destructive) { Task { await cloud.preview(.IDs([job.id])) } }
            }
        }
    }
}

@MainActor extension View {
    func archiveConfirmation(_ desk: Desk, cloud: Cloud, valid: @escaping (TransferJob) -> Bool) -> some View {
        alert("删除这份云端副本？",
              isPresented:Binding(get:{ cloud.confirmation != nil },set:{ if !$0 { cloud.confirmation = nil } }),
              presenting:cloud.confirmation) { plan in
            Button("取消",role:.cancel) {}
            Button("永久删除",role:.destructive) {
                guard case .IDs(let ids) = plan.selection, ids.count == 1, plan.snapshot.count == 1,
                      let id = ids.first, let job = desk.queue.find(id), job.canRemoveArchive(sender:desk.me.id),
                      job.ticket.file.size == plan.snapshot.bytes, valid(job) else {
                    cloud.notice = "传输状态已变化，请重新确认"
                    return
                }
                Task { await cloud.confirm(plan) }
            }
        } message: { plan in
            Text("将永久删除 \(sizeText(plan.snapshot.bytes)) 的云端副本。对方无法再从云端下载，聊天记录和已保存的本机副本仍会保留。")
        }
    }
}

