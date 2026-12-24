import Foundation
import Observation

struct PetiteEcho: Identifiable, Equatable {
    let id: String
    let text: String
}

@MainActor @Observable final class PetiteClient {
    typealias Workspace = PetiteWorkspace
    var state: Workspace?
    var inbox: Workspace.Inbox?
    var apiMode = false
    var showSettings = false
    @ObservationIgnored var noticeChanged: ((TaskNoticeDelta) -> Void)?
    var computer = ""
    var project = ""
    var session = ""
    var drafts: [String:String] = [:]
    var turnDrafts: [String:PetiteDraft] = [:]
    var echoes: [String:[PetiteEcho]] = [:]
    var selectedThread: Workspace.Thread? { current?.sessions.first { $0.id == session } }
    var turn: PetiteDraft {
        get { turnDrafts[key] ?? PetiteDraft() }
        set { turnDrafts[key] = newValue.empty ? nil : newValue }
    }
    var issue: String?
    var viewing: String?
    private var refreshGeneration = 0
    var messages: [Workspace.Message] = []
    var position: [String:Int] = [:]
    var more = false
    var requesting = false
    var openJob: String?
    private var revision = 0
    private var retries: [String:(String,String)] = [:]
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
    var count: Int { inbox?.pending ?? state?.tasks.filter(\.pending).count ?? 0 }
    // One client per signed-in Home. Never use a task's position in /state as
    // its identity: two running jobs can finish in either order.
    private var replies = PetiteReplies()
    var feedRows: [PetiteReplies.Item] { replies.items }
    @ObservationIgnored private var watchGeneration = 0
    @ObservationIgnored private var followingJobs = Set<String>()
    @ObservationIgnored private var historyTicket: Int?
    @ObservationIgnored private var needsHistory = Set<String>()
    private var scope: PetiteReplies.Scope {
        .init(device:computer,project:project,session:session)
    }

    private func reconcile() {
        let jobs = (state?.tasks ?? []).reversed().filter { job in
            !job.temporary && job.device_id == computer && job.project_id == project &&
            (session.isEmpty ? job.id == openJob : job.session_id == session)
        }.sorted { ($0.created_at ?? 0) < ($1.created_at ?? 0) }
        // Do not introduce previously completed task cards into an older
        // page of history. Only retain completions we actually followed.
        let tracked = jobs.filter { !$0.finished || followingJobs.contains($0.id) || $0.id == openJob }
        followingJobs = Set(tracked.map(\.id))
        replies.sync(scope:scope,jobs:tracked,history:messages)
        let pending = Set(feedRows.compactMap { row -> String? in
            guard row.provisional, let job = row.job, job.finished else { return nil }
            return job.id
        })
        needsHistory = needsHistory.intersection(followingJobs).union(pending)
        for row in feedRows where !row.provisional && row.message.role == "assistant" {
            if row.id.hasPrefix("reply-") { needsHistory.remove(String(row.id.dropFirst(6))) }
        }
    }

    // Bind a new thread only to the exact submitted job, never the latest
    // task on this computer. Keep any draft typed while the host was busy.
    private func bindOpenedThread() {
        guard session.isEmpty, let openJob,
              let job = state?.tasks.first(where:{ $0.id == openJob && !$0.temporary &&
                  $0.device_id == computer && $0.project_id == project }),
              !job.session_id.isEmpty, current?.sessions.contains(where:{ $0.id == job.session_id }) == true
        else { return }
        let previous = key
        revision += 1
        watchGeneration += 1
        historyTicket = nil
        session = job.session_id
        if drafts[key] == nil { drafts[key] = drafts.removeValue(forKey:previous) }
        if turnDrafts[key] == nil { turnDrafts[key] = turnDrafts.removeValue(forKey:previous) }
        if retries[key] == nil { retries[key] = retries.removeValue(forKey:previous) }
    }

