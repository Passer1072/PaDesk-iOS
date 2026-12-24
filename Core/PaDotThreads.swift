import Foundation

struct DotThread: Decodable, Identifiable, Equatable {
    let id, title: String
    let archived: Bool
    let updated_at, revision: Int
    var model: String? = nil
    var effort: String? = nil
    var child_model: String? = nil
    var child_effort: String? = nil
    static let main = DotThread(id:"default",title:"默认会话",archived:false,updated_at:0,revision:1)
    static func clean(_ value: String) throws -> String {
        let text = value.trimmingCharacters(in:.whitespacesAndNewlines)
        guard (1...60).contains(text.unicodeScalars.count), text.rangeOfCharacter(from:.controlCharacters) == nil
        else { throw PaError.invalid("会话名需为 1 至 60 个字符，请勿换行") }
        return text
    }
    func validate() throws {
        guard (id == "default" && !archived) || Wire.validID(id), revision >= 1 else { throw PaError.mismatch }
        _ = try Self.clean(title)
    }
}

extension API {
    func dotThreads() async throws -> [DotThread] {
        struct List: Decodable { let threads: [DotThread] }
        let page: List = try await call("GET","/padot/threads")
        guard Set(page.threads.map(\.id)).count == page.threads.count,
              page.threads.contains(where:{ $0.id == "default" }) else { throw PaError.mismatch }
        for row in page.threads { try row.validate() }
        return page.threads
    }
    func dotCreateThread(title: String, request: String) async throws -> DotThread {
        let row: DotThread = try await post("/padot/threads",
            ["title":try DotThread.clean(title),"client_id":try Wire.checked(request)])
        try row.validate()
        guard row.id != "default", !row.archived else { throw PaError.mismatch }
        return row
    }
    func dotChangeThread(_ row: DotThread,title: String? = nil,archived: Bool? = nil) async throws -> DotThread {
        struct Change: Encodable { let revision: Int; let title: String?; let archived: Bool? }
        try row.validate()
        guard (archived != nil) != (title != nil), row.id != "default" || archived == nil else { throw PaError.mismatch }
        let change = Change(revision:row.revision,title:try title.map(DotThread.clean),archived:archived)
        let updated: DotThread = try await call("PATCH","/padot/threads/" + row.id,JSONEncoder().encode(change))
        try updated.validate()
        guard updated.id == row.id, updated.revision >= row.revision,
              archived == nil || archived == updated.archived else { throw PaError.mismatch }
        return updated
    }
    func dotConfigureThread(_ row: DotThread, model: String, effort: String, childModel: String, childEffort: String) async throws -> DotThread {
        struct Change: Encodable {
            let revision: Int
            let model, effort, child_model, child_effort: String
        }
        try row.validate()
        let change = Change(revision:row.revision,model:model,effort:effort,child_model:childModel,child_effort:childModel.isEmpty ? "" : childEffort)
        let updated: DotThread = try await call("PATCH","/padot/threads/" + row.id,JSONEncoder().encode(change))
        try updated.validate()
        guard updated.id == row.id, updated.revision >= row.revision else { throw PaError.mismatch }
        return updated
    }
}
