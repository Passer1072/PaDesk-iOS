import Foundation
import Observation

struct ChatContext {
    let me: Device
    let identity: Identity
    let roster: [String: Device]
    let drive: DriveKey?

    func read(_ packet: Message, peer: Device) throws -> Payload {
        guard try packet.peer(me.id) == peer.id else { throw PaError.mismatch }
        if let envelope = packet.history {
            guard let drive else { throw PaError.mismatch }
            return try drive.history(envelope.key_id).open(packet, me: me, peer: peer, roster: roster)
        }
        return try identity.read(packet, me: me.id, peer: peer)
    }
}

/// Migration is independent from sending. The sole input is the server's delivered-message queue.
/// One worker, exclusive cursors and bounded pages make background suspension safe and idempotent.
@MainActor @Observable
final class HistorySync {
    private(set) var context: ChatContext?
    private(set) var running = false
    private(set) var olderPaused = false
    private(set) var paused = false
    private(set) var issue: String?
    private(set) var revision = 0
    private(set) var skipped = 0
    var enabled: Bool { context != nil }
    private let api: API
    private let store: ChatDatabase?
    @ObservationIgnored private var worker: Task<Void,Never>?
    @ObservationIgnored private var serial = 0
    @ObservationIgnored private var rerun = false
    @ObservationIgnored private var cursor = 0
    @ObservationIgnored private var repeatAt = 0
    @ObservationIgnored private var foreground = false
    @ObservationIgnored var onError: ((Error) -> Void)?
    @ObservationIgnored var onStored: ((Set<String>) async -> Void)?
    @ObservationIgnored var fill: (([IndexRow], String) async throws -> [ChatRow])?

    init(api: API, store: ChatDatabase? = nil) { self.api = api; self.store = store }

    func enable(_ next: ChatContext) async throws {
        guard let drive = next.drive, drive.supportsHistory else { lock(); return }
        if drive.currentID != context?.drive?.currentID {
            lock()
            let target = try drive.history().target
            guard drive.registeredHistoryKey == nil || drive.registeredHistoryKey == target.public_key else {
                throw PaError.mismatch
            }
            try await api.historyKey(target)
            try Task.checkCancellation()
        } else if let registered = drive.registeredHistoryKey, try registered != drive.history().target.public_key {
            lock()
            throw PaError.mismatch
        }
        let changed = context?.roster.mapValues(\.history_key_id) != next.roster.mapValues(\.history_key_id)
        context = next
        if changed || Wire.now >= repeatAt { retry() }
    }
    func lock() {
        stop()
        context = nil
        cursor = 0
        repeatAt = 0
        paused = false
        issue = nil
    }
    func setActive(_ active: Bool) {
        foreground = active
        if !active { stop() }
        else { retry() }
    }
    private func stop() {
        serial &+= 1
        worker?.cancel()
        worker = nil
        running = false
        rerun = false
    }
    func retry() {
        guard let context, let drive = context.drive, foreground else { return }
        if worker != nil { rerun = true; return }
        let current = serial
        worker = Task { [weak self] in
            guard let self else { return }
            defer {
                if current == serial {
                    worker = nil
                    running = false
                    if rerun { rerun = false; retry() }
                }
            }
            do {
                try await Task.sleep(for: .milliseconds(300))
                running = true
                let key = try drive.history()
                let continuing = cursor > 0
                repeatAt = Wire.now + 120
                skipped = 0
                issue = nil
                // Page through large histories without retaining ciphertext or blocking visible reads.
                while !Task.isCancelled {
                    let page = try await api.historyPending(before: cursor)
                    try Task.checkCancellation()
                    guard current == serial, page.messages.count <= 24, !page.has_more || !page.messages.isEmpty,
                          page.messages.allSatisfy({ $0.seq > 0 && (self.cursor == 0 || $0.seq < self.cursor) })
                    else { throw PaError.mismatch }
                    var originals: [String:ChatRow] = [:]
                    if let store {
                        for item in page.messages where item.body.isEmpty && item.delivery_expired == true {
                            originals[item.id] = try await store.row(item.id)
                        }
                    }
                    let local = originals
                    let result: ([[HistoryEntry]], Int) = try await offload {
                        var batches: [[HistoryEntry]] = [], entries = [HistoryEntry]()
                        var size = 32, rejected = 0
                        for item in page.messages {
                            try Task.checkCancellation()
                            guard let group = try? key.entries(for: item, me: context.me, identity: context.identity,
                                                              roster: context.roster,local:local[item.id]),
                                  !group.isEmpty else { rejected += 1; continue }
                            for entry in group {
                                let length = entry.body.utf8.count + 256
                                if length > 8 * 1024 * 1024 - 32 { rejected += 1; continue }
                                if size + length > 8 * 1024 * 1024 || entries.count == 48 {
                                    batches.append(entries); entries = []; size = 32
                                }
                                entries.append(entry); size += length
                            }
                        }
                        if !entries.isEmpty { batches.append(entries) }
                        return (batches, rejected)
                    }
                    skipped += result.1
                    for batch in result.0 {
                        try Task.checkCancellation()
                        let reply = try await api.historyBatch(batch)
                        try Task.checkCancellation()
                        if let results = reply.results {
                            try await store?.applyResults(results)
                            await onStored?(Set(results.filter { $0.owner == context.me.user_id }.map(\.id)))
                            skipped += results.filter { $0.status == "pending" }.count
                        } else if let store {
                            for entry in batch where entry.owner == context.me.user_id {
                                guard try await store.row(entry.id) != nil else { continue }
                                do {
                                    let packet = try await api.message(entry.id,history:true)
                                    guard packet.id == entry.id else { throw PaError.mismatch }
                                    let status = packet.retracted ? "withdrawn" : (packet.archived == true ? "archived" : "pending")
                                    try await store.applyResults([API.HistoryResult(id:entry.id,owner:entry.owner,status:status)])
                                    await onStored?([entry.id])
                                } catch PaError.api(404,_) { /* Unknown status stays unconfirmed. */ }
                            }
                        }
                        paused = reply.chat_paused
                        revision = max(revision, reply.history_revision)
                    }
                    cursor = page.has_more ? (page.messages.map(\.seq).min() ?? 0) : 0
                    olderPaused = cursor > 0
                    if cursor == 0 {
                        if continuing { rerun = true }
                        break
                    }
                    try await Task.sleep(for: .milliseconds(200))
                }
            } catch {
                guard !Task.isCancelled, current == serial else { return }
                issue = friendly(error)
                onError?(error)
            }
        }
    }
}
