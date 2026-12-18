import Foundation
import Photos
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

enum ImportTarget {
    case choose, cloud, peer(Device)
}
struct ImportBatch: Identifiable {
    let id = Wire.id()
    let files: [URL]
    var text = ""
    var voice = false
    var inbox: URL?
    var temporary: URL?

    init(files: [URL], temporary: URL? = nil, voice: Bool = false) {
        self.files = files
        self.temporary = temporary
        self.voice = voice
    }
    init(shared: InboxItem) {
        files = shared.files
        text = shared.text
        inbox = shared.directory
    }
    func release() {
        if let inbox { ShareInbox.discard(inbox) }
        if let temporary { TemporaryImports.clean(temporary) }
    }
}

@MainActor extension Desk {
    /// Provider URLs can be short-lived. Materialize protected encrypted blocks while access is
    /// valid, but leave both messaging and the transfer queue untouched until the user taps Send.
    func stage(_ batch: ImportBatch, for recipient: Device) async throws {
        defer { batch.release() }
        var failed = 0
        for url in batch.files {
            try Task.checkCancellation()
            do {
                try await queue.stage(for:recipient) { store,id in
                    try TemporaryImports.prepare(url,store:store,id:id)
                }
            } catch is CancellationError { throw CancellationError() }
            catch { if batch.files.count == 1 { throw error }; failed += 1 }
        }
        if failed > 0 { throw PaError.invalid("\(failed) 项未能加入待发区，其他项目已保留") }
    }
}

enum TemporaryImports {
    private static var root: URL { FileManager.default.temporaryDirectory.appendingPathComponent("PaDesk-Import", isDirectory:true) }
    static func begin() throws -> URL {
        let dir = root.appendingPathComponent(Wire.id(),isDirectory:true)
        try Paths.folder(dir)
        return dir
    }
    static func clean(_ url: URL) {
        guard url.deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path,
              Wire.validID(url.lastPathComponent) else { return }
        try? FileManager.default.removeItem(at:url)
    }
    static func clearAfterRestart() {
        for url in (try? FileManager.default.contentsOfDirectory(at:root,includingPropertiesForKeys:nil)) ?? [] {
            clean(url)
        }
    }

    /// Hold the security scope only while NSFileCoordinator grants actual read access.
    static func prepare(_ url: URL, store: ArchiveStore, id: String) throws -> Manifest {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        var error: NSError?
        var result: Result<Manifest,Error>?
        NSFileCoordinator().coordinate(readingItemAt:url, options:.withoutChanges, error:&error) { coordinated in
            result = Result { try store.prepare(source:coordinated,id:id) }
        }
        if let error { throw error }
        guard let result else { throw PaError.noAccess }
        return try result.get()
    }

    /// Original PhotoKit resources, including RAW alternates and paired Live Photo movies.
    /// Never substitute a transcoded preview when limited library access excludes a selection.
    static func originals(_ ids: [String]) async throws -> ImportBatch {
        let folder = try begin()
        var success = false
        defer { if !success { clean(folder) } }
        var files: [URL] = []
        for id in ids {
            try Task.checkCancellation()
            let found = PHAsset.fetchAssets(withLocalIdentifiers:[id],options:nil)
            guard let asset = found.firstObject else {
                throw PaError.invalid("所选照片不在授权范围，请在设置中允许访问这些照片")
            }
            let resources = PHAssetResource.assetResources(for:asset).filter {
                [.photo,.video,.audio,.alternatePhoto,.pairedVideo].contains($0.type)
            }
            guard !resources.isEmpty else { throw PaError.invalid("无法获取这项照片或视频的原件") }
            for resource in resources {
                try Task.checkCancellation()
                let name = resource.originalFilename
                guard Paths.safeName(name) else { throw Paths.unsafeName }
                let slot = folder.appendingPathComponent(String(files.count),isDirectory:true)
                try Paths.folder(slot)
                let destination = slot.appendingPathComponent(name)
                let options = PHAssetResourceRequestOptions()
                options.isNetworkAccessAllowed = true
                try await withCheckedThrowingContinuation { (resume: CheckedContinuation<Void,Error>) in
                    PHAssetResourceManager.default().writeData(for:resource,toFile:destination,options:options) { error in
                        if let error { resume.resume(throwing:error) } else { resume.resume() }
                    }
                }
                try FileManager.default.setAttributes([.protectionKey:FileProtectionType.complete],
                                                      ofItemAtPath:destination.path)
                files.append(destination)
            }
        }
        success = true
        return ImportBatch(files:files,temporary:folder)
    }
}

