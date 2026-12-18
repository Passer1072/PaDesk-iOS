import Foundation
import Observation

struct ChatRow: Equatable, Identifiable {
    let message: Message
    let body: Payload?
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
    private(set) var hasEarlier = false
    private(set) var rows: [ChatRow] = []
    var notice: String?
    var query = ""

    init(me: Device, peer: Device, api: API, identity: Identity, vault: LocalVault) {
        self.me = me
        self.peer = peer
        self.api = api
        self.identity = identity
        self.vault = vault
    }
    var filtered: [ChatRow] { query.isEmpty ? rows : rows.filter { $0.matches(query) } }

    func load(older: Bool = false) async {
        guard !loading, !older || (hasEarlier && oldest != nil) else { return }
        loading = true
        defer { loading = false }
        do {
            if !loaded { hidden = try await vault.load(Set<String>.self, .hidden, peer.id) ?? [] }
            let before = older ? (oldest ?? 0) : 0
            let page = try await api.messages(peer: peer.id, before: before)
            guard page.messages.count <= 40, !page.has_more || !page.messages.isEmpty,
                  page.messages.allSatisfy({ $0.seq > 0 && (before == 0 || $0.seq < before) }),
                  zip(page.messages, page.messages.dropFirst()).allSatisfy({ $0.seq < $1.seq })
            else { throw PaError.mismatch }
            try await insert(page.messages)
            if older || !loaded {
                hasEarlier = page.has_more
                if let first = page.messages.first { oldest = first.seq }
            }
            loaded = true
            notice = nil
        } catch {
            if Task.isCancelled { return }
            notice = friendly(error)
            onError?(error)
        }
    }

    func update(_ id: String, event: String) async throws {
        guard event == "message" || rows.contains(where: { $0.id == id }) else { return }
        let message = try await api.message(id)
        guard message.id == id else { throw PaError.mismatch }
        try await insert([message])
    }

    func insert(_ page: [Message]) async throws {
        guard !page.isEmpty else { return }
        let peer = self.peer, me = self.me, identity = self.identity
        let additions = try await offload {
            try page.map { message -> ChatRow in
                guard try message.peer(me.id) == peer.id, message.seq > 0 else { throw PaError.mismatch }
                let body = message.retracted ? nil : try? identity.read(message, me: me.id, peer: peer)
                return ChatRow(message: message, body: body)
            }
        }
        var table = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        for row in additions where !hidden.contains(row.id) {
            if let previous = table[row.id] {
                guard previous.message.seq == row.message.seq else { throw PaError.mismatch }
                if previous.message.retracted || (!row.message.retracted && previous.message.read_at != nil && row.message.read_at == nil) {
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
        rows.removeAll { $0.id == id }
    }

    func setVisible(_ ids: Set<String>) {
        visible = ids
        scheduleRead()
    }
    func foreground(_ flag: Bool) {
        active = flag
        if flag { scheduleRead() } else { readGeneration += 1; readTask?.cancel(); readTask = nil }
    }
    private func scheduleRead() {
        guard active, !visible.isEmpty, readTask == nil else { return }
        let generation = readGeneration
        readTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            guard let self, active, !Task.isCancelled else { return }
            defer { if generation == readGeneration { readTask = nil } }
            let ids = Array(rows.lazy.filter { row in
                self.visible.contains(row.id) && !self.seenIDs.contains(row.id) && row.body != nil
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
