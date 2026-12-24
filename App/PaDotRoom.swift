import SwiftUI
import UniformTypeIdentifiers
import ImageIO

struct DotMark: View {
    @Environment(\.deskStyle) private var style
    var body: some View {
        Image(systemName:"sparkles")
            .font(.title3.bold()).foregroundStyle(style.accentInk).frame(width:40,height:40)
            .background(LinearGradient(colors:[style.accent,style.accent2],startPoint:.topLeading,
                                       endPoint:.bottomTrailing),in:RoundedRectangle(cornerRadius:13))
            .shadow(color:style.glow,radius:8).accessibilityHidden(true)
    }
}

private struct DotExport: FileDocument {
    static var readableContentTypes: [UTType] { [.data] }
    let data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let bytes = configuration.file.regularFileContents else { throw PaError.noAccess }
        data = bytes
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents:data)
    }
}

private struct DotApprovalVisibility: PreferenceKey {
    static var defaultValue: DotApprovalTarget? { nil }
    static func reduce(value: inout DotApprovalTarget?, nextValue: () -> DotApprovalTarget?) {
        if let target = nextValue() { value = target }
    }
}

struct PaDotRoom: View {
    let model: DotSession
    let suite: PetiteClient
    @State private var desktopQuestion: PetiteWorkspace.Notice?
    @State private var visibleApproval: DotApprovalTarget?
    private func respondTo(_ message: DotMessage) {
        if message.replyDecision != nil && model.reference != nil {
            issue = "请先移除参考资料再答复待办"
            return
        }
        guard let id = message.replyDecision, !message.approvalNotice else {
            model.project = nil; model.reply = message; focused = true
            return
        }
        let room = model.roomID
        Task {
            await suite.refresh(model.api)
            guard model.active, room == model.roomID else { return }
            if let question = suite.inbox?.items.first(where:{ $0.decision_id == id && $0.kind == "petite" }) {
                focused = false
                desktopQuestion = question
            } else {
                model.project = nil; model.reply = message; focused = true
            }
        }
    }
    private struct Decision {
        let title, summary: String
        let destructive: Bool
        let action: () async throws -> Void
    }
    @Environment(\.deskStyle) private var style
    @Environment(\.scenePhase) private var phase
    @Environment(\.verticalSizeClass) private var height
    @State private var panel: DotPanel?
    @State private var costTask: String?
    @State private var dockTab: DotDock.Tab = .activity
    @State private var compactOpen = false
    @State private var wideOpen = true
    @State private var highlighted: Int?
    @State private var follow = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var decision: Decision?
    @State private var issue: String?
    @State private var busy = false
    @State private var exporting = false
    @State private var picture: DotArtifact?
    @State private var choosingReference = false
    @State private var importRoom: UUID?
    @State private var document: DotExport?
    @State private var name = ""
    @FocusState private var focused: Bool

