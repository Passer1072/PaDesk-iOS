import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

private struct PetiteBubble: View {
    let entry: PetiteWorkspace.Message
    let quote: () -> Void
    @Environment(\.deskStyle) private var style
    var mine: Bool { entry.role == "user" }
    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            if let citation = entry.quote {
                Text(verbatim:citation.text).lineLimit(3).font(.caption)
                    .foregroundStyle(style.muted).padding(.leading,8)
                    .overlay(alignment:.leading) { Capsule().fill(style.accent).frame(width:2) }
            }
            if let files = entry.attachments { PetiteAttachments(files:files) }
            if let steps = entry.trace,!steps.isEmpty {
                DisclosureGroup("工作过程 · \(steps.count)") {
                    ForEach(steps.indices,id:\.self) { i in PetiteStep(step:steps[i]) }
                }.font(.caption)
            }
            if entry.role == "assistant" { DotAnswerView(entry.text) }
            else { Text(verbatim:entry.text).textSelection(.enabled) }
            HStack(spacing:12) {
                if let stamp = entry.created_at {
                    Text(Date(timeIntervalSince1970:Double(stamp)),format:.dateTime.month().day().hour().minute())
                        .font(.caption2).foregroundStyle(style.muted)
                }
                Button("引用",systemImage:"arrowshape.turn.up.left",action:quote).font(.caption)
            }
        }.padding(12).foregroundStyle(style.ink)
            .background(mine ? style.outgoing : style.incoming,in:RoundedRectangle(cornerRadius:style.radius))
            .contextMenu {
                Button("复制",systemImage:"doc.on.doc") { UIPasteboard.general.string = entry.text }
                Button("引用",systemImage:"arrowshape.turn.up.left",action:quote)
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
    @State private var tools = false
    @State private var turnOptions = false
    @State private var dot = false
    @State private var picking = false
    @State private var importing = false
    @State private var photos: [PhotosPickerItem] = []
    @State private var sourceKey = ""
    @State private var loading = false
    @State private var anchor: Int?
    @State private var past = false
    @State private var atEnd = true
    @State private var unseen = false
    @FocusState private var focused: Bool

    private var jobs: [PetiteWorkspace.Job] {
        (model.state?.tasks ?? []).filter { j in
            j.device_id == model.computer && j.project_id == model.project &&
            (j.id == model.openJob || (!model.session.isEmpty && j.session_id == model.session && !j.finished))
        }
    }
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
                    Text(verbatim:[model.pc?.name,model.current?.name,model.selectedThread?.provider].compactMap{$0}.joined(separator:" · "))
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
                    if model.pc?.petite_v2 == true && model.pc?.online == true {
                        Button("项目工具",systemImage:"slider.horizontal.3") { tools = true }
                    }
                }
            }
            .navigationDestination(isPresented:$dot) {
                if let padot = desk.padot { PaDotRoom(model:padot,suite:model) }
            }
            .sheet(isPresented:$tools) { PetiteTools(model:model,api:desk.api) }
            .sheet(isPresented:$turnOptions) { PetiteTools(model:model,api:desk.api,configure:true) }
            .task(id:model.key) {
                let key = model.key
                loading = true; past = model.position[key] != nil; unseen = false; atEnd = !past
                if !model.session.isEmpty { await model.history(desk.api) }
                guard model.key == key else { return }
                loading = false
                anchor = model.position[key] ?? model.messages.last?.id
            }
            .onChange(of:model.openJob) { _,job in if job != nil { focused = false } }
            .onChange(of:jobs.first?.status) { previous,status in
                if let status, previous != status, let task = jobs.first, task.finished,
                   !task.session_id.isEmpty, !task.temporary {
                    if model.session.isEmpty { model.choose(model.computer,model.project,task.session_id) }
                    else if !past && atEnd { Task { await model.history(desk.api) } }
                    else { unseen = true }
                }
            }
        }
    }
    private var feed: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing:12) {
                    if model.more {
                        Button("加载更早记录") {
                            let old = model.messages.first?.id
                            Task {
                                past = true
                                await model.history(desk.api,earlier:true)
                                if let old { proxy.scrollTo(old,anchor:.top) }
                            }
                        }
                    }
                    if loading { ProgressView().padding() }
                    else if model.messages.isEmpty && jobs.isEmpty {
                        ContentUnavailableView(model.session.isEmpty ? "开始新会话" : "暂无已同步记录",
                                               systemImage:"bubble.left.and.bubble.right",
                                               description:Text("任务只在项目所属电脑运行。"))
                    }
                    ForEach(model.messages) { m in
                        PetiteBubble(entry:m) {
                            guard model.pc?.petite_v2 == true,!model.requesting else { return }
                            model.apiMode = false; model.turn.quote = PetiteQuote(m); focused = true
                        }.id(m.id)
                    }
                    ForEach(jobs) { job in
                        PetiteJobRow(job:job,model:model,api:desk.api)
                            .padding(12).frame(maxWidth:.infinity,alignment:.leading)
                            .background(style.card,in:RoundedRectangle(cornerRadius:style.radius))
                            .id(job.id + job.question_id)
                    }
                    Color.clear.frame(height:1).id("bottom")
                        .onAppear { atEnd = true; if !past { model.position[model.key] = nil } }
                        .onDisappear { atEnd = false }
                }.scrollTargetLayout().padding(12)
            }
            .scrollPosition(id:$anchor,anchor:.top)
            .onChange(of:anchor) { _,value in
                if let value,!loading { model.position[model.key] = atEnd && !past ? nil : value }
            }
            .onChange(of:model.selectedThread?.history_rev) { before,after in
                guard let before, let after, before != after, !model.session.isEmpty else { return }
                guard !past && atEnd && !loading else { unseen = true; return }
                let key = model.key
                Task {
                    await model.history(desk.api)
                    if key == model.key && atEnd && !past { proxy.scrollTo("bottom",anchor:.bottom) }
                }
            }
            .onChange(of:model.openJob) { _,job in
                if job != nil { withAnimation { proxy.scrollTo("bottom",anchor:.bottom) } }
            }
            .scrollDismissesKeyboard(.interactively)
            .refreshable { past = false; unseen = false; await model.refresh(desk.api); await model.history(desk.api) }
            .overlay(alignment:.bottomTrailing) {
                if past || unseen {
                    Button("回到最新",systemImage:"arrow.down") {
                        Task {
                            past = false; unseen = false
                            await model.history(desk.api)
                            proxy.scrollTo("bottom",anchor:.bottom)
                        }
                    }.buttonStyle(.bordered).padding(6)
                }
            }
        }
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
                    chip(options,nil) { model.turn.model = nil; model.turn.effort = nil; model.turn.provider = nil }
                }
                if let quote = draft.quote { chip("引用 · " + quote.text,nil) { model.turn.quote = nil } }
                let files = draft.attachments ?? []
                ForEach(files.indices,id:\.self) { i in
                    chip(files[i].name,files[i].mime.hasPrefix("image/") ? UIImage(data:files[i].data) : nil) {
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
    private func photo(_ bytes: Data,_ i: Int) throws -> PetiteUpload {
        guard let image = UIImage(data:bytes), let data = image.jpegData(compressionQuality:0.82) else { throw PaError.noAccess }
        return PetiteUpload(name:"图片-\(i+1).jpg",mime:"image/jpeg",data:data)
    }
    private func importPhotos(_ items: [PhotosPickerItem],key:String) async {
        guard key == model.key,!importing,!model.requesting else { return }
        importing = true
        defer { importing = false }
        do {
            var files: [PetiteUpload] = []
            for (i,item) in items.enumerated() {
                guard let data = try await item.loadTransferable(type:Data.self) else { throw PaError.noAccess }
                files.append(try photo(data,i))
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
                    files.append(try photo(data,i))
                }
                if key == model.key { try model.turn.append(files) }
            } catch { model.issue = error.localizedDescription }
        }
    }
}
