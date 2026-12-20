import Foundation

struct DotAnswer {
    let body: String
    let sources: String?

    init(_ value: String) {
        // Match only the numbered trailer added by PaCore. Don't hide a heading in ordinary text.
        if let marker = value.range(of:"\n\n资料来源\n",options:.backwards), marker.lowerBound > value.startIndex {
            let tail = value[marker.upperBound...]
            if tail.first == "[", let end = tail.range(of:"] ") {
                let number = tail[tail.index(after:tail.startIndex)..<end.lowerBound]
                if !number.isEmpty && number.utf8.allSatisfy({ (48...57).contains($0) }) {
                    body = String(value[..<marker.lowerBound])
                    sources = String(tail)
                    return
                }
            }
        }
        body = value
        sources = nil
    }
}

struct DotRoomIndex {
    struct Activity: Identifiable {
        let first, last: DotMessage
        var id: String { last.task_id }
        var stamp: Int {
            if let timestamp = last.task.updated_at, timestamp > 0 { return timestamp }
            return last.created_at
        }
        var title: String {
            let title = first.role == "user" ? Self.compact(first.content) : Self.summary(first.content)
            return title.isEmpty ? "PaDot 任务" : title
        }
        var detail: String {
            let task = last.task
            let fallback = task.approval?.summary ?? (last.role == "assistant" ? last.content : "")
            return Self.summary(task.result.isEmpty ? fallback : task.result)
        }
        private static func summary(_ value: String) -> String {
            let text = String(DotAnswer(value).body.prefix(1024))
            return compact(DotMarkdown(text).summary)
        }
        private static func compact(_ s: String) -> String {
            s.prefix(120).split(whereSeparator:{ $0.isWhitespace }).joined(separator:" ")
        }
    }
    struct Group: Identifiable {
        let id: Date
        let rows: [Activity]
    }

    let activity, files: [Group]
    let latest, moments: Set<Int>
    let prompts: [String:String]

    init(_ messages: [DotMessage], calendar: Calendar = .current) {
        var tasks: [String:Activity] = [:], drafts: [String:String] = [:]
        var times = Set<Int>()
        var previous: Date?
        for message in messages {
            let id = message.task_id
            tasks[id] = Activity(first:tasks[id]?.first ?? message,last:message)
            if message.role == "user" { drafts[id] = message.content }
            let date = Date(timeIntervalSince1970:Double(message.created_at))
            let nearby = previous.map { calendar.isDate($0,inSameDayAs:date) && date.timeIntervalSince($0) < 900 }
            if nearby != true { times.insert(message.id) }
            previous = date
        }
        latest = Set(tasks.values.map { $0.last.id })
        moments = times
        prompts = drafts.filter { id,prompt in
            guard let task = tasks[id]?.last.task else { return false }
            return task.status == "failed" && (task.reference_name ?? "").isEmpty && !prompt.isEmpty
        }
        let rows = tasks.values.sorted { a,b in
            a.stamp == b.stamp ? a.last.id > b.last.id : a.stamp > b.stamp
        }
        let grouped = Dictionary(grouping:rows) { calendar.startOfDay(for:Date(timeIntervalSince1970:Double($0.stamp))) }
        activity = grouped.keys.sorted(by:>).map { Group(id:$0,rows:grouped[$0] ?? []) }
        files = activity.compactMap { group in
            let rows = group.rows.filter { !$0.last.task.artifacts.isEmpty }
            return rows.isEmpty ? nil : Group(id:group.id,rows:rows)
        }
    }
}
