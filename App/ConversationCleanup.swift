import SwiftUI

struct ConversationCleanup: View {
    let desk: Desk
    let device: Device
    @Environment(\.deskStyle) private var style
    @State private var preview: ChatDatabase.Preview?
    @State private var canRestore = false
    @State private var confirm = false
    @State private var busy = false
    @State private var notice: String?
    private var risk: String {
        let count = preview?.summary.localOnly ?? 0
        return count == 0 ? "" : "其中 \(count) 条未确认有云端副本，清理后可能无法恢复。"
    }
    var body: some View {
        Form {
            Section {
                LabeledContent("设备", value:desk.display(device))
                if let summary = preview?.summary {
                    LabeledContent("本机记录", value:"\(summary.count) 条 · \(sizeText(summary.bytes))")
                    if !risk.isEmpty { Text(risk).foregroundStyle(style.warning) }
                    Button("清理会话内容",role:.destructive) { confirm = true }.disabled(summary.count == 0)
                } else if busy { ProgressView() }
            } footer: {
                Text("仅清理这台 iPhone 上的会话记录。云端、对方、草稿、待发任务和下载文件保留。")
            }.listRowBackground(style.panel)
            if canRestore {
                Section {
                    Button("恢复云端记录") { change(restore:true) }
                } footer: {
                    Text("再次打开会话时，按需加载云端仍保留的消息。")
                }.listRowBackground(style.panel)
            }
            if let notice { Text(notice).listRowBackground(style.panel) }
        }
        .page(style).disabled(busy)
        .navigationTitle("清理会话内容").navigationBarTitleDisplayMode(.inline)
        .task { await refresh() }
        .alert("清理本机 \(preview?.summary.count ?? 0) 条记录？", isPresented:$confirm) {
            Button("取消",role:.cancel) {}
            Button("仅清理本机",role:.destructive) { change(restore:false) }
        } message: {
            Text("\(risk)不会影响云端、对方、草稿、待发任务或已下载文件。")
        }
    }
    private func refresh() async {
        busy = true
        defer { busy = false }
        do {
            preview = try await desk.vault.chats.preview(LocalSelection(peer:device.id))
            canRestore = try await desk.vault.chats.clearedThrough(device.id) > 0
        } catch { preview = nil; notice = friendly(error) }
    }
    private func change(restore: Bool) {
        guard !busy, let preview else { return }
        busy = true
        Task {
            do {
                if restore {
                    try await desk.vault.chats.allowCloudRestore(device.id)
                    notice = "已开启恢复，请重新打开会话。"
                } else {
                    try await desk.vault.chats.clear(preview, conversation:device.id)
                    notice = "已清理本机 \(preview.summary.count) 条记录。"
                }
                if desk.history?.peer.id == device.id { desk.closeHistory() }
            } catch { notice = friendly(error) }
            await refresh()
        }
    }
}
