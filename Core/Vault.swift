import Foundation

struct LocalTrust: Codable, Equatable {
    var pins = Pins()
    var drive: DriveKey.Fingerprint?
}

struct Draft: Codable, Equatable {
    var text = ""
    var reply: String?
    var quote: String?
    var empty: Bool { text.isEmpty && reply == nil }
}

/// All record names except the trust singleton are validated UUIDs. The AAD binds both account
/// and device as well as the expected file path. Corrupt metadata is never silently replaced.
actor LocalVault {
    enum Area: String, CaseIterable { case trust, drafts, hidden, outbox, transfers, friendTargets, staged }
    nonisolated let files: ArchiveStore
    nonisolated let chats: ChatDatabase
    private let user, device: String
    private let key: Data
    private let base: URL

    init(root: URL, me: Device, identity: Identity) throws {
        guard me.public_key == identity.publicKey.base64EncodedString() else { throw PaError.mismatch }
        user = try Wire.checked(me.user_id)
        device = try Wire.checked(me.id)
        key = identity.localKey
        var dir = root.appendingPathComponent(user).appendingPathComponent(device, isDirectory: true)
        try Paths.folder(dir)
        #if os(iOS)
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try dir.setResourceValues(flags)
        #endif
        base = dir
        files = try ArchiveStore(base: dir)
        chats = ChatDatabase(directory: dir, owner: user, device: device, key: key)
        for area in Area.allCases { try Paths.folder(dir.appendingPathComponent(area.rawValue)) }
    }
    private func path(_ area: Area, _ id: String) throws -> (URL, String) {
        guard (area == .trust && id == "account") || (area != .trust && Wire.validID(id)) else {
            throw PaError.mismatch
        }
        let url = base.appendingPathComponent(area.rawValue).appendingPathComponent(id).appendingPathExtension("box")
        return (url, "PaDesk.local.1/\(user)/\(device)/\(area.rawValue)/\(id)")
    }
    func load<T: Decodable>(_ type: T.Type, _ area: Area, _ id: String) throws -> T? {
        let (url, context) = try path(area, id)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let encrypted = try Data(contentsOf: url)
        let plain = try Crypto.decrypt(encrypted, key: key, context: context)
        return try Wire.decode(type, plain)
    }
    func list<T: Decodable>(_ type: T.Type, _ area: Area) throws -> [String: T] {
        let dir = base.appendingPathComponent(area.rawValue)
        let urls = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        var result: [String:T] = [:]
        for url in urls where url.pathExtension == "box" {
            try Task.checkCancellation()
            let id = url.deletingPathExtension().lastPathComponent
            result[id] = try load(type, area, id)
        }
        return result
    }
    func save<T: Encodable>(_ value: T, _ area: Area, _ id: String) throws {
        let (url, context) = try path(area, id)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let packet = try Crypto.encrypt(encoder.encode(value), key: key, context: context)
        try Paths.protectedWrite(packet, to: url)
    }
    func remove(_ area: Area, _ id: String) throws {
        let (url, _) = try path(area, id)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }
}

/// Propagate cancellation when moving coordinated file access or large hash/decrypt work
/// away from the main actor. Fire-and-forget detached tasks cannot outlive their caller.
func offload<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
    let worker = Task.detached(priority: .userInitiated) { try operation() }
    return try await withTaskCancellationHandler(operation: { try await worker.value },
                                                 onCancel: { worker.cancel() })
}

func friendly(_ error: Error) -> String {
    if let error = error as? PaError { return error.localizedDescription }
    if error is CancellationError { return "操作已暂停" }
    if let network = error as? URLError {
        switch network.code {
        case .timedOut: return PaError.timedOut.localizedDescription
        case .notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost: return "无法连接 PaCore"
        case .cancelled: return "操作已暂停"
        default: return "无法建立安全连接"
        }
    }
    if let file = error as? CocoaError {
        if file.code == .fileWriteOutOfSpace { return PaError.noSpace.localizedDescription }
        return "文件操作失败，请检查空间和访问权限"
    }
    return "操作未完成，请重试"
}
