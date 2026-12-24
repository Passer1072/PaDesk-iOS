import SwiftUI

struct ViewerScreen: View {
    let desk: Desk
    let viewer: Viewer
    @Environment(Access.self) private var access
    @Environment(\.scenePhase) private var phase
    @State private var profile = false
    @State private var chatting = false
    @State private var keyboard = false
    @State private var drag = false
    @State private var cursor = CGPoint(x:0.5,y:0.5)
    @State private var text = ""
    @State private var notice: String?
    @FocusState private var typing: Bool
    var body: some View {
        VStack(spacing:0) {
            HStack(spacing:4) {
                Button(role:.destructive,action:exit) {
                    Image(systemName:"xmark.circle.fill").iconButton("退出远程桌面")
                }.fixedSize()
                Spacer(minLength:2)
                if viewer.stage == .active {
                    ViewThatFits(in:.horizontal) {
                        HStack(spacing:8) {
                            routeStatus
                            controlStatus
                            if viewer.fps > 0 { Text("\(viewer.fps) fps").monospacedDigit() }
                            if viewer.rtt > 0 { Text("\(viewer.rtt) ms").monospacedDigit() }
                        }.fixedSize()
                        VStack(spacing:1) {
                            routeStatus
                            controlStatus
                        }.font(.caption).lineLimit(1).minimumScaleFactor(0.8)
                    }
                } else { Text(verbatim:desk.display(viewer.peer)).lineLimit(1).truncationMode(.middle) }
                Spacer(minLength:2)
                Button {
                    blur()
                    chatting = true
                } label: { Image(systemName:"bubble.left").iconButton("打开会话") }.fixedSize()
                Button {
                    blur()
                    profile = true
                } label: { Image(systemName:"slider.horizontal.3").iconButton("画质与操作帮助") }
                    .fixedSize().disabled(viewer.stage != .active)
            }.padding(.horizontal,10)
            GeometryReader { proxy in
                ZStack {
                    Color.black
                    if viewer.stage == .active {
                        let frame = videoSize(in:proxy.size)
                        ZStack {
                            if let surface = viewer.video { NativeVideo(surface:surface) }
                            else if let image = viewer.image {
                                Image(decorative:image,scale:1).resizable().scaledToFit()
                            }
                            if viewer.focused && viewer.dimensions.width > 0 {
                                TouchPad(viewer:viewer,cursor:$cursor,drag:drag)
                            }
                        }.frame(width:frame.width,height:frame.height)
                        if viewer.dimensions.width == 0 { ProgressView("等待主机画面") }
                    } else {
                        VStack(spacing:12) {
                            if viewer.stage == .ended {
                                Image(systemName:"display.trianglebadge.exclamationmark").font(.largeTitle)
                                Text(verbatim:viewer.reason)
                                Button("返回会话",action:exit).buttonStyle(.bordered)
                            } else {
                                ProgressView()
                                Text(viewer.stage == .requesting ? "等待主机批准 · \(viewer.seconds) 秒" :
                                     "\(viewer.connectingHint) · \(viewer.seconds) 秒")
                            }
                        }
                    }
                }
            }
            if viewer.stage == .active && viewer.granted {
                if viewer.focused {
                    if keyboard { keyboardBar }
                    else { touchBar }
                } else {
                    Button("恢复控制") { viewer.focus() }
                        .buttonStyle(.borderedProminent).frame(minHeight:48)
                        .disabled(viewer.dimensions.width == 0 || viewer.recovering)
                }
            }
        }
        .background(Color.black.ignoresSafeArea())
        .foregroundStyle(.white).tint(Color(rgb:0x8eccff)).preferredColorScheme(.dark)
        .interactiveDismissDisabled(true)
        .onAppear { viewer.start() }
        .onDisappear { viewer.stop("已退出共享", exit:true); desk.history?.foreground(true) }
        .onChange(of:phase) { _,state in if state != .active { blur() } }
        .onChange(of:viewer.focused) { _,active in if !active { keyboard = false; drag = false; text = "" } }
        .onChange(of:desk.selectedPeer) { _,id in if id != viewer.peer.id { exit() } }
        .sheet(isPresented:$profile) { Quality(viewer:viewer) }
        .sheet(isPresented:$chatting,onDismiss:{ desk.history?.foreground(false) }) {
            if let history = desk.history {
                NavigationStack {
                    Chat(desk:desk,model:history,inViewer:true)
                        .toolbar { ToolbarItem(placement:.cancellationAction) { Button("返回") { chatting = false } } }
                }
                .onAppear { history.foreground(true) }
                .presentationDetents([.medium,.large])
            }
        }
        .messageAlert($notice)
    }

