import SwiftUI

struct Home: View {
    enum Page: Hashable { case conversations, drive, tasks, account }
    let desk: Desk
    @Environment(Access.self) private var access
    @Environment(\.scenePhase) private var phase
    @Environment(\.deskStyle) private var style
    @State private var tab = Page.conversations
    @State private var showingDot = false
    @State private var inbox: ImportBatch?
    @State private var inboxCount = 0
    @State private var quota = false
    @State private var suite = PetiteClient()
    private var pendingCount: Int {
        desk.threads.reduce(0) { $0 + max(0,$1.unread) } + max(0,suite.count)
    }

    var body: some View {
        @Bindable var access = access
        @Bindable var desk = desk
        TabView(selection: $tab) {
            Conversations(desk: desk, showingDot: $showingDot, inboxCount: inboxCount, showInbox:{ readInbox(open: true) }, suite:suite)
                .safeAreaInset(edge: .bottom) { if style.floatingTab && desk.selectedPeer == nil && !showingDot { Color.clear.frame(height: 76) } }
                .toolbar(style.floatingTab ? .hidden : .visible, for: .tabBar)
                .tabItem { Label("会话",systemImage:"bubble.left.and.bubble.right") }
                .badge(pendingCount)
                .tag(Page.conversations)
            NavigationStack {
                DriveView(desk: desk)
                    .safeAreaInset(edge: .bottom) { if style.floatingTab { Color.clear.frame(height: 76) } }
            }
                .toolbar(style.floatingTab ? .hidden : .visible, for: .tabBar)
                .tabItem { Label("云盘",systemImage:"externaldrive") }.tag(Page.drive)
            NavigationStack {
                TransfersView(desk: desk)
                    .safeAreaInset(edge: .bottom) { if style.floatingTab { Color.clear.frame(height: 76) } }
            }
                .toolbar(style.floatingTab ? .hidden : .visible, for: .tabBar)
                .tabItem { Label("传输",systemImage:"arrow.up.arrow.down") }
                .badge(desk.queue.jobs.filter(\.attention).count)
                .tag(Page.tasks)
            NavigationStack {
                AccountView(desk: desk)
                    .safeAreaInset(edge: .bottom) { if style.floatingTab { Color.clear.frame(height: 76) } }
            }
                .toolbar(style.floatingTab ? .hidden : .visible, for: .tabBar)
                .tabItem { Label("我的",systemImage:"person.crop.circle") }
                .badge(desk.approvals.count).tag(Page.account)
        }
        .overlay(alignment: .bottom) {
            if style.floatingTab {
                FloatingTabBar(
                    selection: $tab,
                    hidden: desk.selectedPeer != nil || showingDot,
                    unread: pendingCount,
                    activeJobs: desk.queue.jobs.filter(\.attention).count,
                    approvals: desk.approvals.count
                )
            }
        }
        .sheet(item: $inbox, onDismiss: { readInbox(open: false) }) { batch in
            ConfirmImport(desk: desk, batch: batch, target: .choose)
        }
        .fullScreenCover(item: $access.viewer) { viewer in
            ViewerScreen(desk: desk, viewer: viewer)
        }
        .messageAlert($desk.alert)
        .task(id:phase) {
            guard phase == .active else { return }
            let notices = TaskAlerts.scope(desk)
            suite.noticeChanged = { [weak access, weak desk] delta in
                guard let desk, access?.desk === desk else { return }
                TaskAlerts.post(delta,scope:notices)
            }
            while !Task.isCancelled, access.desk === desk {
                await suite.refresh(desk.api)
                try? await Task.sleep(for:.seconds(4))
            }
        }
        .onChange(of: desk.queue.quotaFull) { _, full in if full { quota = true } }
        .alert("云盘空间不足", isPresented: $quota) {
            Button("管理云盘") {
                showingDot = false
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
    @Binding var showingDot: Bool
    let inboxCount: Int
    let showInbox: () -> Void
    @Environment(\.deskStyle) private var style
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var query = ""
    @State private var petite = false
    let suite: PetiteClient
    @State private var invite = false
    @State private var details: Device?
    @State private var managing: Device?
    @State private var cleanup: Device?
    @State private var expandedOwner: String?
    private var term: String { query.trimmingCharacters(in:.whitespacesAndNewlines) }
    private var large: Bool { textSize >= .xxLarge }
    private func matches(_ device: Device) -> Bool {
        term.isEmpty || [device.name,device.username,device.alias ?? "",device.platform,desk.display(device)]
            .contains { $0.localizedCaseInsensitiveContains(term) }
    }

    var body: some View {
        let all = desk.ordered
        let devices = all.filter(matches)
        let own = devices.filter { $0.user_id == desk.user.id }
        let friends = devices.filter { $0.user_id != desk.user.id }
        let groups = Dictionary(grouping: friends, by: \.user_id)
        // A device search narrows navigation, not the account's unread or presence indicators.
        let allGroups = term.isEmpty ? groups : Dictionary(grouping: all, by: \.user_id)
        let threads = Dictionary(desk.threads.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        NavigationStack {
            List {
                if let padot = desk.padot {
                    Button {
                        padot.suiteContext = petite ? suite.context : ["app":"padesk"]
                        showingDot = true
                    } label: {
                        HStack(spacing: 12) {
                            DotMark()
                            VStack(alignment: .leading, spacing: 4) {
                                titleLine("PaDot", pinned: true, unread: suite.count)
                                Text(verbatim: padot.profile?.caption ?? "个人助手")
                                    .lineLimit(1).font(.subheadline).foregroundStyle(style.muted)
                            }
                        }.frame(maxWidth:.infinity, minHeight:54, alignment:.leading).contentShape(Rectangle())
                    }.buttonStyle(.plain).listRowBackground(style.cardHi).accessibilityIdentifier("padot")
                }
                if let pending = suite.inbox?.items.filter({ !$0.decision_id.isEmpty }), !pending.isEmpty {
                    Section("PaDot · 等你决定") {
                        ForEach(pending) { item in PetiteDecisionRow(item:item,client:suite,api:desk.api) }
                    }
                }
                if petite {
                    PetiteSections(desk: desk, model: suite, search: query)
                } else {
                if let status = desk.status {
                    StatusLine(message: status) { Task { await desk.refresh() } }.listRowBackground(style.card)
                }
                if inboxCount > 0 {
                    Button(action: showInbox) { Label("待分享 · \(inboxCount)", systemImage:"square.and.arrow.down") }
                        .frame(minHeight:44).listRowBackground(style.card)
                }
                if !desk.ready && desk.status == nil { ProgressView().frame(maxWidth:.infinity) }
                if desk.ready && all.isEmpty {
                    ContentUnavailableView {
                        Label("还没有其他设备", systemImage:"laptopcomputer.and.iphone")
                    } actions: {
                        Button("添加好友") { invite = true }.buttonStyle(.bordered)
                    }.listRowBackground(Color.clear)
                }
                if desk.ready && !term.isEmpty && devices.isEmpty && !all.isEmpty &&
                   (desk.padot == nil || !"PaDot".localizedCaseInsensitiveContains(term)) {
                    ContentUnavailableView.search(text:term).listRowBackground(Color.clear)
                }
                if !own.isEmpty {
                    Section("我的设备") {
                        ForEach(own) { device in row(device, thread:threads[device.id]) }
                    }
                }
                if !friends.isEmpty {
                    Section("好友") {
                        // Preserve the pinned / most recent order of the first device per account.
                        ForEach(friends.filter { groups[$0.user_id]?.first?.id == $0.id }, id:\.user_id) { first in
                            let owner = first.user_id
                            let group = groups[owner] ?? []
                            let account = allGroups[owner] ?? group
                            let expanded = expandedOwner == owner || !term.isEmpty
                            if let preferred = desk.friendTarget(owner, group:group) {
                                friendHeader(first, preferred:preferred, account:account,
                                             threads:account.compactMap { threads[$0.id] }, expanded:expanded)
                                if expanded {
                                    ForEach(group) { device in
                                        row(device, thread:threads[device.id], preferred:device.id == preferred.id)
                                    }
                                }
                            }
                        }
                    }
                }
                }
            }
            .listStyle(.insetGrouped).page(style, clear: true)
            .navigationTitle(petite ? "Petite" : "PaDesk")
            .searchable(text: $query, prompt:petite ? "筛选电脑或项目" : "设备、好友或备注")
            .refreshable {
                await desk.refresh()
                await suite.refresh(desk.api)
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Button("PaDesk",systemImage:"bubble.left.and.bubble.right") { petite = false; query = "" }
                        Button("Petite",systemImage:"chevron.left.forwardslash.chevron.right") { petite = true; query = "" }
                    } label: {
                        HStack(spacing:4) {
                            Image(systemName:petite ? "chevron.left.forwardslash.chevron.right" : "square.grid.2x2")
                            Text(petite ? "Petite" : "PaDesk")
                            Image(systemName:"chevron.down").font(.caption2)
                        }
                    }.accessibilityLabel("切换应用")
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button { invite = true } label: { Image(systemName:"person.badge.plus").iconButton("添加好友") }
                    Help("会话","点好友进入上次使用的设备，点箭头可先展开设备。搜索时直接显示匹配项。消息只发给选中的设备。点好友旁的更多按钮可改备注或删除好友。")
                }
            }
            .navigationDestination(isPresented: Binding(get: { desk.selectedPeer != nil },
                                                        set: { if !$0 { desk.closeHistory() } })) {
                if let history = desk.history {
                    Chat(desk: desk, model: history).id(history.peer.id)
                }
            }
            .navigationDestination(isPresented: $showingDot) {
                if let padot = desk.padot { PaDotRoom(model: padot,suite:suite) }
            }
            .sheet(isPresented: $invite) { Invitations(desk: desk) }
            .sheet(item: $details) { DeviceDetails(desk: desk, device: $0) }
            .sheet(item: $managing) { DeviceDetails(desk: desk, device: $0, managingFriend: true) }
            .sheet(item: $cleanup) { device in
                NavigationStack {
                    ConversationCleanup(desk:desk, device:device)
                        .toolbar {
                            ToolbarItem(placement:.cancellationAction) { Button("关闭") { cleanup = nil } }
                        }
                }
            }
            .onChange(of: desk.selectedPeer) { _, id in
                guard let id, let device = desk.peers[id] else { return }
                expandedOwner = device.user_id == desk.user.id ? nil : device.user_id
            }
        }
    }

    private func friendHeader(_ first: Device, preferred: Device, account: [Device],
                              threads: [Conversation], expanded: Bool) -> some View {
        let owner = first.user_id
        let count = account.count
        let alias = account.compactMap { $0.alias?.trimmingCharacters(in:.whitespacesAndNewlines) }.first { !$0.isEmpty }
        let name = alias ?? first.username
        let target = desk.display(preferred)
        let identity = name != first.username ? "\(name)，@\(first.username)" : name
        let unread = threads.reduce(0) { $0 + max(0,$1.unread) }
        let online = desk.online && account.contains { $0.online }
        let status = desk.online ? (online ? "在线" : "离线") : "状态未知"
        let pinned = threads.contains { $0.pinned }
        let actions = large ? AnyLayout(VStackLayout(spacing:0)) : AnyLayout(HStackLayout(spacing:0))
        return HStack(spacing:4) {
            Button {
                expandedOwner = owner
                desk.select(preferred.id)
            } label: {
                HStack(spacing:5) {
                    friendAvatar(unread:unread, online:online)
                    VStack(alignment:.leading,spacing:4) {
                        titleLine(name,pinned:pinned,unread:0)
                        Text(verbatim:"\(count) 台设备").font(.subheadline)
                            .foregroundStyle(style.muted).lineLimit(large ? nil : 1).truncationMode(.middle)
                    }
                }
                .frame(maxWidth:.infinity,minHeight:52,alignment:.leading).contentShape(Rectangle())
            }.buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim:"好友 \(identity)，\(count) 台设备"))
            .accessibilityValue(Text(verbatim:"\(status)，\(expanded ? "已展开" : "已收起")，\(pinned ? "有置顶会话，" : "")\(unread) 条未读"))
            .accessibilityHint(Text(verbatim:"打开\(target)的会话"))
            .accessibilityIdentifier("friend_\(owner)")
            actions {
                if term.isEmpty {
                    Button { expandedOwner = expanded ? nil : owner } label: {
                        Image(systemName:expanded ? "chevron.down" : "chevron.forward")
                            .font(.system(size:15,weight:.semibold))
                            .iconButton("\(expanded ? "收起" : "展开")\(identity)的设备")
                    }.buttonStyle(.borderless).accessibilityIdentifier("expandFriend_\(owner)")
                }
                Button { managing = first } label: {
                    Image(systemName:"ellipsis.circle").font(.system(size:20)).iconButton("管理好友 \(identity)")
                }.buttonStyle(.borderless).accessibilityIdentifier("manageFriend_\(owner)")
            }.foregroundStyle(style.accent)
        }.listRowBackground(style.cardHi)
    }

