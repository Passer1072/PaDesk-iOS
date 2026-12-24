import Foundation
import Observation

struct ChatRow: Codable, Equatable, Identifiable {
    let message: Message
    let body: Payload?
    var imported: Bool? = nil
    var originalFrom: String { message.history?.from ?? body?.from ?? message.original_from ?? message.from }
    var originalTo: String { message.history?.to ?? body?.to ?? message.original_to ?? message.to }
    var projected: Bool { originalFrom != message.from || originalTo != message.to }
    var id: String { message.id }
    var summary: String {
        if message.retracted { return "消息已撤回" }
        return body?.preview ?? "消息校验失败"
    }
    func matches(_ query: String) -> Bool {
        query.isEmpty || summary.localizedCaseInsensitiveContains(query)
            || (body?.text.localizedCaseInsensitiveContains(query) ?? false)
            || (body?.quote?.localizedCaseInsensitiveContains(query) ?? false)
    }
    // Only offer a user-confirmed browser action for one explicit web URL.
    // Chat text, deep links and local file paths never become actions.
    var browserLink: URL? {
        guard !message.retracted, let body, body.kind == .text else { return nil }
        let text = body.text.trimmingCharacters(in:.whitespacesAndNewlines)
        guard text.utf8.count <= 8192,
              text.rangeOfCharacter(from:.whitespacesAndNewlines) == nil,
              text.rangeOfCharacter(from:.controlCharacters) == nil, !text.contains("\\"),
              let parts = URLComponents(string:text),
              parts.scheme?.lowercased() == "https" || parts.scheme?.lowercased() == "http",
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil else { return nil }
        return parts.url
    }
}

struct LocalText: Codable, Identifiable {
    let wire: API.Outbound
    let created: Int
    var id: String { wire.id }
}

/// One open target. Compact conversation refreshes never hydrate another thread or fetch history.
@MainActor @Observable
final class History {
    let peer: Device
    let me: Device
    @ObservationIgnored private let api: API
    @ObservationIgnored private let identity: Identity
    @ObservationIgnored private let vault: LocalVault
    @ObservationIgnored private let sync: HistorySync?
    @ObservationIgnored private var gapTask: Task<Void,Never>?
    @ObservationIgnored private var gaps = [IndexRow]()
    @ObservationIgnored private var refreshPending = false
    @ObservationIgnored private var hidden: Set<String> = []
    @ObservationIgnored private var oldest: Int?
    @ObservationIgnored private var visible: Set<String> = []
    @ObservationIgnored private var seenIDs: Set<String> = []
    @ObservationIgnored private var readTask: Task<Void, Never>?
    @ObservationIgnored private var readGeneration = 0
    @ObservationIgnored private var active = false
    @ObservationIgnored var onError: ((Error) -> Void)?
    private(set) var loading = false
    private(set) var loaded = false
    private(set) var locallyCleared = false
    private(set) var hasEarlier = false
    private(set) var rows: [ChatRow] = []
    var notice: String?
    var query = ""

    init(me: Device, peer: Device, api: API, identity: Identity, vault: LocalVault, sync: HistorySync? = nil) {
        self.me = me
        self.peer = peer
        self.api = api
        self.identity = identity
        self.vault = vault
        self.sync = sync
    }
    var filtered: [ChatRow] { query.isEmpty ? rows : rows.filter { $0.matches(query) } }

