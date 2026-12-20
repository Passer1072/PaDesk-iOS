import SwiftUI
import UIKit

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
                    HStack(spacing: 8) {
                        Toggle("下次仅测试 TURN", isOn: Binding(
                            get: { mode.turnTestPending },
                            set: { mode.setTURNTest($0, peer: pc.id, until: until) }
                        ))
                        .disabled(!mode.canTestTURN(peer: pc.id))
                        .accessibilityIdentifier("diagnostics.nextTURNTest")
                        Help("下次仅测试 TURN", "仍需电脑同意。仅对下次远控生效，测试手机到中继的指定线路，随后恢复自动选路。")
                            .buttonStyle(.borderless)
                    }
                    if mode.turnTestPending {
                        Picker("中继线路", selection: Binding(
                            get: { mode.testPath },
                            set: { mode.setTestPath($0,peer:pc.id,until:until) }
                        )) {
                            ForEach(TURNProbePath.allCases, id:\.self) { path in
                                Text(path.rawValue).tag(path)
                            }
                        }
                        .pickerStyle(.menu)
                        .accessibilityIdentifier("diagnostics.turnTransport")
                    }
                    Button("检测服务和网桥") { mode.check(desk) }
                    Button("停止回传",role:.destructive) { mode.stop() }
                }.listRowBackground(style.panel)
                Section("最近事件") {
                    if !mode.last.isEmpty {
                        Button("复制联调记录") {
                            UIPasteboard.general.setItems([["public.utf8-plain-text":
                                mode.last.map { $0.line }.joined(separator:"\n")]],
                                options:[.localOnly:true,.expirationDate:Date().addingTimeInterval(900)])
                        }
                    }
                    ForEach(mode.last, id:\.seq) { event in
                        Text(event.line).font(.footnote.monospacedDigit()).fixedSize(horizontal:false,vertical:true)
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
            Text("向所选电脑加密回传连接阶段、耗时和故障类型。该电脑会在本次远控中记录心跳、画面发送和队列统计。手机锁屏或进入后台自动停止回传。")
        }
    }
}
