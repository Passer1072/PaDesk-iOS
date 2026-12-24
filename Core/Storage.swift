import Foundation
import Observation

enum StorageAction {
    case local(ChatDatabase.Preview)
    case cloud(HistoryPreview, HistoryScope)
    case quota(HistoryPreview)
    case previews(Int)
    case backup(ArchiveStore.Backup)
    case restore(URL)

    var button: String {
        switch self {
        case .local: return "清理本机记录"
        case .cloud: return "清理云端记录"
        case .quota: return "调整同步预留"
        case .previews: return "清理预览缓存"
        case .backup: return "删除本机备份"
        case .restore: return "导入加密备份"
        }
    }
    var detail: String {
        switch self {
        case .local(let snapshot):
            let value = snapshot.summary
            return "本机 \(value.count) 条，共 \(value.bytes) 字节。其中 \(value.localOnly) 条没有已确认的云端副本，清理后可能无法找回。云端、附件、草稿和传输保留。"
        case .cloud(let preview, let scope):
            let target = scope.ids != nil ? "已选" : ((scope.peer != nil || scope.since != nil) ? "筛选范围内" : "全部")
            return "\(target)的云端聊天记录将永久移除，共 \(preview.count) 条，\(preview.bytes) 字节。本机副本与聊天附件保留。"
        case .quota(let preview):
            return "预留 \(preview.chat_quota_bytes ?? 0) 字节。将移除最早的 \(preview.count) 条云端记录，共 \(preview.bytes) 字节。本机副本保留。"
        case .previews(let bytes): return "仅清理本机临时预览，约 \(bytes) 字节。保留已下载的文件。"
        case .backup(let file): return "移除这份 \(file.bytes) 字节的备份。已导出到「文件」的副本保留。"
        case .restore: return "核实账号和完整性后合并到本机，保留已有记录和撤回状态。不会上传、发送消息或产生已读回执。"
        }
    }
}

struct StoredRow: Identifiable {
    let id, peer: String
    let seq, created: Int
    let summary: String
    let archived: Bool
    let bytes: Int?
}

extension LocalSelection {
    // PaCore can select whole peers or dates, but never sees decrypted text
    // or type. Dropping a client-side filter here would widen deletion.
    var requiresExplicitCloudSelection: Bool { kind != nil || minBytes > 0 || !query.isEmpty }

    func cloudScope() throws -> HistoryScope {
        if let ids {
            guard (1...40).contains(ids.count), ids.allSatisfy(Wire.validID) else { throw PaError.mismatch }
            return HistoryScope(ids:ids.sorted())
        }
        guard !requiresExplicitCloudSelection else { throw PaError.invalid("请勾选要清理的云端记录") }
        return HistoryScope(peer:peer,since:since,until:until)
    }

    func cloudRow(_ index: IndexRow, cached: ChatRow?, me: String) throws -> StoredRow? {
        guard index.archived, !index.retracted, index.created_at >= (since ?? 0),
              index.created_at < (until ?? Int.max), (index.chat_bytes ?? 0) >= minBytes else { return nil }
        let device = try index.packet.peer(me)
        guard peer == nil || peer == device else { throw PaError.mismatch }
        let local = cached.flatMap { row in
            index.original(row) && !row.message.retracted && row.body != nil ? row : nil
        }
        let category: Kind? = index.transfer_id == nil ? .text : local?.body?.kind
        guard kind == nil || kind == category, query.isEmpty || local?.matches(query) == true else { return nil }
        return StoredRow(id:index.id,peer:device,seq:index.seq,created:index.created_at,
                         summary:local.map { String($0.summary.prefix(120)) } ?? category?.title ?? "附件消息",
                         archived:true,bytes:index.chat_bytes)
    }
}

extension ChatDatabase {
    /// Only read an existing local copy when the cloud index still describes
    /// the same record. Never fetch missing bodies or change read receipts.
    func storageRows(_ index: HistoryIndex, me: String, filter: LocalSelection) throws -> [StoredRow] {
        try index.messages.reversed().compactMap { entry in
            try filter.cloudRow(entry,cached:row(entry.id),me:me)
        }
    }
}

/// Storage screens own their preview and cursor. Neither opening a management page nor following
/// a cloud index ever decrypts a remote conversation, moves the chat viewport or acknowledges reads.
@MainActor @Observable
final class StorageModel {
    let desk: Desk
    var cloud: Bool
    var usage: HistoryUsage?
    var local: LocalSummary?
    var files: ArchiveStore.Usage?
    var busy = false
    var notice: String?
    var confirm: StorageAction?
    var exported: ArchiveStore.Backup?

    init(_ desk: Desk, cloud: Bool) { self.desk = desk; self.cloud = cloud }
    var capacity: Int { min(500_000_000,max(0,usage?.quota_bytes ?? desk.user.quota_bytes)) }

