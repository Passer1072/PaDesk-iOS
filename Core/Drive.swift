import Foundation

struct DriveStatus: Decodable {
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
        case .chat: return "聊天"
        }
    }
}

struct DrivePage: Decodable {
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
        case .scope(.chat): scopeText = "仅清理聊天附件，单独上传的文件保留。"
        case .scope(.all): scopeText = "所有云盘文件、聊天附件和未完成上传均在清理范围内。"
        case .scope(.drive): scopeText = "仅清理单独上传的文件，聊天附件保留。"
        case .scope(.uploads): scopeText = "这些未完成的上传将无法继续。"
        case .IDs: scopeText = "只清理已勾选的项目。"
        }
        let size = ByteCountFormatter.string(fromByteCount:Int64(bytes),countStyle:.file)
        return "\(scopeText)\n\n将永久删除 \(count) 项，共 \(size)（\(bytes) 字节）。删除后无法再下载，已保存的本机副本不受影响。"
    }
    var title: String {
        switch self {
        case .scope(.all): return "清空整个账号的云盘和聊天归档"
        case .scope(.uploads): return "清理所有未完成的上传"
        case .scope(.drive): return "清理全部独立云盘文件"
        case .scope(.chat): return "清理全部聊天归档"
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
    var fingerprint: Fingerprint { Fingerprint(user: owner, id: id, digest: Crypto.digest(key)) }

    static func create(owner: String) throws -> DriveKey {
        DriveKey(id: Wire.id(), owner: try Wire.checked(owner), key: Crypto.randomKey())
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
        let drive = DriveKey(id: keyID, owner: me.user_id, key: try Wire.b64(grant.key, length: 32))
        guard prior == nil || prior == drive.fingerprint else { throw PaError.mismatch }
        return drive
    }

    func seal(_ item: DriveItem) throws -> DriveEntry {
        try item.validate(id: item.id)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let clear = try encoder.encode(item)
        guard clear.count <= Wire.maxBody else { throw PaError.invalid("归档清单过长，请拆分文件夹") }
        let sealed = try Crypto.encrypt(clear, key: key, context: "drive:\(owner):\(item.id):\(id)")
        return DriveEntry(id: item.id, key_id: id, body: sealed.base64EncodedString())
    }

    func open(_ entry: DriveEntry, expected: String) throws -> DriveItem {
        guard entry.id == expected, entry.key_id == id, entry.body.utf8.count <= 8 * 1024 * 1024,
              Wire.validID(expected) else { throw PaError.mismatch }
        let plain = try Crypto.decrypt(Wire.b64(entry.body), key: key, context: "drive:\(owner):\(entry.id):\(id)")
        let item = try Wire.decode(DriveItem.self, plain)
        try item.validate(id: expected)
        return item
    }

    func publish(_ entry: DriveEntry, api: API) async throws {
        guard entry.key_id == id else { throw PaError.mismatch }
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

    /// Returns nil while another approved device still needs to issue this device's envelope.
    func resolve(prior: DriveKey.Fingerprint?) async throws -> (DriveKey, [String])? {
        var status = try await api.driveKey()
        if status.key_id == nil {
            guard prior == nil, status.envelope == nil else { throw PaError.mismatch }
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
                return (key, status.missing)
            }
        }
        if let prior, prior.id != status.key_id || prior.user != me.user_id { throw PaError.mismatch }
        guard status.envelope != nil else { return nil }
        let key = try DriveKey.unwrap(status, me: me, pins: pins, identity: identity, prior: prior)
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

