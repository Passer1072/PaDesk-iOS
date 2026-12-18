import SwiftUI

struct Home: View {
    enum Page: Hashable { case conversations, drive, tasks, account }
    let desk: Desk
    @Environment(Access.self) private var access
    @Environment(\.scenePhase) private var phase
    @State private var tab = Page.conversations
    @State private var inbox: ImportBatch?
    @State private var inboxCount = 0
    @State private var quota = false

    var body: some View {
        @Bindable var access = access
        @Bindable var desk = desk
        TabView(selection: $tab) {
            Conversations(desk: desk, inboxCount: inboxCount) { readInbox(open: true) }
                .tabItem { Label("会话",systemImage:"bubble.left.and.bubble.right") }
                .badge(desk.threads.reduce(0) { $0 + max(0,$1.unread) })
                .tag(Page.conversations)
            NavigationStack { DriveView(desk: desk) }
                .tabItem { Label("云盘",systemImage:"externaldrive") }.tag(Page.drive)
            NavigationStack { TransfersView(desk: desk) }
                .tabItem { Label("传输",systemImage:"arrow.up.arrow.down") }
                .badge(desk.queue.jobs.filter { $0.busy || $0.phase == .failed }.count)
                .tag(Page.tasks)
            NavigationStack { AccountView(desk: desk) }
                .tabItem { Label("我的",systemImage:"person.crop.circle") }
                .badge(desk.approvals.count).tag(Page.account)
        }
        .sheet(item: $inbox, onDismiss: { readInbox(open: false) }) { batch in
            ConfirmImport(desk: desk, batch: batch, target: .choose)
        }
        .fullScreenCover(item: $access.viewer) { viewer in
            ViewerScreen(desk: desk, viewer: viewer)
        }
        .messageAlert($desk.alert)
        .onChange(of: desk.queue.quotaFull) { _, full in if full { quota = true } }
        .alert("云盘空间不足", isPresented: $quota) {
            Button("管理云盘") {
                desk.closeHistory()
                desk.queue.quotaFull = false
                tab = .drive
            }
            Button("稍后处理",role:.cancel) { desk.queue.quotaFull = false }
        } message: { Text("上传已暂停。清理后可在「传输」中重试。") }
        .onChange(of: phase, initial: true) { _, value in
            if value == .active { readInbox(open: false) }
        }
        .onChange(of: tab) { _, value in desk.history?.foreground(value == .conversations && phase == .active) }
    }
    private func readInbox(open: Bool) {
        let items = ShareInbox.pending()
        inboxCount = items.count
        if open, let first = items.first { inbox = ImportBatch(shared: first) }
    }
}

private struct Conversations: View {
    let desk: Desk
    let inboxCount: Int
    let showInbox: () -> Void
    @Environment(\.deskStyle) private var style
    @State private var query = ""
    @State private var invite = false
    @State private var details: Device?
    private func matches(_ device: Device) -> Bool {
        query.isEmpty || [device.name,device.username,device.alias ?? ""].contains { $0.localizedCaseInsensitiveContains(query) }
    }
    private var people: [String] {
        var known: Set<String> = []
        return desk.friends.filter(matches).compactMap { known.insert($0.user_id).inserted ? $0.user_id : nil }
    }

