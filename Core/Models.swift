import Foundation

enum PaError: LocalizedError, Equatable {
    case invalid(String)
    case api(Int, String)
    case disconnected, timedOut, noAccess, noSpace, mismatch
    var errorDescription: String? {
        switch self {
        case .invalid(let message): return message
        case .api(let status, let code):
            if code == "quota_exceeded" { return "云盘空间不足，请清理后重试" }
            if code == "invalid_code" { return "验证码无效或已过期" }
            switch status {
            case 401: return "登录已失效或账号密码不正确"
            case 403: return "没有此项权限，请确认设备已批准"
            case 404: return "此内容已不存在或不可访问"
            case 409: return "存在冲突，请先刷新再试"
            case 413: return "内容过大，请分批发送"
            case 429: return "操作过于频繁，请稍后重试"
            case 507: return "归档空间不足"
            default: return "PaCore 请求失败（\(status) · \(code)）"
            }
        case .disconnected: return "连接中断，进度已保留"
        case .timedOut: return "连接超时，请重试"
        case .noAccess: return "文件不可读，请重新选择"
        case .noSpace: return "本机可用空间不足"
        case .mismatch: return "身份或内容校验失败，已停止"
        }
    }
    var permanent: Bool {
        switch self {
        case .api(let status, _): return (400..<500).contains(status) && ![408, 429].contains(status)
        case .disconnected, .timedOut: return false
        default: return true
        }
    }
}

/// All values interpolated into protocol paths pass through this validator.
enum Wire {
    static let chunk = 4_194_304
    static let overhead = 24 + 16
    static let frame = 16_384
    static let maxBody = 6 * 1024 * 1024 - 1024
    static let maxArchive = 50_000_000_000
    static func id() -> String { UUID().uuidString.lowercased() }
    static var now: Int { Int(Date().timeIntervalSince1970) }
    static func validID(_ value: String) -> Bool {
        guard value.utf8.count == 36,
              let uuid = UUID(uuidString: value), uuid.uuidString.lowercased() == value else { return false }
        return (uuid.uuid.6 & 0xf0 == 0x40) && (uuid.uuid.8 & 0xc0 == 0x80)
    }
    static func checked(_ value: String) throws -> String {
        guard validID(value) else { throw PaError.mismatch }
        return value
    }
    static func validName(_ value: String) -> Bool {
        (3...32).contains(value.utf8.count) && value.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0)
                || [45,46,95].contains($0)
        }
    }
    static func isDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) }
        catch { throw PaError.invalid("无法识别此版本的数据") }
    }
    static func b64(_ value: String, length: Int? = nil) throws -> Data {
        guard let data = Data(base64Encoded: value), length == nil || data.count == length,
              data.base64EncodedString() == value else { throw PaError.mismatch }
        return data
    }
}

struct User: Codable, Equatable, Identifiable {
    let id, username, role: String
    let quota_bytes, used_bytes: Int
    var history_sync, chat_bytes, chat_count, chat_quota_bytes, file_quota_bytes: Int?
    var chat_paused: Bool?
    var small_file_bytes: Int?
    var transfer_offers: Int?
    var padot_v1: Int?
}

struct Device: Codable, Equatable, Identifiable {
    let id, user_id, username, name, platform, public_key, status: String
    var alias: String? = nil
    let online: Bool
    let last_seen: Int
    let capabilities: [String]
    let direct_allowed: Bool?
    var direct_requested: Bool?
    var account_friend: Bool?
    var friend_last: Bool?
    var history_public_key, history_key_id: String?
    var requested: Bool { direct_requested ?? direct_allowed ?? false }
    var active: Bool { status == "active" }
    var fingerprint: String { (try? Crypto.fingerprint(public_key)) ?? "无效公钥" }
    func validate() throws {
        guard Wire.validID(id), Wire.validID(user_id), Wire.validName(username),
              ["active", "pending", "revoked"].contains(status) else { throw PaError.mismatch }
        _ = try Wire.b64(public_key, length: 32)
    }
    func canHost(for me: Device) -> Bool {
        active && me.active && id != me.id && user_id == me.user_id && platform == "windows"
            && online && capabilities.contains("remote-host-v1")
    }
}

struct Account: Codable {
    enum CodingKeys: String, CodingKey { case user,device,token,expires_at }
    let user: User
    let device: Device
    let token: String?
    let expires_at: Int
    var unlock: RecoveryKey?
    func validate(name: String, identity: Identity, prior: Device? = nil) throws {
        try device.validate()
        guard user.username.lowercased() == name.lowercased(), user.username == device.username,
              device.user_id == user.id, device.platform == "ios", device.status != "revoked",
              device.public_key == identity.publicKey.base64EncodedString(),
              prior == nil || (prior?.id == device.id && prior?.user_id == user.id),
              expires_at > Wire.now else { throw PaError.mismatch }
    }
}

