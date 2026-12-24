import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import ImageIO

enum PetitePicture {
    // Decode the requested display size directly, including orientation.
    // The staging preview never needs to decode the full-resolution photo.
    static func thumbnail(_ bytes: Data, edge: Int) -> CGImage? {
        let options = [kCGImageSourceShouldCache:false] as CFDictionary
        guard bytes.count <= 64 * 1024 * 1024,
              let source = CGImageSourceCreateWithData(bytes as CFData,options),
              let type = CGImageSourceGetType(source), UTType(type as String)?.conforms(to:.image) == true,
              let info = CGImageSourceCopyPropertiesAtIndex(source,0,options) as? [CFString:Any],
              let w = info[kCGImagePropertyPixelWidth] as? Int, let h = info[kCGImagePropertyPixelHeight] as? Int,
              (1...32_768).contains(w), (1...32_768).contains(h), w*h <= 100_000_000 else { return nil }
        let settings = [kCGImageSourceThumbnailMaxPixelSize:edge,kCGImageSourceCreateThumbnailFromImageAlways:true,
                        kCGImageSourceShouldCacheImmediately:true,kCGImageSourceCreateThumbnailWithTransform:true] as CFDictionary
        return CGImageSourceCreateThumbnailAtIndex(source,0,settings)
    }

    static func prepare(_ bytes: Data, index: Int) async throws -> PetiteUpload {
        try Task.checkCancellation()
        guard let photo = thumbnail(bytes,edge:2048) else { throw PaError.invalid("照片过大或格式不支持。") }
        let result = NSMutableData()
        guard let encoder = CGImageDestinationCreateWithData(result,UTType.jpeg.identifier as CFString,1,nil) else {
            throw PaError.noAccess
        }
        CGImageDestinationAddImage(encoder,photo,[kCGImageDestinationLossyCompressionQuality:0.82] as CFDictionary)
        guard CGImageDestinationFinalize(encoder), result.length <= 2_000_000 else {
            throw PaError.invalid("图片超过 2 MB，建议裁剪后再添加。")
        }
        return PetiteUpload(name:"图片-\(index+1).jpg",mime:"image/jpeg",data:result as Data)
    }
}

// Feed identity is the task's prompt/reply reference. The numeric id only
// exists after history sync and must never replace the identity of a live row.
private struct PetiteExpansion {
    var process = false
    var steps = Set<Int>()
}

private struct PetiteFeedChange: Equatable {
    let id: String
    let sequence: Int
    let bytes: Int
    let steps: Int
    let status: String?
    init(_ row: PetiteReplies.Item) {
        id = row.id
        sequence = row.message.id
        bytes = row.message.text.utf8.count
        steps = row.message.trace?.count ?? 0
        status = row.job?.status
    }
}

private struct PetiteBubble: View {
    let row: PetiteReplies.Item
    let model: PetiteClient
    let api: API
    @Binding var expanded: PetiteExpansion
    let quote: () -> Void
    @Environment(\.deskStyle) private var style
    private var entry: PetiteWorkspace.Message { row.message }
    private var mine: Bool { entry.role == "user" }
    private var canQuote: Bool { entry.id > 0 && !row.provisional && model.pc?.petite_v2 == true }
    private func stepBinding(_ index: Int) -> Binding<Bool> {
        Binding(get:{ expanded.steps.contains(index) },set:{ open in
            if open { expanded.steps.insert(index) }
            else { expanded.steps.remove(index) }
        })
    }
    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            if let citation = entry.quote {
                Text(verbatim:citation.text).lineLimit(3).font(.caption)
                    .foregroundStyle(style.muted).padding(.leading,8)
                    .overlay(alignment:.leading) { Capsule().fill(style.accent).frame(width:2) }
            }
            if let files = entry.attachments { PetiteAttachments(files:files) }
            if let steps = entry.trace?.filter(PetiteReplies.isStep), !steps.isEmpty {
                DisclosureGroup("工作过程 · \(steps.count)",isExpanded:$expanded.process) {
                    ForEach(steps.indices,id:\.self) { index in
                        PetiteStep(step:steps[index],expanded:stepBinding(index))
                    }
                }.font(.caption)
            }
            if !entry.text.isEmpty {
                if entry.role == "assistant" { DotAnswerView(entry.text) }
                else { Text(verbatim:entry.text).textSelection(.enabled) }
            }
            if let job = row.job {
                PetiteJobRow(job:job,model:model,api:api,inline:entry)
            }
            if entry.created_at != nil || canQuote {
                HStack(spacing:12) {
                    if let stamp = entry.created_at {
                        Text(Date(timeIntervalSince1970:Double(stamp)),format:.dateTime.month().day().hour().minute())
                            .font(.caption2).foregroundStyle(style.muted)
                    }
                    if canQuote { Button("引用",systemImage:"arrowshape.turn.up.left",action:quote).font(.caption) }
                }
            }
        }.padding(12).foregroundStyle(style.ink)
            .background(mine ? style.outgoing : style.incoming,in:RoundedRectangle(cornerRadius:style.radius))
            .contextMenu {
                if !entry.text.isEmpty {
                    Button("复制",systemImage:"doc.on.doc") {
                        UIPasteboard.general.setItems([["public.utf8-plain-text":entry.text]],options:[.localOnly:true])
                    }
                }
                if canQuote { Button("引用",systemImage:"arrowshape.turn.up.left",action:quote) }
            }
            .padding(mine ? .leading : .trailing,26)
            .frame(maxWidth:.infinity,alignment:mine ? .trailing : .leading)
    }
}