    private var routeStatus: some View {
        Text(viewer.recovering ? "网络恢复中" :
             (viewer.viaTURN && viewer.turnSeconds <= 60 ? "TURN 即将到期，请重连" : viewer.routeTitle))
            .font(.caption.weight(.semibold))
            .foregroundStyle(viewer.viaHome || viewer.viaTURN || viewer.recovering ? Color.orange : Color(rgb:0x75dfb6))
    }
    private var controlStatus: some View {
        Text(viewer.granted ? (viewer.focused ? "控制中" : "已暂停") : "仅查看")
            .foregroundStyle(viewer.focused ? .orange : .white)
    }
    private func videoSize(in bounds:CGSize) -> CGSize {
        let source = viewer.dimensions
        guard source.width > 0, source.height > 0 else { return bounds }
        let factor = min(bounds.width/source.width,bounds.height/source.height)
        return CGSize(width:source.width * factor,height:source.height * factor)
    }
    private func blur() {
        typing = false
        keyboard = false
        viewer.releaseFocus()
        text = ""
    }
    private func exit() {
        blur()
        viewer.stop("已退出共享", exit:true)
        access.viewer = nil
    }
    private var touchBar: some View {
        ScrollView(.horizontal,showsIndicators:false) {
            HStack(spacing:12) {
                Button("暂停",action:blur)
                Button("键盘",systemImage:"keyboard") { keyboard = true; typing = true }
                Button("左击") { viewer.click(cursor) }
                Button("右击") { viewer.click(cursor,right:true) }
                Button(drag ? "结束拖动" : "拖动") { drag.toggle() }
                Button("上滚") { viewer.pointer("wheel",at:cursor,steps:1) }
                Button("下滚") { viewer.pointer("wheel",at:cursor,steps:-1) }
                ForEach(["左","右","上","下"],id:\.self) { direction in
                    Button("指针\(direction)") {
                        let dx: CGFloat = direction == "左" ? -0.03 : direction == "右" ? 0.03 : 0
                        let dy: CGFloat = direction == "上" ? -0.03 : direction == "下" ? 0.03 : 0
                        cursor = CGPoint(x:min(1,max(0,cursor.x + dx)),y:min(1,max(0,cursor.y + dy)))
                        viewer.pointer("move",at:cursor)
                    }
                }
            }.buttonStyle(.bordered).padding(.horizontal,10).frame(minHeight:48)
        }
    }
    private var keyboardBar: some View {
        HStack(spacing:6) {
            Button("完成") { text = ""; keyboard = false; typing = false }
            Menu {
                ForEach(["Enter","Backspace","Escape","Tab","Delete","ArrowLeft","ArrowRight","ArrowUp","ArrowDown"],
                        id:\.self) { code in
                    Button(code) { viewer.keys([code]) }
                }
                ForEach(["A","C","V","X","Z","Y","F","S"],id:\.self) { key in
                    Button("Ctrl + " + key) { viewer.keys(["ControlLeft","Key" + key]) }
                }
                Button("Alt + Tab") { viewer.keys(["AltLeft","Tab"]) }
                Menu("功能键") {
                    ForEach(1...12,id:\.self) { number in
                        Button("F" + String(number)) { viewer.keys(["F" + String(number)]) }
                    }
                }
            } label: { Image(systemName:"command").iconButton("常用按键") }
            TextField("输入远程文本",text:$text).focused($typing).textFieldStyle(.roundedBorder)
                .autocorrectionDisabled().textInputAutocapitalization(.never).submitLabel(.send)
                .onSubmit(sendText)
            Button("发送",action:sendText).frame(minHeight:44).disabled(text.isEmpty)
        }.padding(.horizontal,10)
    }
    private func sendText() {
        do { try viewer.text(text); text = ""; typing = true }
        catch { notice = friendly(error) }
    }
}

