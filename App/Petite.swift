import SwiftUI
import Observation
import UserNotifications

struct PetiteWorkspace: Decodable {
    struct Thread: Identifiable, Decodable { let id, title: String }
    struct Project: Identifiable, Decodable { let id, name: String; let sessions: [Thread] }
    struct Computer: Identifiable, Decodable {
        let id, name, platform: String
        let online: Bool
        let projects: [Project]
    }
    struct Job: Identifiable, Decodable {
        let id, device_id, project_id, session_id, text, status, result, question_id: String
        var pending: Bool { status == "waiting_answer" }
        var finished: Bool { ["failed","done","cancelled","expired","uncertain"].contains(status) }
    }
    struct Message: Identifiable, Decodable { let id: Int; let role, text: String }
    struct History: Decodable { let messages: [Message]; let more: Bool }
    let computers: [Computer]
    let tasks: [Job]
}

@MainActor @Observable final class PetiteClient {
    typealias Workspace = PetiteWorkspace
    var state: Workspace?
    var computer = ""
    var project = ""
    var session = ""
    var drafts: [String:String] = [:]
    var issue: String?
    var messages: [Workspace.Message] = []
    var more = false
    var requesting = false
    var openJob: String?
    private var revision = 0
    private var retries: [String:(String,String)] = [:]
    private var prior: [String:String] = [:]
    var pc: Workspace.Computer? { state?.computers.first { $0.id == computer } }
    var current: Workspace.Project? { pc?.projects.first { $0.id == project } }
    var key: String { [computer,project,session].joined(separator:" ") }
    var context: [String:String] {
        var info = ["app":"petite"]
        if !computer.isEmpty { info["device_id"] = computer }
        if !project.isEmpty { info["project_id"] = project }
        if !session.isEmpty { info["session_id"] = session }
        return info
    }
    var count: Int { state?.tasks.filter(\.pending).count ?? 0 }
    func choose(_ device: String, _ proj: String = "", _ thread: String = "") {
        revision += 1
        computer = device; project = proj; session = thread
        messages = []; more = false; issue = nil
    }
    func refresh(_ api: API) async {
        do {
            let data: Workspace = try await api.call("GET","/suite/state")
            try Task.checkCancellation()
            if !prior.isEmpty {
                for job in data.tasks where prior[job.id] != job.status && (job.pending || job.finished) {
                    if prior[job.id] == nil && job.finished { continue }
                    let center = UNUserNotificationCenter.current()
                    if await center.notificationSettings().authorizationStatus == .authorized {
                        let content = UNMutableNotificationContent()
                        content.title = "PaDot"
                        content.body = job.pending ? "有一项操作需要你决定" : "一项电脑任务已有结果"
                        try? await center.add(UNNotificationRequest(identifier:"petite-" + job.id,content:content,trigger:nil))
                    }
                }
            }
            prior = Dictionary(data.tasks.map { ($0.id,$0.status) },uniquingKeysWith:{ _,new in new })
            state = data
            if pc == nil { choose(data.computers.first(where: \.online)?.id ?? data.computers.first?.id ?? "") }
            else if !project.isEmpty && current == nil { choose(computer) }
        } catch is CancellationError {} catch { if !Task.isCancelled { issue = error.localizedDescription } }
    }
    func history(_ api: API, earlier: Bool = false) async {
        guard !session.isEmpty else { return }
        revision += 1
        let version = revision, before = earlier ? (messages.first?.id ?? 0) : 0
        var url = URLComponents()
        url.path = "/suite/history"
        url.queryItems = [URLQueryItem(name:"device_id",value:computer),URLQueryItem(name:"project_id",value:project),
                          URLQueryItem(name:"session_id",value:session),URLQueryItem(name:"before",value:String(before))]
        guard let path = url.string else { return }
        do {
            let page: Workspace.History = try await api.call("GET",path)
            guard revision == version else { return }
            messages = page.messages + (earlier ? messages : [])
            more = page.more
        } catch { if revision == version { issue = error.localizedDescription } }
    }
    func send(_ api: API) async {
        struct Accepted: Decodable { let task_id: String }
        let draftKey = key, body = drafts[draftKey,default:""].trimmingCharacters(in:.whitespacesAndNewlines)
        guard !requesting, !body.isEmpty, pc?.online == true, current != nil else { return }
        requesting = true; issue = nil
        defer { requesting = false }
        let client = retries[draftKey].flatMap { $0.0 == body ? $0.1 : nil } ?? Wire.id()
        retries[draftKey] = (body,client)
        do {
            let accepted: Accepted = try await api.post("/suite/tasks",["client_id":client,"device_id":computer,
                "project_id":project,"session_id":session,"text":body])
            retries[draftKey] = nil
            if drafts[draftKey]?.trimmingCharacters(in:.whitespacesAndNewlines) == body { drafts[draftKey] = nil }
            openJob = accepted.task_id
            await refresh(api)
        } catch { issue = error.localizedDescription }
    }
    func act(_ job: Workspace.Job, _ api: API, answer: String? = nil) async {
        guard !requesting else { return }
        requesting = true; issue = nil
        defer { requesting = false }
        do {
            var data = ["task_id":job.id]
            if let answer { data["question_id"] = job.question_id; data["text"] = answer }
            let _: ActionOK = try await api.post(answer == nil ? "/suite/cancel" : "/suite/answer",data)
            await refresh(api)
        } catch { issue = error.localizedDescription }
    }
}

