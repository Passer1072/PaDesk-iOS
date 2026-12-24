import Foundation

// One reducer per signed-in client. Numeric history ids remain pagination
// cursors; refs are the identities shared with a running task and SwiftUI.
struct PetiteReplies {
    typealias Message = PetiteWorkspace.Message
    typealias Job = PetiteWorkspace.Job

    struct Scope: Hashable {
        let device, project, session: String
    }
    struct Key: Hashable {
        let scope: Scope
        let taskID: String
    }
    struct Item: Identifiable {
        let id: String
        let message: Message
        let job: Job?
        let provisional: Bool
        var live: Bool { provisional && job?.finished == false }
    }
    static func isStep(_ event: PetiteTrace) -> Bool {
        !["status","reply_start","reply_delta","reasoning","think","thinking"].contains(event.kind)
    }

    private struct Tail {
        let baseline: Int
        var after = 0
        var seen = Set<Int>()
        var modern = false
        var ended = false
        var text = ""
        var steps: [PetiteTrace] = []
        var gaps: [Int:String] = [:]
        var buffered = 0
        var legacyPrompt: Int?
        var legacyReply: Int?
        var archived = false

        // Offsets count UTF-16 code units, not Characters or server event ids.
        // Compare overlapping ranges before extending the contiguous prefix.
        mutating func join(_ start: Int, _ fragment: String) {
            let overlap = text.utf16.count - start
            guard overlap >= 0, overlap < fragment.utf16.count else { return }
            if overlap == 0 { text += fragment; return }
            guard text.utf16.suffix(overlap).elementsEqual(fragment.utf16.prefix(overlap)) else { return }
            text += String(decoding:fragment.utf16.dropFirst(overlap),as:UTF16.self)
        }
        mutating func delta(_ raw: String?, _ payload: String?) {
            let limit = 4 * 1024 * 1024
            guard let raw, raw.utf8.count <= 8, let start = Int(raw), start >= 0, String(start) == raw,
                  let payload, !payload.isEmpty, start <= limit, payload.utf16.count <= limit - start else { return }
            if start > text.utf16.count {
                let existing = gaps[start] ?? ""
                guard existing.utf16.count < payload.utf16.count,
                      payload.utf16.starts(with:existing.utf16),
                      gaps.count < 512 || !existing.isEmpty else { return }
                let extra = payload.utf16.count - existing.utf16.count
                guard buffered + extra <= limit else { return }
                gaps[start] = payload
                buffered += extra
                return
            }
            join(start,payload)
            while let offset = gaps.keys.min(), offset <= text.utf16.count,
                  let fragment = gaps.removeValue(forKey:offset) {
                buffered -= fragment.utf16.count
                join(offset,fragment)
            }
        }
        mutating func receive(_ events: [PetiteTrace]) -> Bool {
            guard !archived, !ended else { return false }
            let last = text.utf16.count
            var added = false
            for event in events {
                guard let id = event.id, id > 0, seen.insert(id).inserted else { continue }
                after = max(after,id)
                switch event.kind {
                case "reply_start": modern = true
                case "reply_delta":
                    modern = true
                    delta(event.title,event.text)
                default:
                    if PetiteReplies.isStep(event) { steps.append(event); added = true }
                }
                if ["done","cancelled","failed","expired","uncertain"].contains(event.status ?? "") { ended = true }
            }
            if added {
                steps.sort { ($0.id ?? 0) < ($1.id ?? 0) }
                if steps.count > 160 { steps.removeFirst(steps.count - 160) }
            }
            return added || ended || last != text.utf16.count
        }
        mutating func archive(_ message: Message) {
            archived = true
            seen.removeAll()
            gaps.removeAll()
            buffered = 0
            text = ""
            if message.trace?.contains(where:PetiteReplies.isStep) == true { steps.removeAll() }
        }
    }

    private var scope: Scope?
    private var tails: [Key:Tail] = [:]
    private var jobs: [Job] = []
    private var history: [Message] = []
    private var rawIDs: [Int] = []
    private(set) var items: [Item] = []
    var watching: [Key] {
        guard let scope else { return [] }
        return jobs.compactMap { job in
            let key = Key(scope:scope,taskID:job.id)
            guard !job.finished, let tail = tails[key], !tail.ended, !tail.archived else { return nil }
            return key
        }
    }
    func after(_ key: Key) -> Int { tails[key]?.after ?? 0 }
    func ended(_ key: Key) -> Bool { tails[key]?.ended == true }

    @discardableResult
    mutating func append(_ events: [PetiteTrace], for key: Key) -> Bool {
        guard key.scope == scope, jobs.contains(where:{ $0.id == key.taskID && !$0.finished }),
              tails[key]?.receive(events) == true else { return false }
        rebuild()
        return true
    }

    mutating func sync(scope next: Scope, jobs source: [Job], history rows: [Message]) {
        let previous = scope
        scope = next
        var ids = Set<String>()
        jobs = source.filter { job in
            job.device_id == next.device && job.project_id == next.project &&
                (next.session.isEmpty || job.session_id == next.session) && ids.insert(job.id).inserted
        }
        // The first turn may be sent before the host assigns a thread. Carry
        // only that exact task to its real session, never to a sibling project.
        var retained: [Key:Tail] = [:]
        let baseline = rows.last?.id ?? 0
        for job in jobs {
            let key = Key(scope:next,taskID:job.id)
            if let tail = tails[key] { retained[key] = tail }
            else if let previous, previous.session.isEmpty, !next.session.isEmpty,
                    previous.device == next.device, previous.project == next.project,
                    let prior = tails[Key(scope:previous,taskID:job.id)] {
                retained[key] = prior
            } else if !job.finished { retained[key] = Tail(baseline:baseline) }
        }
        tails = retained
        // Archived records are immutable. Never rebuild a large multipart
        // response on each progress tick or unchanged state poll.
        if previous != next || !rows.elementsEqual(rawIDs,by:{ $0.id == $1 }) {
            rawIDs = rows.map(\.id)
            history = Self.joinParts(rows)
        }
        rebuild()
    }

