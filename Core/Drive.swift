import Foundation

struct DriveStatus: Decodable {
    var recovery: RecoveryBundle?
    struct Epoch: Decodable { let key_id, secret: String }
    var epochs: [Epoch]?
    var history_sync: Int?
    var history_public_key: String?
    struct Envelope: Decodable {
        let from, to, body: String
        let from_public_key, from_user_id: String?
    }
    let key_id: String?
    let envelope: Envelope?
    let missing: [String]
}
struct DriveGrant: Encodable { let key_id, to, body: String }
struct DriveEntry: Codable, Equatable, Identifiable { let id, key_id, body: String }

enum DriveScope: String, CaseIterable, Codable {
    case all, uploads, drive, chat
    var title: String {
        switch self {
        case .all: return "全部"
        case .uploads: return "未完成"
        case .drive: return "云盘"
        case .chat: return "聊天附件"
        }
    }
}

struct DrivePage: Decodable {
    var chat_bytes, chat_quota_bytes, file_quota_bytes, file_used_bytes: Int?
    var chat_paused: Bool?
    let user: User
    let used_bytes, reserved_bytes, quota_bytes, available_bytes: Int
    let items: [Transfer]
    let has_more: Bool
}

enum CleanupSelection {
    case scope(DriveScope), IDs(Set<String>)
    func confirmationText(count:Int,bytes:Int) -> String {
        let scopeText: String
        switch self {
        case .scope(.chat): scopeText = "仅清理聊天附件，单独上传的文件保留。聊天记录不受影响。"
        case .scope(.all): scopeText = "所有云盘文件、聊天附件和未完成上传均在清理范围内。聊天记录不受影响。"
        case .scope(.drive): scopeText = "仅清理单独上传的文件，聊天附件保留。"
        case .scope(.uploads): scopeText = "这些未完成的上传将无法继续。"
        case .IDs: scopeText = "只清理已勾选的项目。"
        }
        let size = ByteCountFormatter.string(fromByteCount:Int64(bytes),countStyle:.file)
        return "\(scopeText)\n\n将永久删除 \(count) 项，共 \(size)（\(bytes) 字节）。删除后无法再下载，已保存的本机副本不受影响。"
    }
    var title: String {
        switch self {
        case .scope(.all): return "删除全部云盘文件和聊天附件"
        case .scope(.uploads): return "清理所有未完成的上传"
        case .scope(.drive): return "清理全部独立云盘文件"
        case .scope(.chat): return "清理全部聊天附件"
        case .IDs: return "删除勾选的归档"
        }
    }
}
struct CleanupPreview: Decodable {
    let code: String
    let count, bytes, expires_at: Int
}
struct CleanupResult: Decodable {
    let ok, cleanup_pending: Bool
    let count, bytes: Int
}

struct DriveItem: Codable, Equatable, Identifiable {
    var v = 1
    let id: String
    let kind: Kind
    let attachment: Manifest

    func validate(id expected: String) throws {
        guard v == 1, id == expected, attachment.id == id, kind != .text,
              (kind == .folder) == attachment.isFolder else { throw PaError.mismatch }
        try attachment.validate()
    }
}

/// The account drive and device-to-device chat use separate encryption domains.
/// The drive secret is kept in memory only. Each active device opens its own grant on login.
struct DriveKey: Equatable {
    struct Fingerprint: Codable, Equatable { let user, id, digest: String }
    private struct Grant: Codable {
        var v = 1
        var kind = "drive-key"
        let key_id, from, to, user_id, key: String
    }
    let id, owner: String
    private let key: Data
    private var epochs = [String:Data]()
    private var latest: String?
    private(set) var supportsHistory = false
    private(set) var registeredHistoryKey: String?
    var currentID: String { latest ?? id }
    func knows(_ id: String) -> Bool { self.id == id || epochs[id] != nil }
    private func material(_ id: String) throws -> Data {
        if id == self.id { return key }
        guard let value = epochs[id] else { throw PaError.mismatch }
        return value
    }
    var fingerprint: Fingerprint { Fingerprint(user: owner, id: id, digest: Crypto.digest(key)) }
    func history(_ epoch: String? = nil) throws -> HistoryKey {
        let epoch = epoch ?? currentID
        return try HistoryKey(owner: owner, id: epoch, drive: material(epoch))
    }
    func backupLine(_ value: Data, header: BackupHeader, index: Int, decoding: Bool) throws -> Data {
        guard header.owner == owner, index >= 0 else { throw PaError.mismatch }
        let key = try material(header.key_id)
        let context = "padesk/backup/v1:\(owner):\(header.key_id):\(try Wire.checked(header.id)):\(index)"
        return try decoding ? Crypto.decrypt(value, key: key, context: context)
                            : Crypto.encrypt(value, key: key, context: context)
    }