    func load(older: Bool = false) async {
        if loading { if !older { refreshPending = true }; return }
        guard !older || (hasEarlier && oldest != nil) else { return }
        loading = true
        defer {
            loading = false
            if refreshPending {
                refreshPending = false
                Task { [weak self] in await self?.load() }
            }
        }
        do {
            if !loaded { hidden = try await vault.load(Set<String>.self, .hidden, peer.id) ?? [] }
            let before = older ? (oldest ?? 0) : 0
            let initial = !loaded
            let generation = await vault.chats.generation
            let boundary = try await vault.chats.clearedThrough(peer.id)
            locallyCleared = boundary > 0
            let local = try await vault.chats.page(peer: peer.id, before: before)
            if !local.rows.isEmpty {
                try display(local.rows)
                if older || initial {
                    hasEarlier = local.hasMore
                    oldest = local.rows.first?.message.seq
                }
                loaded = true
            }
            if sync?.enabled == true {
                let index = try await api.historyIndex(peer: peer.id, before: before)
                try index.validate(peer: peer.id, me: me.id, before: before)
                let items = index.messages.filter { $0.seq > boundary && !hidden.contains($0.id) }
                let cached = try await vault.chats.reconcile(items, expected: generation)
                try display(cached)
                let known = Set(cached.map(\.id))
                let missing = items.filter { !$0.retracted && !known.contains($0.id) }
                var needed = Dictionary(uniqueKeysWithValues: missing.filter(\.available).map { ($0.id,$0) })
                while !needed.isEmpty {
                    let page = try await api.historyFetch(needed.keys.sorted())
                    guard !page.has_more || !page.messages.isEmpty else { throw PaError.mismatch }
                    for packet in page.messages {
                        guard let item = needed.removeValue(forKey: packet.id), item.matches(packet) else {
                            throw PaError.mismatch
                        }
                    }
                    try await insert(page.messages, expected: generation)
                    if !page.has_more { break }
                }
                if initial || older || oldest == nil {
                    hasEarlier = (index.has_more && (index.messages.first?.seq ?? 0) > boundary) || local.hasMore
                    oldest = index.has_more ? index.messages.first?.seq : local.rows.first?.message.seq ?? index.messages.first?.seq
                }
                loaded = true
                notice = nil
                let gaps = missing.filter { !$0.available } + Array(needed.values)
                self.gaps = gaps.filter { !$0.available }
                if !self.gaps.isEmpty { requestMissing(self.gaps, generation: generation) }
                return
            }
            let page = try await api.messages(peer: peer.id, before: before)
            guard page.messages.count <= 40, !page.has_more || !page.messages.isEmpty,
                  page.messages.allSatisfy({ $0.seq > 0 && (before == 0 || $0.seq < before) }),
                  zip(page.messages, page.messages.dropFirst()).allSatisfy({ $0.seq < $1.seq })
            else { throw PaError.mismatch }
            try await insert(page.messages, expected: generation)
            if older || initial {
                hasEarlier = page.has_more && (page.messages.first?.seq ?? 0) > boundary
                if let first = page.messages.first { oldest = first.seq }
            }
            loaded = true
            notice = nil
        } catch {
            if Task.isCancelled || error is CancellationError { return }
            notice = friendly(error)
            onError?(error)
        }
    }

    private func requestMissing(_ items: [IndexRow], generation: Int) {
        guard active, let fill = sync?.fill else { return }
        gapTask?.cancel()
        gapTask = Task { [weak self] in
            guard let self else { return }
            do {
                let recovered = try await fill(items, peer.id)
                try Task.checkCancellation()
                guard active else { return }
                if !recovered.isEmpty {
                    let ids = Set(recovered.map(\.id))
                    gaps.removeAll { ids.contains($0.id) }
                    try display(try await vault.chats.merge(recovered, expected: generation))
                }
            } catch { if !Task.isCancelled { onError?(error) } }
        }
    }

    func retryMissing() {
        guard active, !gaps.isEmpty, !loading else { return }
        Task { [weak self] in
            guard let self, active else { return }
            requestMissing(gaps,generation:await vault.chats.generation)
        }
    }

    func refreshCached(_ ids: Set<String>) async {
        let matched = rows.map(\.id).filter(ids.contains)
        guard !matched.isEmpty else { return }
        do {
            var changed: [ChatRow] = []
            for id in matched {
                if let row = try await vault.chats.row(id) { changed.append(row) }
            }
            try Task.checkCancellation()
            try display(changed)
        } catch { if !Task.isCancelled { onError?(error) } }
    }