struct PetiteSections: View {
    let desk: Desk
    @Bindable var model: PetiteClient
    @Environment(\.deskStyle) private var style
    var body: some View {
        Section("我的电脑") {
            if model.state == nil { ProgressView() }
            else if model.state?.computers.isEmpty == true { Text("请先在电脑上登录 PaDesk 并添加项目。") }
            ScrollView(.horizontal,showsIndicators:false) {
                HStack {
                    ForEach(model.state?.computers ?? []) { host in
                        Button {
                            model.choose(host.id)
                        } label: {
                            VStack(alignment:.leading) {
                                Label(host.name,systemImage:model.computer == host.id ? "checkmark.circle.fill" : "desktopcomputer")
                                Text(host.platform + (host.online ? " · 可接单" : " · 离线")).font(.caption)
                            }.padding(.vertical,6)
                        }.buttonStyle(.bordered).tint(host.id == model.computer ? style.accent : style.muted)
                    }
                }
            }
            if let pc = model.pc {
                if !pc.online { Text("电脑离线，可查看已同步记录。新任务不会排队。").font(.footnote) }
                if pc.projects.isEmpty { Text("请在这台电脑的 Petite 中选择本机项目。").foregroundStyle(style.muted) }
                ForEach(pc.projects) { p in
                    Button { model.choose(pc.id,p.id) } label: {
                        Label(p.name,systemImage:p.id == model.project ? "folder.fill" : "folder")
                    }.buttonStyle(.plain)
                }
            }
        }
        if let p = model.current {
            Section(p.name) {
                Button("新会话",systemImage:"square.and.pencil") { model.choose(model.computer,p.id) }
                ForEach(p.sessions) { t in
                    Button {
                        model.choose(model.computer,p.id,t.id)
                        Task { await model.history(desk.api) }
                    } label: {
                        Label(t.title.isEmpty ? "未命名会话" : t.title,systemImage:model.session == t.id ? "checkmark.bubble.fill" : "bubble.left")
                    }.buttonStyle(.plain)
                }
                if model.more { Button("更早的消息") { Task { await model.history(desk.api,earlier:true) } } }
                ForEach(model.messages) { m in
                    VStack(alignment:.leading) {
                        Text(m.role == "user" ? "我" : "Petite").font(.caption).foregroundStyle(style.muted)
                        Text(verbatim:m.text).textSelection(.enabled)
                    }
                }
                let key = model.key
                HStack {
                    TextField(model.session.isEmpty ? "交给这台电脑…" : "继续原会话…",text:Binding(get:{model.drafts[key] ?? ""},set:{model.drafts[key] = $0}),axis:.vertical)
                    Button { Task { await model.send(desk.api) } } label:{ Image(systemName:"arrow.up.circle.fill").font(.title) }
                        .accessibilityLabel("发送到项目所属电脑").buttonStyle(.borderless)
                        .disabled(model.pc?.online != true || model.requesting || model.drafts[key,default:""].isEmpty)
                }
            }
        }
        if let issue = model.issue { Text(verbatim:issue).foregroundStyle(.red) }
        Section("任务与待决策事项") {
            ForEach(model.state?.tasks.filter { $0.device_id == model.computer } ?? []) { job in
                PetiteJobRow(job:job,model:model,api:desk.api).id(job.id + job.question_id)
            }
        }
    }
}
private struct PetiteJobRow: View {
    let job: PetiteWorkspace.Job
    let model: PetiteClient
    let api: API
    @State private var response = ""
    @State private var stopping = false
    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            Text(job.text).font(.headline)
            Text(DotTask.label(job.status)).font(.caption).foregroundStyle(.secondary)
            if !job.result.isEmpty { Text(verbatim:job.result).textSelection(.enabled) }
            if job.pending {
                TextField("回复此问题",text:$response,axis:.vertical)
                HStack {
                    Button("回复") { Task { await model.act(job,api,answer:response) } }.disabled(response.isEmpty)
                    Button("允许本次") { Task { await model.act(job,api,answer:"allow") } }
                    Button("拒绝") { Task { await model.act(job,api,answer:"deny") } }
                }.buttonStyle(.bordered).disabled(model.requesting)
            } else if !job.finished {
                Button("取消任务",role:.destructive) { stopping = true }.buttonStyle(.borderless)
                    .confirmationDialog("取消这项任务？",isPresented:$stopping) {
                        Button("取消任务",role:.destructive) { Task { await model.act(job,api) } }
                    }
            }
        }
    }
}