    // Structured children are cancelled together when the view, app phase
    // or scope changes. A slow task never holds up any other task's stream.
    func watchReplies(_ api: API) async {
        guard !Task.isCancelled else { return }
        watchGeneration += 1
        let generation = watchGeneration, watched = scope
        var started = Set<PetiteReplies.Key>()
        var attempts = [String:Int]()
        var retryAt = Date.distantPast
        await withTaskGroup(of:Void.self) { group in
            defer { group.cancelAll() }
            while !Task.isCancelled && watchGeneration == generation && scope == watched {
                if pc?.petite_v2 == true {
                    for stream in replies.watching where started.insert(stream).inserted {
                        group.addTask { [weak self] in
                            await self?.pullReplies(api,stream,generation)
                        }
                    }
                }
                // A completion can precede the history upload and its revision.
                // Retry a few times without disturbing someone reading older pages.
                if !session.isEmpty, viewing == key, historyTicket == nil, Date() >= retryAt {
                    let waiting = needsHistory.filter { attempts[$0,default:0] < 4 }
                    if !waiting.isEmpty {
                        for id in waiting { attempts[id,default:0] += 1 }
                        await history(api)
                        retryAt = Date().addingTimeInterval(1.5)
                    }
                }
                try? await Task.sleep(for:.milliseconds(350))
            }
        }
    }

    private func pullReplies(_ api: API, _ stream: PetiteReplies.Key, _ generation: Int) async {
        while !Task.isCancelled && generation == watchGeneration && replies.watching.contains(stream) {
            let after = replies.after(stream)
            var url = URLComponents()
            url.path = "/suite/timeline"
            url.queryItems = [URLQueryItem(name:"task_id",value:stream.taskID),
                              URLQueryItem(name:"after",value:String(after))]
            guard let path = url.string else { return }
            var pause = 750
            do {
                let page: PetiteTracePage = try await api.call("GET",path)
                guard !Task.isCancelled, generation == watchGeneration, stream.scope == scope,
                      replies.watching.contains(stream) else { return }
                if !page.events.isEmpty { replies.append(page.events,for:stream) }
                if replies.ended(stream) {
                    needsHistory.insert(stream.taskID)
                    return
                }
                if page.more && replies.after(stream) > after { pause = 50 }
            } catch is CancellationError { return }
            catch { pause = 3000 }
            try? await Task.sleep(for:.milliseconds(pause))
        }
    }