    func restoreCloudHistory() async {
        guard !loading && locallyCleared else { return }
        loading = true
        do {
            try await vault.chats.allowCloudRestore(peer.id)
            locallyCleared = false
            loaded = false
            loading = false
            await load()
        } catch { loading = false; notice = friendly(error) }
    }

    func searchLocal() async {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return }
        do {
            let generation = await vault.chats.generation
            let page = try await vault.chats.page(peer: peer.id, query: term)
            guard generation == (await vault.chats.generation), query.trimmingCharacters(in: .whitespacesAndNewlines) == term,
                  !Task.isCancelled else { return }
            try display(page.rows)
        } catch { if !Task.isCancelled { notice = friendly(error) } }
    }

    func update(_ id: String, event: String) async throws {
        guard event == "message" || rows.contains(where: { $0.id == id }) else { return }
        let generation = await vault.chats.generation
        let message = try await api.message(id, history: sync?.enabled == true)
        guard message.id == id else { throw PaError.mismatch }
        try await insert([message], expected: generation)
    }

    func insert(_ page: [Message], expected: Int? = nil) async throws {
        guard !page.isEmpty else { return }
        let peer = self.peer, me = self.me, identity = self.identity
        let boundary = try await vault.chats.clearedThrough(peer.id)
        let context = sync?.context ?? ChatContext(me: me, identity: identity, roster: [me.id:me, peer.id:peer], drive: nil)
        let additions = try await offload {
            try page.compactMap { message -> ChatRow? in
                guard try message.peer(me.id) == peer.id, message.seq > 0 else { throw PaError.mismatch }
                guard message.seq > boundary else { return nil }
                let body = message.retracted ? nil : try? context.read(message, peer: peer)
                return ChatRow(message: message.metadata(), body: body)
            }
        }
        let verified = additions.filter { ($0.message.retracted || $0.body != nil) && !hidden.contains($0.id) }
        if !verified.isEmpty { try display(try await vault.chats.merge(verified, expected: expected)) }
        try display(additions.filter { $0.body == nil && !$0.message.retracted })
    }
    private func display(_ additions: [ChatRow]) throws {
        var table = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        for row in additions where !hidden.contains(row.id) {
            if let previous = table[row.id] {
                guard previous.message.seq == row.message.seq else { throw PaError.mismatch }
                if previous.message.retracted || (!row.message.retracted &&
                    (row.body == nil || (previous.message.read_at != nil && row.message.read_at == nil))) {
                    continue
                }
            }
            table[row.id] = row
        }
        rows = table.values.filter { !hidden.contains($0.id) }.sorted { $0.message.seq < $1.message.seq }
        scheduleRead()
    }

    func removeLocal(_ id: String) async throws {
        _ = try Wire.checked(id)
        hidden.insert(id)
        do { try await vault.save(hidden, .hidden, peer.id) }
        catch { hidden.remove(id); throw error }
        try await vault.chats.clear(vault.chats.preview(LocalSelection(ids: [id], peer: peer.id)))
        rows.removeAll { $0.id == id }
    }

    func setVisible(_ ids: Set<String>) {
        visible = ids
        scheduleRead()
    }
    func foreground(_ flag: Bool) {
        active = flag
        if flag { scheduleRead() }
        else { readGeneration += 1; readTask?.cancel(); readTask = nil; gapTask?.cancel(); gapTask = nil }
    }
    private func scheduleRead() {
        guard active, !visible.isEmpty, readTask == nil else { return }
        let generation = readGeneration
        readTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            guard let self, active, !Task.isCancelled else { return }
            defer { if generation == readGeneration { readTask = nil } }
            let ids = Array(rows.lazy.filter { row in
                self.visible.contains(row.id) && !self.seenIDs.contains(row.id) && row.body != nil && row.imported != true
                    && row.message.to == self.me.id && row.message.read_at == nil && !row.message.retracted
            }.prefix(50).map(\.id))
            guard !ids.isEmpty else { return }
            do {
                try await api.markRead(ids)
                seenIDs.formUnion(ids)
            } catch {
                if !Task.isCancelled { onError?(error) }
            }
        }
    }
}
