import AVFoundation
import QuickLook
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct AttachmentRef: Identifiable {
    let item: DriveItem
    let from, to: String
    private(set) var originMessage: String?
    private(set) var offer: FileOffer?
    var id: String { item.id }
    init(_ item: DriveItem, from: String, to: String) { self.item = item; self.from = from; self.to = to }
    init?(_ row: ChatRow) {
        guard let body = row.body, let manifest = body.attachment else { return nil }
        self.init(DriveItem(id:manifest.id,kind:body.kind,attachment:manifest),
                  from:row.originalFrom,to:row.originalTo)
        if !row.message.retracted && !row.projected { originMessage = row.message.id }
        if let value = row.message.offer,
           (try? value.validate(manifest,from:from,to:to,message:row.message.id)) != nil { offer = value }
    }

    @MainActor func current(_ queue: TransferQueue) -> FileOffer? {
        guard let state = queue.offerFor(id,fallback:offer), state.from == from, state.to == to,
              state.message_id == (originMessage ?? offer?.message_id), state.size == item.attachment.size else {
            return nil
        }
        return state
    }

    @MainActor func canReceive(_ queue: TransferQueue) -> Bool {
        guard let value = current(queue), !value.terminal, queue.find(id) == nil else { return false }
        if value.stage == .cloud { return true }
        return originMessage != nil && to == queue.me.id && (!value.delivered || value.can_cloud)
    }

    @MainActor func receive(_ queue: TransferQueue) async throws {
        try await queue.download(item,sender:from,recipient:to,message:originMessage,offer:current(queue))
    }

    enum Tap: String {
        case photo = "查看大图"
        case preview = "打开预览"
        case save = "存储到文件"
        case receive = "接收此文件，直连时双方会交换网络地址"
        case resume = "继续接收"
        case unavailable = "长按查看附件操作"
    }
    var canPreview: Bool {
        guard !item.attachment.isFolder else { return false }
        if item.isPhoto { return true }
        let ext = (item.attachment.name as NSString).pathExtension.lowercased()
        return ["pdf","txt","log","json","wav","mp3","m4a","aac","mp4","mov","m4v","caf"].contains(ext)
    }
    @MainActor func tap(in queue: TransferQueue) -> Tap {
        if let job = queue.find(id) {
            guard job.ticket.item == item else { return .unavailable }
            if job.ticket.upload || job.phase == .done {
                return item.isPhoto ? .photo : (canPreview ? .preview : .save)
            }
            if job.phase == .paused || job.phase == .failed { return .resume }
            return .unavailable
        }
        // Legacy cloud files carry no offer. Only a deliberate tap may resolve their status.
        if canReceive(queue) || queue.offerFor(id,fallback:offer) == nil { return .receive }
        return .unavailable
    }
}

private let offerHint = "发送或接收只同意本次文件直连，双方会交换网络地址。对方离线、直连失败或选择立即发送时，改走加密云端。空间足够时直连成功也会留存云端副本，空间不足则仅直连。"

struct OfferHelp: View {
    var body: some View { Help("单文件直连",offerHint) }
}

