import Foundation
import Observation

@Observable @MainActor
final class Cloud {
    struct Confirmation: Identifiable {
        let id = Wire.id()
        let selection: CleanupSelection
        let snapshot: CleanupPreview
        let completedUploads: Set<String>
    }
    @ObservationIgnored private let desk: Desk
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var visible: Set<String> = []
    @ObservationIgnored private var readers: [String:Task<Void,Never>] = [:]
    @ObservationIgnored private var searching = false
    private(set) var page: DrivePage?
    private(set) var rows: [Transfer] = []
    private(set) var entries: [String:DriveItem] = [:]
    private(set) var failures: [String:String] = [:]
    private(set) var busy = false
    private(set) var cleaning = false
    private(set) var scope: DriveScope = .all
    var selection: Set<String> = []
    var confirmation: Confirmation?
    var notice: String?

    init(_ desk: Desk, scope: DriveScope = .all) {
        self.desk = desk
        self.scope = scope
    }

    func open(_ scope: DriveScope) async {
        generation += 1
        self.scope = scope
        readers.values.forEach { $0.cancel() }
        readers.removeAll()
        failures.removeAll()
        entries.removeAll()
        selection.removeAll()
        rows.removeAll()
        page = nil
        busy = false
        await more()
    }

    func more() async {
        guard !busy, page?.has_more != false else { return }
        busy = true
        notice = nil
        let revision = generation
        defer { if revision == generation { busy = false } }
        do {
            let cursor = rows.last?.cursor ?? 0
            let update = try await desk.api.drive(scope, before: cursor)
            guard revision == generation else { return }
            guard update.items.count <= 40, !update.has_more || !update.items.isEmpty
            else { throw PaError.mismatch }
            var prior = cursor > 0 ? cursor : Int.max
            for file in update.items {
                guard let position = file.cursor, position > 0, position < prior, Wire.validID(file.id),
                      (0...Wire.maxArchive).contains(file.size), Wire.validID(file.from), Wire.validID(file.to),
                      file.standalone != nil, file.has_entry != nil else { throw PaError.mismatch }
                prior = position
            }
            let known = Set(rows.map(\.id))
            guard Set(update.items.map(\.id)).count == update.items.count else { throw PaError.mismatch }
            try desk.applyUsage(update)
            rows += update.items.filter { !known.contains($0.id) }
            page = update
            visible.formIntersection(rows.map(\.id))
            pump()
        } catch {
            if revision != generation || Task.isCancelled { return }
            notice = friendly(error)
            desk.handle(error, visible: false)
        }
    }

    func show(_ id: String, active: Bool) {
        if active { visible.insert(id); pump() }
        else {
            visible.remove(id)
            if !searching { readers[id]?.cancel() }
        }
    }

    func retry(_ id: String) { failures[id] = nil; pump() }

    // A filter can hide rows before their appearance callbacks run. Only an
    // explicit search should read metadata for offscreen, already loaded rows.
    // It never fetches another page, starts a download, or marks a chat read.
    func searchLoaded(_ enabled: Bool) {
        searching = enabled
        if enabled { pump() }
        else {
            for (id, reader) in readers where !visible.contains(id) { reader.cancel() }
        }
    }
    var hasPendingMetadata: Bool {
        desk.driveKey != nil && rows.contains {
            $0.has_entry == true && entries[$0.id] == nil && failures[$0.id] == nil
        }
    }

    /// Metadata is decrypted only on demand, with no speculative crawl of the user's archive.
    func pump() {
        guard let key = desk.driveKey else { return }
        let revision = generation
        let api = desk.api
        for row in rows where (searching || visible.contains(row.id)) && row.has_entry == true {
            let id = row.id
            guard readers.count < 4 else { break }
            guard readers[id] == nil, entries[id] == nil, failures[id] == nil else { continue }
            readers[id] = Task { [weak self] in
                guard let self else { return }
                defer {
                    if revision == generation { readers[id] = nil; pump() }
                }
                do {
                    let sealed = try await api.driveEntry(id)
                    let item = try await offload { try key.open(sealed, expected: id) }
                    guard item.attachment.size == row.size else { throw PaError.mismatch }
                    guard revision == generation, !Task.isCancelled else { return }
                    entries[id] = item
                } catch {
                    if revision != generation || Task.isCancelled { return }
                    failures[id] = friendly(error)
                    desk.handle(error, visible: false)
                }
            }
        }
    }

