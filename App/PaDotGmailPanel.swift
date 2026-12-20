import SwiftUI

// Only GET /status is automatic. A scoped sheet owns the search and preview in memory.
struct DotGmailPanel: View {
    let model: DotSession
    let pick: Bool
    let staged: () -> Void
    @Environment(\.deskStyle) private var style
    @Environment(\.scenePhase) private var phase
    @Environment(\.openURL) private var openURL
    @State private var status: DotMailStatus?
    @State private var showingSearch = false
    @State private var query = ""
    @State private var results: [DotMailHeader]?
    @State private var preview: DotMailPreview?
    @State private var selected: DotMailDraft?
    @State private var request: Task<Void,Never>?
    @State private var disconnecting = false
    @State private var issue: String?
    @State private var notice: String?
    @State private var visible = false
    @State private var details = false

    var body: some View {
        Form {
            if let issue { Text(verbatim:issue).foregroundStyle(style.warning).listRowBackground(style.card) }
            if let notice { Text(verbatim:notice).foregroundStyle(style.muted).listRowBackground(style.card) }
            account
            if status?.usable == true && (pick || showingSearch) {
                if let preview { mailPreview(preview) } else { search }
            }
        }
        .page(style).navigationTitle(pick ? "Gmail 邮件" : "服务授权")
        .toolbar {
            ToolbarItem(placement:.topBarTrailing) {
                if request != nil { ProgressView() }
                else {
                    Button { refresh(manual:true) } label: {
                        Image(systemName:"arrow.clockwise").iconButton("刷新授权状态")
                    }
                }
            }
        }
        .alert("断开本账号的 Gmail？",isPresented:$disconnecting) {
            Button("取消",role:.cancel) {}
            Button("确认断开",role:.destructive) { disconnect() }
        } message: {
            Text("这会断开此 PaDesk 账号所有设备的 Gmail 授权，并移除本机待发邮件资料。已发送的任务不受影响。")
        }
        .onAppear { visible = true; refresh() }
        .onDisappear {
            visible = false
            request?.cancel()
            request = nil
            clear()
        }
        .onChange(of:phase) { _,new in
            if new == .active { refresh() }
            if new == .background { clear() }
        }
        .task(id:phase) {
            guard phase == .active else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for:.seconds(20)) } catch { return }
                if !disconnecting { refresh() }
            }
        }
        .privacySensitive()
    }

    private var account: some View {
        Section {
            HStack {
                Image(systemName:"envelope").foregroundStyle(style.accent)
                Text("Gmail").font(.headline)
                Spacer()
                if let status {
                    Text(!status.configured ? "服务未配置" : status.connected ? "已连接 · 只读" : "未连接")
                        .font(.subheadline).foregroundStyle(status.usable ? style.good : style.muted)
                }
                Button { details = true } label: { Image(systemName:"questionmark.circle").iconButton("授权说明") }
                    .buttonStyle(.borderless)
                    .alert("只读授权",isPresented:$details) {
                        Button("好") {}
                    } message: {
                        Text("授权跟随 PaDesk 账号。只有主动搜索或预览时才读取邮件，不加载邮件里的链接、远程图片或附件。只在你加入草稿并点发送后，所选模型才会收到预览中的文字。")
                    }
            }
            if let status {
                if !status.configured {
                    Text("请管理员先在 PaCore 配置 Gmail OAuth。").foregroundStyle(style.muted)
                }
                if status.connected {
                    if status.configured && !pick && !showingSearch {
                        Button("选择邮件",systemImage:"magnifyingglass") { showingSearch = true }
                    }
                    Button("断开连接",role:.destructive) { disconnecting = true }
                } else if status.configured {
                    Button("前往 Google 授权",systemImage:"arrow.up.forward.square") { authorize() }
                    Text("请在浏览器中选择自己的 Google 账号，确认只读权限后返回。请勿转发授权链接。")
                        .font(.footnote).foregroundStyle(style.muted)
                }
            }
        }.listRowBackground(style.card).disabled(request != nil)
    }

    @ViewBuilder private var search: some View {
        Section {
            HStack {
                TextField("主题、发件人或 is:unread",text:$query)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .submitLabel(.search).onSubmit { find() }
                Button { find() } label: {
                    Image(systemName:"magnifyingglass").iconButton("搜索邮件")
                }.buttonStyle(.borderless)
            }
        } footer: {
            Text("留空搜索收件箱，最多显示 10 封。")
        }.listRowBackground(style.card).disabled(request != nil)
        if let results {
            Section {
                if results.isEmpty { Text("没有匹配的邮件").foregroundStyle(style.muted) }
                ForEach(results) { item in
                    Button { inspect(item) } label: {
                        HStack {
                            VStack(alignment:.leading,spacing:5) {
                                Text(verbatim:item.title).font(.headline).lineLimit(2).foregroundStyle(style.ink)
                                Text(verbatim:item.from).font(.subheadline).lineLimit(1)
                                Text(verbatim:item.date).font(.caption).lineLimit(1)
                            }.foregroundStyle(style.muted)
                            Spacer()
                            Image(systemName:"chevron.right").font(.caption)
                        }.padding(.vertical,4)
                    }
                }
            }.listRowBackground(style.card).disabled(request != nil)
        }
    }

    private func mailPreview(_ item: DotMailPreview) -> some View {
        Section {
            Button("返回邮件列表",systemImage:"chevron.left") { preview = nil; selected = nil }
            if item.truncated { Text("仅包含摘要或截断正文").font(.footnote).foregroundStyle(style.warning) }
            Text(verbatim:item.reference.text).font(.body).textSelection(.enabled)
                .frame(maxWidth:.infinity,alignment:.leading)
            Text("点发送后，所选模型会收到上述文字，仅用于本轮任务。")
                .font(.footnote).foregroundStyle(style.muted)
            if selected == nil {
                Text("邮件仅可用于独立的新任务，请先取消项目关联、补充或其他待发资料。")
                    .font(.footnote).foregroundStyle(style.warning)
            } else { Button("加入本轮草稿") { stage(item) }.buttonStyle(PrimaryAction()) }
        }.listRowBackground(style.card).disabled(request != nil)
    }

    private func clear() {
        query = ""
        preview = nil
        selected = nil
        results = nil
    }

    private func check() throws {
        try Task.checkCancellation()
        guard visible, model.active, phase == .active else { throw CancellationError() }
    }

    private func perform(clearIssue: Bool = true, _ work: @escaping @MainActor () async throws -> Void) {
        guard visible, model.active, request == nil else { return }
        if clearIssue { issue = nil; notice = nil }
        request = Task { @MainActor in
            defer { if !Task.isCancelled { request = nil } }
            do { try check(); try await work() }
            catch is CancellationError {}
            catch {
                guard visible, model.active, !Task.isCancelled else { return }
                if case PaError.api(let code,_) = error, [400,401,403,404,409].contains(code) {
                    clear()
                    if [401,403,409].contains(code) { model.clearMail() }
                }
                issue = DotMailIssue.label(error)
            }
        }
    }

    private func refresh(manual: Bool = false) {
        perform(clearIssue:manual) {
            let fresh = try await model.api.gmailStatus()
            try check()
            if status != fresh {
                clear()
                if status != nil {
                    disconnecting = false
                    issue = nil
                    notice = fresh.usable ? "Gmail 已连接" : "Gmail 授权已更新"
                }
                status = fresh
            }
            if !model.currentMail(fresh) {
                model.clearMail()
                notice = "授权已变更，请重新选择邮件"
            }
        }
    }

    private func authorize() {
        perform {
            guard let origin = model.api.controlOrigin else { throw PaError.mismatch }
            let start = try await model.api.gmailStart()
            try check()
            let target = try start.validated(for:origin)
            openURL(target) { opened in
                if !opened && visible { issue = "无法打开系统浏览器，请稍后重试" }
            }
        }
    }

    private func disconnect() {
        perform {
            let revoked = try await model.api.gmailDisconnect()
            try check()
            model.clearMail()
            clear()
            status = DotMailStatus(configured:status?.configured ?? false,connected:false,binding_id:nil)
            notice = revoked ? "已断开 Gmail" : "PaCore 已断开，请在 Google 账号中撤销授权。"
        }
    }

    private func find() {
        perform {
            let found = try await model.api.gmailSearch(query)
            try check()
            results = found
        }
    }

    private func inspect(_ mail: DotMailHeader) {
        perform {
            let draft = model.mailDraft
            let item = try await model.api.gmailPreview(mail)
            try check()
            guard item.bindingID == status?.binding_id else { throw PaError.api(409,"gmail") }
            selected = draft
            preview = item
        }
    }

    private func stage(_ item: DotMailPreview) {
        perform {
            guard let selected else { throw PaError.invalid("请先处理已有的待发资料或未完成任务") }
            try await model.stageMail(item,draft:selected)
            try check()
            staged()
        }
    }
}
