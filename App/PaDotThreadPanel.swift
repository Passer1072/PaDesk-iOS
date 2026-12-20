import SwiftUI

struct DotThreadPanel: View {
    let model: DotSession
    let close: () -> Void
    @Environment(\.deskStyle) private var style
    @State private var busy = false
    @State private var title = ""
    @State private var editing: DotThread?
    @State private var archive: DotThread?
    @State private var issue: String?
    @State private var query = ""
    @FocusState private var focused: Bool

    var body: some View {
        Form {
            if let issue { Text(verbatim:issue).foregroundStyle(style.warning).listRowBackground(style.card) }
            if model.legacyThreads {
                Text("请先更新 PaCore，当前仅可使用默认会话。").listRowBackground(style.card)
            } else {
                editor
                if model.threads.count > 5 {
                    TextField("搜索会话",text:$query).listRowBackground(style.card)
                }
                group(false)
                group(true)
            }
        }
        .page(style).navigationTitle("会话管理").disabled(busy || model.sending)
        .toolbar {
            ToolbarItem(placement:.topBarTrailing) {
                if busy { ProgressView() }
                else {
                    Button { reload() } label: { Image(systemName:"arrow.clockwise").iconButton("刷新会话") }
                }
            }
        }
        .alert("归档会话？",isPresented:Binding(get:{ archive != nil },set:{ if !$0 { archive = nil } }),
               presenting:archive) { row in
            Button("取消",role:.cancel) {}
            Button("归档") { run { try await model.changeThread(row,archived:true) } }
        } message: { row in
            Text(verbatim:"「" + row.title + "」的历史记录会保留，恢复后可继续使用。")
        }
        .onAppear { reload() }
    }

    private var editor: some View {
        Section(editing == nil ? "新开 PaDot 会话" : "修改会话名") {
            TextField("会话名，最多 60 字",text:$title).focused($focused)
            HStack {
                Button(editing == nil ? "创建并进入" : "保存名称") {
                    let input = title
                    focused = false
                    if let editing {
                        run { try await model.changeThread(editing,title:input); reset() }
                    } else {
                        run { try await model.createThread(input); reset(); close() }
                    }
                }.disabled(title.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                Spacer()
                if editing != nil { Button("取消",role:.cancel) { reset() } }
            }.buttonStyle(.borderless)
        }.listRowBackground(style.card)
    }

    @ViewBuilder private func group(_ archived: Bool) -> some View {
        let rows = model.threads.filter {
            $0.archived == archived && (query.isEmpty || $0.title.localizedCaseInsensitiveContains(query))
        }
        if !rows.isEmpty {
            Section(archived ? "已归档" : "会话") {
                ForEach(rows) { row in
                    HStack {
                        Button {
                            run { try await model.selectThread(row.id); close() }
                        } label: {
                            VStack(alignment:.leading,spacing:5) {
                                Text(verbatim:row.title).lineLimit(2).foregroundStyle(style.ink)
                                Text(verbatim:moment(row.updated_at)).font(.caption).foregroundStyle(style.muted)
                            }.frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
                        }.buttonStyle(.plain).disabled(archived)
                        if model.threadID == row.id {
                            Image(systemName:"checkmark.circle.fill").foregroundStyle(style.accent).accessibilityLabel("当前会话")
                        }
                        if archived {
                            Button("恢复") { run { try await model.changeThread(row,archived:false) } }
                                .buttonStyle(.borderless)
                        }
                        Menu {
                            Button("改名",systemImage:"pencil") {
                                editing = row
                                title = row.title
                                focused = true
                            }
                            if row.id != "default" && !archived {
                                Button("归档",systemImage:"archivebox") { archive = row }
                            }
                        } label: { Image(systemName:"ellipsis").iconButton("会话操作") }
                    }
                }
            }.listRowBackground(style.card)
        }
    }
    private func reset() { title = ""; editing = nil; focused = false }
    private func reload() { run { try await model.reloadThreads() } }
    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy, model.active else { return }
        busy = true
        issue = nil
        Task { @MainActor in
            defer { busy = false }
            do { try await action() }
            catch PaError.api(409,_) {
                try? await model.reloadThreads()
                editing = editing.flatMap { old in model.threads.first { $0.id == old.id } }
                issue = "其他设备已修改此会话，请核对后重试"
            } catch { issue = error.localizedDescription }
        }
    }
}
