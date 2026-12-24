import SwiftUI

struct DotServiceHub: View {
    let model: DotSession
    let staged: () -> Void
    @Environment(\.deskStyle) private var style
    var body: some View {
        List {
            Section("当前 PaDesk 账号") {
                NavigationLink {
                    DotGmailPanel(model:model,pick:false,staged:staged)
                } label: { Label("Gmail 邮件",systemImage:"envelope") }
                NavigationLink {
                    DotServiceEditor(model:model,keys:true)
                } label: { Label("模型服务密钥",systemImage:"key") }
                NavigationLink {
                    DotSuiteProjects(model:model)
                } label: { Label("Petite 项目",systemImage:"folder.badge.person.crop") }
            }.listRowBackground(style.card)
        }.page(style).navigationTitle("服务授权")
    }
}

struct DotSuiteProjects: View {
    let model: DotSession
    @Environment(\.deskStyle) private var style
    @State private var directory: DotSuiteDirectory?
    @State private var loading = false
    @State private var request = UUID()

    var body: some View {
        List {
            Section {
                Text("同账号已批准的电脑自动互通，无需配对。PaDot 会根据任务和当前会话选择项目，只在项目所属电脑在线时执行。")
                    .font(.footnote).foregroundStyle(style.muted)
                if let hosts = directory?.computers {
                    if hosts.isEmpty {
                        Text("请先在 Windows 或 Linux 电脑登录同一账号并完成设备审批。")
                    }
                } else if loading {
                    ProgressView("正在获取电脑和项目…")
                } else {
                    Button("暂时无法确认电脑状态，点此重试") { request = UUID() }
                }
            }.listRowBackground(style.card)
            ForEach(directory?.computers ?? []) { host in
                Section {
                    HStack {
                        Label { Text(verbatim:host.name) } icon: { Image(systemName:"desktopcomputer") }
                        Spacer()
                        Text(verbatim:host.platform).foregroundStyle(style.muted)
                        Text(host.online ? "在线" : "离线").foregroundStyle(host.online ? style.good : style.muted)
                    }.font(.subheadline.bold())
                    if host.projects.isEmpty {
                        Text("请在这台电脑切换到 Petite，添加本机项目。").font(.footnote).foregroundStyle(style.muted)
                    }
                    ForEach(host.projects) { project in
                        Label { Text(verbatim:project.name) } icon: { Image(systemName:"folder") }
                    }
                }.listRowBackground(style.card)
            }
            Section("兼容旧版") {
                NavigationLink("独立版 Petite 配对与授权") { DotServiceEditor(model:model,keys:false) }
            }.listRowBackground(style.card)
        }
        .page(style).navigationTitle("Petite 项目")
        .toolbar {
            ToolbarItem(placement:.topBarTrailing) {
                Button { request = UUID() } label: { Image(systemName:"arrow.clockwise").iconButton("刷新电脑和项目") }
                    .disabled(loading)
            }
        }
        .task(id:request) {
            let ticket = request
            loading = true
            directory = nil
            let result = try? await model.api.dotSuiteDirectory()
            guard !Task.isCancelled, model.active, ticket == request else { return }
            directory = result
            loading = false
        }
        .privacySensitive()
    }
}

private struct DotServiceEditor: View {
    let model: DotSession
    let keys: Bool
    @Environment(\.deskStyle) private var style
    @Environment(\.scenePhase) private var phase
    @State private var configured: Set<String>?
    @State private var editing: DotKeyService?
    @State private var secret = ""
    @State private var pair: DotPairPreview?
    @State private var issue: String?
    @State private var busy = false
    @State private var removal: Removal?
    private struct Removal {
        let title, detail: String
        let action: @MainActor () async throws -> Void
    }

    var body: some View {
        Form {
            if let issue { Text(verbatim:issue).foregroundStyle(style.warning).listRowBackground(style.card) }
            if keys { providers } else { projects }
        }
        .page(style).navigationTitle(keys ? "模型服务密钥" : "独立版 Petite 配对")
        .disabled(busy)
        .toolbar {
            ToolbarItem(placement:.topBarTrailing) {
                if busy { ProgressView() }
                else { Button { reload() } label: { Image(systemName:"arrow.clockwise").iconButton("刷新") } }
            }
        }
        .alert(removal?.title ?? "确认移除",isPresented:Binding(get:{ removal != nil },set:{ if !$0 { removal = nil } }),
               presenting:removal) { target in
            Button("取消",role:.cancel) {}
            Button("确认移除",role:.destructive) { run(target.action) }
        } message: { target in Text(verbatim:target.detail) }
        .onAppear { reload() }
        .onDisappear { clear() }
        .onChange(of:phase) { _,new in if new == .background { clear() } }
        .privacySensitive()
    }