    private func friendAvatar(unread: Int, online: Bool) -> some View {
        ZStack(alignment:.topLeading) {
            Image(systemName:"person.fill").font(.system(size:17,weight:.medium))
                .foregroundStyle(style.accent).frame(width:34,height:34)
                .background(style.selected,in:Circle()).offset(y:6)
            Circle().fill(online ? style.good : style.muted)
                .overlay(Circle().stroke(style.paper,lineWidth:1.5))
                .frame(width:11,height:11).offset(x:24,y:30)
            if unread > 0 {
                Text(verbatim:unread > 99 ? "99+" : String(unread))
                    .font(.system(size:11,weight:.bold)).monospacedDigit().lineLimit(1).fixedSize()
                    .padding(.horizontal,4).frame(minWidth:18,minHeight:18)
                    .background(Color(rgb:0xdf283b),in:Capsule()).foregroundStyle(.white)
                    .offset(x:23)
            }
        }
        .frame(width:52,height:44,alignment:.topLeading)
        .accessibilityHidden(true)
    }

    private func titleLine(_ title:String, pinned:Bool, unread:Int, nested:Bool = false) -> some View {
        let layout = large || (pinned && unread > 0)
            ? AnyLayout(VStackLayout(alignment:.leading,spacing:4)) : AnyLayout(HStackLayout(spacing:5))
        return layout {
            Text(verbatim:title).font(.headline).foregroundStyle(style.ink)
                .lineLimit(textSize.isAccessibilitySize ? nil : 2).truncationMode(.middle)
                .frame(maxWidth:.infinity,alignment:.leading)
            if pinned || unread > 0 {
                HStack(spacing:5) {
                    if pinned {
                        Image(systemName:"pin.fill").font(.system(size:14)).foregroundStyle(style.accent)
                            .accessibilityLabel("已置顶")
                    }
                    if unread > 0 {
                        Text(verbatim:unread > 99 ? "99+" : String(unread)).font(.caption.bold())
                            .padding(.horizontal,7).padding(.vertical,3)
                            .background(nested ? Color(rgb:0xdf283b) : style.accent,in:Capsule())
                            .foregroundStyle(nested ? Color.white : style.accentInk)
                            .accessibilityLabel(Text("\(unread) 条未读"))
                    }
                }.fixedSize()
            }
        }
    }

