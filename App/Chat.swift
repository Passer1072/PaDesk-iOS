import SwiftUI
import UniformTypeIdentifiers

struct Chat: View {
    enum Mode: String,CaseIterable { case messages = "消息", photos = "照片", files = "文件" }
    let desk: Desk
    let model: History
    var inViewer = false
    @Environment(Access.self) private var access
    @Environment(BurstBus.self) private var bursts
    @Environment(\.deskStyle) private var style
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.verticalSizeClass) private var verticalSize
    @Environment(\.openURL) private var openURL
    @State private var sendTick = 0
    @State private var mode = Mode.messages
    @State private var fileFilter = ChatFileFilter.all
    @State private var cleaning = false
    @State private var searching = false
    @State private var jumping: String?
    @State private var showLatest = false
    @State private var pendingLink: URL?
    @State private var pendingDelete: ChatRow?
    @State private var pendingRetract: ChatRow?
    @State private var detail: AttachmentRef?
    @State private var archive: Cloud
    @State private var photo: DriveItem?
    @State private var prepared: PreparedAttachment?
    @State private var preparing: Task<Void,Never>?
    @State private var selectedForward: ForwardPicker.Content?
    @State private var voice = false
    @State private var choosingRemote = false
    @State private var sending = false
    @State private var transfer: TransferJob?
    @State private var importing = false
    @State private var localError: String?
    @FocusState private var focused: Bool

    init(desk:Desk,model:History,inViewer:Bool = false) {
        self.desk = desk
        self.model = model
        self.inViewer = inViewer
        _archive = State(initialValue:Cloud(desk))
    }

    private var peer: Device { desk.peers[model.peer.id] ?? model.peer }
    private var compact: Bool { verticalSize == .compact || textSize.isAccessibilitySize }
    private var draft: Draft { desk.draft(peer.id) }
    private var staged: [StagedAttachment] { desk.queue.drafts(for:peer) }
    private var outgoing: [TransferJob] {
        let visible = Set(model.rows.map(\.id))
        return desk.queue.jobs.filter { job in
            guard let message = job.ticket.message, message.to == peer.id,
                  job.phase != .done, job.phase != .closed, !job.backgroundCopy else { return false }
            return job.ticket.offer == nil || !visible.contains(message.id)
        }
    }

    var body: some View {
        chatAlerts(chatSheets(chatChrome))
    }

    private var chatChrome: some View {
        chatCanvas
            .background((style.layout == 0 && style.glass ? Color.clear : style.paper.opacity(style.glass ? 0.55 : 1.0)).ignoresSafeArea())
            .navigationTitle(desk.display(peer)).navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden,for:.tabBar)
            .toolbar {
                ToolbarItem(placement:.principal) {
                    HStack(spacing:6) {
                        Circle().fill(peer.online ? style.good : style.muted).frame(width:8,height:8)
                        Text(verbatim:desk.display(peer)).font(.headline).lineLimit(1)
                    }.accessibilityLabel(Text("\(desk.display(peer))，\(peer.online ? "在线" : "离线")"))
                }
                ToolbarItem(placement:.topBarTrailing) { controls }
            }
            .onDrop(of:[UTType.fileURL,UTType.data],isTargeted:nil) { providers in
                receive(providers)
                return true
            }
            .onChange(of:mode) { _,value in if value != .messages { model.setVisible([]) } }
            .task(id:jumping) {
                guard let destination = jumping else { return }
                do { try await Task.sleep(for:.milliseconds(350)) } catch { return }
                if jumping == destination { jumping = nil }
            }
            .onDisappear { focused = false; model.setVisible([]); preparing?.cancel() }
    }

    private var chatCanvas: some View {
        @Bindable var model = model
        return VStack(spacing:0) {
            if !compact && !searching && (style.layout == 2 || mode != .messages) {
                Picker("内容",selection:$mode) {
                    ForEach(Mode.allCases,id:\.self) { item in Text(item.rawValue).tag(item) }
                }.pickerStyle(.segmented).padding(.horizontal,12).padding(.vertical,8)
            }
            if searching {
                HStack {
                    TextField("搜索本机聊天记录",text:$model.query).textFieldStyle(.roundedBorder)
                        .task(id:model.query) {
                            do { try await Task.sleep(for:.milliseconds(250)) } catch { return }
                            await model.searchLocal()
                        }
                        .autocorrectionDisabled().submitLabel(.search)
                    Button(action:endSearch) {
                        Image(systemName:"xmark.circle.fill").iconButton("取消搜索")
                    }.fixedSize()
                }.padding(.horizontal,12)
            }
            if mode == .files {
                Picker("附件类型",selection:$fileFilter) {
                    ForEach(ChatFileFilter.allCases,id:\.self) { item in Text(item.rawValue).tag(item) }
                }
                .pickerStyle(.menu).frame(maxWidth:.infinity,alignment:.leading).padding(.horizontal,12)
            }
            if let issue = model.notice {
                StatusLine(message:issue) { Task { await model.load(older:model.loaded && model.hasEarlier) } }
                    .padding(.horizontal,12)
            }
            if model.loading { ProgressView().padding(8) }
            else if !compact && model.hasEarlier && (searching || mode != .messages) {
                Button(searching ? "搜索更早消息" : "加载更早记录") { Task { await model.load(older:true) } }
                    .frame(minHeight:44)
            }
            if let preparing {
                HStack {
                    ProgressView("正在解密校验")
                    Button("取消") { preparing.cancel() }.frame(minHeight:44)
                }
            }
            contents
            if !searching {
                if !compact || !focused { pendingRows }
                if mode == .messages { composer }
            }
        }
    }

    private func chatSheets<Content: View>(_ content: Content) -> some View {
        content
            .sheet(item:$photo) { item in AttachmentPreview(desk:desk,item:item).id(item.id) }
            .sheet(item:$prepared) { document in
                if document.file.canPreview {
                    AttachmentPreview(desk:desk,item:document.file.item,documentURL:document.url)
                } else {
                    ExportDocument(url:document.url) { prepared = nil }
                }
            }
            .sheet(item:$detail) { AttachmentView(desk:desk,file:$0) }
            .sheet(isPresented:$cleaning) {
                NavigationStack {
                    ConversationCleanup(desk:desk,device:peer)
                        .toolbar { ToolbarItem(placement:.cancellationAction) { Button("完成") { cleaning = false } } }
                }
            }
            .sheet(item:$transfer) { job in
                AttachmentView(desk:desk,file:AttachmentRef(job.ticket.item,from:job.ticket.sender,to:job.ticket.recipient))
            }
            .sheet(isPresented:$voice) { VoiceComposer(desk:desk,peer:peer).presentationDetents([.medium,.large]) }
            .sheet(isPresented:Binding(get:{ selectedForward != nil },set:{ if !$0 { selectedForward = nil } })) {
                if let selectedForward { ForwardPicker(desk:desk,content:selectedForward) }
            }
    }

    private func chatAlerts<Content: View>(_ content: Content) -> some View {
        content
            .confirmationDialog("申请共享 \(desk.display(peer)) 的主屏幕",isPresented:$choosingRemote,titleVisibility:.visible) {
                Button("仅查看") { startRemote(false) }
                Button("请求鼠标与键盘操作") { startRemote(true) }
                Button("取消",role:.cancel) {}
            } message: { Text("每次均须由 Windows 主机批准。批准后将通过直连交换网络地址。") }
            .alert("前往外部网站？",isPresented:Binding(get:{ pendingLink != nil },set:{ if !$0 { pendingLink = nil } }),
                   presenting:pendingLink) { link in
                Button("取消",role:.cancel) {}
                Button("打开") { openURL(link) }
            } message: { link in Text(verbatim:link.absoluteString) }
            .alert("撤回消息？",isPresented:Binding(get:{ pendingRetract != nil },set:{ if !$0 { pendingRetract = nil } }),
                   presenting:pendingRetract) { row in
                Button("取消",role:.cancel) {}
                Button("撤回",role:.destructive) {
                    desk.perform {
                        desk.queue.retract(row.id)
                        try await desk.api.retract(row.id)
                        try await model.update(row.id,event:"retract")
                    }
                }
            } message: { _ in Text("对方将无法再从聊天下载附件，已保存的副本仍会保留。") }
            .alert("仅从本机删除？",isPresented:Binding(get:{ pendingDelete != nil },set:{ if !$0 { pendingDelete = nil } }),
                   presenting:pendingDelete) { row in
                Button("取消",role:.cancel) {}
                Button("本机删除",role:.destructive) { desk.perform { try await model.removeLocal(row.id) } }
            } message: { _ in Text("此消息将在本机隐藏。对方的消息和云端归档不受影响。") }
            .archiveConfirmation(desk,cloud:archive) { job in
                model.rows.contains { !$0.message.retracted && $0.body?.attachment == job.ticket.file
                    && $0.originalFrom == desk.me.id && $0.originalTo == peer.id }
            }
            .onChange(of:archive.notice) { _,message in
                if let message { localError = message; archive.notice = nil }
            }
            .messageAlert($localError)
    }

    private func endSearch() {
        model.query = ""
        searching = false
    }

    private var controls: some View {
        Menu {
            Button("搜索",systemImage:"magnifyingglass") { focused = false; searching = true }
            Button("加载更早记录",systemImage:"clock.arrow.circlepath") { Task { await model.load(older:true) } }
                .disabled(!model.hasEarlier || model.loading)
            Picker("内容",selection:$mode) {
                ForEach(Mode.allCases,id:\.self) { item in Text(item.rawValue).tag(item) }
            }
            if !inViewer && peer.canHost(for:desk.me) {
                Button("远程桌面",systemImage:"display") { choosingRemote = true }
            }
            if !inViewer {
                if model.locallyCleared {
                    Button("恢复会话历史",systemImage:"arrow.counterclockwise") {
                        Task { await model.restoreCloudHistory() }
                    }.disabled(model.loading)
                }
                Button("清理或恢复本机会话",systemImage:"internaldrive") { focused = false; cleaning = true }
            }
            if !inViewer && style.layout == 3 {
                Button("全部设备",systemImage:"list.bullet") { desk.closeHistory() }
            }
            Button("会话帮助",systemImage:"questionmark.circle") {
                localError = "上滑加载旧消息。长按气泡可复制、引用或转发。已读仅表示消息被查看。下载后会核对文件完整性，传输中请保持 PaDesk 在前台。"
            }
        } label: { Image(systemName:"ellipsis.circle").iconButton("会话菜单") }
    }

    @ViewBuilder private var contents: some View {
        if mode == .messages {
            MessageTable(desk:desk,model:model,rows:model.filtered,style:style,jumpID:jumping,showLatest:$showLatest,act:act)
                .frame(maxWidth:.infinity,maxHeight:.infinity)
                .overlay {
                    if model.loaded && model.filtered.isEmpty {
                        if model.locallyCleared && !searching && !inViewer {
                            ContentUnavailableView {
                                Label("本机记录已清理",systemImage:"bubble.left")
                            } description: {
                                Text("可按需恢复云端仍保留的消息。")
                            } actions: {
                                Button("恢复会话历史") { Task { await model.restoreCloudHistory() } }
                                    .disabled(model.loading)
                            }
                        } else {
                            ContentUnavailableView(model.query.isEmpty ? "开始聊天" : "未找到消息",systemImage:"bubble.left")
                                .allowsHitTesting(false)
                        }
                    }
                }
                .overlay(alignment:.bottomTrailing) {
                    if !searching, showLatest, let id = model.rows.last?.id {
                        Button { locate(id) } label: {
                            Image(systemName:"arrow.down").iconButton("回到最新")
                        }.background(.regularMaterial,in:Circle()).padding(12)
                    }
                }
        } else {
            let attachments = model.filtered.reversed().compactMap { row -> ChatFile? in
                guard let file = AttachmentRef(row) else { return nil }
                let include = mode == .files ? fileFilter.includes(file.item)
                    : file.item.isPhoto || ChatFileFilter.videos.includes(file.item)
                return include ? ChatFile(row:row, file:file) : nil
            }
            ScrollView {
                let count = mode == .photos && textSize < .xxLarge ? 2 : 1
                LazyVGrid(columns:Array(repeating:GridItem(.flexible(),spacing:10),count:count),spacing:10) {
                    ForEach(attachments) { entry in
                        let item = entry.file
                        Button { activate(item) } label: {
                            VStack {
                                if mode == .photos { Thumbnail(desk:desk,item:item.item) }
                                FileCard(desk:desk,item:item.item,thumbnailCaption:mode == .photos,
                                         offer:item.current(desk.queue))
                            }.padding(12).background(style.panel,in:RoundedRectangle(cornerRadius:style.radius))
                        }.buttonStyle(.plain)
                        .accessibilityHint(Text(verbatim:item.tap(in:desk.queue).rawValue))
                        .contextMenu {
                            Button("查看原消息",systemImage:"text.bubble") { locate(entry.id) }
                            Button("查看附件",systemImage:"doc") { detail = item }
                            Button("引用",systemImage:"arrowshape.turn.up.left") { act(.quote,entry.row) }
                            Button("转发",systemImage:"arrowshape.turn.up.right") { act(.forward,entry.row) }
                        }
                        .accessibilityAction(named:Text("查看原消息")) { locate(entry.id) }
                        .accessibilityAction(named:Text("查看附件")) { detail = item }
                    }
                }.padding(12)
                if attachments.isEmpty { ContentUnavailableView("本页暂无附件",systemImage:"doc") }
            }.frame(maxWidth:.infinity,maxHeight:.infinity)
        }
    }

    private struct ChatFile: Identifiable {
        let row: ChatRow
        let file: AttachmentRef
        var id: String { row.id }
    }

    private func locate(_ id: String) {
        guard model.rows.contains(where:{ $0.id == id }) else {
            localError = "原消息尚未加载或已被删除"
            return
        }
        endSearch()
        mode = .messages
        jumping = id
    }

    @ViewBuilder private var pendingRows: some View {
        let texts = desk.pending.filter { $0.wire.to == peer.id }
        if importing { ProgressView("正在读取文件") }
        if !texts.isEmpty || !outgoing.isEmpty {
            ScrollView(.horizontal,showsIndicators:false) {
                HStack {
                    ForEach(outgoing) { job in
                        let file = AttachmentRef(job.ticket.item,from:job.ticket.sender,to:job.ticket.recipient)
                        Button { activate(file) } label: {
                            Label("\(job.ticket.file.name) · \(job.label)",systemImage:job.ticket.item.kind.symbol)
                                .lineLimit(1).frame(maxWidth:240,minHeight:44)
                        }
                        .accessibilityHint(Text(verbatim:file.tap(in:desk.queue).rawValue))
                        .contextMenu { Button("传输详情",systemImage:"doc") { transfer = job } }
                        .accessibilityAction(named:Text("传输详情")) { transfer = job }
                    }
                    ForEach(texts) { record in
                        Menu {
                            Button("重试") { desk.retry(record.id) }
                            Button("移除未发消息",role:.destructive) { desk.perform { try await desk.removePending(record.id) } }
                        } label: {
                            Text(verbatim:desk.sendErrors[record.id] ?? "消息排队中").frame(minHeight:44)
                        }.disabled(desk.sending.contains(record.id))
                    }
                }.padding(.horizontal,12)
            }.background(style.panel)
        }
    }

    private var composer: some View {
        VStack(spacing:5) {
            if style.layout == 3 && !focused && !inViewer && !compact {
                ScrollView(.horizontal,showsIndicators:false) {
                    HStack {
                        Button("全部设备") { desk.closeHistory() }.frame(minHeight:44)
                        ForEach(desk.ordered.prefix(8)) { device in
                            Button { desk.select(device.id) } label: {
                                Text(verbatim:desk.display(device)).lineLimit(1).padding(.horizontal,12)
                                    .frame(minHeight:44).background(device.id == peer.id ? style.selected : style.paper,
                                                                   in:Capsule())
                            }
                        }
                    }.padding(.horizontal,8)
                }
            }
            if let quote = draft.quote {
                HStack {
                    Text(verbatim:"引用 · \(quote)").lineLimit(compact ? 1 : 2).foregroundStyle(style.muted)
                    Spacer()
                    Button { desk.changeDraft(peer.id,Draft(text:draft.text)) } label: {
                        Image(systemName:"xmark.circle").iconButton("取消引用")
                    }
                }.padding(.leading,12)
            }
            if !staged.isEmpty {
                StagedTray(desk:desk,device:peer,attachments:staged,sending:sending).id(peer.id)
            }
            HStack(alignment:.bottom,spacing:2) {
                ImportMenu(desk:desk,target:.peer(peer),paste:receive).id(peer.id).disabled(sending || importing)
                ComposerField(value:Binding(get:{ draft.text },set:{ value in
                    var edited = desk.draft(model.peer.id)
                    edited.text = value
                    desk.changeDraft(model.peer.id,edited)
                }),focus:$focused,lines:compact ? 2 : 4,accept:receive)
                .id(peer.id)
                .overlay(alignment:.topLeading) {
                    if draft.text.isEmpty && !focused {
                        Text(staged.isEmpty ? "消息" : "添加附言").foregroundStyle(style.muted)
                            .lineLimit(1).padding(.horizontal,11).padding(.vertical,10).allowsHitTesting(false)
                    }
                }
                .background(style.paper,in:RoundedRectangle(cornerRadius:style.radius))
                if draft.text.isEmpty && staged.isEmpty {
                    Button { focused = false; voice = true } label: {
                        Image(systemName:"mic").font(.title3).iconButton("录制语音")
                    }
                }
                if !compact || !draft.text.isEmpty || !staged.isEmpty {
                    if desk.queue.transferOffers && !staged.isEmpty { OfferHelp() }
                    Button(action:submit) {
                        Image(systemName:"arrow.up.circle.fill").font(.title).iconButton("发送")
                    }
                    .disabled((draft.text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty && staged.isEmpty)
                              || sending || importing || desk.queue.preparing > 0 ||
                              staged.contains { desk.queue.editing.contains($0.id) })
                }
            }
        }.padding(.horizontal, 8).padding(.vertical, 7)
        .background {
            if style.glass {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).fill(style.card.opacity(0.45)))
            } else {
                RoundedRectangle(cornerRadius: 24, style: .continuous).fill(style.panel)
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).stroke(style.line, lineWidth: 1))
        .padding(.horizontal, 10).padding(.bottom, 6)
        .sensoryFeedback(.impact(flexibility: .soft, intensity: 0.6), trigger: sendTick) { _, _ in style.fxHaptic }
    }

    private func submit() {
        guard !sending, desk.selectedPeer == peer.id else { return }
        let recipient = peer, message = draft, files = staged
        sendTick += 1
        bursts.emit(nx: 0.88, ny: 0.90)
        sending = true
        Task {
            defer { sending = false }
            do { try await desk.submit(message,attachments:files,to:recipient) }
            catch { localError = friendly(error) }
        }
    }
    private func receive(_ providers:[NSItemProvider]) {
        guard !importing, !providers.isEmpty else { return }
        importing = true
        let target = peer
        Task {
            defer { importing = false }
            do {
                let received = try await TemporaryImports.dropped(providers)
                try await desk.stage(received,for:target)
            } catch { localError = friendly(error) }
        }
    }
    private func startRemote(_ control: Bool) {
        do {
            guard desk.selectedPeer == peer.id, access.viewer == nil else { throw PaError.mismatch }
            let viewer = try Viewer(desk:desk,peer:peer,control:control)
            focused = false
            model.foreground(false)
            access.viewer = viewer
        } catch { localError = friendly(error) }
    }
    private func activate(_ file: AttachmentRef) {
        let queue = desk.queue
        switch file.tap(in:queue) {
        case .photo:
            focused = false
            photo = file.item
        case .preview, .save:
            guard preparing == nil else { return }
            focused = false
            let store = queue.files, manifest = file.item.attachment, target = peer.id
            preparing = Task {
                defer { preparing = nil }
                do {
                    let url = try await offload { try store.export(manifest) }
                    let document = PreparedAttachment(file,url:url,store:store)
                    guard !Task.isCancelled, target == peer.id,
                          [.preview,.save].contains(file.tap(in:queue)) else { return }
                    prepared = document
                } catch {
                    if !Task.isCancelled { localError = friendly(error) }
                }
            }
        case .receive: desk.perform { try await file.receive(queue) }
        case .resume:
            if let job = queue.find(file.id) { queue.resume(job) }
        case .unavailable: break
        }
    }

    private func act(_ action:RowAction,_ row:ChatRow) {
        switch action {
        case .open: detail = AttachmentRef(row)
        case .activate:
            if let file = AttachmentRef(row) { activate(file) }
        case .quote:
            endSearch()
            mode = .messages
            desk.changeDraft(peer.id,Draft(text:draft.text,reply:row.id,quote:String(row.summary.prefix(160))))
            focused = true
        case .copy:
            let value = row.body?.text.isEmpty == false ? row.body?.text ?? "" : row.summary
            UIPasteboard.general.setItems([["public.utf8-plain-text":value]],options:[.localOnly:true])
        case .forward:
            if let file = AttachmentRef(row) {
                if let job = desk.queue.find(file.id), job.localReady { selectedForward = .file(job) }
                else { detail = file }
            } else if let body = row.body { selectedForward = .text(body.text) }
        case .retract: pendingRetract = row
        case .browser: pendingLink = row.browserLink
        case .removeArchive:
            guard let file = row.body?.attachment, let job = desk.queue.find(file.id), job.ticket.file == file,
                  job.canRemoveArchive(sender:desk.me.id) else { return }
            Task { await archive.preview(.IDs([file.id])) }
        case .remove: pendingDelete = row
        case .jump:
            if let id = row.body?.reply_to { locate(id) }
        }
    }
}
