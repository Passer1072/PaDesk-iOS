import SwiftUI

struct PetiteAnswerForm: View {
    let form: PetiteDecision?
    let detail: String
    let legacyApproval: Bool
    let send: (String,[String:String]?) async -> Void
    @State private var confirming = false
    @State private var busy = false
    @State private var answer = ""
    @State private var values: [String:String] = [:]
    @State private var other = Set<String>()
    @Environment(\.deskStyle) private var style
    func submit(_ text: String,_ map: [String:String]? = nil) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            await send(text,map)
        }
    }
    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            if let form, form.kind == "question" {
                ForEach(form.questions ?? []) { question in
                    questionField(question)
                }
                HStack {
                    Button("拒答") { submit("deny") }
                    Button("提交答复") {
                        guard form.validate(values) else { return }
                        let lines = (form.questions ?? []).map { q in (q.header ?? q.question) + " · " + (values[q.id] ?? "") }
                        submit(String(lines.joined(separator:"\n").prefix(1800)),values)
                    }.disabled(!form.validate(values)).buttonStyle(.borderedProminent)
                }.buttonStyle(.bordered)
            } else if form != nil || legacyApproval {
                HStack {
                    Button("拒绝") { submit("deny") }
                    if (form == nil && !detail.contains("无法远程批准")) || (form?.kind == "approval" && form?.canApprove == true) {
                        Button("允许本次") { confirming = true }
                            .buttonStyle(.borderedProminent)
                            .confirmationDialog("仅允许本次电脑操作？",isPresented:$confirming,titleVisibility:.visible) {
                                Button("确认允许") { submit("allow") }
                                Button("取消",role:.cancel) {}
                            } message: { Text(verbatim:detail) }
                    }
                }.buttonStyle(.bordered)
            } else {
                TextField("由 PaDot 转达答复",text:$answer,axis:.vertical).lineLimit(1...6)
                Button("发送答复") { submit(answer.trimmingCharacters(in:.whitespacesAndNewlines)) }
                    .buttonStyle(.bordered).disabled(answer.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
            }
        }.disabled(busy)
    }
    private func questionField(_ q: PetiteDecision.Question) -> some View {
        VStack(alignment:.leading,spacing:8) {
            if let h = q.header, !h.isEmpty { Text(verbatim:h).font(.subheadline.bold()).foregroundStyle(style.accent) }
            Text(verbatim:q.question)
            let options = q.options ?? []
            ForEach(options.indices,id:\.self) { i in
                let option = options[i]
                Button {
                    other.remove(q.id)
                    values[q.id] = option.label
                } label: {
                    HStack(alignment:.top) {
                        Image(systemName:values[q.id] == option.label && !other.contains(q.id) ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(style.accent)
                        VStack(alignment:.leading,spacing:3) {
                            Text(verbatim:option.label)
                            if let subtitle = option.description, !subtitle.isEmpty {
                                Text(verbatim:subtitle).font(.caption).foregroundStyle(style.muted)
                            }
                        }
                    }.frame(maxWidth:.infinity,minHeight:42,alignment:.leading).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            if !options.isEmpty && q.isOther == true {
                Button("其他",systemImage:other.contains(q.id) ? "checkmark.circle.fill" : "circle") {
                    if other.insert(q.id).inserted { values[q.id] = "" }
                }.buttonStyle(.borderless)
            }
            if options.isEmpty || other.contains(q.id) {
                TextField("输入答复",text:Binding(get:{ values[q.id] ?? "" },set:{ values[q.id] = $0 }),axis:.vertical)
                    .lineLimit(1...6).textFieldStyle(.roundedBorder)
            }
        }.padding(10).background(style.card,in:RoundedRectangle(cornerRadius:style.radius))
    }
}

struct PetiteAttachments: View {
    let files: [PetiteAttachment]
    @State private var image: UIImage?
    var body: some View {
        ForEach(files.indices,id:\.self) { i in
            let file = files[i]
            HStack {
                if let bytes = file.preview, let pixels = PetitePicture.thumbnail(bytes,edge:720) {
                    let thumb = UIImage(cgImage:pixels)
                    Button { image = thumb } label: {
                        Image(uiImage:thumb).resizable().scaledToFit().frame(maxWidth:108,maxHeight:100)
                            .clipShape(RoundedRectangle(cornerRadius:10))
                    }.buttonStyle(.borderless).accessibilityLabel("放大缩略图")
                } else {
                    Image(systemName:"doc").foregroundStyle(.secondary)
                }
                VStack(alignment:.leading) {
                    Text(verbatim:file.name).lineLimit(2)
                    Text(ByteCountFormatter.string(fromByteCount:file.size,countStyle:.file) + " · 原件在项目电脑")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.sheet(isPresented:Binding(get:{ image != nil && i == 0 },set:{ if !$0 { image = nil } })) {
                NavigationStack {
                    if let selected = image {
                        Image(uiImage:selected).resizable().scaledToFit().padding().navigationTitle("缩略图")
                            .navigationBarTitleDisplayMode(.inline)
                            .toolbar { ToolbarItem(placement:.confirmationAction) { Button("关闭") { image = nil } } }
                    }
                }
            }
        }
    }
}

struct PetiteStep: View {
    let step: PetiteTrace
    var expanded: Binding<Bool>? = nil
    @State private var localOpen = false
    var label: String {
        if let title = step.title, !title.isEmpty { return title }
        if let status = step.status { return DotTask.label(status) }
        return step.kind
    }
    var body: some View {
        DisclosureGroup(isExpanded:expanded ?? $localOpen) {
            if let text = step.text, !text.isEmpty {
                Text(verbatim:text).font(.system(.caption,design:.monospaced)).textSelection(.enabled)
                    .frame(maxWidth:.infinity,alignment:.leading)
            } else { Text("无附加输出").font(.caption).foregroundStyle(.secondary) }
        } label: {
            HStack {
                Text(verbatim:label).font(.subheadline)
                Spacer()
                if let stamp = step.created_at {
                    Text(Date(timeIntervalSince1970:Double(stamp)),style:.time).font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
    }
}

struct PetiteTimeline: View {
    let api: API
    let model: PetiteClient
    let id: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.deskStyle) private var style
    @Environment(\.scenePhase) private var phase
    @State private var after = 0
    @State private var events: [PetiteTrace] = []
    @State private var issue = ""
    @State private var retry = 0
    @State private var loading = true
    private func load() async {
        loading = true; issue = ""
        defer { loading = false }
        do {
            while !Task.isCancelled {
                let previous = after
                let path = "/suite/timeline?task_id=\(id)&after=\(after)"
                let page: PetiteTracePage = try await api.call("GET",path)
                try Task.checkCancellation()
                // Consume transport-only events too, so an all-delta page
                // advances the cursor without rendering raw reply fragments.
                for event in page.events.sorted(by:{ ($0.id ?? 0) < ($1.id ?? 0) }) {
                    guard let sequence = event.id, sequence > after else { continue }
                    after = sequence
                    if PetiteReplies.isStep(event) { events.append(event) }
                }
                if events.count > 400 { events.removeFirst(events.count-400) }
                if page.more && after > previous { continue }
                if model.state?.tasks.first(where:{ $0.id == id })?.finished != false { break }
                try await Task.sleep(for:.seconds(2))
            }
        } catch is CancellationError {} catch { if !Task.isCancelled { issue = error.localizedDescription } }
    }
    var body: some View {
        NavigationStack {
            List {
                ForEach(events,id:\.id) { event in PetiteStep(step:event) }
                if loading { ProgressView() }
                else if !issue.isEmpty {
                    Text(verbatim:issue).foregroundStyle(.secondary)
                    Button("重新加载") { retry += 1 }
                } else if events.isEmpty { Text("暂无进度") }
            }.page(style).navigationTitle("工作过程").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement:.confirmationAction) { Button("关闭") { dismiss() } } }
                .task(id:phase == .active ? retry : nil) {
                    if phase == .active { await load() }
                }
        }
    }
}
