import SwiftUI
import UserNotifications

struct PetiteNotificationSettings: View {
    @Environment(Access.self) private var access
    @Environment(\.scenePhase) private var phase
    @Environment(\.openURL) private var openURL
    @State private var state: UNAuthorizationStatus?
    @State private var issue = ""

    private func refresh() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        state = settings.authorizationStatus
    }

    var body: some View {
        Section {
            if let desk = access.desk { TaskAlertOptions(scope:TaskAlerts.scope(desk)) }
            if let state {
                if state == .notDetermined {
                    Button("允许任务提醒") {
                        Task {
                            do {
                                _ = try await UNUserNotificationCenter.current().requestAuthorization(options:[.alert,.sound,.badge])
                                await refresh()
                            } catch { issue = error.localizedDescription }
                        }
                    }
                } else {
                    let status = state == .denied ? "未允许" : (state == .authorized ? "已允许" : "临时允许")
                    LabeledContent("系统通知权限",value:status)
                    Button("打开系统通知设置") {
                        if let url = URL(string:UIApplication.openNotificationSettingsURLString) { openURL(url) }
                    }
                }
            } else { ProgressView("正在检查系统通知权限…") }
            if !issue.isEmpty { Text(verbatim:issue).foregroundStyle(.red) }
        } header: { Text("任务提醒") } footer: {
            Text("权限状态只代表这台设备允许显示通知。若侧载版无法接收后台推送，可将网页版添加到主屏幕，并在网页版的 Petite 设置中启用推送。")
        }
        .task(id:phase) { if phase == .active { await refresh() } }
    }
}

struct PetiteTaskList: View {
    let api: API
    let model: PetiteClient
    let project: String
    @Binding var filter: PetiteWorkspace.TaskFilter
    let opened: () -> Void

    var body: some View {
        Picker("任务状态",selection:$filter) {
            ForEach(PetiteWorkspace.TaskFilter.allCases,id:\.self) { item in
                Text(verbatim:item.rawValue).tag(item)
            }
        }.pickerStyle(.segmented)
        let jobs = model.state?.jobs(device:model.computer,project:project,filter:filter) ?? []
        if jobs.isEmpty { Text("暂无符合条件的任务").foregroundStyle(.secondary) }
        ForEach(jobs) { job in PetiteJobRow(job:job,model:model,api:api,opened:opened) }
    }
}

struct PetiteActivity: View {
    let api: API
    let model: PetiteClient
    var project: String? = nil
    @State private var filter: PetiteWorkspace.TaskFilter = .all
    @Environment(\.dismiss) private var dismiss
    @Environment(\.deskStyle) private var style
    var body: some View {
        NavigationStack {
            List {
                if let project {
                    Section(model.current?.name ?? "项目任务") {
                        PetiteTaskList(api:api,model:model,project:project,filter:$filter) { dismiss() }
                    }
                } else {
                    let notices = model.inbox?.items ?? []
                    if notices.isEmpty { Text("暂无任务动态").foregroundStyle(.secondary) }
                    ForEach(notices) { item in
                        VStack(alignment:.leading,spacing:8) {
                            let kind = item.kind == "petite" ? "Petite" : "后台子代理"
                            let label = item.status.map(DotTask.label) ?? ""
                            HStack {
                                Text(verbatim:[kind,label].filter { !$0.isEmpty }.joined(separator:" · "))
                                Spacer()
                                if let time = item.created_at {
                                    Text(Date(timeIntervalSince1970:Double(time)),format:.dateTime.month().day().hour().minute())
                                }
                            }.font(.caption).foregroundStyle(style.muted)
                            if item.decision_id.isEmpty { DotAnswerView(item.text) }
                            else {
                                PetiteDecisionRow(item:item,client:model,api:api)
                                    .id(item.decision_id)
                            }
                        }
                    }
                }
                if let issue = model.issue { Text(verbatim:issue).foregroundStyle(.red) }
            }
            .page(style)
            .navigationTitle(project == nil ? "PaDot · 任务动态" : "项目任务")
            .navigationBarTitleDisplayMode(.inline)
            .refreshable { await model.refresh(api) }
            .toolbar {
                ToolbarItem(placement:.confirmationAction) { Button("完成") { dismiss() } }
            }
        }
    }
}

// A task can be steered from the list even if a different room is open.
// Resolve the original coordinates again before sending. Never retarget to
// the newly selected project or to another task in the same room.
struct PetiteSteering: View {
    let model: PetiteClient
    let api: API
    let task: PetiteWorkspace.Job
    @State private var text = ""
    @State private var working = false
    @State private var issue = ""
    @Environment(\.dismiss) private var dismiss
    @Environment(\.deskStyle) private var style
    private var draft: String { text.trimmingCharacters(in:.whitespacesAndNewlines) }
    private func send() {
        guard !working else { return }
        working = true
        issue = ""
        Task {
            defer { working = false }
            do {
                guard let state = model.state else { throw PaError.noAccess }
                let command = try state.steering(task,text:draft)
                let result = try await api.performPetite(command)
                guard result.yes("accepted") else { throw PaError.mismatch }
                dismiss()
                await model.refresh(api)
            } catch { issue = error.localizedDescription }
        }
    }
    var body: some View {
        NavigationStack {
            Form {
                Section("调整正在执行的任务") {
                    if let target = model.state?.target(of:task) {
                        Text(verbatim:target.title).font(.headline)
                    }
                    Text(verbatim:task.text).font(.footnote).lineLimit(4)
                    TextField("输入新的方向",text:$text,axis:.vertical).lineLimit(2...8).disabled(working)
                    if working { ProgressView("等待原机接收…") }
                    if !issue.isEmpty { Text(verbatim:issue).foregroundStyle(.red) }
                }
            }.page(style)
            .navigationTitle("调整方向").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("关闭") { dismiss() } }
                ToolbarItem(placement:.confirmationAction) {
                    Button("发送") { send() }.disabled(draft.isEmpty || working)
                }
            }
        }
    }
}