    var body: some View {
        NavigationStack {
            List {
                if let status = desk.status {
                    StatusLine(message: status) { Task { await desk.refresh() } }.listRowBackground(style.panel)
                }
                if inboxCount > 0 {
                    Button(action: showInbox) { Label("待分享 · \(inboxCount)", systemImage:"square.and.arrow.down") }
                        .frame(minHeight:44).listRowBackground(style.panel)
                }
                if !desk.ready && desk.status == nil { ProgressView().frame(maxWidth:.infinity) }
                if desk.ready && desk.ordered.isEmpty {
                    ContentUnavailableView {
                        Label("还没有其他设备", systemImage:"laptopcomputer.and.iphone")
                    } actions: {
                        Button("添加好友") { invite = true }.buttonStyle(.bordered)
                    }.listRowBackground(Color.clear)
                }
                if !desk.own.filter(matches).isEmpty {
                    Section("我的设备") {
                        ForEach(desk.own.filter(matches)) { device in row(device) }
                    }
                }
                if !people.isEmpty {
                    Section("好友") {
                        ForEach(people, id:\.self) { owner in
                            let group = desk.friends.filter { $0.user_id == owner && matches($0) }
                            if let first = group.first {
                                HStack {
                                    Label { Text(verbatim: desk.ownerLabel(first)).font(.headline) }
                                        icon: { Image(systemName:"person.circle.fill").foregroundStyle(style.accent) }
                                    Spacer()
                                    Button("管理") { details = first }.buttonStyle(.borderless).frame(minHeight:44)
                                }.listRowBackground(style.paper)
                                ForEach(group) { device in row(device) }
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped).page(style)
            .navigationTitle("PaDesk")
            .searchable(text: $query, prompt:"设备、好友或备注")
            .refreshable { await desk.refresh() }
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button { invite = true } label: { Image(systemName:"person.badge.plus").iconButton("添加好友") }
                    Help("会话","点设备开始聊天。好友按账号分组，消息只发给选中的设备。新设备在「我的」中审批。文件会加密归档，接收方离线时也能投递。")
                }
            }
            .navigationDestination(isPresented: Binding(get: { desk.selectedPeer != nil },
                                                        set: { if !$0 { desk.closeHistory() } })) {
                if let history = desk.history {
                    Chat(desk: desk, model: history).id(history.peer.id)
                }
            }
            .sheet(isPresented: $invite) { Invitations(desk: desk) }
            .sheet(item: $details) { DeviceDetails(desk: desk, device: $0) }
        }
    }

    private func row(_ device: Device) -> some View {
        let thread = desk.threads.first { $0.id == device.id }
        let id = device.id
        let draft = desk.draft(id)
        return HStack(spacing: 4) {
            Button { desk.select(id) } label: {
                HStack(spacing: 12) {
                    DeviceBadge(device: device)
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 5) {
                            Text(verbatim: desk.display(device)).font(.headline).foregroundStyle(style.ink).lineLimit(2)
                            if thread?.pinned == true { Image(systemName:"pin.fill").foregroundStyle(style.accent) }
                            Spacer(minLength: 0)
                            if let thread, thread.unread > 0 {
                                Text("\(thread.unread)").font(.callout.bold()).padding(.horizontal, 8)
                                    .padding(.vertical, 3).background(style.accent, in: Capsule())
                                    .foregroundStyle(style.accentInk)
                            }
                        }
                        if !draft.empty {
                            Text(verbatim: "草稿 · \(draft.text)").lineLimit(1).foregroundStyle(style.warning)
                        } else if style.layout == 1 || (thread?.latest_at ?? 0) > 0 {
                            HStack {
                                Text(device.online ? "在线" : "离线")
                                if let thread, thread.latest_at > 0 {
                                    Spacer()
                                    Text(verbatim: moment(thread.latest_at))
                                }
                            }.font(.subheadline).foregroundStyle(style.muted)
                        }
                    }
                }
                .frame(maxWidth:.infinity, minHeight:52, alignment:.leading).contentShape(Rectangle())
            }.buttonStyle(.plain)
            Menu {
                Button(thread?.pinned == true ? "取消置顶" : "置顶",systemImage:"pin") {
                    desk.perform {
                        try await desk.api.pin(id, pinned: thread?.pinned != true)
                        try await desk.refreshThreads()
                    }
                }
                Button("设备详情", systemImage:"info.circle") { details = device }
            } label: { Image(systemName:"ellipsis").iconButton("会话操作") }
        }.listRowBackground(style.panel)
    }
}

struct AccountView: View {
    @Environment(\.deskStyle) private var style
    @Environment(Access.self) private var access
    let desk: Desk
    @State private var details: Device?
    @State private var invite = false
    @State private var logout = false
    private var devices: [Device] { [desk.me] + desk.own }
    var body: some View {
        List {
            Section {
                HStack(spacing: 14) {
                    Image("Mark").resizable().frame(width: 52,height: 52)
                    VStack(alignment: .leading,spacing: 4) {
                        Text(verbatim:"@\(desk.user.username)").font(.title2.bold())
                        Text(desk.user.role == "owner" ? "管理员" : "成员").foregroundStyle(style.muted)
                    }
                }.listRowBackground(style.panel)
            }
            if !desk.approvals.isEmpty {
                Section("待批准") { ForEach(desk.approvals) { deviceRow($0) } }
            }
            Section("我的设备") { ForEach(devices) { deviceRow($0) } }
            Section {
                Button { invite = true } label: { Label("邀请与好友",systemImage:"person.badge.plus") }
                NavigationLink { AppearanceView() } label: { Label("外观",systemImage:"paintpalette") }
                NavigationLink { ServicesView(desk:desk) } label: { Label("家庭服务",systemImage:"house") }
                NavigationLink { About() } label: { Label("关于 PaDesk",systemImage:"info.circle") }
            }.listRowBackground(style.panel)
            Section {
                Button("退出登录", role:.destructive) { logout = true }.frame(minHeight:44)
            }.listRowBackground(style.panel)
        }
        .page(style).navigationTitle("我的").refreshable { await desk.refresh() }
        .toolbar { ToolbarItem(placement:.topBarTrailing) {
            Help("账号与设备","每台新设备都要独立批准。请在两台设备上核对完整指纹。退出仅清除此登录会话，本机设备密钥会保留用于下次登录。")
        }}
        .sheet(item:$details) { DeviceDetails(desk:desk,device:$0) }
        .sheet(isPresented:$invite) { Invitations(desk:desk) }
        .confirmationDialog("退出登录？",isPresented:$logout,titleVisibility:.visible) {
            Button("退出登录",role:.destructive) { access.signOut() }
            Button("取消",role:.cancel) {}
        } message: { Text("传输将暂停。本机密钥和已保存的加密副本会保留。") }
    }
    private func deviceRow(_ device: Device) -> some View {
        Button { details = device } label: {
            HStack {
                DeviceBadge(device:device)
                Text(verbatim:desk.display(device)).foregroundStyle(style.ink)
                Spacer()
                if device.id == desk.me.id { Text("本机").foregroundStyle(style.muted) }
                Image(systemName:"chevron.right").foregroundStyle(style.muted)
            }
        }.listRowBackground(style.panel)
    }
}