    func choose(_ device: String, _ proj: String = "", _ thread: String = "") {
        revision += 1
        if device != computer || proj != project || thread != session { watchGeneration += 1 }
        replies = PetiteReplies()
        followingJobs.removeAll()
        needsHistory.removeAll()
        historyTicket = nil
        apiMode = false; computer = device; project = proj; session = thread
        messages = []; more = false; issue = nil; openJob = nil
        reconcile()
    }
    func refresh(_ api: API) async {
        refreshGeneration += 1
        let ticket = refreshGeneration
        do {
            let data: Workspace = try await api.call("GET","/suite/state")
            try Task.checkCancellation()
            let feed: Workspace.Inbox = try await api.call("GET","/suite/inbox")
            try Task.checkCancellation()
            guard ticket == refreshGeneration else { return }
            // Commit the scoped state atomically. A notification permission
            // prompt or another refresh must not interleave two snapshots.
            let alerts = TaskNoticeDelta(previous:state, inbox:inbox, current:data, feed:feed)
            inbox = feed
            state = data
            if pc?.api_inference_v1 != true { apiMode = false }
            if pc == nil { choose(data.computers.first(where: \.online)?.id ?? data.computers.first?.id ?? "") }
            else if !project.isEmpty && current == nil { choose(computer) }
            bindOpenedThread()
            reconcile()
            if !alerts.empty { noticeChanged?(alerts) }
        } catch is CancellationError {} catch { if !Task.isCancelled && ticket == refreshGeneration { issue = error.localizedDescription } }
    }
    func history(_ api: API, earlier: Bool = false) async {
        guard !session.isEmpty else { return }
        revision += 1
        let version = revision
        historyTicket = version
        defer { if historyTicket == version { historyTicket = nil } }
        let recent = messages.isEmpty ? position[key] : nil
        let before = earlier ? (messages.first?.id ?? 0) : (recent.map { $0 + 24 } ?? 0)
        var url = URLComponents()
        url.path = "/suite/history"
        url.queryItems = [URLQueryItem(name:"device_id",value:computer),URLQueryItem(name:"project_id",value:project),
                          URLQueryItem(name:"session_id",value:session),URLQueryItem(name:"before",value:String(before))]
        guard let path = url.string else { return }
        do {
            let page: Workspace.History = try await api.call("GET",path)
            guard revision == version, !Task.isCancelled else { return }
            if let recent,!earlier,!page.messages.contains(where:{ $0.id == recent }) {
                position[key] = nil
                await history(api)
                return
            }
            if earlier {
                messages = page.messages + messages
                more = page.more
            } else if let first = page.messages.first, let overlap = messages.firstIndex(where:{ $0.id == first.id }) {
                messages = Array(messages.prefix(overlap)) + page.messages
                if overlap == 0 { more = page.more }
            } else {
                messages = page.messages
                more = page.more
            }
            reconcile()
        } catch { if !Task.isCancelled && revision == version { issue = error.localizedDescription } }
    }
    func send(_ api: API) async {
        struct Accepted: Decodable { let task_id: String }
        let draftKey = key, raw = drafts[draftKey,default:""].trimmingCharacters(in:.whitespacesAndNewlines)
        let draft = turn, body = raw.isEmpty ? "请查看附件" : raw
        guard !requesting, (!raw.isEmpty || !(draft.attachments ?? []).isEmpty), pc?.online == true, current != nil else { return }
        guard draft.empty || (pc?.petite_v2 == true && !apiMode) else { issue = "请选择支持附件和引用的原机 CLI。"; return }
        guard body.utf8.count <= 32000 else { issue = "请将本轮输入缩短至 32 KB 以内。"; return }
        requesting = true; issue = nil
        let echo = PetiteEcho(id:Wire.id(),text:body)
        echoes[draftKey,default:[]].append(echo)
        drafts[draftKey] = ""
        defer { requesting = false }
        let mode = apiMode && pc?.api_inference_v1 == true ? "api" : "cli"
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let fingerprint = mode + "|" + Crypto.digest(Data(body.utf8)) + "|" + Crypto.digest(try encoder.encode(draft))
            let client = retries[draftKey].flatMap { $0.0 == fingerprint ? $0.1 : nil } ?? Wire.id()
            retries[draftKey] = (fingerprint,client)
            let request = PetiteTask(client_id:client,device_id:computer,project_id:project,session_id:session,
                                     execution_mode:mode,text:body,extras:draft.empty ? nil : draft)
            let accepted: Accepted = try await api.post("/suite/tasks",request)
            retries[draftKey] = nil
            echoes[draftKey]?.removeAll { $0.id == echo.id }
            if turnDrafts[draftKey] == draft { turnDrafts[draftKey] = nil }
            if draftKey == key { apiMode = false; openJob = accepted.task_id }
            await refresh(api)
        } catch {
            echoes[draftKey]?.removeAll { $0.id == echo.id }
            if (drafts[draftKey] ?? "").isEmpty { drafts[draftKey] = raw }
            issue = error.localizedDescription
        }
    }
    func act(_ job: Workspace.Job, _ api: API, answer: String? = nil, answers: [String:String]? = nil) async {
        guard !requesting else { return }
        requesting = true; issue = nil
        defer { requesting = false }
        do {
            if let answer {
                let data = PetiteAnswer(task_id:job.id,question_id:job.question_id,text:answer,answers:answers)
                try await api.action("/suite/answer",data)
            } else { try await api.action("/suite/cancel",["task_id":job.id]) }
            await refresh(api)
        } catch { issue = error.localizedDescription }
    }
}
