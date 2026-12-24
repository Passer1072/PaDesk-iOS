import SwiftUI

/// The menu target belongs to this list row, independently of the open room.
struct PetiteThreadRow: View {
    let model: PetiteClient
    let api: API
    let host: PetiteWorkspace.Computer
    let project: String
    let thread: PetiteWorkspace.Thread
    let open: () -> Void

    @State private var renaming = false
    @State private var confirming = false
    @State private var heading = ""
    @State private var working = false
    @State private var tool: PetiteTools.Entry?
    @State private var issue = ""

    private var name: String { thread.title.isEmpty ? "未命名会话" : thread.title }
    private var edited: String { heading.trimmingCharacters(in:.whitespacesAndNewlines) }
    private var visible: Bool { model.computer == host.id && model.project == project }
    private var hasMenu: Bool {
        host.supports("sessions.pin") || host.supports("sessions.rename") || host.supports("sessions.archive") ||
            host.supports("sessions.fork") || host.supports("sessions.context")
    }

    private func run(_ method: String, _ params: PetiteFields) {
        guard !working, visible, let current = model.pc else { return }
        working = true
        issue = ""
        Task {
            defer { working = false }
            do {
                let request = try PetiteCommand(host:current,project:project,session:thread.id,method:method,params:params)
                _ = try await api.performPetite(request)
                guard visible else { return }
                if method == "sessions.archive", model.session == thread.id {
                    model.choose(host.id,project)
                }
                await model.refresh(api)
            } catch {
                if visible { issue = error.localizedDescription }
            }
        }
    }

    @ViewBuilder private var actions: some View {
        if host.supports("sessions.pin") {
            Button(thread.pinned == true ? "取消置顶" : "置顶会话",systemImage:thread.pinned == true ? "pin.slash" : "pin") {
                run("sessions.pin",["pinned":.bool(thread.pinned != true)])
            }
        }
        if host.supports("sessions.rename") {
            Button("重命名会话",systemImage:"pencil") {
                heading = thread.title
                renaming = true
            }
        }
        if host.supports("sessions.context") {
            Button("上下文用量",systemImage:"gauge.with.dots.needle.33percent") { tool = .usage }
        }
        if host.supports("sessions.fork") {
            Button("从这里分叉",systemImage:"arrow.triangle.branch") { tool = .fork }
        }
        if host.supports("sessions.archive") {
            Button("归档会话",systemImage:"archivebox") { confirming = true }
        }
    }

    var body: some View {
        VStack(alignment:.leading) {
            HStack {
                Button {
                    guard visible else { return }
                    model.choose(host.id,project,thread.id)
                    open()
                } label: {
                    Label(name,systemImage:model.session == thread.id ? "checkmark.bubble.fill" : "bubble.left")
                        .frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .contextMenu { if hasMenu && !working { actions } }
                if thread.pinned == true {
                    Image(systemName:"pin.fill").font(.caption).foregroundStyle(.secondary).accessibilityLabel("已置顶")
                }
                if working {
                    ProgressView().accessibilityLabel("正在等待原机回执")
                } else if hasMenu {
                    Menu { actions } label: {
                        Image(systemName:"ellipsis.circle").frame(width:44,height:44)
                    }.buttonStyle(.borderless).accessibilityLabel("会话操作")
                }
            }
            if !issue.isEmpty { Text(verbatim:issue).font(.footnote).foregroundStyle(.red) }
        }
        .sheet(item:$tool) { entry in
            PetiteTools(model:model,api:api,entry:entry,targetID:thread.id,onSession:open)
        }
        .alert("重命名会话",isPresented:$renaming) {
            TextField("会话名称",text:$heading)
            Button("保存") { run("sessions.rename",["title":.string(edited)]) }
                .disabled(edited.isEmpty || edited.utf16.count > 120 || edited == thread.title)
            Button("取消",role:.cancel) {}
        } message: { Text("会话名称最多 120 个字符。") }
        .confirmationDialog("归档这段会话？",isPresented:$confirming,titleVisibility:.visible) {
            Button("归档会话") { run("sessions.archive",["archived":.bool(true)]) }
            Button("取消",role:.cancel) {}
        } message: { Text(verbatim:host.name + " · " + name + " 将从活动列表移出，可在原机恢复。") }
    }
}
