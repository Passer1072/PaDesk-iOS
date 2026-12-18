import SwiftUI

@main @MainActor
struct PaDeskApp: App {
    @Environment(\.scenePhase) private var phase
    @AppStorage("palette") private var palette = 0
    @AppStorage("layout") private var layout = 0
    @State private var access = Access()

    var body: some Scene {
        let style = Style(palette, layout)
        WindowGroup {
            Group {
                if let desk = access.desk {
                    Home(desk: desk).id(desk.me.id)
                } else if let pending = access.pending {
                    ApprovalWait(device: pending)
                } else if !access.restored {
                    VStack(spacing: 22) {
                        Image("Mark").resizable().frame(width: 76, height: 76)
                        ProgressView()
                    }
                } else {
                    // Each origin starts with a fresh form, including all secure fields.
                    Login().id(access.origin?.address)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(style.background.ignoresSafeArea())
            .environment(access)
            .environment(\.deskStyle, style)
            .tint(style.accent)
            .preferredColorScheme(style.dark ? .dark : .light)
            .overlay {
                if phase != .active {
                    style.background.ignoresSafeArea().overlay {
                        Image("Mark").resizable().frame(width: 76, height: 76)
                    }.allowsHitTesting(false)
                }
            }
            .task {
                if !access.restored { TemporaryImports.clearAfterRestart(); await access.restore() }
            }
            .onChange(of: phase) { _, state in
                if state == .active { access.resume() }
                else if state == .background { access.background() }
                else { access.obscure() }
            }
        }
    }
}

private struct Login: View {
    @Environment(Access.self) private var access
    @Environment(\.deskStyle) private var style
    @State private var serverInput = ""
    @State private var username = ""
    @State private var password = ""
    @State private var device = "iPhone"
    @State private var code = ""
    @State private var register = false
    @FocusState private var focus: Field?
    private enum Field { case account, password, name, code }
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ZStack(alignment: .bottomLeading) {
                        GeometryReader { proxy in
                            Image("Harbor").resizable().scaledToFill()
                                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .center)
                                .clipped()
                        }
                        LinearGradient(colors: [.clear,.black.opacity(0.56)], startPoint: .top, endPoint: .bottom)
                        HStack(spacing: 12) {
                            Image("Mark").resizable().frame(width: 48,height: 48)
                            Text("PaDesk").font(.largeTitle.bold()).foregroundStyle(.white)
                        }.padding(20)
                    }
                    .frame(height: 174).clipShape(RoundedRectangle(cornerRadius: 22,style: .continuous))

                    if let server = access.origin {
                        HStack(spacing:12) {
                            VStack(alignment:.leading,spacing:4) {
                                Text("PaCore").font(.headline)
                                Text(verbatim:server.address).font(.body.monospaced())
                                    .fixedSize(horizontal:false,vertical:true)
                            }.frame(maxWidth:.infinity,alignment:.leading)
                            Button("更换") {
                                focus = nil
                                access.changeServer()
                            }.frame(minHeight:44).fixedSize().disabled(access.working)
                        }
                    }
                    if access.offline {
                        Text("无法恢复登录").font(.title2.bold())
                        if let notice = access.notice { StatusLine(message: notice) }
                        Button(access.working ? "连接中…" : "重新连接") { Task { await access.restore() } }
                            .buttonStyle(PrimaryAction()).disabled(access.working)
                        Button("使用其他账号") { access.signOut() }.frame(maxWidth: .infinity, minHeight: 44)
                            .disabled(access.working)
                    } else if access.origin == nil {
                        Text("连接 PaCore").font(.title2.bold())
                        TextField("https://…",text:$serverInput)
                            .accessibilityLabel("PaCore 服务器地址")
                            .textInputAutocapitalization(.never).keyboardType(.URL)
                            .autocorrectionDisabled().submitLabel(.next)
                            .onSubmit { access.selectServer(serverInput) }
                            .frame(minHeight:54).padding(.horizontal,16)
                            .background(style.panel,in:RoundedRectangle(cornerRadius:14))
                            .overlay(RoundedRectangle(cornerRadius:14).stroke(style.line))
                        if let notice = access.notice { StatusLine(message:notice) }
                        Button("继续") { access.selectServer(serverInput) }
                            .buttonStyle(PrimaryAction()).disabled(serverInput.isEmpty || access.working)
                    } else {
                        Picker("账号", selection: $register) {
                            Text("登录").tag(false)
                            Text("邀请注册").tag(true)
                        }.pickerStyle(.segmented)
                        VStack(spacing: 0) {
                            TextField("账号", text: $username).textContentType(.username)
                                .textInputAutocapitalization(.never).keyboardType(.asciiCapable)
                                .autocorrectionDisabled().focused($focus, equals: .account)
                                .submitLabel(.next).onSubmit { focus = .password }.frame(minHeight: 54)
                            Divider()
                            SecureField(register ? "密码 · 至少 12 位" : "密码", text: $password)
                                .textContentType(register ? .newPassword : .password)
                                .focused($focus, equals: .password).submitLabel(.next)
                                .onSubmit { focus = .name }.frame(minHeight: 54)
                            Divider()
                            HStack {
                                Text("本机").foregroundStyle(style.muted)
                                TextField("设备名称", text: $device).multilineTextAlignment(.trailing)
                                    .autocorrectionDisabled().focused($focus, equals: .name)
                                    .submitLabel(register ? .next : .go)
                                    .onSubmit { if register { focus = .code } else { submit() } }
                            }.frame(minHeight: 54)
                            if register {
                                Divider()
                                SecureField("邀请码或首次引导码", text: $code)
                                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                                    .focused($focus, equals: .code).submitLabel(.go)
                                    .onSubmit { submit() }.frame(minHeight: 54)
                            }
                        }.padding(.horizontal, 16).background(style.panel, in: RoundedRectangle(cornerRadius: 14))
                            .overlay(RoundedRectangle(cornerRadius: 14).stroke(style.line))
                        if let notice = access.notice { StatusLine(message: notice) }
                        Button(action: submit) {
                            if access.working { ProgressView() }
                            else { Text(register ? "创建账号" : "登录") }
                        }
                        .buttonStyle(PrimaryAction())
                        .disabled(access.working || username.isEmpty || password.isEmpty || device.isEmpty || (register && code.isEmpty))
                    }
                }
                .frame(maxWidth: 490).padding(.horizontal, 22).padding(.vertical, 12)
                .frame(maxWidth: .infinity)
            }
            .background(style.background.ignoresSafeArea())
            .scrollDismissesKeyboard(.interactively)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Help("登录","填写管理员提供的 PaCore HTTPS 域名，可带端口。核对完整地址后再输入账号密码。不同服务器分别保存设备密钥，首次登录须在可信设备上批准。PaDesk 不保存密码。")
                }
            }
        }
    }
    private func submit() {
        guard !access.working, let server = access.origin else { return }
        focus = nil
        let account = username, label = device
        let secret = password, invite = register ? code.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        password = ""
        code = ""
        Task { await access.submit(server: server, username: account, name: label, password: secret, invite: invite) }
    }
}