/// Used on the message itself, in the transfer list and in attachment details.
/// Accept is never tied to thumbnail rendering, .task or onAppear.
struct OfferButtons: View {
    let queue: TransferQueue
    let value: FileOffer
    var file: AttachmentRef?
    @State private var busy = false
    @State private var issue: String?
    @State private var stopping = false
    private var sending: Bool { queue.me.id == value.from }
    private var job: TransferJob? { queue.find(value.id) }
    private var receive: Bool { file?.canReceive(queue) == true }
    private var sendNow: Bool { sending && !value.delivered && job?.pending == true && value.canRequestCloud }
    private var canStop: Bool {
        if sending { return !value.delivered && (value.canDecline || value.stage == .cloudRequested) }
        return value.to == queue.me.id && value.canDecline
    }
    var body: some View {
        if !value.terminal && (receive || sendNow || canStop) {
            VStack(alignment:.leading,spacing:4) {
                ViewThatFits(in:.horizontal) {
                    HStack(spacing:6) { actions }.fixedSize(horizontal:true,vertical:false)
                    VStack(alignment:.leading,spacing:4) { actions }
                }
                if let issue { Text(verbatim:issue).font(.callout).foregroundStyle(.orange) }
            }
            .disabled(busy)
            .confirmationDialog(sending ? "取消发送这个文件？" : "拒收这个文件？",
                                isPresented:$stopping,titleVisibility:.visible) {
                Button(sending ? "取消发送" : "拒收",role:.destructive) { run { try await queue.stopOffer(value) } }
                Button("返回",role:.cancel) {}
            }
        }
    }
    @ViewBuilder private var actions: some View {
        if receive, let file {
            Button(value.to == queue.me.id ? "接收" : "下载") { run { try await file.receive(queue) } }
                .buttonStyle(.borderedProminent).frame(minHeight:44)
                .accessibilityHint(offerHint)
        }
        if sendNow, let job {
            Button("立即发送") { run { try await queue.sendNow(job) } }
                .buttonStyle(.bordered).frame(minHeight:44)
                .accessibilityHint("通过云端归档，对方仍需点击接收")
        }
        if canStop {
            Button(sending ? "取消发送" : "拒收") { stopping = true }.buttonStyle(.bordered).frame(minHeight:44)
        }
        if receive && (value.directNow || value.stage == .waiting) { OfferHelp() }
    }
    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        issue = nil
        Task {
            defer { busy = false }
            do { try await action() }
            catch { issue = friendly(error) }
        }
    }
}

struct FileCard: View {
    let desk: Desk
    let item: DriveItem
    var thumbnailCaption = false
    var offer: FileOffer?
    @Environment(\.deskStyle) private var style
    @Environment(\.dynamicTypeSize) private var textSize
    var body: some View {
        let job = desk.queue.find(item.id)
        let status = job?.label ?? offer?.label(for:desk.me.id) ?? "可下载"
        HStack(spacing: 8) {
            if !thumbnailCaption && textSize < .xxLarge {
                if style.layout == 1 { Capsule().fill(style.accent).frame(width:4) }
                Image(systemName:item.kind.symbol).font(.title2).frame(width:28)
            }
            VStack(alignment:.leading,spacing:5) {
                Text(verbatim:item.attachment.name).font(thumbnailCaption ? .subheadline.weight(.semibold) : .headline)
                    .lineLimit(thumbnailCaption ? 2 : 3).truncationMode(.middle)
                Text(verbatim:"\(sizeText(item.attachment.size)) · \(status)")
                    .font(thumbnailCaption ? .footnote : .subheadline).lineLimit(2)
                if let job, job.showsProgress {
                    ProgressView(value:Double(job.done),total:Double(max(1,job.ticket.file.size)))
                }
            }.frame(maxWidth:.infinity,alignment:.leading)
            if !thumbnailCaption {
                Image(systemName: job?.localReady == true ? "checkmark.circle" :
                        (offer?.terminal == true ? "minus.circle" : "arrow.down.circle"))
            }
        }
        .frame(maxWidth:.infinity,minHeight:54,alignment:.leading).contentShape(Rectangle())
    }
}

