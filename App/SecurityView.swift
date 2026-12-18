import SwiftUI

struct RecoveryPanel: View {
    @Environment(Access.self) private var access
    @Environment(\.deskStyle) private var style
    @State private var open = false
    @State private var code = ""
    @State private var confirm = false
    @State private var useCode = false
    var body: some View {
        DisclosureGroup("所有设备都丢失了？", isExpanded: $open) {
            VStack(alignment: .leading, spacing: 14) {
                if let request = access.recovery, request.status == "pending", request.expires_at > Wire.now {
                    Label("已申请，等待管理员批准", systemImage:"clock")
                    Text("申请有效至 \(moment(request.expires_at))").font(.footnote)
                    Button("刷新申请") { Task { await access.refreshRecovery() } }
                } else {
                    Button("申请账号恢复") { useCode = false; confirm = true }
                }
                Text("批准后，请在 10 分钟内使用原密码在这台设备重新登录。")
                    .font(.footnote).foregroundStyle(style.muted)
                if access.pendingOwner {
                    SecureField("管理员应急码", text: $code)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().textFieldStyle(.roundedBorder)
                    Button("使用应急码恢复") { useCode = true; confirm = true }.disabled(code.isEmpty)
                }
            }.frame(maxWidth:.infinity,alignment:.leading).padding(.vertical,12).disabled(access.working)
        }
        .alert("确认恢复账号？",isPresented:$confirm) {
            Button("取消",role:.cancel) {}
            Button(useCode ? "确认恢复" : "提交申请",role:.destructive) {
                let value = useCode ? code.trimmingCharacters(in:.whitespacesAndNewlines) : nil
                code = ""
                Task { await access.requestRecovery(code:value) }
            }
        } message: {
            Text("批准后，其他所有设备都会下线并失去授权。仅本机可在限时内重新验证。需要账号已建立加密恢复包。")
        }
        .onDisappear { code = "" }
    }
}

struct SecurityView: View {
    let desk: Desk
    @Environment(\.deskStyle) private var style
    @Environment(\.scenePhase) private var phase
    @State private var old = ""
    @State private var new = ""
    @State private var verify = ""
    @State private var emergency: String?
    @State private var queue: [RecoveryReview] = []
    @State private var notice: String?
    @State private var busy = false
    @State private var action: Action?
    private enum Action {
        case password, issueCode
        case review(RecoveryReview, Bool)
        var button: String {
            switch self {
            case .password: return "更改密码"
            case .issueCode: return "生成新应急码"
            case .review(_,let approve): return approve ? "已核对，批准" : "拒绝"
            }
        }
        var detail: String {
            switch self {
            case .password: return "其他已登录设备会下线。已保存的文件和聊天记录保留。"
            case .issueCode: return "上一枚应急码将失效。新应急码只显示一次，请离线妥善保管。"
            case .review(let item,let approve):
                let target = "@\(item.username) · \(item.name)\n\(item.fingerprint)"
                return target + (approve ? "\n批准后该账号所有旧设备会下线并失去授权。请先通过可信方式逐组核对指纹。"
                                          : "\n此申请会被拒绝。")
            }
        }
    }
    var body: some View {
        List {
            if let notice { Text(verbatim:notice).foregroundStyle(style.warning) }
            Section("更改密码") {
                SecureField("当前密码",text:$old).textContentType(.password)
                SecureField("新密码，至少 12 位",text:$new).textContentType(.newPassword)
                SecureField("再次输入新密码",text:$verify).textContentType(.newPassword)
                if !verify.isEmpty && verify != new {
                    Text("两次新密码不一致").font(.footnote).foregroundStyle(style.warning)
                }
                Button("更改密码") { action = .password }
                    .disabled(desk.driveKey == nil || old.isEmpty || new.unicodeScalars.count < 12 || new != verify)
            }.listRowBackground(style.panel)
            if desk.user.role == "owner" { ownerSections }
            if busy { ProgressView() }
        }
        .page(style).navigationTitle("账号安全").navigationBarTitleDisplayMode(.inline)
        .disabled(busy)
        .toolbar {
            ToolbarItem(placement:.topBarTrailing) {
                Help("账号恢复","重新登录和恢复均需原密码。恢复包只保存加密密钥。管理员负责核对指纹、批准恢复，无法直接读取个人云盘。")
            }
        }
        .task { await refresh() }
        .refreshable { await refresh() }
        .alert("确认操作",isPresented:Binding(get:{action != nil},set:{if !$0 {action = nil}}),presenting:action) { item in
            Button("取消",role:.cancel) {}
            Button(item.button,role:.destructive) { execute(item) }
        } message: { item in Text(verbatim:item.detail) }
        .onChange(of:phase) { _, next in if next != .active { clearSensitive() } }
        .onDisappear { clearSensitive() }
    }
    @ViewBuilder private var ownerSections: some View {
        Section("管理员应急码") {
            if let emergency {
                Text(verbatim:emergency).font(.body.monospaced()).textSelection(.enabled)
                Button("已离线保存，隐藏") { self.emergency = nil }
            } else { Button("生成新应急码") { action = .issueCode } }
        }.listRowBackground(style.panel)
        Section("账号恢复申请") {
            if queue.isEmpty { Text("没有待处理申请").foregroundStyle(style.muted) }
            ForEach(queue) { item in
                VStack(alignment:.leading, spacing:10) {
                    Text(verbatim:"@\(item.username) · \(item.name)").font(.headline)
                    Text(verbatim:"\(item.platform) · \(moment(item.expires_at)) 到期").font(.footnote)
                    Text(verbatim:item.fingerprint).font(.footnote.monospaced()).textSelection(.enabled)
                    HStack {
                        Button("核对并批准") { action = .review(item,true) }
                        Spacer()
                        Button("拒绝",role:.destructive) { action = .review(item,false) }
                    }.buttonStyle(.bordered)
                }.padding(.vertical,6)
            }
        }.listRowBackground(style.panel)
    }
    private func clearSensitive() { emergency = nil; old = ""; new = ""; verify = "" }
    private func refresh() async {
        guard desk.user.role == "owner" else { return }
        do { queue = try await desk.api.recoveryQueue().filter { $0.status == "pending" && $0.expires_at > Wire.now } }
        catch { if !Task.isCancelled { notice = friendly(error); desk.handle(error, visible:false) } }
    }
    private func execute(_ item: Action) {
        guard !busy else { return }
        busy = true; notice = nil
        Task {
            defer { busy = false }
            do {
                switch item {
                case .password:
                    guard let drive = desk.driveKey, verify == new else { throw PaError.mismatch }
                    let current = old, replacement = new
                    clearSensitive()
                    try await desk.api.changePassword(me:desk.me, identity:desk.identity, drive:drive, old:current, new:replacement)
                    notice = "密码已更改"
                case .issueCode:
                    let code = try await desk.api.recoveryCode()
                    if phase == .active { emergency = code }
                case .review(let item, let approve):
                    try await desk.api.reviewRecovery(item, approve:approve)
                    await refresh()
                }
            } catch { notice = friendly(error); desk.handle(error, visible:false) }
        }
    }
}