    @ViewBuilder private var providers: some View {
        if let configured {
            ForEach(DotKeyService.allCases) { service in
                let linked = configured.contains(service.id)
                Section {
                    LabeledContent(service.title,value:linked ? "已配置" : "未配置")
                    if editing == service {
                        field("输入新的 API Key")
                        Button("确认保存") {
                            let value = secret
                            clear()
                            run { try await model.api.dotUpdateKey(service,key:value) }
                        }.disabled(!DotKeyService.accepts(secret))
                        Button("取消",role:.cancel) { clear() }
                    } else {
                        Button(linked ? "更换密钥" : "配置密钥") { clear(); editing = service }
                        if linked {
                            Button("移除密钥",role:.destructive) {
                                removal = Removal(title:"移除 \(service.title) 密钥？",
                                    detail:"本账号所有设备都将停止使用该密钥，服务商处的密钥仍然有效。") {
                                    try await model.api.dotUpdateKey(service,key:nil)
                                }
                            }
                        }
                    }
                } footer: {
                    if editing == service { Text("保存到 PaCore 后，本账号所有设备共用。密钥不在本机保存。") }
                }.listRowBackground(style.card)
            }
        }
    }

    @ViewBuilder private var projects: some View {
        Section("连接旧版项目") {
            Text("已批准的同账号设备可直接从左上角进入 Petite，选择电脑和项目。仅旧版独立程序需要配对码。").font(.footnote).foregroundStyle(style.muted)
            if let pair {
                Text(verbatim:pair.name).font(.headline)
                Text(verbatim:pair.scope).foregroundStyle(style.muted)
                Text("手动审批 · 不分享摘要").font(.subheadline)
                Button("确认连接") {
                    clear()
                    run { try await model.api.dotPairApprove(pair) }
                }
                Button("取消",role:.cancel) { clear() }
            } else {
                field("一次性配对码")
                Button("核对项目") {
                    let value = secret
                    clear()
                    run(refresh:false) {
                        let info = try await model.api.dotPairPreview(value)
                        if phase == .active && model.active { pair = info }
                    }
                }.disabled(secret.isEmpty)
            }
        }.listRowBackground(style.card)
        Section("已授权项目") {
            if model.projects.isEmpty { Text("暂无已授权项目").foregroundStyle(style.muted) }
            ForEach(model.projects) { project in
                VStack(alignment:.leading,spacing:8) {
                    Text(verbatim:project.caption)
                    if let host = project.device_id { Text(verbatim:host).font(.caption).foregroundStyle(style.muted) }
                    if project.revision != nil {
                        NavigationLink("编辑项目授权") { DotPolicyEditor(model:model,project:project) }
                    }
                    Button("断开项目",role:.destructive) {
                        removal = Removal(title:"断开项目？",detail:project.name + " 的待执行步骤将取消，进行中的操作请在原电脑核实。") {
                            try await model.api.dotUnbind(project)
                        }
                    }.buttonStyle(.borderless)
                }.padding(.vertical,4)
            }
        }.listRowBackground(style.card)
    }

    private func field(_ label: String) -> some View {
        SecureField(label,text:$secret).textInputAutocapitalization(.never)
            .autocorrectionDisabled().keyboardType(.asciiCapable)
    }
    private func clear() { secret = ""; pair = nil; editing = nil }
    private func reload() { clear(); run {} }
    private func run(refresh: Bool = true,_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy, model.active else { return }
        busy = true
        issue = nil
        Task { @MainActor in
            defer { busy = false }
            do {
                try await operation()
                guard refresh && model.active else { return }
                if keys { configured = try await model.api.dotConfiguredKeys() }
                else { try await model.reloadProjects() }
            } catch PaError.api(_, "invalid_code") {
                issue = "配对码无效或已过期，请在 Petite 重新生成"
            } catch PaError.invalid(let title) { issue = title }
            catch { issue = "操作未确认，请刷新后核对" }
        }
    }
}
