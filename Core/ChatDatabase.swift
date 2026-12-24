import Foundation
import SQLite3

struct LocalPage {
    let rows: [ChatRow]
    let hasMore: Bool
    var recordBytes: [String:Int] = [:]
}
struct LocalSummary: Equatable {
    var count = 0
    var bytes = 0
    var localOnly = 0
}
struct LocalSelection {
    var ids: Set<String>?
    var peer: String?
    var since: Int?
    var until: Int?
    var kind: Kind?
    var minBytes = 0
    var query = ""
    func includes(_ row: ChatRow, bytes: Int) -> Bool {
        (ids?.contains(row.id) ?? true) && row.message.created_at >= (since ?? 0)
            && row.message.created_at < (until ?? Int.max)
            && (kind == nil || row.body?.kind == kind) && bytes >= minBytes && row.matches(query)
    }
}

/// One protected directory per origin + account + device. Only hashed identifiers and monotone
/// positions are indexed. AAD binds all three to the encrypted row. Never write plaintext to a WAL,
/// a search index, or temporary SQLite tables. Retraction tombstones outlive local cleanup.
actor ChatDatabase {
    nonisolated let file: URL
    private let owner, device: String
    private let key: Data
    private var connection: OpaquePointer?
    private(set) var generation = 0
    private var revision = 0
    private var scope: String { "padesk.chat.1/\(owner)/\(device)" }

    init(directory: URL, owner: String, device: String, key: Data) {
        file = directory.appendingPathComponent("history.sqlite3")
        self.owner = owner
        self.device = device
        self.key = key
    }
    deinit { if let connection { sqlite3_close_v2(connection) } }
    private func error(_ code: Int32) -> PaError {
        code == SQLITE_FULL ? .noSpace : .invalid("无法访问加密聊天记录")
    }
    private func open() throws -> OpaquePointer {
        if let connection { return connection }
        guard key.count == 32, Wire.validID(owner), Wire.validID(device) else { throw PaError.mismatch }
        var db: OpaquePointer?
        let status = sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        guard status == SQLITE_OK, let db else {
            if let db { sqlite3_close_v2(db) }
            throw error(status)
        }
        sqlite3_busy_timeout(db, 2000)
        let sql = """
        PRAGMA trusted_schema=OFF;
        PRAGMA temp_store=MEMORY;
        PRAGMA secure_delete=ON;
        PRAGMA journal_mode=DELETE;
        PRAGMA auto_vacuum=INCREMENTAL;
        CREATE TABLE IF NOT EXISTS chats (id TEXT PRIMARY KEY NOT NULL, peer TEXT NOT NULL,
            seq INTEGER NOT NULL UNIQUE, packet BLOB NOT NULL);
        CREATE INDEX IF NOT EXISTS thread ON chats(peer,seq);
        CREATE TABLE IF NOT EXISTS local_clears(peer TEXT PRIMARY KEY NOT NULL, through_seq INTEGER NOT NULL);
        """
        let result = sqlite3_exec(db, sql, nil, nil, nil)
        guard result == SQLITE_OK else { sqlite3_close_v2(db); throw error(result) }
        connection = db
        return db
    }

    private enum Binding { case text(String), number(Int), bytes(Data) }
    private func statement<T>(_ sql: String, _ values: [Binding] = [], _ work: (OpaquePointer) throws -> T) throws -> T {
        let db = try open()
        var handle: OpaquePointer?
        let result = sqlite3_prepare_v2(db, sql, -1, &handle, nil)
        guard result == SQLITE_OK, let handle else { throw error(result) }
        defer { sqlite3_finalize(handle) }
        let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in values.enumerated() {
            let position = Int32(index + 1)
            let rc: Int32
            switch value {
            case .text(let text): rc = sqlite3_bind_text(handle, position, text, -1, copy)
            case .number(let n): rc = sqlite3_bind_int64(handle, position, Int64(n))
            case .bytes(let bytes):
                guard bytes.count <= 16 * 1024 * 1024 else { throw PaError.invalid("单条聊天记录过大") }
                rc = bytes.withUnsafeBytes { sqlite3_bind_blob(handle, position, $0.baseAddress, Int32($0.count), copy) }
            }
            guard rc == SQLITE_OK else { throw error(rc) }
        }
        return try work(handle)
    }
    private func run(_ sql: String, _ values: [Binding] = []) throws {
        try statement(sql, values) { stmt in
            let result = sqlite3_step(stmt)
            guard result == SQLITE_DONE else { throw error(result) }
        }
    }
    private func transaction<T>(_ work: () throws -> T) throws -> T {
        try run("BEGIN IMMEDIATE")
        do {
            let value = try work()
            try Task.checkCancellation()
            try run("COMMIT")
            revision &+= 1
            return value
        } catch { try? run("ROLLBACK"); throw error }
    }
    private func tag(_ id: String, _ kind: String) throws -> String {
        Crypto.digest(key + Data("\(scope)/\(kind)/\(try Wire.checked(id))".utf8))
    }
    private func check(_ row: ChatRow) throws -> (String, String) {
        let m = row.message
        let peer = try m.peer(device)
        guard m.seq > 0, m.created_at > 0, peer != device, (row.body == nil) == m.retracted,
              m.transfer_id.map(Wire.validID) ?? true, row.originalFrom != row.originalTo,
              (m.from == peer ? row.originalFrom : row.originalTo) == peer else { throw PaError.mismatch }
        let original = Message(id: m.id, seq: m.seq, from: row.originalFrom, to: row.originalTo, body: "",
                               transfer_id: m.transfer_id, created_at: m.created_at, read_at: m.read_at, retracted: m.retracted)
        try row.body?.validate(original)
        return try (tag(m.id, "m"), tag(peer, "p"))
    }
    private func next(_ stmt: OpaquePointer) throws -> (row: ChatRow, bytes: Int)? {
        try Task.checkCancellation()
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_DONE { return nil }
        guard rc == SQLITE_ROW, let a = sqlite3_column_text(stmt, 0), let b = sqlite3_column_text(stmt, 1),
              let blob = sqlite3_column_blob(stmt, 3) else { throw error(rc) }
        let seq = Int(sqlite3_column_int64(stmt, 2)), size = Int(sqlite3_column_bytes(stmt, 3))
        guard (Wire.overhead...16 * 1024 * 1024).contains(size) else { throw PaError.mismatch }
        let id = String(cString: a), peer = String(cString: b)
        let packet = Data(bytes: blob, count: size)
        let row = try Wire.decode(ChatRow.self, Crypto.decrypt(packet, key: key, context: "\(scope)/\(id)/\(peer)/\(seq)"))
        guard row.message.seq == seq, try check(row) == (id, peer) else { throw PaError.mismatch }
        return (row, size)
    }
    func row(_ id: String) throws -> ChatRow? {
        try statement("SELECT id,peer,seq,packet FROM chats WHERE id=?", [.text(tag(id, "m"))]) { try next($0)?.row }
    }
    func page(peer: String? = nil, before: Int = 0, limit: Int = 40,
              filter: LocalSelection = LocalSelection(), query: String = "") throws -> LocalPage {
        guard (1...100).contains(limit) else { throw PaError.mismatch }
        let peer = peer ?? filter.peer
        var sql = "SELECT id,peer,seq,packet FROM chats WHERE seq<?"
        var args: [Binding] = [.number(before > 0 ? before : Int.max)]
        let boundary = try peer.map { try clearedThrough($0) } ?? 0
        if let peer { sql += " AND peer=?"; args.append(.text(try tag(peer, "p"))) }
        return try statement(sql + " ORDER BY seq DESC", args) { stmt in
            var result = [ChatRow]()
            var sizes = [String:Int]()
            while let (row, bytes) = try next(stmt) {
                if row.message.retracted && row.message.seq <= boundary { continue }
                guard filter.includes(row, bytes: bytes), row.matches(query) else { continue }
                if result.count == limit { return LocalPage(rows: result.reversed(), hasMore: true,recordBytes:sizes) }
                result.append(row)
                sizes[row.id] = bytes
            }
            return LocalPage(rows: result.reversed(), hasMore: false,recordBytes:sizes)
        }
    }
    @discardableResult private func save(_ incoming: ChatRow, preserve: Bool = false) throws -> Bool {
        let (id, peer) = try check(incoming)
        let old = try row(incoming.id), m = incoming.message
        if let old {
            guard old.message.seq == m.seq, old.message.from == m.from, old.message.to == m.to,
                  old.message.created_at == m.created_at else { throw PaError.mismatch }
            if old.message.retracted || (preserve && !m.retracted) { return false }
            guard m.retracted || old.body == incoming.body else { throw PaError.mismatch }
        }
        var metadata = m.metadata(read:old?.message.read_at)
        if !m.retracted, metadata.offer == nil, m.transfer_id == old?.message.transfer_id {
            metadata.offer = old?.message.offer
        }
        let stored = ChatRow(message:metadata,body:incoming.body,imported:incoming.imported)
        if old == stored { return false }
        let packet = try Crypto.encrypt(JSONEncoder().encode(stored), key: key, context: "\(scope)/\(id)/\(peer)/\(m.seq)")
        try run("INSERT INTO chats(id,peer,seq,packet) VALUES(?,?,?,?) ON CONFLICT(id) DO UPDATE SET packet=excluded.packet",
                [.text(id), .text(peer), .number(m.seq), .bytes(packet)])
        return true
    }
    func merge(_ rows: [ChatRow], expected: Int? = nil) throws -> [ChatRow] {
        guard expected == nil || expected == generation else { throw CancellationError() }
        return try transaction {
            var limits = [String:Int]()
            return try rows.compactMap { value -> ChatRow? in
                try Task.checkCancellation()
                let peer = try value.message.peer(device)
                if limits[peer] == nil { limits[peer] = try clearedThrough(peer) }
                guard value.message.seq > (limits[peer] ?? 0) else { return nil }
                try save(value)
                guard let saved = try row(value.id) else { throw PaError.mismatch }
                return saved
            }
        }
    }
    /// Apply receipts and withdrawal before asking the server for missing bodies.
    func reconcile(_ index: [IndexRow], expected: Int) throws -> [ChatRow] {
        guard expected == generation else { throw CancellationError() }
        return try transaction {
            try index.compactMap { item in
                let current = try row(item.id)
                if let current {
                    guard item.original(current) || (item.retracted && current.message.seq == item.seq) else {
                        throw PaError.mismatch
                    }
                    if current.message.retracted { return current }
                }
                if item.retracted {
                    try save(ChatRow(message: item.packet, body: nil))
                } else if let current {
                    try save(ChatRow(message: item.packet.metadata(read: current.message.read_at), body: current.body,
                                     imported:current.imported))
                } else { return nil }
                return try row(item.id)
            }
        }
    }

    struct Preview {
        let summary: LocalSummary
        fileprivate let revision: Int
        fileprivate let filter: LocalSelection
        fileprivate let owner, device: String
    }
    private func iterate(_ selection: LocalSelection, process: (ChatRow, Int) throws -> Void) throws {
        var sql = "SELECT id,peer,seq,packet FROM chats"
        var args: [Binding] = []
        if let peer = selection.peer { sql += " WHERE peer=?"; args.append(.text(try tag(peer, "p"))) }
        try statement(sql + " ORDER BY seq", args) { stmt in
            while let (row, size) = try next(stmt) {
                if selection.includes(row, bytes: size) { try process(row, size) }
            }
        }
    }
    func preview(_ selection: LocalSelection = LocalSelection()) throws -> Preview {
        var summary = LocalSummary()
        try iterate(selection) { row, size in
            guard !row.message.retracted else { return }
            summary.count += 1; summary.bytes += size
            if row.message.archived != true { summary.localOnly += 1 }
        }
        return Preview(summary: summary, revision: revision, filter: selection, owner: owner, device: device)
    }
    /// Local-only high water mark. Old cloud pages and peer backfills cannot undo a deliberate clear.
    func clearedThrough(_ peer: String) throws -> Int {
        try statement("SELECT COALESCE(MAX(through_seq),0) FROM local_clears WHERE peer=?",
                      [.text(tag(peer, "p"))]) { stmt in
            let rc = sqlite3_step(stmt)
            guard rc == SQLITE_ROW else { throw error(rc) }
            return Int(sqlite3_column_int64(stmt, 0))
        }
    }
    func allowCloudRestore(_ peer: String) throws {
        try transaction { try run("DELETE FROM local_clears WHERE peer=?", [.text(tag(peer, "p"))]) }
        generation &+= 1
    }
    func clear(_ preview: Preview, conversation: String? = nil) throws {
        guard preview.revision == revision, preview.owner == owner, preview.device == device else {
            throw PaError.invalid("聊天记录已变化，请重新确认")
        }
        if let conversation {
            let f = preview.filter
            guard conversation != device, f.peer == conversation, f.ids == nil, f.kind == nil,
                  f.since == nil, f.until == nil, f.minBytes == 0, f.query.isEmpty else { throw PaError.mismatch }
        }
        try transaction {
            try run("CREATE TEMP TABLE IF NOT EXISTS removals(id TEXT PRIMARY KEY NOT NULL)")
            try run("DELETE FROM removals")
            var count = 0, boundary = 0
            try iterate(preview.filter) { row, _ in
                boundary = max(boundary, row.message.seq)
                guard !row.message.retracted else { return }
                try run("INSERT INTO removals VALUES(?)", [.text(tag(row.id, "m"))])
                count += 1
            }
            guard count == preview.summary.count else { throw PaError.mismatch }
            if let conversation, boundary > 0 {
                try run("""
                    INSERT INTO local_clears(peer,through_seq) VALUES(?,?) ON CONFLICT(peer)
                    DO UPDATE SET through_seq=max(through_seq,excluded.through_seq)
                    """, [.text(tag(conversation,"p")), .number(boundary)])
            }
            try run("DELETE FROM chats WHERE id IN (SELECT id FROM removals)")
            try run("DELETE FROM removals")
        }
        generation &+= 1
        if let connection { sqlite3_exec(connection, "PRAGMA incremental_vacuum", nil, nil, nil) }
    }

    func export(to url: URL, drive: DriveKey, selection: LocalSelection = LocalSelection()) throws -> Int {
        guard owner == drive.owner else { throw PaError.mismatch }
        return try BackupStream.write(to: url, drive: drive) { append in
            try iterate(selection) { row, _ in
                try append(ChatRecord(message: row.message, payload: row.body))
            }
        }
    }

    /// A cloud cleanup changes synchronization status, never the local body or delivery state.
    func applyResults(_ results: [API.HistoryResult]) throws {
        try transaction {
            for result in results where result.owner == owner {
                guard let existing = try row(result.id), !existing.message.retracted else { continue }
                let original = existing.message
                let withdrawn = result.status == "withdrawn"
                let packet = Message(id:original.id,seq:original.seq,from:original.from,to:original.to,body:"",
                                     transfer_id:original.transfer_id,created_at:original.created_at,read_at:original.read_at,
                                     retracted:withdrawn,archived:result.status == "archived",archive_state:result.status,
                                     original_from:existing.originalFrom,original_to:existing.originalTo)
                try save(ChatRow(message:packet,body:withdrawn ? nil : existing.body,imported:existing.imported))
            }
        }
    }

    func release(_ scope: HistoryScope) throws {
        let selection = LocalSelection(ids:scope.ids.map(Set.init),peer:scope.peer,since:scope.since,until:scope.until)
        try transaction {
            try iterate(selection) { row, _ in
                if row.message.archived == true, !row.message.retracted {
                    try save(ChatRow(message:row.message.metadata(synced:false),body:row.body,imported:row.imported))
                }
            }
        }
    }

    /// Decryption, validation and encrypted inserts share one transaction. Nothing becomes visible
    /// to another reader until the authenticated count + EOF and every route have been verified.
    func restore(from url: URL, drive: DriveKey, me: Device, roster: [String: Device]) throws -> Int {
        guard owner == drive.owner, owner == me.user_id, device == me.id else { throw PaError.mismatch }
        return try transaction {
            var changes = 0
            try BackupStream.read(from: url, drive: drive) { record in
                var value = try record.project(me: me, roster: roster)
                value.imported = true
                if try save(value, preserve: true) { changes += 1 }
            }
            return changes
        }
    }
}
