import SwiftUI

struct DeviceDetails: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.deskStyle) private var style
    let desk: Desk
    let device: Device
    var managingFriend = false
    @State private var name = ""
    @State private var risk: Risk?
    @State private var problem: String?
    @State private var busy = false
    private var own: Bool { device.user_id == desk.user.id }
    private var accountOnly: Bool { managingFriend && !own }
    private var friendCount: Int { desk.friends.filter { $0.user_id == device.user_id }.count }
    private var newName: String { name.trimmingCharacters(in:.whitespacesAndNewlines) }
    private var tooLong: Bool { newName.unicodeScalars.count > (own ? 80 : 40) }
    private var canSave: Bool {
        !tooLong && (own ? !newName.isEmpty && newName != device.name : newName != (device.alias ?? ""))
    }
    private var guidance: String {
        if own { return "批准新设备前请核对指纹。远程控制仅限同账号设备，每次都要在被控端同意。" }
        let scope = device.account_friend == true
            ? "好友、备注、置顶和上次使用的好友设备随账号同步。草稿和待发送任务保留在本机。"
            : "当前核心按设备配对。"
        return scope + "备注仅自己可见。" +
            (desk.queue.transferOffers ? "新附件逐个同意直连。" : "文件直连需两台设备单独授权。") +
            "好友无法远控或访问你的云盘。"
    }
    private enum Risk: String, Identifiable {
        case allowFiles = "允许与此设备共享直连地址？"
        case stopFiles = "撤销此设备的直连许可？"
        case approve = "批准这台设备？"
        case logout = "让这台设备下线？"
        case revoke = "删除这台设备的授权？"
        case unlink = "断开这台好友设备？"
        case remove = "解除双方所有设备的好友关系？"
        var id: String { rawValue }
        func impact(accountFriend: Bool, synced: Bool) -> String {
            switch self {
            case .allowFiles: return "双方确认后，两台设备可为旧版归档附件交换网络地址。请先核对公钥指纹。此操作不会授予云盘或远控权限。"
            case .stopFiles: return "立即停止与此设备的直传，暂停进行中的文件邀请。对方已获知的地址无法收回。"
            case .approve: return "这台设备将可访问账号云盘和已同步的聊天记录、收发消息并发起同账号远控申请。"
                + (synced ? "已添加的好友会同步到此设备。" : "") + "核对公钥指纹后再批准。"
            case .logout: return "结束这台设备上的会话，保留设备授权。它可以重新登录。"
            case .revoke: return "立即结束登录并删除授权。重新接入需要再次批准。已保存的本机副本会保留。"
            case .unlink: return accountFriend
                ? "这台好友设备将与本账号的全部设备断开。其他好友设备和已归档文件保留。重新配对需要新的好友码。"
                : "只断开当前两台设备的联系，其他配对和归档保留。"
            case .remove: return "双方账号的所有设备配对和双方私人备注将同时删除。已归档文件保留。重新添加需新的好友码。"
            }
        }
        var action: String {
            switch self {
            case .allowFiles: return "已核对，允许"
            case .stopFiles: return "撤销许可"
            case .approve: return "已核对，批准"
            case .logout: return "确认下线"
            case .revoke: return "删除授权"
            case .unlink: return "确认解绑"
            case .remove: return "删除好友"
            }
        }
    }
    var body: some View {
        NavigationStack {
            Form {
                identity
                if own && device.status == "pending" {
                    Section {
                        Text("请与待批准设备逐组核对指纹。批准后它可访问你的云盘和已同步的聊天记录。").foregroundStyle(style.warning)
                        Button("批准设备") { risk = .approve }
                        Button("拒绝并撤销", role:.destructive) { risk = .revoke }
                    }.listRowBackground(style.panel)
                } else {
                    if !accountOnly, let peer = desk.peers[device.id], peer.active, peer.id != desk.me.id,
                       peer.user_id == device.user_id, peer.public_key == device.public_key, desk.queue.direct != nil {
                        Section(desk.queue.transferOffers ? "旧版归档直传" : "附件直传") {
                            if own {
                                Text("同账号已批准的设备可通过局域网或公网候选地址直传已归档的聊天附件。")
                            } else {
                                LabeledContent("本机与此设备", value:consentLabel(peer))
                                if peer.requested {
                                    Button("撤销直连许可",role:.destructive) { risk = .stopFiles }
                                } else {
                                    Button("允许与此设备直连") { risk = .allowFiles }
                                }
                            }
                            if !peer.online || !peer.capabilities.contains(FileWire.capability) {
                                Text("对方离线或未支持直传。可从家庭归档读取附件。")
                                    .font(.footnote).foregroundStyle(style.muted)
                            }
                        }.listRowBackground(style.panel)
                    }
                    if own || accountOnly {
                        Section(own ? "设备名" : "私人备注") {
                            TextField(own ? "设备名称" : "留空可清除备注",text:$name)
                                .onSubmit { if canSave { apply(nil) } }
                            if tooLong { Text(own ? "设备名最多 80 个字符" : "备注最多 40 个字符").foregroundStyle(style.warning) }
                            Button("保存") { apply(nil) }.disabled(!canSave)
                        }.listRowBackground(style.panel)
                    }
                    Section {
                        if own && device.id != desk.me.id {
                            if desk.user.history_sync == 1 {
                                Button("远程下线") { risk = .logout }
                            }
                            Button("删除设备授权",role:.destructive) { risk = .revoke }
                        } else if accountOnly {
                            Button("删除好友",role:.destructive) { risk = .remove }
                        } else if !own {
                            Button("解除此设备绑定",role:.destructive) { risk = .unlink }
                        }
                    }.listRowBackground(style.panel)
                }
                if let problem { StatusLine(message:problem) }
            }
            .disabled(busy).page(style)
            .navigationTitle(own ? "设备详情" : accountOnly ? "管理好友" : "好友设备")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("关闭") { dismiss() } }
                ToolbarItem(placement:.topBarTrailing) {
                    Help(accountOnly ? "管理好友" : "设备详情",guidance)
                }
            }
            .onAppear { name = own ? device.name : device.alias ?? "" }
            .alert(risk?.rawValue ?? "", isPresented: Binding(get:{ risk != nil },set:{ if !$0 { risk = nil } }),
                   presenting:risk) { item in
                Button("取消",role:.cancel) {}
                Button(item.action, role:item == .approve || item == .allowFiles ? nil : .destructive) { apply(item) }
            } message: { item in
                let target = accountOnly ? "@\(device.username)" : "\(desk.display(device)) · @\(device.username)"
                Text(verbatim:target + "\n" + item.impact(accountFriend:device.account_friend == true,synced:desk.friendSync))
            }
        }
    }

    @ViewBuilder private var identity: some View {
        if accountOnly {
            Section {
                Label {
                    Text(verbatim:"@\(device.username)").font(.headline)
                        .fixedSize(horizontal:false,vertical:true)
                } icon: { Image(systemName:"person.circle.fill").foregroundStyle(style.accent) }
                LabeledContent("已绑定设备",value:"\(friendCount) 台")
            }.listRowBackground(style.panel)
        } else {
            Section {
                HStack {
                    DeviceBadge(device:device)
                    VStack(alignment:.leading,spacing:4) {
                        Text(verbatim: desk.display(device)).font(.headline)
                        Text(verbatim:"@\(device.username)").foregroundStyle(style.muted)
                    }.fixedSize(horizontal:false,vertical:true)
                }
                LabeledContent("平台",value:device.platform)
                if device.last_seen > 0 { LabeledContent("最近在线", value:moment(device.last_seen)) }
            }.listRowBackground(style.panel)
            Section("公钥指纹 · SHA-256") {
                Text(verbatim:device.fingerprint).font(.body.monospaced()).textSelection(.enabled)
            }.listRowBackground(style.panel)
        }
    }

    private func consentLabel(_ peer: Device) -> String {
        if peer.direct_allowed == true {
            return peer.direct_requested == true ? "已互相授权" : "信息不全，仅归档"
        }
        return peer.requested ? "等待对方同意" : "未授权"
    }

    private func apply(_ decision: Risk?) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                guard let fresh = desk.peers[device.id], fresh.user_id == device.user_id,
                      fresh.public_key == device.public_key, fresh.status == device.status,
                      fresh.account_friend == device.account_friend else { throw PaError.mismatch }
                switch decision {
                case .approve: try await desk.api.decide(device.id,.approve)
                case .allowFiles, .stopFiles:
                    try await desk.setFileConsent(fresh,allow:decision == .allowFiles)
                    dismiss()
                    return
                case .logout:
                    guard own, device.id != desk.me.id, fresh.active else { throw PaError.mismatch }
                    desk.queue.block(device.id)
                    desk.historyDirect?.block(device.id)
                    try await desk.api.decide(device.id,.logout)
                case .revoke:
                    desk.queue.block(device.id)
                    desk.historyDirect?.block(device.id)
                    try await desk.api.decide(device.id,.revoke)
                case .unlink:
                    desk.queue.block(device.id)
                    try await desk.api.unlink(device.id)
                case .remove:
                    for peer in desk.peers.values where peer.user_id == device.user_id {
                        desk.queue.block(peer.id)
                    }
                    try await desk.api.unfriend(device.user_id)
                case nil:
                    guard canSave else { return }
                    if own { try await desk.api.rename(device.id,newName) }
                    else { try await desk.api.renameFriend(device.user_id,alias:newName) }
                }
                try await desk.refreshDevices()
                try await desk.refreshThreads()
                dismiss()
            } catch { problem = friendly(error); desk.handle(error,visible:false) }
        }
    }
}

