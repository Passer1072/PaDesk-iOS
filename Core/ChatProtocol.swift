import Clibsodium
import Foundation

struct HistoryEnvelope: Codable, Equatable {
    let key_id, author, from, to, public_key: String
}
struct HistoryTarget: Codable, Equatable {
    let owner, key_id, public_key: String
}
struct HistoryEntry: Codable {
    let id, owner, key_id, body: String
}

/// Derived only while there is an unlocked account grant. No device key or session token is copied.
struct HistoryKey {
    let target: HistoryTarget
    private let secret: Data
    init(owner: String, id: String, drive: Data) throws {
        Crypto.start()
        guard drive.count == 32 else { throw PaError.mismatch }
        let domain = Array("padesk/history/v1:\(try Wire.checked(owner)):\(try Wire.checked(id))".utf8)
        var seed = [UInt8](repeating: 0, count: 32)
        var raw = Array(drive), pub = seed, privateKey = seed
        defer { sodium_memzero(&raw, 32); sodium_memzero(&seed, 32); sodium_memzero(&privateKey, 32) }
        guard crypto_generichash(&seed, 32, domain, UInt64(domain.count), raw, 32) == 0,
              crypto_box_seed_keypair(&pub, &privateKey, seed) == 0 else { throw PaError.mismatch }
        secret = Data(privateKey)
        target = HistoryTarget(owner: owner, key_id: id, public_key: Data(pub).base64EncodedString())
    }

    private struct Wrapper: Decodable {
        let v: Int
        let kind, owner, key_id, author: String
        let message: Payload
    }

    func open(_ packet: Message, me: Device, peer: Device, roster: [String:Device]) throws -> Payload {
        guard let h = packet.history, h.key_id == target.key_id, me.user_id == target.owner,
              me.active, peer.active, !packet.retracted, try packet.peer(me.id) == peer.id,
              let author = roster[h.author], author.public_key == h.public_key,
              h.author == h.from || (h.author == h.to && author.user_id == me.user_id)
        else { throw PaError.mismatch }
        var plain = try Crypto.unbox(packet.body, peer: Wire.b64(author.public_key, length: 32), secret: secret)
        defer { plain.resetBytes(in: 0..<plain.count) }
        let wrapped = try Wire.decode(Wrapper.self, plain)
        guard wrapped.v == 1, wrapped.kind == "chat-history", wrapped.owner == me.user_id,
              wrapped.key_id == h.key_id, wrapped.author == h.author else { throw PaError.mismatch }
        let record = ChatRecord(message: packet, payload: wrapped.message)
        let row = try record.project(me: me, roster: roster)
        guard row.message.from == packet.from, row.message.to == packet.to,
              packet.original_from == nil || packet.original_from == h.from,
              packet.original_to == nil || packet.original_to == h.to else { throw PaError.mismatch }
        return wrapped.message
    }

    func entries(for message: Message, me: Device, identity: Identity, roster: [String:Device],
                 local: ChatRow? = nil) throws -> [HistoryEntry] {
        guard me.user_id == target.owner, let peer = roster[try message.peer(me.id)], peer.active,
              let requests = message.targets, requests.count <= 2 else { throw PaError.mismatch }
        var owners = Set<String>()
        let accepted = requests.filter { item in
            guard owners.insert(item.owner).inserted else { return false }
            if item.owner == me.user_id { return item == target }
            return message.from == me.id && item.owner == peer.user_id &&
                peer.history_key_id == item.key_id && peer.history_public_key == item.public_key
        }
        guard !accepted.isEmpty else { return [] }
        return try identity.archive(message, me: me, peer: peer, targets: accepted, local:local)
    }
}

struct HistoryIndex: Decodable {
    let messages: [IndexRow]
    let has_more: Bool
    let history_revision: Int
    func validate(peer: String?, me: String, before: Int, limit: Int = 40) throws {
        var seen = Set<String>()
        guard messages.count <= limit, !has_more || !messages.isEmpty,
              zip(messages, messages.dropFirst()).allSatisfy({ $0.seq < $1.seq })
        else { throw PaError.mismatch }
        for row in messages {
            let other = try row.packet.peer(me)
            guard peer == nil || other == peer, other != me, row.seq > 0, row.created_at > 0,
                  before == 0 || row.seq < before, seen.insert(row.id).inserted,
                  row.transfer_id.map(Wire.validID) ?? true else { throw PaError.mismatch }
        }
    }
}