struct TaskControls: View {
    let queue: TransferQueue
    let job: TransferJob
    @Environment(\.dynamicTypeSize) private var textSize
    var body: some View {
        let layout = textSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment:.leading,spacing:4))
                                                  : AnyLayout(HStackLayout(spacing:8))
        VStack(alignment:.leading,spacing:8) {
            layout {
                Text(job.backgroundCopy ? job.backupLabel : job.label).frame(maxWidth:.infinity,alignment:.leading)
                if job.busy {
                    Button("暂停") { queue.pause(job) }.buttonStyle(.bordered).fixedSize()
                } else if job.phase == .paused || job.phase == .failed {
                    Button(job.phase == .failed ? "重试" : "继续") { queue.resume(job) }.buttonStyle(.bordered).fixedSize()
                }
            }
            if let offer = job.ticket.offer, job.phase != .done && job.phase != .closed {
                OfferButtons(queue:queue,value:offer)
            }
            if job.phase != .done && job.phase != .closed && !job.pending {
                ProgressView(value:Double(job.done),total:Double(max(1,job.ticket.file.size)))
                Text(verbatim:"\(sizeText(job.done)) / \(sizeText(job.ticket.file.size))").monospacedDigit()
            }
            if let reason = job.reason { Text(verbatim:reason).foregroundStyle(.orange) }
        }
    }
}

struct ExportDocument: UIViewControllerRepresentable {
    let url: URL
    let done: () -> Void
    func makeCoordinator() -> Delegate { Delegate(done) }
    func makeUIViewController(context:Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting:[url],asCopy:true)
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ uiViewController:UIDocumentPickerViewController,context:Context) {}
    final class Delegate: NSObject,UIDocumentPickerDelegate {
        let done: () -> Void
        init(_ done:@escaping () -> Void) { self.done = done }
        func documentPickerWasCancelled(_ controller:UIDocumentPickerViewController) { done() }
        func documentPicker(_ controller:UIDocumentPickerViewController,didPickDocumentsAt urls:[URL]) { done() }
    }
}

/// Retain verified plaintext only for the life of a system preview or export picker.
final class PreparedAttachment: Identifiable {
    let file: AttachmentRef
    let url: URL
    private let store: ArchiveStore
    init(_ file: AttachmentRef, url: URL, store: ArchiveStore) {
        self.file = file
        self.url = url
        self.store = store
    }
    deinit { store.release(url) }
}

private struct PreviewDocument: UIViewControllerRepresentable {
    let url: URL
    func makeCoordinator() -> Source { Source(url) }
    func makeUIViewController(context:Context) -> QLPreviewController {
        let viewer = QLPreviewController()
        viewer.dataSource = context.coordinator
        return viewer
    }
    func updateUIViewController(_ viewer:QLPreviewController,context:Context) {
        guard context.coordinator.url != url else { return }
        context.coordinator.url = url
        viewer.reloadData()
    }
    static func dismantleUIViewController(_ viewer:QLPreviewController,coordinator:Source) {
        viewer.dataSource = nil
    }
    final class Source: NSObject,QLPreviewControllerDataSource {
        var url: URL
        init(_ url:URL) { self.url = url }
        func numberOfPreviewItems(in controller:QLPreviewController) -> Int { 1 }
        func previewController(_ controller:QLPreviewController,previewItemAt index:Int) -> QLPreviewItem { url as NSURL }
    }
}