    var body: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width >= 730
            let visible = wide ? wideOpen : compactOpen
            ScrollViewReader { scroll in
                workspace(scroll,wide:wide,visible:visible,width:geometry.size.width)
            }
            .onChange(of:wide) { _,_ in compactOpen = false }
            .toolbar {
                ToolbarItem(placement:.topBarTrailing) {
                    Button { toggle(wide) } label: {
                        Image(systemName:"sidebar.right")
                            .iconButton(visible ? "收起 PaDot 侧栏" : "打开 PaDot 侧栏")
                    }
                }
            }
        }
        .navigationTitle("PaDot").navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden,for:.tabBar)
        .toolbar {
            ToolbarItem(placement:.principal) {
                Button { panel = .choices } label: {
                    VStack(spacing:1) {
                        Text(verbatim:"PaDot · " + model.currentThread.title).font(.headline).foregroundStyle(style.ink).lineLimit(1)
                        Text(verbatim:model.profile?.caption ?? "模型与预设").lineLimit(1).font(.caption)
                    }
                }.accessibilityLabel("模型与预设").accessibilityValue(Text(verbatim:model.currentThread.title))
            }
            ToolbarItem(placement:.topBarTrailing) {
                Menu {
                    Button("刷新任务",systemImage:"arrow.clockwise") { Task { await model.refresh() } }
                    Button("会话管理",systemImage:"bubble.left.and.bubble.right") { panel = .threads }
                    Button("模型与预设",systemImage:"slider.horizontal.3") { panel = .choices }
                    Button("PaDot 设置",systemImage:"gearshape") { panel = .configuration }
                    Button("服务授权",systemImage:"person.badge.key") { panel = .services }
                    Button("Token 与费用",systemImage:"chart.bar") { panel = .economy }
                    Button("用量与并发",systemImage:"gauge.with.dots.needle.33percent") { panel = .usage }
                    Button("定时任务",systemImage:"calendar.badge.clock") { panel = .schedules }
                } label: { Image(systemName:"ellipsis.circle").iconButton("PaDot 操作") }
            }
        }
        .sheet(item:$desktopQuestion) { notice in
            NavigationStack {
                Form {
                    PetiteDecisionRow(item:notice,client:suite,api:model.api) {
                        desktopQuestion = nil
                        Task { await model.refresh() }
                    }
                }.page(style).navigationTitle("PaDot · 等你决定")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement:.cancellationAction) { Button("关闭") { desktopQuestion = nil } } }
            }
        }
        .sheet(item:$picture) { file in
            DotPicturePreview(model:model,file:file)
        }
        .sheet(item:$panel,onDismiss:{ costTask = nil }) { item in
            NavigationStack {
                Group {
                    switch item {
                    case .choices: DotPreferenceView(model:model)
                    case .configuration: DotConfigurationPage(model:model)
                    case .usage: DotUsageView(api:model.api)
                    case .economy: DotEconomyView(model:model,task:costTask).id(ObjectIdentifier(model))
                    case .schedules: DotScheduleView(api:model.api,projects:model.projects)
                    case .services: DotServiceHub(model:model,staged:finishMail).id(ObjectIdentifier(model))
                    case .email: DotGmailPanel(model:model,pick:true,staged:finishMail).id(ObjectIdentifier(model))
                    case .threads: DotThreadPanel(model:model) { panel = nil; compactOpen = false }
                    }
                }
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement:.cancellationAction) { Button("关闭") { panel = nil } } }
            }
        }
        .alert(decision?.title ?? "确认操作",
               isPresented:Binding(get:{ decision != nil },set:{ if !$0 { decision = nil } }),
               presenting:decision) { choice in
            Button("取消",role:.cancel) {}
            Button("确认",role:choice.destructive ? .destructive : nil) { perform(choice.action) }
        } message: { choice in Text(verbatim:choice.summary) }
        .messageAlert($issue)
        .onChange(of:model.roomID) { _,_ in
            follow = true
            highlighted = nil
            decision = nil
            focused = false
            choosingReference = false
            if panel == .email || panel == .services { panel = nil }
        }
        .fileImporter(isPresented:$choosingReference,allowedContentTypes:[.plainText,.commaSeparatedText,
            UTType(filenameExtension:"md") ?? .text]) { result in
            perform(refresh:false) {
                let url = try result.get()
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let ref = try await DotReference.load(url)
                guard model.active, importRoom == model.roomID, model.reference == nil else { return }
                model.reference = ref
            }
        }
        .fileExporter(isPresented:$exporting,document:document,contentType:.data,defaultFilename:name) { outcome in
            document = nil
            if case let .failure(error) = outcome { issue = error.localizedDescription }
        }
        .onDisappear { model.releaseApproval() }
        .task(id:phase) {
            guard phase == .active else { model.releaseApproval(); return }
            await model.refresh()
            while !Task.isCancelled {
                do { try await Task.sleep(for:.milliseconds(model.pollMilliseconds)) } catch { return }
                await model.refresh(force:false)
            }
        }
    }

    private func finishMail() {
        compactOpen = false
        panel = nil
        focused = true
    }
    private func toggle(_ wide: Bool) {
        focused = false
        withAnimation(reduceMotion ? nil : .easeInOut(duration:0.2)) {
            if wide { wideOpen.toggle() } else { compactOpen.toggle() }
        }
    }

    private func workspace(_ scroll: ScrollViewProxy,wide: Bool,visible: Bool,width: CGFloat) -> some View {
        let overlay = visible && !wide
        let side: CGFloat = wide ? min(340,width * 0.40) : min(340,max(0,width - 32))
        return ZStack(alignment:.trailing) {
            VStack(spacing:0) {
                if let notice = model.notice {
                    StatusLine(message:notice) { Task { await model.refresh() } }.padding(.horizontal)
                }
                GeometryReader { viewport in
                    timeline(scroll,height:viewport.size.height).id(model.roomID)
                }
                .onPreferenceChange(DotApprovalVisibility.self) { visibleApproval = $0 }
                composer
            }
            .frame(maxWidth:.infinity,maxHeight:.infinity)
            .padding(.trailing,visible && wide ? side : 0)
            .allowsHitTesting(!overlay).accessibilityHidden(overlay)
            if overlay {
                style.background.opacity(0.75).contentShape(Rectangle())
                    .onTapGesture { toggle(false) }.accessibilityHidden(true)
            }
            if visible {
                DotDock(model:model,tab:$dockTab,busy:busy,close:{ toggle(wide) },locate:{ id in
                    if !wide { compactOpen = false }
                    follow = false
                    highlighted = id
                    scroll.scrollTo(id,anchor:.center)
                },export:openFile,choose:{ panel = $0 },older:{ older(scroll) })
                .frame(width:side).transition(.move(edge:.trailing))
            }
        }
        .clipped()
        .task(id:highlighted) {
            guard highlighted != nil else { return }
            do { try await Task.sleep(for:.seconds(1.8)) } catch { return }
            highlighted = nil
        }
    }

    private func older(_ scroll: ScrollViewProxy) {
        let anchor = model.messages.first?.id
        Task {
            await model.refresh(earlier:true)
            if let anchor, !follow { scroll.scrollTo(anchor,anchor:.top) }
        }
    }

    private func timeline(_ scroll: ScrollViewProxy, height: CGFloat) -> some View {
        ScrollView {
                LazyVStack(spacing:12) {
                    if model.more {
                        Button("加载更早的任务") {
                            follow = false
                            older(scroll)
                        }.frame(minHeight:44).disabled(model.loading)
                    }
                    if model.messages.isEmpty {
                        if model.loaded {
                            DotMark().padding(.top,36)
                            Text("PaDot 会将任务交给 PaCore 和所选模型处理，请勿发送密码或密钥。")
                                .font(.subheadline).multilineTextAlignment(.center).foregroundStyle(style.muted).padding(.horizontal)
                        } else if model.loading { ProgressView().padding() }
                    }
                    ForEach(model.currentPosts) { turn in
                        VStack(alignment:.trailing,spacing:4) {
                            Text(verbatim:turn.post.text)
                                .padding(12).background(style.outgoing,in:RoundedRectangle(cornerRadius:style.radius))
                            Text(turn.stale ? "审批已变更" : turn.failed ? "未确认送达" : "发送中")
                                .font(.caption).foregroundStyle(turn.failed ? style.warning : style.muted)
                            if turn.failed {
                                HStack {
                                    if !turn.stale { Button("重试") { Task { await model.deliverPost(turn.id) } } }
                                    Button("移除") { model.dropPost(turn.id) }
                                }.font(.caption)
                            }
                        }.frame(maxWidth:.infinity,alignment:.trailing)
                    }
                    ForEach(model.messages) { message in
                        VStack(spacing:10) {
                            if model.index.moments.contains(message.id) {
                                let day = Date(timeIntervalSince1970:Double(message.created_at))
                                Text(verbatim:dotDay(day) + " " + day.formatted(date:.omitted,time:.shortened))
                                    .font(.caption).foregroundStyle(style.muted).padding(.top,8)
                            }
                            bubble(message)
                                .background {
                                    if let target = model.index.approval, target.id == message.id {
                                        GeometryReader { proxy in
                                            let frame = proxy.frame(in:.scrollView)
                                            let shown = frame.height > 0 && frame.maxY > 0 && frame.maxY <= height + 1
                                            Color.clear.preference(key:DotApprovalVisibility.self,value:shown ? target : nil)
                                        }
                                    }
                                }
                                .contextMenu {
                                    Button("复制消息",systemImage:"doc.on.doc") {
                                        UIPasteboard.general.setItems([["public.utf8-plain-text":message.content]],options:[.localOnly:true])
                                    }
                                    Button(message.replyDecision == nil ? "引用" : "答复") {
                                        respondTo(message)
                                    }.disabled(model.mailStaged || model.sending)
                                }
                            if model.index.latest.contains(message.id) { card(message) }
                        }
                        .background(highlighted == message.id ? style.accent.opacity(0.14) : .clear,
                                    in:RoundedRectangle(cornerRadius:style.radius))
                        .id(message.id)
                    }
                }.padding(12)
            }
            .scrollDismissesKeyboard(.interactively)
            .overlay(alignment:.bottomTrailing) {
                if !follow, let id = model.messages.last?.id {
                    Button {
                        follow = true
                        scroll.scrollTo(id,anchor:.bottom)
                    } label: {
                        Image(systemName:"arrow.down").iconButton("回到最新消息")
                            .background(style.panel,in:Circle()).overlay(Circle().stroke(style.lineHi))
                    }.padding(8)
                }
            }
            .onChange(of:model.messages.last?.id, initial:true) { _, last in
                if follow, let last { scroll.scrollTo(last,anchor:.bottom) }
            }
    }
    private func bubble(_ message: DotMessage) -> some View {
        let mine = message.role == "user"
        return VStack(alignment:mine ? .trailing : .leading,spacing:5) {
            Group {
                if mine || message.task.decision_notice == true { Text(verbatim:message.content).textSelection(.enabled) }
                else { DotAnswerView(message.content,ownMenu:false) }
            }.foregroundStyle(style.ink)
                .padding(12).background(mine ? style.outgoing : style.incoming,in:RoundedRectangle(cornerRadius:style.radius))
                .accessibilityHint((mine ? "我" : "PaDot") + " · " + moment(message.created_at))
        }.frame(maxWidth:.infinity,alignment:mine ? .trailing : .leading)
    }
    private func card(_ message: DotMessage) -> some View {
        let task = message.task
        return VStack(alignment:.leading,spacing:8) {
            HStack(spacing:10) {
                Text(verbatim:task.statusText).font(.subheadline.bold())
                    .foregroundStyle(task.status == "done" ? style.good : style.accent)
                Spacer(minLength:2)
                if message.replyDecision != nil {
                    Button("答复") { respondTo(message) }
                        .frame(minHeight:44).disabled(model.mailStaged || model.sending)
                }
                if model.index.prompts[task.id] != nil {
                    Button("重新编辑") {
                        do { try model.reedit(task.id); focused = true }
                        catch { issue = error.localizedDescription }
                    }.frame(minHeight:44).disabled(choosingReference)
                }
                if !task.finished && task.decision_id == nil && task.status != "executing" {
                    Button("取消任务",role:.destructive) {
                        decision = Decision(title:"取消任务？",summary:message.content,destructive:true) {
                            try await model.api.dotRun(task.id,resume:false)
                        }
                    }.frame(minHeight:44)
                }
            }
            if message.approvalNotice {
                Text(verbatim:approvalHint(message)).font(.footnote).foregroundStyle(style.muted)
            }
            if !task.result.isEmpty && task.result != task.approval?.summary && task.result != message.content {
                if task.decision_notice == true { Text(verbatim:task.result).textSelection(.enabled) }
                else { DotAnswerView(task.result) }
            }
            if let name = task.reference_name, !name.isEmpty {
                Label { Text(verbatim:"参考资料 · " + name) } icon: { Image(systemName:"paperclip") }
                    .font(.caption).foregroundStyle(style.accent)
            }
            if task.needsCostReview {
                costButton(task.id)
            } else if task.status == "paused" {
                Button("恢复任务") { perform { try await model.api.dotRun(task.id,resume:true) } }.buttonStyle(.bordered)
            }
            ForEach(task.children) { child in
                DisclosureGroup {
                    DotAnswerView(child.result.isEmpty ? "尚无结果" : child.result)
                        .frame(maxWidth:.infinity,alignment:.leading)
                    if DotTask.needsCostReview(status:child.status,result:child.result) { costButton(child.id) }
                } label: {
                    Label("子代理 \(child.id.suffix(5)) · \(DotTask.label(child.status))",systemImage:"point.3.connected.trianglepath.dotted")
                        .font(.subheadline).frame(minHeight:40)
                }
            }
            if let approval = task.approval, !task.needsCostReview {
                Text(verbatim:approval.summary).textSelection(.enabled).foregroundStyle(style.warning)
                HStack {
                    Spacer()
                    Button("拒绝") { decide(approval,allow:false) }.buttonStyle(.bordered)
                    Button("批准") { decide(approval,allow:true) }.buttonStyle(.borderedProminent)
                }
            }
            ForEach(task.artifacts) { file in
                HStack {
                    Button { openFile(file) } label: {
                        Image(systemName:file.previewable ? "photo" : "arrow.down.doc")
                        Text(verbatim:file.name).lineLimit(2).truncationMode(.middle)
                        Text(verbatim:sizeText(file.size)).font(.caption).foregroundStyle(style.muted)
                    }.frame(minHeight:44)
                    Spacer()
                    if file.previewable {
                        Button { exportFile(file) } label: { Image(systemName:"arrow.down.doc").iconButton("保存图片") }
                    }
                    Button(role:.destructive) {
                        decision = Decision(title:"删除成果？",summary:file.name,destructive:true) {
                            try await model.api.dotRemove(file)
                        }
                    } label: { Image(systemName:"trash").iconButton("删除成果") }
                }
            }
        }
        .disabled(busy).padding(.horizontal,12).padding(.vertical,5)
        .background(style.card,in:RoundedRectangle(cornerRadius:style.radius))
        .overlay(RoundedRectangle(cornerRadius:style.radius).stroke(style.line))
    }
    private func openFile(_ file: DotArtifact) {
        if file.previewable { picture = file }
        else { exportFile(file) }
    }
    private func exportFile(_ file: DotArtifact) {
        let room = model.roomID
        perform(refresh:false) {
            let bytes = try await model.api.dotArtifact(file)
            guard model.active, model.roomID == room else { return }
            document = DotExport(data:bytes)
            name = file.name.components(separatedBy:CharacterSet(charactersIn:"/\\:").union(.controlCharacters)).joined(separator:"_")
            exporting = true
        }
    }
    private func costButton(_ id: String) -> some View {
        Button("前往确认费用",systemImage:"creditcard") {
            costTask = id
            panel = .economy
        }.buttonStyle(.bordered)
    }
    private func decide(_ approval: DotApproval, allow: Bool) {
        decision = Decision(title:allow ? "批准这项操作？" : "拒绝这项操作？",summary:approval.summary,destructive:!allow) {
            try await model.api.dotDecide(approval.id,allow:allow)
        }
    }
    private func perform(refresh: Bool = true, _ action: @escaping () async throws -> Void) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do { try await action(); if refresh { await model.refresh() } }
            catch { issue = error.localizedDescription }
        }
    }
    private var visibleTarget: DotApprovalTarget? {
        guard phase == .active, !compactOpen, visibleApproval == model.currentApproval else { return nil }
        return visibleApproval
    }
    private func approvalHint(_ message: DotMessage) -> String {
        let direct = visibleTarget?.id == message.id &&
            (model.text.isEmpty || model.approvalAnchor(visible:visibleTarget) == message.id)
        if message.task.can_approve == true {
            return direct ? "直接回复「同意」或「不同意」，仅对本次操作有效。" : "点「答复」指定本次操作，然后回复「同意」或「不同意」。"
        }
        return direct ? "可直接回复「不同意」。如需批准，请在原电脑核实。" : "可点「答复」后回复「不同意」。如需批准，请在原电脑核实。"
    }
    @ViewBuilder private var pendingRows: some View {
        if !model.currentPosts.isEmpty {
            ScrollView {
                VStack(spacing:4) {
                    ForEach(model.currentPosts) { turn in
                        HStack {
                            Text(verbatim:turn.post.text).lineLimit(1).frame(maxWidth:.infinity,alignment:.leading)
                            Text(turn.stale ? "审批已变更" : turn.failed ? "未确认送达" : "发送中")
                                .foregroundStyle(turn.failed ? style.warning : style.muted)
                            if turn.failed {
                                if !turn.stale {
                                    Button("重试") { Task { await model.deliverPost(turn.id) } }.frame(minHeight:40)
                                }
                                Button { model.dropPost(turn.id) } label: {
                                    Image(systemName:"xmark").iconButton("移除未确认消息")
                                }
                            }
                        }.font(.footnote).frame(minHeight:40)
                    }
                }
            }.frame(height:min(88,CGFloat(model.currentPosts.count) * 44))
        }
    }
    private func sendTurn() {
        let room = model.roomID
        let target = visibleTarget
        follow = true
        if model.plainTurn {
            do {
                let id = try model.beginPlain(visibleApproval:target)
                Task { await model.deliverPost(id) }
            } catch { issue = error.localizedDescription }
        } else {
            perform(refresh:false) {
                guard room == model.roomID else { throw PaError.invalid("会话已切换，请确认草稿") }
                try await model.submit(visibleApproval:target)
            }
        }
    }
    private var composer: some View {
        let input = Binding(get:{ model.text },set:{ model.edit($0,visibleApproval:visibleTarget) })
        return VStack(spacing:4) {
            if let reply = model.reply {
                HStack {
                    Text(verbatim:(reply.replyDecision == nil ? "引用 · " : "答复 · ") + reply.content)
                        .lineLimit(1).font(.caption).foregroundStyle(style.muted)
                    Spacer()
                    Button { model.reply = nil } label: { Image(systemName:"xmark").iconButton("取消引用") }
                }
            } else if let project = model.project {
                HStack {
                    Text(verbatim:project.caption).lineLimit(2).font(.caption).foregroundStyle(style.muted)
                    Spacer()
                    Button { model.project = nil } label: { Image(systemName:"xmark").iconButton("取消关联") }
                }
            }
            if let ref = model.reference {
                HStack {
                    Image(systemName:model.mailStaged ? "envelope" : "paperclip")
                    Text(verbatim:"仅本次 · " + ref.name).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength:2)
                    Button { model.reference = nil } label: { Image(systemName:"xmark").iconButton("移除参考资料") }
                        .disabled(busy || model.sending)
                }.font(.caption).foregroundStyle(style.accent)
            }
            HStack(alignment:.bottom,spacing:4) {
                if model.reference == nil && model.reply?.replyDecision == nil {
                    Button { importRoom = model.roomID; choosingReference = true } label: { Image(systemName:"paperclip").iconButton("添加参考资料") }
                        .disabled(busy || model.sending)
                        .accessibilityHint("仅本次任务使用，支持最多 32000 字节的 UTF-8 文本、Markdown 或 CSV")
                    Button { focused = false; panel = .email } label: {
                        Image(systemName:"envelope").iconButton("从 Gmail 选择邮件")
                    }.disabled(busy || choosingReference || model.sending)
                }
                if !model.projects.isEmpty && model.reply == nil {
                    Menu {
                        Section("旧版独立项目 · 仅关联本次任务") {
                            ForEach(model.projects) { project in
                                Button { model.project = project } label: { Text(verbatim:project.caption) }
                            }
                        }
                    } label: { Image(systemName:"folder").iconButton("关联旧版独立项目") }
                        .disabled(model.mailStaged || model.sending)
                }
                TextField(model.reply == nil ? "交给 PaDot…" : "回复这条消息…",text:input,axis:.vertical)
                    .lineLimit(1...(height == .compact ? 2 : 5)).focused($focused)
                    .frame(minHeight:44).accessibilityLabel("PaDot 任务")
                Button(action:sendTurn) {
                    if model.sending { ProgressView().frame(width:44,height:44) }
                    else { Image(systemName:"arrow.up.circle.fill").font(.title).iconButton("发送给 PaDot") }
                }.disabled(busy || model.sending || model.text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
            }
        }.padding(.leading,14).padding(.trailing,4).padding(.vertical,5)
            .background(style.cardHi,in:RoundedRectangle(cornerRadius:18))
            .overlay(RoundedRectangle(cornerRadius:18).stroke(style.lineHi)).padding(.horizontal,10).padding(.bottom,6)
    }
}