struct IndexRow: Codable, Identifiable, Equatable {
    let id: String
    let seq: Int
    let from, to: String
    let created_at: Int
    let transfer_id: String?
    let read_at: Int?
    let retracted, archived, available: Bool
    var original_from, original_to, archive_state: String?
    var chat_bytes: Int?
    var offer: FileOffer?
    var packet: Message {
        Message(id: id, seq: seq, from: from, to: to, body: "", transfer_id: transfer_id,
                created_at: created_at, read_at: read_at, retracted: retracted, archived: archived,
                archive_state:archive_state,original_from:original_from,original_to:original_to,offer:offer)
    }
    func matches(_ message: Message) -> Bool {
        message.id == id && message.seq == seq && message.from == from && message.to == to &&
        message.created_at == created_at && (message.retracted || message.transfer_id == transfer_id)
    }
    func original(_ row: ChatRow) -> Bool {
        matches(row.message) && (original_from == nil || original_from == row.originalFrom) &&
        (original_to == nil || original_to == row.originalTo)
    }
}

extension Message {
    /// Keep only the validated metadata in SQLite. Avoid storing a second copy of the payload or archive packet.
    func metadata(read: Int? = nil, synced: Bool? = nil) -> Message {
        Message(id: id, seq: seq, from: from, to: to, body: "", transfer_id: transfer_id,
                created_at: created_at, read_at: read_at ?? read, retracted: retracted, archived: synced ?? archived,
                archive_state:synced == false ? "cleared" : archive_state,
                original_from:history?.from ?? original_from,original_to:history?.to ?? original_to,
                offer:retracted ? nil : offer)
    }
}

/// Portable, authenticated only inside an approved data channel or a verified encrypted backup.
/// Endpoints are the ORIGINAL devices. Projection always happens after validating the nested body.
struct ChatRecord: Codable, Identifiable {
    let id: String
    let seq: Int
    let from, to: String
    let transfer_id: String?
    let created_at: Int
    let read_at: Int?
    let retracted: Bool
    let message: Payload?

    init(message m: Message, payload: Payload?) {
        id = m.id; seq = m.seq
        from = m.history?.from ?? payload?.from ?? m.original_from ?? m.from
        to = m.history?.to ?? payload?.to ?? m.original_to ?? m.to
        transfer_id = m.transfer_id; created_at = m.created_at; read_at = m.read_at
        retracted = m.retracted; message = payload
    }

    // Cross-platform backups and history P2P share one portable record.
    // A tombstone is an explicit null message. Offers and local job state
    // never grant authority after import and are intentionally not exported.
    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(seq, forKey: .seq)
        try values.encode(from, forKey: .from)
        try values.encode(to, forKey: .to)
        try values.encode(transfer_id, forKey: .transfer_id)
        try values.encode(created_at, forKey: .created_at)
        try values.encode(read_at, forKey: .read_at)
        try values.encode(retracted, forKey: .retracted)
        try values.encode(message, forKey: .message)
    }

    func project(me: Device, roster: [String:Device]) throws -> ChatRow {
        guard me.active, Wire.validID(id), seq > 0, created_at > 0, from != to,
              transfer_id.map(Wire.validID) ?? true, read_at.map({ $0 >= 0 }) ?? true,
              let sender = roster[from], let recipient = roster[to],
              sender.user_id == me.user_id || recipient.user_id == me.user_id,
              (message == nil) == retracted else { throw PaError.mismatch }
        let original = Message(id: id, seq: seq, from: from, to: to, body: "", transfer_id: transfer_id,
                               created_at: created_at, read_at: read_at, retracted: retracted)
        try message?.validate(original)
        let outgoing = from == me.id || (to != me.id && sender.user_id == me.user_id)
        guard (outgoing ? recipient : sender).active else { throw PaError.mismatch }
        let wire = Message(id: id, seq: seq, from: outgoing ? me.id : from, to: outgoing ? to : me.id, body: "",
                           transfer_id: transfer_id, created_at: created_at, read_at: read_at,
                           retracted: retracted, archived: false, original_from: from, original_to: to)
        return ChatRow(message: wire, body: message)
    }
}

struct HistoryUsage: Decodable {
    let used_bytes, quota_bytes, reserved_bytes, available_bytes: Int
    let chat_bytes, chat_count, chat_quota_bytes, chat_default_bytes, history_revision: Int
    let file_quota_bytes, file_used_bytes, chat_attachment_bytes, standalone_bytes: Int
    let chat_custom, chat_paused: Bool
}
struct HistoryPreview: Decodable {
    let code: String
    let count, bytes: Int
    let chat_quota_bytes: Int?
}
struct HistoryScope: Encodable {
    var ids: [String]?
    var peer: String?
    var since, until: Int?
}
struct BackupHeader: Codable {
    var v = 1
    var kind = "padesk-backup"
    let owner, key_id, id: String
}