/// Keep the dismiss control outside Quick Look's navigation and gesture handling.
/// Tapping the document can hide the system chrome, but never our close button.
struct AttachmentPreview: View {
    let desk: Desk
    let item: DriveItem
    var documentURL: URL?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.deskStyle) private var style
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var pixels: CGImage?
    @State private var issue: String?

    var body: some View {
        VStack(spacing:0) {
            HStack(spacing:8) {
                Text(verbatim:item.attachment.name).font(.headline).lineLimit(1)
                    .truncationMode(.middle).foregroundStyle(style.ink)
                    .frame(maxWidth:.infinity,alignment:.leading)
                Button { dismiss() } label: {
                    HStack(spacing:5) {
                        Image(systemName:"xmark").font(.system(size:17,weight:.semibold))
                        if !textSize.isAccessibilitySize { Text("关闭").font(.body.weight(.semibold)) }
                    }
                    .padding(.horizontal,8).frame(minWidth:44,minHeight:44).contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(style.accent).fixedSize()
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("关闭预览").accessibilityIdentifier("attachment.preview.close")
                .accessibilitySortPriority(2)
            }
            .padding(.horizontal,12).padding(.top,8).padding(.bottom,2)
            .background(style.panel).zIndex(1)
            Divider()
            Group {
                if item.isPhoto {
                    if let pixels {
                        PhotoCanvas(image:pixels) { dismiss() }
                            .accessibilityLabel(Text(verbatim:item.attachment.name))
                    } else if let issue { problem(issue) }
                    else { ProgressView("正在解密校验").tint(style.accent).foregroundStyle(style.ink) }
                } else if let documentURL {
                    PreviewDocument(url:documentURL)
                } else { problem("文件暂不可用") }
            }
            .frame(maxWidth:.infinity,maxHeight:.infinity).clipped()
        }
        .background(style.paper)
        .presentationDragIndicator(.visible)
        .accessibilityAction(.escape) { dismiss() }
        .task(id:item.id) {
            guard item.isPhoto else { return }
            guard item.localPhoto(in:desk.queue) else { issue = "本机副本已移除"; return }
            do {
                let result = try await Thumbnails.shared.photo(item.attachment,store:desk.queue.files)
                try Task.checkCancellation()
                guard item.localPhoto(in:desk.queue) else { issue = "本机副本已移除"; return }
                if let result { pixels = result }
                else { issue = "图片过大或格式不支持，可在附件详情中存储到「文件」后查看" }
            } catch {
                if !Task.isCancelled { issue = friendly(error) }
            }
        }
        .onDisappear { pixels = nil }
    }

    private func problem(_ text: String) -> some View {
        ScrollView {
            Text(verbatim:text).foregroundStyle(style.ink).multilineTextAlignment(.center).padding()
        }.scrollBounceBehavior(.basedOnSize)
    }
}