private struct OriginalPicker: UIViewControllerRepresentable {
    let finish: (Result<[String],Error>) -> Void
    func makeCoordinator() -> Delegate { Delegate(finish) }
    func makeUIViewController(context:Context) -> PHPickerViewController {
        var config = PHPickerConfiguration(photoLibrary:.shared())
        config.filter = .any(of:[.images,.videos])
        config.selectionLimit = 50
        config.selection = .ordered
        config.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration:config)
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ uiViewController:PHPickerViewController,context:Context) {}
    final class Delegate: NSObject, PHPickerViewControllerDelegate {
        let finish: (Result<[String],Error>) -> Void
        init(_ finish:@escaping (Result<[String],Error>) -> Void) { self.finish = finish }
        func picker(_ picker:PHPickerViewController,didFinishPicking results:[PHPickerResult]) {
            let ids = results.compactMap(\.assetIdentifier)
            if ids.count != results.count { finish(.failure(PaError.noAccess)) }
            else { finish(.success(ids)) }
        }
    }
}

/// A shared import button for either one explicitly selected peer or the private drive.
struct ImportMenu: View {
    let desk: Desk
    let target: ImportTarget
    var paste: (([NSItemProvider]) -> Void)? = nil
    @State private var files = false
    @State private var folders = false
    @State private var photos = false
    @State private var preparing = false
    @State private var batch: ImportBatch?
    @State private var error: String?
    @State private var pickedPeer: Device?
    private func freezeTarget() {
        if case .peer(let device) = target { pickedPeer = device } else { pickedPeer = nil }
    }
    private func accept(_ item: ImportBatch,peer: Device?) async throws {
        if let peer { try await desk.stage(item,for:peer) }
        else if case .peer = target { item.release(); throw PaError.invalid("请在目标会话重新选择") }
        else { batch = item }
    }
    var body: some View {
        Menu {
            Button("文件",systemImage:"doc") { freezeTarget(); folders = false; files = true }
            Button("文件夹",systemImage:"folder") { freezeTarget(); folders = true; files = true }
            Button("照片和视频原件",systemImage:"photo.on.rectangle") { freezeTarget(); requestPhotos() }
            if let paste {
                PasteButton(supportedContentTypes:[.fileURL,.folder,.image,.movie,.pdf,.audio,.archive],payloadAction:paste)
            }
        } label: {
            if preparing { ProgressView().frame(width:44,height:44) }
            else { Image(systemName:"plus.circle").font(.title2).iconButton("添加文件") }
        }
        .disabled(preparing || !desk.ready)
        .fileImporter(isPresented:$files,allowedContentTypes:folders ? [.folder] : [.item],
                      allowsMultipleSelection:true) { result in
            do {
                let urls = try result.get()
                if !urls.isEmpty {
                    let fixed = pickedPeer
                    preparing = true
                    Task {
                        defer { preparing = false }
                        do { try await accept(ImportBatch(files:urls),peer:fixed) }
                        catch let issue { error = friendly(issue) }
                    }
                }
            } catch let issue { if (issue as? CocoaError)?.code != .userCancelled { error = friendly(issue) } }
        }
        .sheet(isPresented:$photos) {
            OriginalPicker { result in
                photos = false
                let fixed = pickedPeer
                Task {
                    do {
                        let ids = try result.get()
                        if ids.isEmpty { return }
                        preparing = true
                        defer { preparing = false }
                        let received = try await TemporaryImports.originals(ids)
                        try await accept(received,peer:fixed)
                    } catch let issue { error = friendly(issue) }
                }
            }
            .ignoresSafeArea()
        }
        .sheet(item:$batch) { batch in ConfirmImport(desk:desk,batch:batch,target:target) }
        .messageAlert($error)
    }
    private func requestPhotos() {
        Task {
            let status = await PHPhotoLibrary.requestAuthorization(for:.readWrite)
            guard status == .authorized || status == .limited else {
                error = "未获得照片访问权限。可在系统设置中允许所选照片，或通过「文件」添加原件。"
                return
            }
            photos = true
        }
    }
}

struct ConfirmImport: View {
    let desk: Desk
    let batch: ImportBatch
    let target: ImportTarget
    @Environment(\.dismiss) private var dismiss
    @Environment(\.deskStyle) private var style
    @State private var selected = ""
    @State private var text = ""
    @State private var position = 0
    @State private var running = false
    @State private var error: String?
    @State private var discard = false
    @State private var worker: Task<Void,Never>?

