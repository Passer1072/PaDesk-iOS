import SwiftUI

struct DeviceDetails: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.deskStyle) private var style
    let desk: Desk
    let device: Device
    @State private var name = ""
    @State private var risk: Risk?
    @State private var problem: String?
    @State private var busy = false
    private var own: Bool { device.user_id == desk.user.id }
    private enum Risk: String, Identifiable {
        case allowFiles = "允许与此设备共享直连地址？"
        case stopFiles = "撤销此设备的直连许可？"
        case approve = "批准这台设备？"
        case revoke = "永久撤销这台设备？"
        case unlink = "断开这台好友设备？"
        case remove = "解除双方所有设备的好友关系？"
        var id: String { rawValue }
        var impact: String {
            switch self {
            case .allowFiles: return "仅在双方确认后，两台设备才能为附件直传交换局域网和公网候选地址。请先核对公钥指纹。此操作不会授予云盘或远控权限。"
            case .stopFiles: return "本机立即停止与此设备的直传。只要归档还可读，下载将继续从家庭服务器取回。对方已获知的地址无法收回。"
            case .approve: return "这台设备将可访问账号云盘、收发消息和发起远控申请。仅在逐组核对公钥指纹后批准。"
            case .revoke: return "此设备的登录立即失效，原密钥无法再登录。已经保存的本机副本不会消失。"
            case .unlink: return "只断开当前两台设备的联系，其他配对和归档保留。"
            case .remove: return "两个账号之间的所有设备配对和双方私人备注将同时删除。云盘归档保留。"
            }
        }
        var action: String {
            switch self {
            case .allowFiles: return "已核对，允许"
            case .stopFiles: return "撤销许可"
            case .approve: return "已核对，批准"
            case .revoke: return "永久撤销"
            case .unlink: return "断开配对"
            case .remove: return "删除好友"
            }
        }
    }
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        DeviceBadge(device:device)
                        VStack(alignment:.leading,spacing:4) {
                            Text(verbatim: desk.display(device)).font(.headline)
                            Text(verbatim:"@\(device.username)").foregroundStyle(style.muted)
                        }
                    }
                    LabeledContent("平台",value:device.platform)
                    if device.last_seen > 0 { LabeledContent("最近在线", value:moment(device.last_seen)) }
                }.listRowBackground(style.panel)
                Section("公钥指纹 · SHA-256") {
                    Text(verbatim:device.fingerprint).font(.body.monospaced()).textSelection(.enabled)
                }.listRowBackground(style.panel)
                if own && device.status == "pending" {
                    Section {
                        Text("请与待批准设备逐组核对指纹。批准后它可访问你的云盘。").foregroundStyle(style.warning)
                        Button("批准设备") { risk = .approve }
                        Button("拒绝并撤销", role:.destructive) { risk = .revoke }
                    }.listRowBackground(style.panel)
                } else {
                    if let peer = desk.peers[device.id], peer.active, peer.id != desk.me.id,
                       peer.user_id == device.user_id, peer.public_key == device.public_key, desk.queue.direct != nil {
                        Section("附件直传") {
                            if own {
                                Text("同账号已批准的设备可通过局域网或公网候选地址直传已归档的聊天附件。")
                            } else {
                                LabeledContent("地址共享", value:consentLabel(peer))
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
                    Section(own ? "设备名" : "私人备注") {
                        TextField(own ? "设备名称" : "留空可清除备注",text:$name)
                        Button("保存") { apply(nil) }
                    }.listRowBackground(style.panel)
                    Section {
                        if own && device.id != desk.me.id {
                            Button("撤销设备",role:.destructive) { risk = .revoke }
                        } else if !own {
                            Button("断开此配对",role:.destructive) { risk = .unlink }
                            Button("删除好友",role:.destructive) { risk = .remove }
                        }
                    }.listRowBackground(style.panel)
                }
                if let problem { StatusLine(message:problem) }
            }
            .disabled(busy).page(style)
            .navigationTitle(own ? "设备详情" : "好友设备").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("关闭") { dismiss() } }
                ToolbarItem(placement:.topBarTrailing) {
                    Help("设备详情","私人备注只对自己的账号可见。同一好友的多台设备可分别配对。好友关系不授予远控和云盘访问。")
                }
            }
            .onAppear { name = own ? device.name : device.alias ?? "" }
            .alert(risk?.rawValue ?? "", isPresented: Binding(get:{ risk != nil },set:{ if !$0 { risk = nil } }),
                   presenting:risk) { item in
                Button("取消",role:.cancel) {}
                Button(item.action, role:item == .approve || item == .allowFiles ? nil : .destructive) { apply(item) }
            } message: { item in Text(verbatim:item.impact) }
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
                      fresh.public_key == device.public_key, fresh.status == device.status else { throw PaError.mismatch }
                switch decision {
                case .approve: try await desk.api.decide(device.id,.approve)
                case .allowFiles, .stopFiles:
                    try await desk.setFileConsent(fresh,allow:decision == .allowFiles)
                    dismiss()
                    return
                case .revoke:
                    desk.queue.direct?.block(device.id)
                    try await desk.api.decide(device.id,.revoke)
                case .unlink:
                    desk.queue.direct?.block(device.id)
                    try await desk.api.unlink(device.id)
                case .remove:
                    for peer in desk.peers.values where peer.user_id == device.user_id {
                        desk.queue.direct?.block(peer.id)
                    }
                    try await desk.api.unfriend(device.user_id)
                case nil:
                    let value = name.trimmingCharacters(in:.whitespacesAndNewlines)
                    if own { try await desk.api.rename(device.id,value) }
                    else { try await desk.api.renameFriend(device.user_id,alias:value) }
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
    let desk: Desk
    @State private var invite: Invite?
    @State private var code = ""
    @State private var member = false
    @State private var busy = false
    @State private var status: String?
    @State private var copied = false
    var body: some View {
        NavigationStack {
            Form {
                Section("添加好友设备") {
                    TextField("对方的设备配对码",text:$code).autocorrectionDisabled().textInputAutocapitalization(.never)
                    Button("确认配对") { execute {
                        try await desk.api.accept(code.trimmingCharacters(in:.whitespacesAndNewlines))
                        try await desk.refreshDevices()
                        try await desk.refreshThreads()
                        dismiss()
                    }}.disabled(code.isEmpty)
                }.listRowBackground(style.panel)
                Section("发出邀请") {
                    if desk.user.role == "owner" {
                        Picker("邀请类型",selection:$member) {
                            Text("好友配对").tag(false)
                            Text("成员注册").tag(true)
                        }.pickerStyle(.segmented).onChange(of:member) { _,_ in invite = nil; copied = false }
                    }
                    Text(member ? "持码者可注册独立账号，使用家庭服务器的存储配额。" : "持码者可与本机互发消息和文件。")
                        .foregroundStyle(style.warning)
                    Button("生成一次性邀请码") { execute {
                        invite = try await desk.api.invite(member:member)
                        copied = false
                    }}
                    if let invite {
                        Text(verbatim:invite.code).font(.body.monospaced())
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
                    Help("邀请","好友码只绑定两台设备，一次有效。注册邀请码仅用于创建成员账户。请通过可信方式交给对方，不要公开分享。")
                }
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
