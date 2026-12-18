import Foundation

/// Offer state is metadata, never authority to download. Before every receiving action
/// validate the server's current binding to the decrypted original endpoints and file.
struct FileOffer: Codable, Equatable, Sendable, Identifiable {
    enum Stage: String, Codable, Sendable {
        case waiting, accepted, uploading, cloud, received, declined, cancelled, deleted
        case cloudRequested = "cloud_requested"
    }
    enum Action: String, Sendable { case accept, cloud, received, decline, cancel }
    let id, message_id, from, to: String
    let size: Int
    let stage: Stage
    let accepted, delivered, direct, can_cloud, peer_online: Bool
    let updated_at: Int

    var terminal: Bool { [.declined,.cancelled,.deleted].contains(stage) }
    var directNow: Bool { stage == .accepted && accepted && !delivered && direct }
    var canDecline: Bool { (stage == .waiting || stage == .accepted) && !delivered }
    var canRequestCloud: Bool { can_cloud && [.waiting,.accepted,.received].contains(stage) }
    var directOnly: Bool { !can_cloud && [.waiting,.accepted,.received].contains(stage) }
    func label(for me: String) -> String {
        if terminal || me == from { return status }
        if me != to { return stage == .cloud ? "云端可下载" : "等待原设备归档" }
        if stage == .cloud { return delivered ? "已接收 · 已归档" : "云端待接收" }
        if delivered { return can_cloud ? "已接收 · 正在归档" : "已接收 · 仅直连" }
        if stage == .waiting || stage == .accepted { return can_cloud ? "点击接收" : "点击接收 · 仅直连" }
        return "等待云端归档"
    }
    var status: String {
        switch stage {
        case .waiting: return peer_online ? (can_cloud ? "等待接收方同意" : "等待接收方同意 · 仅直连") :
            (can_cloud ? "对方离线，转入云端" : "等待对方上线 · 仅直连")
        case .accepted: return peer_online ? (can_cloud ? "已同意，正在连接" : "已同意 · 仅直连") :
            (can_cloud ? "等待对方上线" : "等待对方上线 · 仅直连")
        case .cloudRequested: return "等待云端传输"
        case .uploading: return delivered ? "对方已接收 · 正在归档" : "正在归档"
        case .cloud: return delivered ? "对方已接收 · 已归档" : "已归档"
        case .received: return can_cloud ? "对方已接收 · 等待归档" : "对方已接收 · 仅直连"
        case .declined: return "已拒收"
        case .cancelled: return "已取消"
        case .deleted: return "云端已清理"
        }
    }
    func validate(_ file: Manifest, from sender: String, to receiver: String, message mid: String) throws {
        guard [id, message_id, from, to].allSatisfy(Wire.validID), id == file.id, size == file.size,
              (0...Wire.maxArchive).contains(size), from == sender, to == receiver, sender != receiver,
              message_id == mid, updated_at > 0, !direct || directNow else { throw PaError.mismatch }
    }
    func validate(_ ticket: Ticket) throws {
        guard let mid = ticket.message?.id ?? ticket.sourceMessage else { throw PaError.mismatch }
        try validate(ticket.file,from:ticket.sender,to:ticket.recipient,message:mid)
    }
}

extension API {
    func fileOffer(_ id: String, action: FileOffer.Action? = nil) async throws -> FileOffer {
        let path = "/transfers/\(try Wire.checked(id))/offer"
        if let action { return try await post(path + "/" + action.rawValue, [String:String]()) }
        return try await call("GET",path)
    }
}