    private var recipient: Device? {
        switch target {
        case .cloud: return nil
        case .peer(let device): return device
        case .choose: return desk.peers[selected]
        }
    }
    private var cloud: Bool {
        switch target {
        case .choose: return selected == "drive"
        case .cloud: return true
        case .peer: return false
        }
    }
    private var title: String {
        if cloud { return "我的云盘" }
        if let recipient { return desk.target(recipient) }
        return "选择接收设备"
    }
    var body: some View {
        NavigationStack {
            Form {
                Section("接收目标") {
                    if case .choose = target {
                        Picker("发送至",selection:$selected) {
                            Text("请选择").tag("")
                            if !batch.files.isEmpty && batch.text.isEmpty { Text("我的云盘").tag("drive") }
                            ForEach(desk.ordered) { item in Text(verbatim:desk.target(item)).tag(item.id) }
                        }.disabled(position > 0 || running)
                    }
                    Label { Text(verbatim:title).font(.headline) }
                        icon: { Image(systemName:cloud ? "externaldrive" : "paperplane") }
                }.listRowBackground(style.panel)
                if !batch.files.isEmpty {
                    Section("共 \(batch.files.count) 个项目") {
                        ForEach(Array(batch.files.enumerated()),id:\.offset) { index,url in
                            HStack {
                                Text(verbatim:url.lastPathComponent).lineLimit(3)
                                Spacer()
                                if index < position { Image(systemName:"checkmark").foregroundStyle(style.good) }
                                if running && index == position { ProgressView() }
                            }
                        }
                    }.listRowBackground(style.panel)
                }
                if !cloud {
                    Section {
                        TextField(batch.files.isEmpty ? "文本" : "附言",text:$text,axis:.vertical).lineLimit(1...5)
                            .disabled(running || position > 0)
                    }.listRowBackground(style.panel)
                }
                if let error { StatusLine(message:error) }
                if desk.driveKey == nil && !batch.files.isEmpty {
                    StatusLine(message:desk.cloudIssue ?? "等待云盘密钥")
                }
                if batch.inbox != nil && !running {
                    Button("丢弃暂存",role:.destructive) { discard = true }
                }
            }
            .page(style).navigationTitle("确认发送").navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(true)
            .onAppear { if position == 0 && text.isEmpty { text = batch.text } }
            .onDisappear { worker?.cancel() }
            .toolbar {
                if !cloud && !batch.files.isEmpty && desk.queue.transferOffers {
                    ToolbarItem(placement:.topBarTrailing) { OfferHelp() }
                }
                ToolbarItem(placement:.cancellationAction) {
                    Button(running ? "停止" : "取消") {
                        if running { worker?.cancel() }
                        else {
                            if batch.inbox == nil { batch.release() }
                            dismiss()
                        }
                    }
                }
                ToolbarItem(placement:.confirmationAction) {
                    Button(cloud ? "上传" : "发送") { run() }
                        .disabled(running || (!cloud && recipient == nil) ||
                                  (!batch.files.isEmpty && desk.driveKey == nil) ||
                                  (batch.files.isEmpty && text.isEmpty))
                }
            }
            .confirmationDialog("丢弃尚未发送的暂存内容？",isPresented:$discard,titleVisibility:.visible) {
                Button("永久丢弃",role:.destructive) { batch.release(); dismiss() }
                Button("取消",role:.cancel) {}
            }
        }
    }
    private func run() {
        guard !running, cloud || recipient != nil else { return }
        let peer = recipient
        running = true
        error = nil
        worker = Task {
            defer { running = false }
            do {
                if batch.files.isEmpty, let peer {
                    try await desk.send(Draft(text:text),to:peer.id)
                }
                while position < batch.files.count {
                    try Task.checkCancellation()
                    let file = batch.files[position]
                    let draft = peer.map { desk.draft($0.id) }
                    let caption = Draft(text:position == 0 ? text : "", reply:position == 0 ? draft?.reply : nil,
                                        quote:position == 0 ? draft?.quote : nil)
                    try await desk.queue.upload(to:peer,caption:caption,hint:batch.voice ? .voice : nil) { store,id in
                        try TemporaryImports.prepare(file,store:store,id:id)
                    }
                    position += 1
                    if position == 1, let peer, var draft, draft.reply != nil {
                        draft.reply = nil
                        draft.quote = nil
                        desk.changeDraft(peer.id,draft)
                    }
                }
                batch.release()
                dismiss()
            } catch let issue {
                error = Task.isCancelled ? "已停止，已排队的项目保留" : friendly(issue)
            }
        }
    }
}