    static func bytes(_ text: String) throws -> Int {
        let parts = text.replacingOccurrences(of:",",with:".").split(separator:".",omittingEmptySubsequences:false)
        guard (1...2).contains(parts.count), !parts[0].isEmpty, parts[0].count <= 3,
              parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }),
              let whole = Int(parts[0]), whole <= 500 else { throw PaError.invalid("请输入 0 至 500 MB") }
        let digits = parts.count == 2 ? String(parts[1]) : ""
        guard digits.count <= 6, let tail = Int(digits + String(repeating:"0",count:6-digits.count)),
              whole < 500 || tail == 0 else { throw PaError.invalid("最多保留 6 位小数，不能超过 500 MB") }
        return whole * 1_000_000 + tail
    }
    static func megabytes(_ bytes: Int) -> String {
        var text = String(format:"%d.%06d",bytes/1_000_000,bytes%1_000_000)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text
    }
    func run(_ work: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true; notice = nil
        Task {
            defer { busy = false }
            do { try await work() }
            catch {
                if case PaError.api(409, _) = error { notice = "范围已变化，请刷新后重新确认" }
                else { notice = friendly(error) }
                desk.handle(error,visible:false)
            }
        }
    }
    func refresh() async {
        do {
            if cloud {
                guard desk.historySync.enabled else { return }
                let update = try await desk.api.historyUsage()
                guard update.quota_bytes >= 0, update.used_bytes >= 0, update.reserved_bytes >= 0,
                      update.chat_quota_bytes >= 0, update.chat_quota_bytes <= min(500_000_000,update.quota_bytes),
                      update.file_quota_bytes == update.quota_bytes - update.chat_quota_bytes,
                      update.chat_bytes >= 0, update.chat_count >= 0, update.file_used_bytes >= 0,
                      update.used_bytes >= update.file_used_bytes, update.chat_bytes == update.used_bytes - update.file_used_bytes,
                      update.available_bytes >= 0 else { throw PaError.mismatch }
                usage = update
            } else {
                let archive = desk.vault.files, tickets = desk.queue.jobs.map(\.ticket), staged = desk.queue.staged
                local = try await desk.vault.chats.preview().summary
                files = try await offload { try archive.usage(tickets,drafts:staged) }
            }
        } catch { if !Task.isCancelled { notice = friendly(error); desk.handle(error,visible:false) } }
    }
    func quota(_ input: String, reset: Bool) {
        run {
            let bytes = try reset ? self.usage?.chat_default_bytes ?? 0 : Self.bytes(input)
            guard bytes <= self.capacity else { throw PaError.invalid("预留不能超过账号总容量") }
            let snapshot = try await self.desk.api.historyQuota(bytes:bytes,reset:reset)
            guard snapshot.chat_quota_bytes == bytes else { throw PaError.mismatch }
            self.confirm = .quota(snapshot)
        }
    }
    func preview(_ scope: LocalSelection) {
        run {
            if self.cloud {
                let query = try scope.cloudScope()
                let snapshot = try await self.desk.api.historyClear(query)
                guard snapshot.count > 0 else { throw PaError.invalid("没有可清理的云端聊天记录") }
                self.confirm = .cloud(snapshot,query)
            } else {
                let snapshot = try await self.desk.vault.chats.preview(scope)
                guard snapshot.summary.count > 0 else { throw PaError.invalid("没有可清理的本机聊天记录") }
                self.confirm = .local(snapshot)
            }
        }
    }
    func execute(_ action: StorageAction, reload: (() async -> Void)? = nil) {
        run {
            let desk = self.desk, archive = desk.vault.files
            switch action {
            case .local(let preview):
                try await desk.vault.chats.clear(preview)
                desk.closeHistory()
            case .cloud(let snapshot,let scope):
                try await desk.api.historyConfirm(snapshot,quota:false)
                try await desk.vault.chats.release(scope)
                desk.changedStorage()
            case .quota(let snapshot):
                try await desk.api.historyConfirm(snapshot,quota:true)
                desk.changedStorage()
            case .previews:
                try await offload { try archive.prunePreviews() }
            case .backup(let file):
                try await offload { try archive.removeBackup(file) }
            case .restore(let url):
                guard let drive = desk.driveKey else { throw PaError.invalid("等待云盘密钥授权") }
                #if os(iOS)
                let scope = url.startAccessingSecurityScopedResource()
                defer { if scope { url.stopAccessingSecurityScopedResource() } }
                #endif
                let count = try await desk.vault.chats.restore(from:url,drive:drive,me:desk.me,roster:desk.peers)
                self.notice = "已合并 \(count) 条本机记录"
                desk.closeHistory()
            }
            await self.refresh()
            await reload?()
        }
    }
    func export(selection: LocalSelection = LocalSelection()) {
        run {
            let desk = self.desk, db = desk.vault.chats, id = Wire.id()
            guard let drive = desk.driveKey else { throw PaError.invalid("等待云盘密钥授权") }
            let url = try desk.vault.files.backupURL(id)
            let count = try await db.export(to:url,drive:drive,selection:selection)
            await self.refresh()
            self.notice = "已加密备份 \(count) 条记录"
            self.exported = self.files?.backups.first { $0.id == id }
        }
    }
}