/// Fit the bounded raster to the current safe viewport. Rotation discards the old zoom/offset.
private struct PhotoCanvas: UIViewRepresentable {
    let image: CGImage
    let close: () -> Void
    func makeUIView(context:Context) -> Canvas { Canvas(frame:.zero) }
    func updateUIView(_ view:Canvas,context:Context) {
        view.close = close
        if view.photo.image?.cgImage !== image {
            view.photo.image = UIImage(cgImage:image)
            view.viewport = .zero
            view.setNeedsLayout()
        }
    }
    static func dismantleUIView(_ view:Canvas,coordinator:()) {
        view.close = nil
        view.photo.image = nil
        view.delegate = nil
    }
    final class Canvas: UIScrollView, UIScrollViewDelegate {
        let photo = UIImageView()
        var viewport: CGSize = .zero
        var close: (() -> Void)?
        override init(frame:CGRect) {
            super.init(frame:frame)
            delegate = self
            minimumZoomScale = 1
            maximumZoomScale = 6
            contentInsetAdjustmentBehavior = .never
            showsHorizontalScrollIndicator = false
            showsVerticalScrollIndicator = false
            backgroundColor = .black
            addSubview(photo)
            let twice = UITapGestureRecognizer(target:self,action:#selector(zoomPhoto(_:)))
            twice.numberOfTapsRequired = 2
            let once = UITapGestureRecognizer(target:self,action:#selector(tapped))
            once.require(toFail:twice)
            addGestureRecognizer(twice)
            addGestureRecognizer(once)
            isAccessibilityElement = true
            accessibilityTraits = [.image,.adjustable]
        }
        required init?(coder:NSCoder) { nil }
        func viewForZooming(in scrollView:UIScrollView) -> UIView? { photo }
        override func layoutSubviews() {
            super.layoutSubviews()
            guard let image = photo.image, bounds.width > 0, bounds.height > 0 else { return }
            if viewport != bounds.size {
                viewport = bounds.size
                zoomScale = 1
                let scale = min(viewport.width / image.size.width,viewport.height / image.size.height)
                photo.frame = CGRect(x:0,y:0,width:image.size.width*scale,height:image.size.height*scale)
                contentSize = photo.bounds.size
                contentOffset = .zero
            }
            photo.center = CGPoint(x:max(viewport.width,contentSize.width)/2,
                                   y:max(viewport.height,contentSize.height)/2)
        }
        @objc private func tapped() {
            if zoomScale <= minimumZoomScale { close?() }
            else { setZoomScale(minimumZoomScale,animated:true) }
        }
        @objc private func zoomPhoto(_ tap: UITapGestureRecognizer) {
            guard zoomScale <= minimumZoomScale else { setZoomScale(minimumZoomScale,animated:true); return }
            let p = tap.location(in:photo)
            let w = bounds.width / 2.5, h = bounds.height / 2.5
            zoom(to:CGRect(x:p.x-w/2,y:p.y-h/2,width:w,height:h),animated:true)
        }
        override func accessibilityIncrement() { setZoomScale(min(maximumZoomScale,zoomScale+1),animated:false) }
        override func accessibilityDecrement() { setZoomScale(max(minimumZoomScale,zoomScale-1),animated:false) }
        override func accessibilityPerformEscape() -> Bool { close?(); return true }
    }
}

struct AttachmentView: View {
    let desk: Desk
    let file: AttachmentRef
    @Environment(\.deskStyle) private var style
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?
    @State private var exportURL: URL?
    @State private var preview = false
    @State private var exporting = false
    @State private var busy = false
    @State private var discard = false
    @State private var forward = false
    @State private var worker: Task<Void,Never>?
    private var job: TransferJob? { desk.queue.find(file.id) }
    var body: some View {
        NavigationStack {
            List {
                Section {
                    let value = file.current(desk.queue)
                    FileCard(desk:desk,item:file.item,offer:value)
                    if file.item.attachment.isFolder {
                        NavigationLink("目录 · \(file.item.attachment.entries.count) 项") {
                            List(file.item.attachment.entries,id:\.path) { entry in
                                Label { Text(verbatim:entry.path) }
                                    icon: { Image(systemName:entry.dir ? "folder" : "doc") }
                            }.navigationTitle("文件清单")
                        }
                    }
                    if let job {
                        if job.phase != .done && !job.backgroundCopy { TaskControls(queue:desk.queue,job:job) }
                        if !job.ticket.upload && job.directBytes > 0 {
                            LabeledContent("本次设备直传",value:sizeText(job.directBytes))
                        }
                    } else if let value {
                        OfferButtons(queue:desk.queue,value:value,file:file)
                    } else {
                        Button("下载并校验",systemImage:"arrow.down.circle") {
                            Task {
                                do {
                                    try await file.receive(desk.queue)
                                }
                                catch let issue { error = friendly(issue) }
                            }
                        }
                    }
                }.listRowBackground(style.panel)
                if let job, job.localReady || file.item.localPhoto(in:desk.queue) {
                    Section {
                        if file.canPreview {
                            Button(file.item.kind == .voice ? "播放语音" : "打开预览",systemImage:"eye") { open(preview:true) }
                        }
                        if job.localReady {
                            Button("存储到「文件」",systemImage:"square.and.arrow.down") { open(preview:false) }
                            Button("转发到设备",systemImage:"arrowshape.turn.up.right") { forward = true }
                        }
                    }.listRowBackground(style.panel)
                }
                if let job, !job.busy, !job.backgroundCopy {
                    Section {
                        Button(job.phase == .done ? "删除本机副本" : "丢弃本机任务",role:.destructive) { discard = true }
                    }.listRowBackground(style.panel)
                }
                if busy { ProgressView("正在解密校验") }
                if let error { StatusLine(message:error) }
            }
            .disabled(busy).page(style)
            .navigationTitle("附件").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("关闭") { worker?.cancel(); dismiss() } }
                ToolbarItem(placement:.topBarTrailing) {
                    Help("附件","本机副本以密文保存。预览和导出前会重新验证每个文件的 SHA-256。导出到其他位置的副本由你自行管理。永久删除归档请前往「云盘」。")
                }
            }
            .sheet(isPresented:$preview,onDismiss:release) {
                AttachmentPreview(desk:desk,item:file.item,documentURL:exportURL).id(file.id)
            }
            .sheet(isPresented:$exporting,onDismiss:release) {
                if let exportURL { ExportDocument(url:exportURL) { exporting = false } }
            }
            .sheet(isPresented:$forward) {
                if let job { ForwardPicker(desk:desk,content:.file(job)) }
            }
            .confirmationDialog("删除本机副本及对应的传输记录？",isPresented:$discard,titleVisibility:.visible) {
                Button("删除本机副本",role:.destructive) {
                    guard let job else { return }
                    Task {
                        do { try await desk.queue.discardLocal(job); dismiss() }
                        catch let issue { error = friendly(issue) }
                    }
                }
                Button("取消",role:.cancel) {}
            } message: { Text("未发送的内容将丢失。聊天消息和云端归档保留。") }
        }
        .onDisappear { worker?.cancel(); if !preview && !exporting { release() } }
    }
    private func open(preview:Bool) {
        guard !busy else { return }
        if preview && file.item.isPhoto { self.preview = true; return }
        busy = true
        let store = desk.queue.files, manifest = file.item.attachment
        worker = Task {
            defer { busy = false }
            do {
                let url = try await offload { try store.export(manifest) }
                if Task.isCancelled { store.release(url); return }
                exportURL = url
                self.preview = preview
                exporting = !preview
            } catch let issue { error = friendly(issue) }
        }
    }
    private func release() {
        if let exportURL { desk.queue.files.release(exportURL) }
        exportURL = nil
    }
}