    static func create(owner: String) throws -> DriveKey {
        DriveKey(id: Wire.id(), owner: try Wire.checked(owner), key: Crypto.randomKey())
    }

    func recovery(_ unlock: RecoveryKey) throws -> RecoveryBundle {
        try unlock.encode(key, owner: owner, id: id)
    }
    static func recover(_ bundle: RecoveryBundle, id: String, owner: String, unlock: RecoveryKey,
                        prior: Fingerprint?) throws -> DriveKey {
        let value = try DriveKey(id: id, owner: owner, key: unlock.decode(bundle, owner: owner, id: id))
        guard prior == nil || prior == value.fingerprint else { throw PaError.mismatch }
        return value
    }

    func wrap(from me: Device, to device: Device, identity: Identity) throws -> DriveGrant {
        guard me.active, device.active, me.user_id == owner, device.user_id == owner,
              me.public_key == identity.publicKey.base64EncodedString() else { throw PaError.mismatch }
        try me.validate()
        try device.validate()
        let grant = Grant(key_id: id, from: me.id, to: device.id, user_id: owner, key: key.base64EncodedString())
        return DriveGrant(key_id: id, to: device.id, body: try identity.seal(grant, peerKey: device.public_key))
    }

    static func unwrap(_ status: DriveStatus, me: Device, pins: Pins, identity: Identity,
                       prior: Fingerprint?) throws -> DriveKey {
        guard me.active, me.public_key == identity.publicKey.base64EncodedString(),
              let keyID = status.key_id, Wire.validID(keyID), let envelope = status.envelope,
              envelope.to == me.id, envelope.body.utf8.count < 4096 else { throw PaError.mismatch }
        let peer = try pins.historicalPublicKey(envelope.from, owner: me.user_id,
                                               hint: envelope.from_public_key, user: envelope.from_user_id)
        let grant = try identity.open(Grant.self, packet: envelope.body, peerKey: peer)
        guard grant.v == 1, grant.kind == "drive-key", grant.from == envelope.from,
              grant.to == me.id, grant.user_id == me.user_id, grant.key_id == keyID else { throw PaError.mismatch }
        var drive = DriveKey(id: keyID, owner: me.user_id, key: try Wire.b64(grant.key, length: 32))
        guard prior == nil || prior == drive.fingerprint else { throw PaError.mismatch }
        drive.supportsHistory = status.history_sync == 1
        drive.registeredHistoryKey = status.history_public_key
        for item in status.epochs ?? [] {
            guard !drive.knows(item.key_id) else { throw PaError.mismatch }
            drive.epochs[item.key_id] = try Crypto.epoch(owner: drive.owner, id: item.key_id, secret: item.secret, key: drive.key)
            if drive.latest == nil { drive.latest = item.key_id }
        }
        return drive
    }

    func seal(_ item: DriveItem) throws -> DriveEntry {
        try item.validate(id: item.id)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let clear = try encoder.encode(item)
        guard clear.count <= Wire.maxBody else { throw PaError.invalid("归档清单过长，请拆分文件夹") }
        let sealed = try Crypto.encrypt(clear, key: material(currentID), context: "drive:\(owner):\(item.id):\(currentID)")
        return DriveEntry(id: item.id, key_id: currentID, body: sealed.base64EncodedString())
    }

