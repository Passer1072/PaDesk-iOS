import SwiftUI
import UniformTypeIdentifiers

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

struct PaDotRoom: View {
    let model: DotSession
    private enum Panel: String, Identifiable {
        case choices, usage, schedules
        var id: String { rawValue }
    }
    private struct Decision {
        let title, summary: String
        let destructive: Bool
        let action: () async throws -> Void
    }
    @Environment(\.deskStyle) private var style
    @Environment(\.scenePhase) private var phase
    @Environment(\.verticalSizeClass) private var height
    @State private var panel: Panel?
    @State private var decision: Decision?
    @State private var issue: String?
    @State private var busy = false
    @State private var exporting = false
    @State private var choosingReference = false
    @State private var document: DotExport?
    @State private var name = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing:0) {
            if let notice = model.notice {
                StatusLine(message:notice) { Task { await model.refresh() } }.padding(.horizontal)
            }
            timeline
            composer
        }
        .navigationTitle("PaDot").navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden,for:.tabBar)
        .toolbar {
            ToolbarItem(placement:.principal) {
                Button { panel = .choices } label: {
                    VStack(spacing:1) {
                        Text("PaDot").font(.headline).foregroundStyle(style.ink)
                        Text(verbatim:model.profile?.caption ?? "模型与预设").lineLimit(1).font(.caption)
                    }
                }.accessibilityLabel("模型与预设")
            }
            ToolbarItem(placement:.topBarTrailing) {
                Menu {
                    Button("刷新任务",systemImage:"arrow.clockwise") { Task { await model.refresh() } }
                    Button("模型与预设",systemImage:"slider.horizontal.3") { panel = .choices }
                    Button("用量与并发",systemImage:"gauge.with.dots.needle.33percent") { panel = .usage }
                    Button("定时任务",systemImage:"calendar.badge.clock") { panel = .schedules }
                } label: { Image(systemName:"ellipsis.circle").iconButton("PaDot 操作") }
            }
        }
        .sheet(item:$panel) { item in
            NavigationStack {
                Group {
                    switch item {
                    case .choices: DotPreferenceView(model:model)
                    case .usage: DotUsageView(api:model.api)
                    case .schedules: DotScheduleView(api:model.api,projects:model.projects)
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
        .fileImporter(isPresented:$choosingReference,allowedContentTypes:[.plainText,.commaSeparatedText,
            UTType(filenameExtension:"md") ?? .text]) { result in
            perform(refresh:false) {
                let url = try result.get()
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                model.reference = try await DotReference.load(url)
            }
        }
        .fileExporter(isPresented:$exporting,document:document,contentType:.data,defaultFilename:name) { outcome in
            document = nil
            if case let .failure(error) = outcome { issue = error.localizedDescription }
        }
        .task(id:phase) {
            guard phase == .active else { return }
            await model.refresh()
            while !Task.isCancelled {
                do { try await Task.sleep(for:.seconds(model.notice == nil ? 3 : 8)) } catch { return }
                await model.refresh(force:false)
            }
        }
    }

    private var timeline: some View {
        let latest = Dictionary(model.messages.map { ($0.task_id,$0.id) },uniquingKeysWith:{ _,new in new })
        return ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(spacing:12) {
                    if model.more {
                        Button("加载更早的任务") {
                            let anchor = model.messages.first?.id
                            Task {
                                await model.refresh(earlier:true)
                                if let anchor { scroll.scrollTo(anchor,anchor:.top) }
                            }
                        }.frame(minHeight:44).disabled(model.loading)
                    }
                    if model.messages.isEmpty {
                        if model.loaded {
                            DotMark().padding(.top,36)
                            Text("PaDot 会将任务交给 PaCore 和所选模型处理，请勿发送密码或密钥。")
                                .font(.subheadline).multilineTextAlignment(.center).foregroundStyle(style.muted).padding(.horizontal)
                        } else if model.loading { ProgressView().padding() }
                    }
                    ForEach(model.messages) { message in
                        VStack(spacing:10) {
                            bubble(message)
                            if latest[message.task_id] == message.id { card(message) }
                        }.id(message.id)
                    }
                }.padding(12)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of:model.messages.last?.id, initial:true) { _, last in
                if let last { scroll.scrollTo(last,anchor:.bottom) }
            }
        }
    }
    private func bubble(_ message: DotMessage) -> some View {
        let mine = message.role == "user"
        return VStack(alignment:mine ? .trailing : .leading,spacing:5) {
            Text(verbatim:message.content).textSelection(.enabled).foregroundStyle(style.ink)
                .padding(12).background(mine ? style.outgoing : style.incoming,in:RoundedRectangle(cornerRadius:style.radius))
            Text(verbatim:(mine ? "我" : "PaDot") + " · " + moment(message.created_at))
                .font(.caption).foregroundStyle(style.muted)
        }.frame(maxWidth:.infinity,alignment:mine ? .trailing : .leading)
    }
    private func card(_ message: DotMessage) -> some View {
        let task = message.task
        return VStack(alignment:.leading,spacing:8) {
            HStack(spacing:10) {
                Text(verbatim:DotTask.label(task.status)).font(.subheadline.bold())
                    .foregroundStyle(task.status == "done" ? style.good : style.accent)
                Spacer(minLength:2)
                Button("补充") { model.project = nil; model.reply = message; focused = true }.frame(minHeight:44)
                if !task.finished {
                    Button("取消任务",role:.destructive) {
                        decision = Decision(title:"取消任务？",summary:message.content,destructive:true) {
                            try await model.api.dotRun(task.id,resume:false)
                        }
                    }.frame(minHeight:44)
                }
            }
            if !task.result.isEmpty && task.result != task.approval?.summary && task.result != message.content {
                Text(verbatim:task.result).textSelection(.enabled)
            }
            if let name = task.reference_name, !name.isEmpty {
                Label { Text(verbatim:"参考资料 · " + name) } icon: { Image(systemName:"paperclip") }
                    .font(.caption).foregroundStyle(style.accent)
            }
            if task.status == "paused" {
                Button("恢复任务") { perform { try await model.api.dotRun(task.id,resume:true) } }.buttonStyle(.bordered)
            }
            ForEach(task.children) { child in
                DisclosureGroup {
                    Text(verbatim:child.result.isEmpty ? "尚无结果" : child.result)
                        .textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading)
                } label: {
                    Label("子代理 \(child.id.suffix(5)) · \(DotTask.label(child.status))",systemImage:"point.3.connected.trianglepath.dotted")
                        .font(.subheadline).frame(minHeight:40)
                }
            }
            if let approval = task.approval {
                Text(verbatim:approval.summary).textSelection(.enabled).foregroundStyle(style.warning)
                HStack {
                    Spacer()
                    Button("拒绝") { decide(approval,allow:false) }.buttonStyle(.bordered)
                    Button("批准") { decide(approval,allow:true) }.buttonStyle(.borderedProminent)
                }
            }
            ForEach(task.artifacts) { file in
                HStack {
                    Button {
                        perform(refresh:false) {
                            let bytes = try await model.api.dotArtifact(file)
                            document = DotExport(data:bytes)
                            name = file.name.components(separatedBy:CharacterSet(charactersIn:"/\\:").union(.controlCharacters)).joined(separator:"_")
                            exporting = true
                        }
                    } label: {
                        Image(systemName:"arrow.down.doc")
                        Text(verbatim:file.name).lineLimit(2).truncationMode(.middle)
                        Text(verbatim:sizeText(file.size)).font(.caption).foregroundStyle(style.muted)
                    }.frame(minHeight:44)
                    Spacer()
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
    private var composer: some View {
        @Bindable var model = model
        return VStack(spacing:4) {
            if let reply = model.reply {
                HStack {
                    Text(verbatim:"沿用原任务设置 · " + reply.content)
                        .lineLimit(1).font(.caption).foregroundStyle(style.muted)
                    Spacer()
                    Button { model.reply = nil } label: { Image(systemName:"xmark").iconButton("取消补充") }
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
                    Image(systemName:"paperclip")
                    Text(verbatim:"仅本次 · " + ref.name).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength:2)
                    Button { model.reference = nil } label: { Image(systemName:"xmark").iconButton("移除参考资料") }
                        .disabled(busy || model.sending)
                }.font(.caption).foregroundStyle(style.accent)
            }
            HStack(alignment:.bottom,spacing:4) {
                if model.reference == nil {
                    Button { choosingReference = true } label: { Image(systemName:"paperclip").iconButton("添加参考资料") }
                        .disabled(busy || model.sending)
                        .accessibilityHint("仅本次任务使用，支持最多 32000 字节的 UTF-8 文本、Markdown 或 CSV")
                }
                if !model.projects.isEmpty && model.reply == nil {
                    Menu {
                        Section("仅关联本次任务") {
                            ForEach(model.projects) { project in
                                Button { model.project = project } label: { Text(verbatim:project.caption) }
                            }
                        }
                    } label: { Image(systemName:"folder").iconButton("关联项目") }
                }
                TextField(model.reply == nil ? "交给 PaDot…" : "补充这项任务…",text:$model.text,axis:.vertical)
                    .lineLimit(1...(height == .compact ? 2 : 5)).focused($focused)
                    .frame(minHeight:44).accessibilityLabel("PaDot 任务")
                Button { perform(refresh:false) { try await model.submit() } } label: {
                    if model.sending { ProgressView().frame(width:44,height:44) }
                    else { Image(systemName:"arrow.up.circle.fill").font(.title).iconButton("发送给 PaDot") }
                }.disabled(busy || model.sending || model.text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
            }
        }.padding(.leading,14).padding(.trailing,4).padding(.vertical,5)
            .background(style.cardHi,in:RoundedRectangle(cornerRadius:18))
            .overlay(RoundedRectangle(cornerRadius:18).stroke(style.lineHi)).padding(.horizontal,10).padding(.bottom,6)
    }
}