struct ForwardPicker: View {
    enum Content { case text(String), file(TransferJob) }
    let desk: Desk
    let content: Content
    @Environment(\.dismiss) private var dismiss
    @Environment(\.deskStyle) private var style
    @State private var selected: Device?
    @State private var busy = false
    @State private var notice: String?
    var body: some View {
        NavigationStack {
            List {
                if let notice { StatusLine(message:notice) }
                ForEach(desk.ordered) { target in
                    Button { selected = target } label: {
                        HStack { DeviceBadge(device:target); Text(verbatim:desk.target(target)) }
                    }.listRowBackground(style.panel)
                }
                if busy { ProgressView("正在重新加密") }
            }
            .disabled(busy).interactiveDismissDisabled(busy).page(style)
            .navigationTitle("转发到").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement:.cancellationAction) { Button("取消") { dismiss() }.disabled(busy) } }
            .alert("确认转发？",isPresented:Binding(get:{ selected != nil },set:{ if !$0 { selected = nil } }),
                   presenting:selected) { device in
                Button("取消",role:.cancel) {}
                Button("发送") {
                    busy = true
                    Task {
                        defer { busy = false }
                        do {
                            switch content {
                            case .text(let value): try await desk.send(Draft(text:value),to:device.id)
                            case .file(let job): try await desk.queue.forward(job,to:device)
                            }
                            dismiss()
                        } catch { notice = friendly(error) }
                    }
                }
            } message: { target in
                if case .file = content, desk.queue.transferOffers {
                    Text(verbatim:desk.target(target) + "\n" + offerHint)
                } else { Text(verbatim:desk.target(target)) }
            }
        }
    }
}