struct Invitations: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.deskStyle) private var style
    @Environment(\.dynamicTypeSize) private var textSize
    let desk: Desk
    private struct Pairing {
        let code: String
        let synced: Bool
    }
    @State private var pending: Pairing?
    @State private var invite: Invite?
    @State private var code = ""
    @State private var member = false
    @State private var busy = false
    @State private var status: String?
    @State private var copied = false
    private var cleanedCode: String { code.trimmingCharacters(in:.whitespacesAndNewlines) }
    private var friendScope: String {
        desk.friendSync ? "双方账号已批准的设备可互发消息和文件，之后批准的设备也会加入。"
                        : "只配对本机与对方分享好友码的设备。"
    }
    private var typePicker: some View {
        Picker("邀请类型",selection:$member) {
            Text(desk.friendSync ? "添加好友" : "设备配对").tag(false)
            Text("成员注册").tag(true)
        }.onChange(of:member) { _,_ in invite = nil; copied = false }
    }
    var body: some View {
        NavigationStack {
            Form {
                Section("使用好友码") {
                    TextField("输入对方的好友码",text:$code).autocorrectionDisabled().textInputAutocapitalization(.never)
                        .accessibilityIdentifier("friendCode")
                    Button(desk.friendSync ? "添加好友" : "配对设备") {
                        pending = Pairing(code:cleanedCode,synced:desk.friendSync)
                    }.disabled(cleanedCode.isEmpty).accessibilityIdentifier("acceptInvite")
                }.listRowBackground(style.panel)
                Section("发出邀请") {
                    if desk.user.role == "owner" {
                        if textSize >= .xxLarge { typePicker.pickerStyle(.inline) }
                        else { typePicker.pickerStyle(.segmented) }
                    }
                    Text(verbatim:member ? "持码者可注册独立账号，使用家庭服务器的存储配额。" : friendScope)
                        .foregroundStyle(style.warning)
                    Button("生成一次性邀请码") { execute {
                        invite = try await desk.api.invite(member:member)
                        copied = false
                    }}
                    if let invite {
                        Text(verbatim:invite.code).font(.body.monospaced()).fixedSize(horizontal:false,vertical:true)
                        LabeledContent("失效时间",value:moment(invite.expires_at))
                        Button(copied ? "已复制" : "复制邀请码",systemImage:"doc.on.doc") {
                            UIPasteboard.general.setItems([["public.utf8-plain-text":invite.code]],
                                options:[.localOnly:true,.expirationDate:Date(timeIntervalSince1970:TimeInterval(invite.expires_at))])
                            copied = true
                        }
                    }
                }.listRowBackground(style.panel)
                if let status { StatusLine(message:status) }
            }
            .disabled(busy).page(style)
            .navigationTitle("邀请与好友").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("关闭") { dismiss() } }
                ToolbarItem(placement:.topBarTrailing) {
                    Help("邀请",friendScope + (desk.queue.transferOffers ? "新附件逐个同意直连。" : "文件直连需逐台授权。") +
                         "好友不能远控或管理服务器。成员码用于注册。邀请码只可使用一次，请私下分享。")
                }
            }
            .alert(pending?.synced == true ? "添加好友？" : "绑定这两台设备？",
                   isPresented:Binding(get:{ pending != nil },set:{ if !$0 { pending = nil } }),
                   presenting:pending) { choice in
                Button("取消",role:.cancel) {}
                Button(choice.synced ? "确认添加" : "确认配对") {
                    execute {
                        guard choice.synced == desk.friendSync else { throw PaError.mismatch }
                        try await desk.api.accept(choice.code)
                        try await desk.refreshDevices()
                        try await desk.refreshThreads()
                        dismiss()
                    }
                }
            } message: { choice in
                Text(verbatim:(choice.synced
                    ? "双方账号已批准的设备可互发消息和文件，之后批准的设备也会加入。重新配对只恢复本次两台设备的访问。"
                    : "只有当前两台设备可以互发消息和文件。") +
                    (desk.queue.transferOffers ? "新附件逐个同意直连。" : "文件直连需单独授权。") + "不开放远控。")
            }
        }
    }
    private func execute(_ action: @escaping @MainActor () async throws -> Void) {
        busy = true
        status = nil
        Task {
            defer { busy = false }
            do { try await action() }
            catch { status = friendly(error); desk.handle(error,visible:false) }
        }
    }
}

