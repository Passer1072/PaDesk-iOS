import SwiftUI

struct DiagnosticsView: View {
    @Environment(\.deskStyle) private var style
    let desk: Desk
    @State private var choice: Device?
    private var available: [Device] { desk.own.filter { DiagnosticMode.canSend(desk,to:$0) } }
    var body: some View {
        let mode = desk.diagnostics
        List {
            if let pc = mode.destination, let until = mode.until {
                Section("加密回传中") {
                    LabeledContent("接收电脑",value:pc.name)
                    LabeledContent("剩余时间") { Text(until, style:.timer).monospacedDigit() }
                    LabeledContent("提交至 PaCore",value:"\(mode.sent) 条")
                    if mode.failed { Text("部分事件回传失败").foregroundStyle(style.warning) }
                    Button("检测服务和网桥") { mode.check(desk) }
                    Button("停止回传",role:.destructive) { mode.stop() }
                }.listRowBackground(style.panel)
                Section("最近事件") {
                    ForEach(mode.last, id:\.seq) { event in
                        LabeledContent(event.code,value:"\(event.ms) ms")
                            .font(.footnote.monospacedDigit())
                    }
                }.listRowBackground(style.panel)
            } else {
                Section("选择本人在线电脑") {
                    if available.isEmpty {
                        Text("请先在 Windows 打开 PaDesk 并登录同一账号。").foregroundStyle(style.muted)
                    }
                    ForEach(available) { pc in
                        Button { choice = pc } label: {
                            Label(pc.name,systemImage:"desktopcomputer")
                        }
                    }
                }.listRowBackground(style.panel)
            }
        }
        .page(style)
        .navigationTitle("远程联调")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("开启 15 分钟联调？", isPresented: Binding(
            get: { choice != nil }, set: { if !$0 { choice = nil } }
        ), titleVisibility:.visible, presenting:choice) { pc in
            Button("回传到 " + pc.name) { mode.start(desk,pc:pc) }
            Button("取消",role:.cancel) {}
        } message: { _ in
            Text("仅发送连接、传输阶段与耗时。电脑可在「账号与设备 → iPhone 联调」查看。锁屏或进入后台自动关闭。")
        }
    }
}