private struct NativeVideo: UIViewRepresentable {
    let surface: PaRTPDisplay
    func makeUIView(context:Context) -> PaRTPDisplay { surface }
    func updateUIView(_ uiView:PaRTPDisplay,context:Context) {}
}

private struct Quality: View {
    @Bindable var viewer: Viewer
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            Form {
                Section(viewer.routeTitle) {
                    if viewer.dimensions.width > 0 {
                        LabeledContent("当前画面",value:"\(Int(viewer.dimensions.width)) × \(Int(viewer.dimensions.height))")
                    }
                    if viewer.fps > 0 { LabeledContent("解码帧率",value:"\(viewer.fps) fps") }
                    if viewer.rtt > 0 { LabeledContent("网络往返",value:"\(viewer.rtt) ms") }
                    if viewer.video != nil {
                        LabeledContent("网络抖动",value:"\(viewer.jitter) ms")
                        LabeledContent("接收缓冲",value:"\(viewer.bufferedMS) ms")
                        LabeledContent("本次采样丢帧",value:"\(viewer.dropped)")
                    }
                    if viewer.viaHome {
                        Help("连接方式","\(viewer.directFailure)。手机和电脑分别直连 PaCore，按需更新桌面变化区域。")
                    } else if viewer.viaTURN {
                        if viewer.turnSeconds <= 60 {
                            LabeledContent("凭据即将到期",value:"\(viewer.turnSeconds) 秒")
                        }
                        Help("连接方式","直连和家庭中转均未建立。Cloudflare TURN 正在转发加密数据，凭据到期后请重新发起远控。")
                    }
                }
                if !viewer.viaHome && !viewer.viaTURN {
                    Section(viewer.video == nil ? "JPEG" : "H.264") {
                        Toggle("自动调整画质",isOn:Binding(get:{ viewer.automaticQuality }, set:{ viewer.setAdaptive($0) }))
                        if viewer.automaticQuality {
                            LabeledContent("当前上限", value:"\(viewer.profileWidth) px · \(viewer.profileFPS) fps")
                            Text("根据网络往返时间、抖动、接收缓冲与丢帧自动调整，作用于本次直连。").font(.footnote)
                        } else {
                            Menu("选择预设") {
                                ForEach(ViewerPreset.allCases.filter { viewer.video != nil || $0 != .high }) { preset in
                                    let option = preset.settings(video:viewer.video != nil)
                                    Button("\(preset.rawValue) · \(option.width) px · \(option.fps) fps") { viewer.applyPreset(preset) }
                                }
                            }
                            Picker("画面宽度",selection:$viewer.profileWidth) {
                                ForEach(viewer.video == nil ? [640,800,960,1280,1600,1920] : [640,960,1280,1600,1920,2560],id:\.self) {
                                    Text("\($0) px").tag($0)
                                }
                            }
                            Picker("调节方式",selection:$viewer.streamMode) {
                                Text("画质优先").tag("quality")
                                Text("帧率优先").tag("fps")
                                Text("智能平衡").tag("balance")
                                Text("手动").tag("manual")
                            }
                            Stepper("帧率上限 \(viewer.profileFPS)",value:$viewer.profileFPS,
                                    in:(viewer.video == nil ? 3 : 5)...(viewer.video == nil ? 24 : 120))
                            Stepper("画质 \(viewer.quality)",value:$viewer.quality,in:35...85)
                            if viewer.streamMode == "manual" {
                                Picker("码率上限",selection:$viewer.streamBitrate) {
                                    Text("省流").tag(2_000_000)
                                    Text("高清").tag(8_000_000)
                                    Text("超清").tag(14_000_000)
                                    Text("原画").tag(30_000_000)
                                }
                            }
                        }
                        if viewer.video != nil {
                            Button("本次会话切换至 JPEG") { viewer.fallback(notify:true) }
                        }
                    }
                }
                if viewer.audioActive {
                    Section("声音") {
                        Toggle("静音",isOn:Binding(get:{ viewer.audioMuted }, set:{ viewer.setAudioMuted($0) }))
                    }
                }
                Section("操作帮助") {
                    Text("恢复控制后，轻点左击，长按右击，单指移动指针，双指上下滚动。开启拖动后再滑动可按住左键。打开聊天、失去焦点或暂停时会释放输入。")
                    Help("画质与帧率","设置值是请求上限，实际画面取决于主机和网络。往返时间仅反映网络耗时。")
                }
            }.navigationTitle("画面与控制").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement:.confirmationAction) {
                    Button(viewer.viaHome || viewer.viaTURN ? "完成" : "应用") { viewer.profile(); dismiss() }
                }}
        }
    }
}