private struct ApprovalWait: View {
    @Environment(Access.self) private var access
    @Environment(\.deskStyle) private var style
    let device: Device
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Image(systemName: "checkmark.shield").font(.system(size: 52)).foregroundStyle(style.accent)
                    Text("等待设备批准").font(.largeTitle.bold())
                    if let server = access.origin { Text(verbatim:server.address).font(.body.monospaced()) }
                    Text(verbatim: "@\(device.username) · \(device.name)").font(.headline)
                    Text("请在已登录设备上核对以下指纹，确认无误后批准。")
                    Text(verbatim: device.fingerprint).font(.body.monospaced())
                        .textSelection(.enabled).padding(16)
                        .background(style.selected, in: RoundedRectangle(cornerRadius: 14))
                    if let notice = access.notice { StatusLine(message: notice) }
                    Button("已批准，刷新") { Task { await access.checkApproval() } }.buttonStyle(PrimaryAction())
                    if access.pendingRecovery { RecoveryPanel() }
                    Button("退出登录", role: .destructive) { access.signOut() }.frame(maxWidth: .infinity, minHeight: 44)
                }.padding(24).frame(maxWidth: 500)
            }
            .background(style.background.ignoresSafeArea())
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Help("批准设备","在另一台已批准设备的「我的」里打开待批准设备。逐组核对 SHA-256 指纹。设备名可以重复，请勿只凭名称批准。")
                }
            }
        }
    }
}