    private func row(_ device: Device, thread: Conversation?, preferred: Bool = false) -> some View {
        let id = device.id
        let draft = desk.draft(id)
        let nested = device.user_id != desk.user.id
        let name = desk.display(device)
        let state = device.online ? "在线" : "离线"
        let last = thread?.latest_at ?? 0
        let flags = [state,thread?.pinned == true ? "已置顶" : nil,
                     (thread?.unread ?? 0) > 0 ? "\(thread?.unread ?? 0) 条未读" : nil,
                     draft.empty ? nil : "有草稿"].compactMap { $0 }.joined(separator:"，")
        return HStack(spacing: 4) {
            Button { desk.select(id) } label: {
                HStack(spacing: 9) {
                    if nested {
                        Capsule().fill(preferred ? style.accent : style.line).frame(width:3,height:34)
                            .accessibilityHidden(true)
                    }
                    if !large { DeviceBadge(device:device,size:nested ? 34 : 40) }
                    VStack(alignment: .leading, spacing: 5) {
                        titleLine(name,pinned:thread?.pinned == true,unread:thread?.unread ?? 0,nested:nested)
                        if !draft.empty {
                            Text(verbatim: "草稿 · \(draft.text)").lineLimit(1).foregroundStyle(style.warning)
                        } else if large || style.layout == 1 || last > 0 {
                            Text(verbatim:last > 0 ? state + " · " + moment(last) : state)
                                .font(.subheadline).foregroundStyle(style.muted)
                        }
                    }
                }
                .padding(.leading,nested && !large ? 6 : 0)
                .frame(maxWidth:.infinity, minHeight:52, alignment:.leading).contentShape(Rectangle())
            }.buttonStyle(.plain)
            .accessibilityIdentifier("peer_\(id)")
            .accessibilityLabel(Text(verbatim:"\(desk.ownerLabel(device))，\(name)，\(device.platform)"))
            .accessibilityValue(Text(verbatim:flags))
            .accessibilityHint(Text(preferred ? "点好友时默认打开此会话" : "打开此会话"))
            .contextMenu { actions(device, thread:thread) }
            Menu { actions(device, thread:thread) } label: { Image(systemName:"ellipsis").iconButton("\(name)的会话操作") }
            .buttonStyle(.borderless)
        }.listRowBackground(style.card)
    }
    @ViewBuilder private func actions(_ device: Device, thread: Conversation?) -> some View {
        Button(thread?.pinned == true ? "取消置顶" : "置顶",systemImage:"pin") {
            desk.perform {
                try await desk.api.pin(device.id, pinned: thread?.pinned != true)
                try await desk.refreshThreads()
            }
        }
        Button("设备详情", systemImage:"info.circle") { details = device }
        if device.user_id != desk.user.id { Button("管理好友", systemImage:"person") { managing = device } }
        Button(role:.destructive) { cleanup = device } label: { Label("清理会话内容",systemImage:"trash") }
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
                }.listRowBackground(style.card)
            }
            if !desk.approvals.isEmpty {
                Section("待批准") { ForEach(desk.approvals) { deviceRow($0) } }
            }
            Section("我的设备") { ForEach(devices) { deviceRow($0) } }
            Section {
                Button { invite = true } label: { Label("邀请与好友",systemImage:"person.badge.plus") }
                if desk.user.role == "owner" {
                    NavigationLink { MemberQuotaView(desk: desk) } label: {
                        Label("成员容量",systemImage:"person.2.badge.gearshape")
                    }
                }
                NavigationLink { StorageView(desk: desk) } label: { Label("存储管理",systemImage:"internaldrive") }
                NavigationLink { DiagnosticsView(desk:desk) } label: {
                    Label(desk.diagnostics.destination == nil ? "远程联调" : "远程联调 · 回传中", systemImage:"waveform.path.ecg")
                }
                if desk.user.history_sync == 1 {
                    NavigationLink { SecurityView(desk: desk) } label: { Label("账号安全",systemImage:"lock.shield") }
                }
                NavigationLink {
                    Form { PetiteNotificationSettings() }.navigationTitle("任务提醒").page(style,clear:true)
                } label: { Label("任务提醒",systemImage:"bell") }
                NavigationLink { DeviceLoginSettings() } label: { Label("本机登录",systemImage:"key") }
                NavigationLink { AppearanceView() } label: { Label("外观工坊",systemImage:"paintpalette") }
                NavigationLink { ServicesView(desk:desk) } label: { Label("家庭服务",systemImage:"house") }
                NavigationLink { About() } label: { Label("关于 PaDesk",systemImage:"info.circle") }
            }.listRowBackground(style.card)
            Section {
                Button("退出登录", role:.destructive) { logout = true }.frame(minHeight:44)
            }.listRowBackground(style.card)
        }
        .page(style, clear: true).navigationTitle("我的").refreshable { await desk.refresh() }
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
        }.listRowBackground(style.card)
    }
}