struct VoiceComposer: View {
    let desk: Desk
    let peer: Device
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.deskStyle) private var style
    @State private var recorder: AVAudioRecorder?
    @State private var player: AVAudioPlayer?
    @State private var folder: URL?
    @State private var recording = false
    @State private var seconds = 0
    @State private var issue: String?
    @State private var working = false
    @State private var open = true

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing:20) {
                    Text(verbatim:desk.target(peer)).font(.headline).lineLimit(2).truncationMode(.middle)
                    Text(String(format:"%02d:%02d",seconds / 60,seconds % 60))
                        .font(.system(.largeTitle,design:.monospaced)).lineLimit(1).minimumScaleFactor(0.55)
                    if let issue { StatusLine(message:issue) }
                    if recording {
                        Button("结束录音",systemImage:"stop.circle.fill") { stopRecording() }.buttonStyle(PrimaryAction())
                    } else if recorder != nil {
                        let layout = textSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing:8))
                                                                  : AnyLayout(HStackLayout(spacing:8))
                        layout {
                            Button("重录") { Task { await start() } }.buttonStyle(.bordered)
                            Button("试听",systemImage:"play.fill") { play() }.buttonStyle(.bordered)
                        }
                        HStack {
                            Button("发送语音") { send() }.buttonStyle(PrimaryAction())
                            if desk.queue.transferOffers { OfferHelp() }
                        }
                    } else {
                        Button("开始录音",systemImage:"mic.fill") { Task { await start() } }.buttonStyle(PrimaryAction())
                    }
                }.disabled(working).padding(24)
            }.scrollBounceBehavior(.basedOnSize)
            .navigationTitle("语音").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement:.cancellationAction) { Button("取消") { dismiss() }.disabled(working) } }
        }
        .interactiveDismissDisabled(working)
        .task(id:recording) {
            while recording && !Task.isCancelled {
                do { try await Task.sleep(for:.milliseconds(250)) } catch { return }
                if let recorder, recorder.isRecording { seconds = Int(recorder.currentTime) }
                else { stopRecording() }
            }
        }
        .onChange(of:phase) { _,new in if new == .background { stopRecording(); player?.stop() } }
        .onDisappear {
            open = false
            stopRecording()
            player?.stop()
            if let folder { TemporaryImports.clean(folder) }
            try? AVAudioSession.sharedInstance().setActive(false,options:.notifyOthersOnDeactivation)
        }
    }

    private func start() async {
        working = true
        defer { working = false }
        guard await AVAudioApplication.requestRecordPermission() else {
            issue = "请在系统设置中允许麦克风访问"
            return
        }
        guard open, phase != .background else { return }
        do {
            issue = nil
            player?.stop()
            recorder = nil
            if let folder { TemporaryImports.clean(folder) }
            let directory = try TemporaryImports.begin()
            folder = directory
            let url = directory.appendingPathComponent("语音-\(Wire.now).m4a")
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord,mode:.default,options:[.defaultToSpeaker])
            try session.setActive(true)
            let audio = try AVAudioRecorder(url:url,settings:[
                AVFormatIDKey:kAudioFormatMPEG4AAC, AVSampleRateKey:44100,
                AVNumberOfChannelsKey:1, AVEncoderBitRateKey:64000
            ])
            guard audio.record(forDuration:300) else { throw PaError.invalid("录音启动失败") }
            recorder = audio
            seconds = 0
            recording = true
        } catch { issue = friendly(error) }
    }
    private func stopRecording() {
        recorder?.stop()
        recording = false
    }
    private func play() {
        guard let url = recorder?.url else { return }
        do {
            let player = try AVAudioPlayer(contentsOf:url)
            self.player = player
            player.play()
        } catch { issue = friendly(error) }
    }
    private func send() {
        guard !working, let url = recorder?.url else { return }
        working = true
        player?.stop()
        Task {
            defer { working = false }
            do {
                let source = desk.draft(peer.id)
                try await desk.queue.upload(to:peer,caption:Draft(reply:source.reply,quote:source.quote),hint:.voice) { store,id in
                    try store.prepare(source:url,id:id)
                }
                if source.reply != nil { desk.changeDraft(peer.id,Draft(text:source.text)) }
                dismiss()
            } catch { issue = friendly(error) }
        }
    }
}