    func localOrCloud(_ file: Transfer) -> DriveItem? {
        entries[file.id] ?? desk.queue.find(file.id)?.ticket.item
    }

    func download(_ file: Transfer) async throws {
        guard file.state == "committed" else { throw PaError.invalid("此文件尚未归档") }
        if let item = localOrCloud(file) {
            try await desk.queue.download(item, sender: file.from, recipient: file.to)
            return
        }
        guard file.has_entry == false, let messageID = file.message_id,
              (file.from == desk.me.id || desk.historySync.enabled), let peer = desk.peers[file.to], peer.active else {
            throw PaError.invalid("请从原发送设备读取此旧归档")
        }
        let message = try await desk.api.message(messageID, history: desk.historySync.enabled)
        let payload = try desk.historySync.context?.read(message, peer: peer)
            ?? desk.identity.read(message, me: desk.me.id, peer: peer)
        guard message.id == messageID, payload.from == file.from, payload.to == file.to,
              let attachment = payload.attachment, attachment.id == file.id
        else { throw PaError.mismatch }
        let item = DriveItem(id: file.id, kind: payload.kind, attachment: attachment)
        entries[file.id] = item
        try await desk.queue.download(item, sender: file.from, recipient: file.to)
    }

    func preview(_ selection: CleanupSelection) async {
        guard !cleaning else { return }
        cleaning = true
        confirmation = nil
        defer { cleaning = false }
        do {
            // A scoped operation covers more than the currently visible page.
            // Capture already committed uploads before requesting the preview.
            // Do not mark a newly completed or direct-only transfer afterwards.
            let completed = Set(desk.queue.jobs.compactMap { job -> String? in
                guard case .scope(let scope) = selection, job.canRemoveArchive(sender:desk.me.id)
                else { return nil }
                let standalone = job.ticket.sender == job.ticket.recipient
                return scope == .all || scope == (standalone ? .drive : .chat) ? job.id : nil
            })
            let snapshot = try await desk.api.previewCleanup(selection)
            guard snapshot.count > 0, !snapshot.code.isEmpty else { notice = "没有可清理的文件"; return }
            guard snapshot.bytes >= 0, snapshot.expires_at > Wire.now else { throw PaError.mismatch }
            confirmation = Confirmation(selection: selection, snapshot: snapshot, completedUploads:completed)
        } catch { notice = friendly(error); desk.handle(error, visible: false) }
    }
    func confirm(_ plan: Confirmation) async {
        guard !cleaning else { return }
        cleaning = true
        confirmation = nil
        defer { cleaning = false }
        do {
            let result = try await desk.api.cleanup(plan.snapshot)
            switch plan.selection {
            case .IDs(let ids):
                for id in ids { desk.queue.direct?.forget(id) }
                for job in desk.queue.jobs where ids.contains(job.id) { job.archiveRemoved = true }
            case .scope(let scope):
                // The list can be paginated. Close even in-memory senders whose
                // rows weren't loaded. This never deletes a local packet.
                if scope == .all || scope == .chat { desk.queue.direct?.forgetSent() }
                for job in desk.queue.jobs where plan.completedUploads.contains(job.id) {
                    job.archiveRemoved = true
                }
                // Include known upload reservations and downloaded copies from
                // the displayed page. Never delete any local packet.
                for row in rows where scope == .all || (scope == .uploads && row.state == "uploading")
                    || (scope == .chat && row.standalone == false) || (scope == .drive && row.standalone == true) {
                    desk.queue.direct?.forget(row.id)
                    desk.queue.find(row.id)?.archiveRemoved = true
                }
            }
            await open(scope)
            notice = result.cleanup_pending ? "归档已删除，磁盘回收中" : "已清理 \(result.count) 项"
        } catch PaError.api(409, _) {
            await open(scope)
            notice = "文件列表已变化，请重新选择和确认"
        } catch { notice = friendly(error); desk.handle(error, visible: false) }
    }
}