struct AppearanceView: View {
    @AppStorage("palette") private var palette = 0
    @AppStorage("layout") private var layout = 0
    @Environment(\.deskStyle) private var style
    var body: some View {
        Form {
            Section("配色") {
                ForEach(0..<4,id:\.self) { index in
                    Button { palette = index } label: {
                        HStack {
                            Circle().fill(Style(index).accent).frame(width:26,height:26)
                            Text(verbatim:Style.names[index]).foregroundStyle(style.ink)
                            Spacer()
                            if palette == index { Image(systemName:"checkmark") }
                        }.frame(minHeight:44)
                    }.accessibilityAddTraits(palette == index ? .isSelected : [])
                }
            }.listRowBackground(style.panel)
            Section("会话布局") {
                Picker("布局",selection:$layout) {
                    ForEach(0..<4,id:\.self) { index in Text(verbatim:Style.layouts[index]).tag(index) }
                }.pickerStyle(.inline).labelsHidden()
            }.listRowBackground(style.panel)
        }.page(style).navigationTitle("外观")
    }
}

struct ServicesView: View {
    let desk: Desk
    @Environment(\.deskStyle) private var style
    @State private var services: [Service] = []
    @State private var notice: String?
    @State private var selected: (service: Service, action: String)?
    @State private var loading = true
    var body: some View {
        List {
            if loading { ProgressView() }
            else if services.isEmpty { ContentUnavailableView("暂无可用服务",systemImage:"house") }
            ForEach(services) { service in
                Section(service.name) {
                    if service.actions.isEmpty { Text("已连接") }
                    ForEach(service.actions,id:\.self) { action in
                        Button { selected = (service,action) } label: { Text(verbatim:action) }
                    }
                }.listRowBackground(style.panel)
            }
            if let notice { Text(verbatim:notice) }
        }
        .page(style).navigationTitle("家庭服务")
        .task {
            defer { loading = false }
            do { services = try await desk.api.services() } catch { notice = friendly(error) }
        }
        .alert("允许执行操作？",isPresented:Binding(get:{ selected != nil },set:{ if !$0 { selected = nil } }),
               presenting:selected) { choice in
            Button("取消",role:.cancel) {}
            Button("确认执行") {
                Task {
                    do {
                        let status = try await desk.api.run(service:choice.service.id,action:choice.action)
                        notice = "操作完成 · \(status)"
                    } catch { notice = friendly(error) }
                }
            }
        } message: { item in Text(verbatim:"\(item.service.name) · \(item.action)\n此操作会实际影响家庭设备。") }
    }
}

struct About: View {
    @Environment(Access.self) private var access
    @Environment(\.deskStyle) private var style
    var body: some View {
        List {
            Section {
                Image("Mark").resizable().frame(width:64,height:64)
                LabeledContent("PaDesk", value: Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "1")
                if let server = access.origin { LabeledContent("PaCore", value:server.address) }
            }
            Section("开源许可") {
                ForEach(["libsodium","WebRTC"],id:\.self) { name in
                    NavigationLink(name) {
                        ScrollView {
                            Text(verbatim:license(name)).font(.body.monospaced()).textSelection(.enabled).padding()
                        }.navigationTitle(name)
                    }
                }
            }
        }.page(style).navigationTitle("关于")
    }
    private func license(_ name: String) -> String {
        guard let url = Bundle.main.url(forResource:name,withExtension:"txt"),
              let value = try? String(contentsOf:url,encoding:.utf8) else { return "未找到许可文件" }
        return value
    }
}