    func open(_ entry: DriveEntry, expected: String) throws -> DriveItem {
        guard entry.id == expected, knows(entry.key_id), entry.body.utf8.count <= 8 * 1024 * 1024,
              Wire.validID(expected) else { throw PaError.mismatch }
        let plain = try Crypto.decrypt(Wire.b64(entry.body), key: material(entry.key_id),
                                       context: "drive:\(owner):\(entry.id):\(entry.key_id)")
        let item = try Wire.decode(DriveItem.self, plain)
        try item.validate(id: expected)
        return item
    }

    func publish(_ entry: DriveEntry, api: API) async throws {
        guard entry.key_id == currentID else { throw PaError.mismatch }
        do { try await api.saveEntry(entry) }
        catch PaError.api(409, _) {
            let existing = try await api.driveEntry(entry.id)
            guard try open(existing, expected: entry.id) == open(entry, expected: entry.id) else { throw PaError.mismatch }
        }
    }
}

struct DriveBroker {
    let api: API
    let me: Device
    let identity: Identity
    let pins: Pins
    var unlock: RecoveryKey?

    private func ensureRecovery(_ key: DriveKey, status: DriveStatus) async throws {
        guard let unlock else { return }
        var stored = status.recovery
        if stored == nil {
            do { try await api.action("/drive/recovery", key.recovery(unlock)); return }
            catch PaError.api(409, _) { stored = try await api.driveKey().recovery }
        }
        guard let stored else { throw PaError.mismatch }
        _ = try DriveKey.recover(stored, id: key.id, owner: me.user_id, unlock: unlock, prior: key.fingerprint)
    }

    /// Returns nil while another approved device still needs to issue this device's envelope.
    func resolve(prior: DriveKey.Fingerprint?) async throws -> (DriveKey, [String])? {
        var status = try await api.driveKey()
        if status.key_id == nil {
            guard prior == nil, status.envelope == nil, status.recovery == nil else { throw PaError.mismatch }
            let candidate = try DriveKey.create(owner: me.user_id)
            var won = false
            do {
                try await api.grant(candidate.wrap(from: me, to: me, identity: identity))
                won = true
            } catch PaError.api(409, _) {
                // Another device won initialization. Discard this candidate and read the winner.
            }
            status = try await api.driveKey()
            guard status.key_id != nil, !won || status.key_id == candidate.id else { throw PaError.mismatch }
            if won {
                let key = try DriveKey.unwrap(status, me: me, pins: pins, identity: identity, prior: candidate.fingerprint)
                try await ensureRecovery(key, status: status)
                return (key, status.missing)
            }
        }
        if let prior, prior.id != status.key_id || prior.user != me.user_id { throw PaError.mismatch }
        if status.envelope == nil, let unlock, let stored = status.recovery, let id = status.key_id, me.active {
            let restored = try DriveKey.recover(stored, id: id, owner: me.user_id, unlock: unlock, prior: prior)
            let grant = try restored.wrap(from: me, to: me, identity: identity)
            do { try await api.action("/drive/recover", RecoveryBundle(key_id: id, body: grant.body)) }
            catch PaError.api(409, _) { /* A trusted sibling may have provisioned this grant concurrently. */ }
            status = try await api.driveKey()
            guard status.key_id == id else { throw PaError.mismatch }
        }
        guard status.envelope != nil else { return nil }
        let key = try DriveKey.unwrap(status, me: me, pins: pins, identity: identity, prior: prior)
        try await ensureRecovery(key, status: status)
        return (key, status.missing)
    }

    func provision(_ key: DriveKey, missing: [String], devices: [Device]) async throws {
        let ids = Set(missing)
        for peer in devices where ids.contains(peer.id) && peer.id != me.id && peer.active && peer.user_id == me.user_id {
            _ = try pins.historicalPublicKey(peer.id, owner: me.user_id, hint: peer.public_key, user: peer.user_id)
            do { try await api.grant(key.wrap(from: me, to: peer, identity: identity)) }
            catch PaError.api(409, _) { continue } // Never replace an existing envelope.
        }
    }
}