    private static func replacing(_ row: Message, text: String, steps: [PetiteTrace]?) -> Message {
        Message(id:row.id,role:row.role,text:text,ref:row.ref,created_at:row.created_at,
                quote:row.quote,attachments:row.attachments,trace:steps)
    }
    // Keep the raw page intact. If pagination starts mid-reply, never attach
    // an orphan continuation to an unrelated record.
    static func joinParts(_ rows: [Message]) -> [Message] {
        var output: [Message] = []
        var next = 1
        var ids = Set<Int>()
        for row in rows {
            guard row.id <= 0 || ids.insert(row.id).inserted else { continue }
            if let head = output.last, head.role == "assistant", row.role == "assistant",
               let ref = head.ref, ref.hasPrefix("reply-") || ref.hasPrefix("reply."),
               let part = row.ref, part.hasPrefix(ref + "-part-") {
                let number = next == 1 && part == ref + "-part-2" ? 2 : next
                if part == ref + "-part-" + String(number) {
                    output[output.count - 1] = replacing(head,text:head.text + row.text,steps:head.trace)
                    next = number + 1
                    continue
                }
            }
            output.append(row)
            next = 1
        }
        return output
    }

    // R15 has random refs. Bind only a unique new matching user message and
    // the directly following assistant reply, never an old repeated prompt.
    private func legacyPair(_ rows: [Message], _ job: Job, _ tail: Tail) -> (Int?, Int?) {
        let candidates = rows.indices.filter { index in
            let row = rows[index]
            guard row.role == "user", row.id > tail.baseline, row.text == job.text,
                  row.ref?.hasPrefix("prompt-") != true else { return false }
            if let time = row.created_at, let sent = job.created_at, sent > 0, time < sent - 1 { return false }
            return true
        }
        guard candidates.count == 1, let first = candidates.first else { return (nil,nil) }
        let following = first + 1
        guard rows.indices.contains(following), rows[following].role == "assistant",
              rows[following].ref?.hasPrefix("reply-") != true else { return (first,nil) }
        return (first,following)
    }

    private mutating func rebuild() {
        guard let scope else { items = []; return }
        let rows = history
        var byRef: [String:Int] = [:]
        var byID: [Int:Int] = [:]
        var feed: [Item] = []
        for (index,row) in rows.enumerated() {
            byID[row.id] = index
            if let ref = row.ref { byRef[ref] = index }
            let steps = row.trace?.filter(Self.isStep)
            let message = Self.replacing(row,text:row.text,steps:steps)
            let prefix = row.role == "user" ? "prompt-" : "reply-"
            let id = row.ref.flatMap { $0.hasPrefix(prefix) ? $0 : nil } ?? "history:" + String(row.id)
            feed.append(Item(id:id,message:message,job:nil,provisional:false))
        }
        for job in jobs {
            let key = Key(scope:scope,taskID:job.id)
            let promptKey = "prompt-" + job.id, replyKey = "reply-" + job.id
            var prompt = byRef[promptKey].flatMap { rows[$0].role == "user" ? $0 : nil }
            var reply = byRef[replyKey].flatMap { rows[$0].role == "assistant" ? $0 : nil }
            if prompt == nil, reply == nil, let tail = tails[key], !tail.modern {
                prompt = tail.legacyPrompt.flatMap { byID[$0] }
                reply = tail.legacyReply.flatMap { byID[$0] }
                if reply == nil, !tail.archived, jobs.filter({ $0.text == job.text }).count == 1 {
                    (prompt,reply) = legacyPair(rows,job,tail)
                    if let prompt { tails[key]?.legacyPrompt = rows[prompt].id }
                    if let reply { tails[key]?.legacyReply = rows[reply].id }
                }
            }
            if let prompt {
                feed[prompt] = Item(id:promptKey,message:rows[prompt],job:nil,provisional:false)
            }
            if let reply {
                let row = feed[reply].message
                let steps = row.trace?.isEmpty == false ? row.trace : tails[key]?.steps
                let message = Self.replacing(row,text:row.text,steps:steps)
                feed[reply] = Item(id:replyKey,message:message,job:job.pending ? job : nil,provisional:false)
                if tails[key]?.archived == false { tails[key]?.archive(row) }
                continue
            }
            if tails[key]?.archived == true { continue }
            // The client supplies only followed tasks. A fast turn can finish
            // before its first poll and must remain visible until history arrives.
            if prompt == nil {
                let row = Message(id:0,role:"user",text:job.text,ref:promptKey,created_at:job.created_at,
                                  quote:job.extras?.quote,attachments:job.extras?.attachments,trace:nil)
                feed.append(Item(id:promptKey,message:row,job:nil,provisional:true))
            }
            var text = tails[key]?.text ?? ""
            if job.status == "done", job.result.hasPrefix(text),
               text.isEmpty || (!job.result.hasSuffix("…详见原机完整记录") && !job.result.hasSuffix("…内容较长，请打开完整会话。")) {
                text = job.result
            }
            let row = Message(id:0,role:"assistant",text:text,ref:replyKey,created_at:nil,
                              quote:nil,attachments:nil,trace:tails[key]?.steps)
            feed.append(Item(id:replyKey,message:row,job:job,provisional:true))
        }
        items = feed
    }
}