struct Challenge: Decodable {
    let id, box: String
    var opaque: Int?
    var required: Bool?
}
struct Invite: Decodable, Identifiable {
    let code: String
    let expires_at: Int
    var id: String { code }
}
struct ActionOK: Decodable { let ok: Bool }
struct DevicePage: Decodable { let devices: [Device]; var history_sync: Int? }
struct Threads: Decodable {
    let conversations: [Conversation]
    let event_cursor: Int
}
struct Conversation: Decodable, Identifiable {
    let device_id: String
    let latest_id: String?
    let latest_seq, latest_at: Int
    let unread: Int
    let pinned: Bool
    var id: String { device_id }
}
struct MessagePage: Decodable {
    let messages: [Message]
    let has_more: Bool
}
struct Events: Decodable { let events: [Event]; let cursor: Int }
struct Event: Decodable {
    let seq: Int
    let type, id, peer: String
    var signal: SessionSignal?
}
struct Message: Codable, Identifiable, Equatable {
    let id: String
    let seq: Int
    let from, to, body: String
    let transfer_id: String?
    let created_at: Int
    let read_at: Int?
    let retracted: Bool
    var archived: Bool?
    var history: HistoryEnvelope?
    var targets: [HistoryTarget]?
    var archive_state, original_from, original_to: String?
    var delivery_expired: Bool?
    var offer: FileOffer?
    func peer(_ me: String) throws -> String {
        guard Wire.validID(id), from == me || to == me else { throw PaError.mismatch }
        return try Wire.checked(from == me ? to : from)
    }
}

enum Kind: String, Codable {
    case text, file, folder, image, video, voice
    var title: String {
        switch self {
        case .text: return "文字"
        case .file: return "文件"
        case .folder: return "文件夹"
        case .image: return "图片"
        case .video: return "视频"
        case .voice: return "语音"
        }
    }
    var symbol: String {
        switch self {
        case .text: return "text.bubble"
        case .file: return "doc"
        case .folder: return "folder"
        case .image: return "photo"
        case .video: return "film"
        case .voice: return "waveform"
        }
    }
    static func classify(_ url: URL) -> Kind {
        switch url.pathExtension.lowercased() {
        case "jpg","jpeg","png","webp","gif","heic","heif","tiff","dng","avif","bmp","raw": return .image
        case "mp4","mov","webm","m4v","avi","mkv","3gp": return .video
        default: return .file
        }
    }
}

struct Payload: Codable, Identifiable, Equatable {
    var v = 1
    let id, from, to: String
    let kind: Kind
    let text: String
    var reply_to, quote: String?
    var attachment: Manifest?
    var preview: String { if let file = attachment { return "[\(kind.title)] \(file.name)" }; return text }
    func validate(_ message: Message) throws {
        guard v == 1, id == message.id, from == message.from, to == message.to, !message.retracted,
              Wire.validID(id), Wire.validID(from), Wire.validID(to),
              reply_to.map(Wire.validID) ?? true, attachment?.id == message.transfer_id,
              (kind == .text) == (attachment == nil) else { throw PaError.mismatch }
        if let attachment {
            try attachment.validate()
            guard (kind == .folder) == attachment.isFolder else { throw PaError.mismatch }
        }
    }
}

struct Entry: Codable, Equatable {
    let path: String
    let size: Int
    let sha256: String
    let dir: Bool
}

struct Manifest: Codable, Identifiable, Equatable {
    let id, key, name: String
    let size: Int
    let entries: [Entry]
    // Display-only metadata. Older clients can omit it when projecting the same file.
    var thumb: String? = nil
    static func ==(a: Self, b: Self) -> Bool {
        a.id == b.id && a.key == b.key && a.name == b.name && a.size == b.size && a.entries == b.entries
    }
    var chunks: Int { size / Wire.chunk + (size % Wire.chunk == 0 ? 0 : 1) }
    var isFolder: Bool { entries.first?.dir == true || entries.count > 1 }
    func length(at index: Int) throws -> Int {
        guard (0...Wire.maxArchive).contains(size), index >= 0, index < chunks else { throw PaError.mismatch }
        return min(Wire.chunk, size - index * Wire.chunk)
    }
}

extension Manifest {
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(id: fields.decode(String.self, forKey: .id),
                      key: fields.decode(String.self, forKey: .key),
                      name: fields.decode(String.self, forKey: .name),
                      size: fields.decode(Int.self, forKey: .size),
                      entries: fields.decode([Entry].self, forKey: .entries))
        // A bad optional preview must not break authentication or receipt of the original.
        if !isFolder, Kind.classify(URL(fileURLWithPath:name)) == .image,
           let value = try? fields.decode(String.self, forKey: .thumb),
           value.utf8.count <= InlinePhoto.base64Limit, !value.isEmpty {
            thumb = value
        }
    }
}

struct Transfer: Codable, Identifiable {
    let id, from, to: String
    let size, chunk_size, chunks: Int
    let received: [Int]
    let state: String
    let created_at: Int
    let message_id: String?
    var cursor: Int?
    var has_entry, standalone: Bool?
    func validate(_ manifest: Manifest, sender: String, recipient: String) throws {
        guard id == manifest.id, from == sender, to == recipient,
              size == manifest.size, chunk_size == Wire.chunk, chunks == manifest.chunks,
              ["uploading", "committed"].contains(state),
              received.count <= chunks, received.allSatisfy({ (0..<chunks).contains($0) }),
              Set(received).count == received.count,
              state != "committed" || received.count == chunks else { throw PaError.mismatch }
    }
}
struct Library: Decodable {
    let items: [Transfer]
    let user: User
    let capacity_bytes, used_bytes, reserved_bytes: Int
}
struct SessionSignal: Codable {
    let id, from, to, kind, payload: String
    let created_at: Int
    var transfer_id: String?
}
struct SessionDescription: Codable { let type, sdp: String }
