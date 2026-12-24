import Foundation

extension DriveItem {
    var isPhoto: Bool {
        !attachment.isFolder && (kind == .image || Kind.classify(URL(fileURLWithPath:attachment.name)) == .image)
    }
}

/// File lists use the same type detection as the image viewer. An older sender
/// may have sent a photo or video as a generic file.
enum ChatFileFilter: String, CaseIterable {
    case all = "全部", images = "图片", videos = "视频", voice = "语音", other = "其他"

    func includes(_ item: DriveItem) -> Bool {
        if self == .all { return true }
        if item.attachment.isFolder { return self == .other }
        if item.isPhoto { return self == .images }
        if item.kind == .video || (item.kind == .file && Kind.classify(URL(fileURLWithPath:item.attachment.name)) == .video) {
            return self == .videos
        }
        return self == (item.kind == .voice ? .voice : .other)
    }
}

/// The two local-storage categories mirror ArchiveStore's byte accounting.
/// In particular, a completed direct-only delivery need not have a cloud copy.
enum TransferFilter: String, CaseIterable {
    case all = "全部传输", pending = "未完成", cloud = "云端传输"
    case media = "本机媒体", files = "本机文件", unfinishedStorage = "待传输数据"

    func includes(_ ticket: Ticket, removed: Bool, backgroundCopy: Bool) -> Bool {
        switch self {
        case .all: return true
        case .pending: return !ticket.completed && !backgroundCopy && ticket.offer?.terminal != true
        case .unfinishedStorage: return !ticket.completed
        case .cloud:
            guard !removed else { return false }
            if let offer = ticket.offer {
                return !offer.terminal && (backgroundCopy || [.cloud, .cloudRequested, .uploading].contains(offer.stage))
            }
            return !ticket.offered
        case .media, .files:
            return ticket.completed && ([Kind.image,.video,.voice].contains(ticket.item.kind) == (self == .media))
        }
    }
}

enum FileSearch {
    static func matches(_ query: String, item: DriveItem?, devices: [String], status: String = "") -> Bool {
        let text = query.trimmingCharacters(in:.whitespacesAndNewlines)
        if text.isEmpty { return true }
        return ([item?.attachment.name ?? "", item?.kind.title ?? "", status] + devices)
            .contains { $0.localizedCaseInsensitiveContains(text) }
    }
}

extension TransferJob {
    /// An accepted or directly delivered offer does not prove there is an archive.
    func canRemoveArchive(sender: String) -> Bool {
        ticket.upload && ticket.sender == sender && phase == .done && !archiveRemoved
            && (!ticket.offered || ticket.offer?.stage == .cloud)
    }
}