struct PetiteRoom: View {
    let desk: Desk
    @Bindable var model: PetiteClient
    @Environment(\.deskStyle) private var style
    @Environment(\.dismiss) private var dismiss
    @State private var tools: PetiteTools.Entry?
    @State private var projectTasks = false
    @State private var activity = false
    @State private var turnOptions = false
    @State private var dot = false
    @State private var picking = false
    @State private var importing = false
    @State private var photos: [PhotosPickerItem] = []
    @State private var sourceKey = ""
    @State private var loading = false
    @Environment(\.scenePhase) private var phase
    @State private var anchor: String?
    @State private var expanded: [String:PetiteExpansion] = [:]
    @State private var past = false
    @State private var atEnd = true
    @State private var unseen = false
    @FocusState private var focused: Bool

    private var watchKey: String? { phase == .active && !dot ? model.key : nil }
    private var subtitle: String {
        let thread = model.selectedThread
        return [model.pc?.name,model.current?.name,thread?.provider,thread?.model,thread?.effort]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator:" · ")
    }
    private var followingKey: String? { atEnd && !past && !loading ? watchKey : nil }
    private var maySend: Bool {
        let message = (model.drafts[model.key] ?? "").trimmingCharacters(in:.whitespacesAndNewlines)
        return model.pc?.online == true && model.current != nil && !model.requesting && !importing &&
            (!message.isEmpty || !(model.turn.attachments ?? []).isEmpty)
    }
    var body: some View {
        NavigationStack {
            VStack(spacing:0) {
                HStack {
                    Image(systemName:"circle.fill").font(.system(size:7)).foregroundStyle(model.pc?.online == true ? style.good : style.muted)
                    Text(verbatim:subtitle)
                        .font(.caption).foregroundStyle(style.muted).lineLimit(1)
                }.padding(.vertical,6)
                feed
                if let issue = model.issue {
                    Button { model.issue = nil } label: {
                        Label(issue,systemImage:"xmark.circle").font(.footnote).foregroundStyle(.red).lineLimit(4)
                    }.padding(.horizontal)
                }
                if model.pc?.online != true { Text("原机已离线，可查看云端历史。").font(.caption).foregroundStyle(style.muted) }
                composer
            }
            .background(style.background.ignoresSafeArea())
            .navigationTitle(model.selectedThread?.title ?? "新会话")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("完成") { dismiss() } }
                ToolbarItemGroup(placement:.topBarTrailing) {
                    if let padot = desk.padot {
                        Button {
                            padot.suiteContext = model.context
                            dot = true
                        } label: { Image(systemName:"sparkles").accessibilityLabel("PaDot") }
                    }
                    roomMenu
                }
            }
            .navigationDestination(isPresented:$dot) {
                if let padot = desk.padot { PaDotRoom(model:padot,suite:model) }
            }
            .sheet(item:$tools) { entry in PetiteTools(model:model,api:desk.api,entry:entry) }
            .sheet(isPresented:$projectTasks) { PetiteActivity(api:desk.api,model:model,project:model.project) }
            .sheet(isPresented:$activity) { PetiteActivity(api:desk.api,model:model) }
            .sheet(isPresented:$turnOptions) { PetiteTools(model:model,api:desk.api,configure:true) }
            .task(id:model.key) { await loadHistory() }
            .task(id:watchKey) {
                guard watchKey != nil else { return }
                await model.watchReplies(desk.api)
            }
            .onChange(of:followingKey,initial:true) { _,key in model.viewing = key }
            .onDisappear { if model.viewing == model.key { model.viewing = nil } }
        }
    }
    private var roomMenu: some View {
        Menu {
            Button("新会话",systemImage:"square.and.pencil") {
                model.choose(model.computer,model.project)
            }.disabled(model.requesting || importing || model.session.isEmpty)
            if let project = model.current, !project.sessions.isEmpty {
                Menu("切换会话",systemImage:"bubble.left.and.bubble.right") {
                    ForEach(project.sessions) { session in
                        Button {
                            if model.session != session.id { model.choose(model.computer,project.id,session.id) }
                        } label: {
                            Label(session.title.isEmpty ? "未命名会话" : session.title,
                                  systemImage:session.id == model.session ? "checkmark" : (session.pinned == true ? "pin" : "bubble.left"))
                        }
                    }
                }.disabled(model.requesting || importing)
            }
            Button("项目任务",systemImage:"checklist") { projectTasks = true }
            Button("PaDot · 任务动态",systemImage:"tray.full") { activity = true }
            if let pc = model.pc, pc.online, pc.petite_v2 == true {
                Divider()
                if pc.supports("sessions.search") { Button("搜索项目会话",systemImage:"magnifyingglass") { tools = .search } }
                if pc.supports("sessions.context"), model.selectedThread != nil {
                    Button("上下文用量",systemImage:"gauge.with.dots.needle.33percent") { tools = .usage }
                }
                if pc.supports("files.list") { Button("项目文件",systemImage:"folder") { tools = .files } }
                if pc.supports("changes.list") { Button("变更与快照",systemImage:"arrow.triangle.2.circlepath") { tools = .changes } }
                if pc.supports("notes.list") { Button("项目备忘",systemImage:"note.text") { tools = .notes } }
                if pc.supports("workbench.summary") { Button("清单、提醒与自动化",systemImage:"clock") { tools = .workbench } }
                Button("全部项目工具",systemImage:"slider.horizontal.3") { tools = .tools }
            }
        } label: { Image(systemName:"ellipsis.circle").accessibilityLabel("会话与项目工具") }
    }
    private func loadHistory() async {
        let key = model.key, rev = model.selectedThread?.history_rev
        loading = true; past = model.position[key] != nil; unseen = false; atEnd = !past
        if !model.session.isEmpty { await model.history(desk.api) }
        guard !Task.isCancelled, model.key == key else { return }
        if !past, rev != model.selectedThread?.history_rev, !model.session.isEmpty {
            await model.history(desk.api)
            guard !Task.isCancelled, model.key == key else { return }
        }
        loading = false
        if let id = model.position[key], let row = model.feedRows.first(where:{ $0.message.id == id }) {
            anchor = row.id
        } else {
            past = false; atEnd = true; anchor = "bottom"
        }
    }
    private func expansion(_ key: String) -> Binding<PetiteExpansion> {
        Binding(get:{ expanded[key] ?? PetiteExpansion() },set:{ expanded[key] = $0 })
    }
    private var feed: some View {
        let rows = model.feedRows
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing:12) {
                    if model.more {
                        Button("加载更早记录") {
                            let old = rows.first?.id, key = model.key
                            past = true; model.viewing = nil
                            Task {
                                guard key == model.key else { return }
                                await model.history(desk.api,earlier:true)
                                if key == model.key, let old { proxy.scrollTo(old,anchor:.top) }
                            }
                        }
                    }
                    if rows.isEmpty {
                        if loading { ProgressView().padding() }
                        else {
                            ContentUnavailableView(model.session.isEmpty ? "开始新会话" : "暂无已同步记录",
                                                   systemImage:"bubble.left.and.bubble.right",
                                                   description:Text("任务只在项目所属电脑运行。"))
                        }
                    }
                    ForEach(rows) { row in
                        PetiteBubble(row:row,model:model,api:desk.api,expanded:expansion(row.id)) {
                            guard row.message.id > 0, !row.provisional, !model.requesting else { return }
                            model.apiMode = false; model.turn.quote = PetiteQuote(row.message); focused = true
                        }.id(row.id)
                    }
                    ForEach(model.echoes[model.key] ?? []) { echo in
                        Text(verbatim:echo.text)
                            .padding(12)
                            .background(style.outgoing,in:RoundedRectangle(cornerRadius:style.radius))
                            .frame(maxWidth:.infinity,alignment:.trailing)
                            .id(echo.id)
                    }
                    Color.clear.frame(height:1).id("bottom")
                        .onAppear {
                            atEnd = true
                            if !past && !loading { model.position[model.key] = nil; unseen = false }
                        }
                        .onDisappear { atEnd = false }
                }.scrollTargetLayout().padding(12)
            }
            .scrollPosition(id:$anchor,anchor:.top)
            .onChange(of:anchor) { _,value in
                guard let value,!loading else { return }
                if atEnd && !past { model.position[model.key] = nil }
                else if let item = rows.first(where:{ $0.id == value }),item.message.id > 0 {
                    model.position[model.key] = item.message.id
                }
            }
            .onChange(of:rows.map(PetiteFeedChange.init)) { old,new in
                guard !loading, !old.isEmpty, !new.isEmpty, watchKey != nil else { return }
                if atEnd && !past { proxy.scrollTo("bottom",anchor:.bottom) }
                else { unseen = true }
            }
            .onChange(of:model.selectedThread?.history_rev) { before,after in
                guard let after, before != after, !model.session.isEmpty, !loading else { return }
                guard followingKey != nil else { unseen = true; return }
                let key = model.key
                Task {
                    guard followingKey == key else { return }
                    await model.history(desk.api)
                    if followingKey == key { proxy.scrollTo("bottom",anchor:.bottom) }
                }
            }
            .onChange(of:model.openJob) { _,job in
                guard job != nil else { return }
                focused = false
                if past { Task { await latest(proxy) } }
                else { withAnimation { proxy.scrollTo("bottom",anchor:.bottom) } }
            }
            .scrollDismissesKeyboard(.interactively)
            .refreshable {
                let key = model.key
                await model.refresh(desk.api)
                if key == model.key { await latest(proxy) }
            }
            .overlay(alignment:.bottomTrailing) {
                if past || unseen {
                    Button("回到最新",systemImage:"arrow.down") {
                        Task { await latest(proxy) }
                    }.buttonStyle(.bordered).padding(6)
                }
            }
        }
    }
    private func latest(_ proxy: ScrollViewProxy) async {
        let key = model.key
        past = false; unseen = false; model.position[key] = nil
        await model.history(desk.api)
        if key == model.key { proxy.scrollTo("bottom",anchor:.bottom) }
    }
    private var composer: some View {
        let key = model.key
        let draft = model.turn
        return VStack(alignment:.leading,spacing:6) {
            if !draft.empty { staged(draft) }
            if model.apiMode {
                HStack {
                    Text("本轮账号 API · 只生成建议，计入预算").font(.caption)
                    Spacer()
                    Button("切回 CLI") { model.apiMode = false }.font(.caption)
                }
            }
            HStack(alignment:.bottom,spacing:6) {
                Menu {
                    if model.pc?.petite_v2 == true && !model.apiMode {
                        Button("选择文件",systemImage:"paperclip") { sourceKey = key; picking = true }
                        Button("选择照片",systemImage:"photo") { sourceKey = key; photoPicker = true }
                        if model.pc?.supports("models.list") == true {
                            Button("本轮模型与思考强度",systemImage:"slider.horizontal.3") { turnOptions = true }
                        }
                    }
                    if model.pc?.api_inference_v1 == true {
                        Toggle("本次使用账号 API",isOn:$model.apiMode).disabled(!draft.empty)
                    }
                    Button("新会话",systemImage:"square.and.pencil") { model.choose(model.computer,model.project) }
                } label: { Image(systemName:"plus").iconButton("更多输入选项") }.disabled(model.requesting || importing)
                TextField(model.session.isEmpty ? "交给这台电脑…" : "继续原会话…",
                          text:Binding(get:{model.drafts[key] ?? ""},set:{model.drafts[key] = $0}),axis:.vertical)
                    .focused($focused).lineLimit(1...6).padding(.vertical,10)
                if model.pc?.petite_v2 == true && !model.apiMode {
                    PasteButton(supportedContentTypes:[.image],payloadAction:paste)
                        .labelStyle(.iconOnly).buttonBorderShape(.circle).disabled(model.requesting || importing)
                }
                Button { Task { await model.send(desk.api) } } label:{
                    if importing || model.requesting { ProgressView().frame(width:44,height:44) }
                    else { Image(systemName:"arrow.up.circle.fill").font(.title).iconButton("发送到项目所属电脑") }
                }.disabled(!maySend)
            }
        }.padding(8).background(style.panel,in:RoundedRectangle(cornerRadius:24))
            .overlay(RoundedRectangle(cornerRadius:24).stroke(style.lineHi)).padding(10)
            .fileImporter(isPresented:$picking,allowedContentTypes:[.data],allowsMultipleSelection:true) { result in
                do { try importFiles(result.get(),key:sourceKey) } catch { model.issue = error.localizedDescription }
            }
            .photosPicker(isPresented:$photoPicker,selection:$photos,maxSelectionCount:8,matching:.images)
            .onChange(of:photos) { _,new in
                guard !new.isEmpty else { return }
                photos = []
                let original = sourceKey
                Task { await importPhotos(new,key:original) }
            }
    }
    @State private var photoPicker = false
    private func staged(_ draft: PetiteDraft) -> some View {
        ScrollView(.horizontal,showsIndicators:false) {
            HStack {
                let options = [draft.provider,draft.model,draft.effort].compactMap{$0}.joined(separator:" · ")
                if !options.isEmpty {
                    chip(options,nil) { model.turn.resetModel() }
                }
                if let quote = draft.quote { chip("引用 · " + quote.text,nil) { model.turn.quote = nil } }
                let files = draft.attachments ?? []
                ForEach(files.indices,id:\.self) { i in
                    let preview = files[i].mime.hasPrefix("image/") ? PetitePicture.thumbnail(files[i].data,edge:128) : nil
                    chip(files[i].name,preview.map { UIImage(cgImage:$0) }) {
                        model.turn.remove(at:i)
                    }
                }
            }.padding(2)
        }.disabled(model.requesting)
    }
    private func chip(_ label: String,_ thumb: UIImage?,_ remove: @escaping () -> Void) -> some View {
        HStack {
            if let thumb { Image(uiImage:thumb).resizable().scaledToFill().frame(width:38,height:38).clipped() }
            Text(verbatim:label).font(.caption).lineLimit(1).frame(maxWidth:170)
            Button("移除",systemImage:"xmark.circle.fill",action:remove).labelStyle(.iconOnly)
        }.padding(8).background(style.cardHi,in:RoundedRectangle(cornerRadius:12))
    }
    private func importFiles(_ urls:[URL],key:String) throws {
        guard key == model.key,!model.requesting,urls.count <= 8 else { throw PaError.invalid("最多选择 8 个文件") }
        let files = try urls.map { url in
            let granted = url.startAccessingSecurityScopedResource()
            defer { if granted { url.stopAccessingSecurityScopedResource() } }
            let info = try url.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey,.contentTypeKey])
            guard info.isRegularFile == true,info.isSymbolicLink != true,(info.fileSize ?? Int.max) <= 2_000_000 else {
                throw PaError.invalid("请在项目电脑添加较大的原件。")
            }
            let handle = try FileHandle(forReadingFrom:url)
            defer { try? handle.close() }
            let data = try handle.read(upToCount:2_000_001) ?? Data()
            return PetiteUpload(name:url.lastPathComponent,mime:info.contentType?.preferredMIMEType ?? "application/octet-stream",data:data)
        }
        try model.turn.append(files)
    }
    private func importPhotos(_ items: [PhotosPickerItem],key:String) async {
        guard key == model.key,!importing,!model.requesting else { return }
        importing = true
        defer { importing = false }
        do {
            var files: [PetiteUpload] = []
            for (i,item) in items.enumerated() {
                guard let data = try await item.loadTransferable(type:Data.self) else { throw PaError.noAccess }
                guard model.key == key else { return }
                files.append(try await PetitePicture.prepare(data,index:i))
            }
            if model.key == key { try model.turn.append(files) }
        } catch { model.issue = error.localizedDescription }
    }
    private func paste(_ providers:[NSItemProvider]) {
        let key = model.key
        guard providers.count <= 8,!importing,!model.requesting else { return }
        importing = true
        Task {
            defer { importing = false }
            do {
                var files: [PetiteUpload] = []
                for (i,p) in providers.enumerated() {
                    let data: Data = try await withCheckedThrowingContinuation { c in
                        p.loadDataRepresentation(forTypeIdentifier:UTType.image.identifier) { data,error in
                            if let data { c.resume(returning:data) } else { c.resume(throwing:error ?? PaError.noAccess) }
                        }
                    }
                    guard model.key == key else { return }
                    files.append(try await PetitePicture.prepare(data,index:i))
                }
                if key == model.key { try model.turn.append(files) }
            } catch { model.issue = error.localizedDescription }
        }
    }
}