private struct DotPicturePreview: View {
    let model: DotSession
    let file: DotArtifact
    @Environment(\.dismiss) private var dismiss
    @Environment(\.deskStyle) private var style
    @State private var image: CGImage?
    @State private var issue: String?
    @State private var document: DotExport?
    @State private var exporting = false
    @State private var zoom = false

    var body: some View {
        NavigationStack {
            GeometryReader { viewport in
                ZStack {
                    if let image {
                        ScrollView([.horizontal,.vertical]) {
                            let factor: CGFloat = zoom ? 2 : 1
                            Image(decorative:image,scale:1).resizable().scaledToFit()
                                .frame(width:viewport.size.width * factor,height:viewport.size.height * factor)
                                .onTapGesture(count:2) { zoom.toggle() }
                        }
                    } else if let issue { Text(verbatim:issue).padding() }
                    else { ProgressView("正在加载图片…") }
                }.frame(maxWidth:.infinity,maxHeight:.infinity)
            }
            .background(style.paper).navigationTitle(file.name).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("关闭") { dismiss() } }
                ToolbarItemGroup(placement:.topBarTrailing) {
                    Button(zoom ? "缩小" : "放大") { zoom.toggle() }.disabled(image == nil)
                    Button("另存为") { exporting = true }.disabled(document == nil)
                }
            }
            .fileExporter(isPresented:$exporting,document:document,contentType:.data,
                          defaultFilename:Paths.safeName(file.name) ? file.name : "PaDot.jpg") { result in
                if case .failure(let error) = result { image = nil; issue = error.localizedDescription }
            }
            .task(id:file.id) {
                let room = model.roomID
                do {
                    let bytes = try await model.api.dotArtifact(file)
                    let pixels = try await Self.decode(bytes)
                    try Task.checkCancellation()
                    guard model.active, room == model.roomID else { return }
                    image = pixels
                    document = DotExport(data:bytes)
                } catch { if !Task.isCancelled { issue = "图片预览失败，请返回消息尝试另存为。" } }
            }
            .onChange(of:model.roomID) { _,_ in dismiss() }
            .accessibilityAction(.escape) { dismiss() }
        }
    }

    private nonisolated static func decode(_ data:Data) async throws -> CGImage {
        let options = [kCGImageSourceShouldCache:false] as CFDictionary
        guard data.count <= 2_000_000, data.starts(with:[0xff,0xd8,0xff]),
              let source = CGImageSourceCreateWithData(data as CFData,options),
              let type = CGImageSourceGetType(source), UTType(type as String) == .jpeg,
              let info = CGImageSourceCopyPropertiesAtIndex(source,0,options) as? [CFString:Any],
              let w = info[kCGImagePropertyPixelWidth] as? Int, let h = info[kCGImagePropertyPixelHeight] as? Int,
              (1...8192).contains(w), (1...8192).contains(h), w*h <= 16_777_216 else { throw PaError.mismatch }
        let settings = [kCGImageSourceThumbnailMaxPixelSize:4096,kCGImageSourceCreateThumbnailFromImageAlways:true,
                        kCGImageSourceShouldCacheImmediately:true,kCGImageSourceCreateThumbnailWithTransform:true] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source,0,settings) else { throw PaError.mismatch }
        return image
    }
}