private struct TouchPad: UIViewRepresentable {
    let viewer: Viewer
    @Binding var cursor: CGPoint
    let drag: Bool
    func makeCoordinator() -> Delegate { Delegate(self) }
    func makeUIView(context:Context) -> UIView {
        let view = UIView()
        let delegate = context.coordinator
        let tap = UITapGestureRecognizer(target:delegate,action:#selector(Delegate.tap(_:)))
        let hold = UILongPressGestureRecognizer(target:delegate,action:#selector(Delegate.hold(_:)))
        hold.minimumPressDuration = 0.48
        tap.require(toFail:hold)
        let move = UIPanGestureRecognizer(target:delegate,action:#selector(Delegate.pan(_:)))
        move.maximumNumberOfTouches = 1
        let wheel = UIPanGestureRecognizer(target:delegate,action:#selector(Delegate.scroll(_:)))
        wheel.minimumNumberOfTouches = 2
        wheel.maximumNumberOfTouches = 2
        for recognizer in [tap,hold,move,wheel] { view.addGestureRecognizer(recognizer) }
        return view
    }
    func updateUIView(_ uiView:UIView,context:Context) { context.coordinator.pad = self }
    static func dismantleUIView(_ uiView:UIView,coordinator:Delegate) { coordinator.release() }

    @MainActor final class Delegate: NSObject {
        var pad: TouchPad
        private var held = false
        init(_ pad:TouchPad) { self.pad = pad }
        private func point(_ gesture:UIGestureRecognizer) -> CGPoint? {
            guard let view = gesture.view, view.bounds.width > 0, view.bounds.height > 0 else { return nil }
            let p = gesture.location(in:view)
            return CGPoint(x:min(1,max(0,p.x/view.bounds.width)),y:min(1,max(0,p.y/view.bounds.height)))
        }
        @objc func tap(_ gesture:UITapGestureRecognizer) {
            guard let point = point(gesture) else { return }
            pad.cursor = point
            pad.viewer.click(point)
        }
        @objc func hold(_ gesture:UILongPressGestureRecognizer) {
            guard gesture.state == .began,let p = point(gesture) else { return }
            pad.cursor = p
            pad.viewer.click(p,right:true)
        }
        @objc func pan(_ gesture:UIPanGestureRecognizer) {
            guard let p = point(gesture) else { release(); return }
            pad.cursor = p
            switch gesture.state {
            case .began where pad.drag:
                held = true
                pad.viewer.pointer("down",at:p)
            case .changed,.began: pad.viewer.pointer("move",at:p)
            case .ended,.cancelled,.failed: release()
            default: break
            }
        }
        @objc func scroll(_ gesture:UIPanGestureRecognizer) {
            guard let view = gesture.view else { return }
            let step = Int(gesture.translation(in:view).y / 30)
            if step != 0 {
                pad.viewer.pointer("wheel",at:pad.cursor,steps:step)
                gesture.setTranslation(.zero,in:view)
            }
        }
        func release() {
            if held { held = false; pad.viewer.pointer("up",at:pad.cursor) }
        }
    }
}

