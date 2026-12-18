import UIKit
import UniformTypeIdentifiers

final class ShareViewController: UIViewController {
    private let heading = UILabel()
    private let detail = UILabel()
    private let save = UIButton(type:.system)
    private let cancel = UIButton(type:.system)
    private var task: Task<Void,Never>?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
        heading.text = "PaDesk"
        heading.font = .preferredFont(forTextStyle:.largeTitle)
        detail.font = .preferredFont(forTextStyle:.body)
        detail.text = "暂存 \(providers.count) 项。打开 PaDesk 选择接收设备后再发送。"
        for label in [heading,detail] {
            label.adjustsFontForContentSizeCategory = true
            label.numberOfLines = 0
            label.setContentCompressionResistancePriority(.required,for:.vertical)
        }
        save.configuration = .filled()
        save.setTitle("暂存到 PaDesk",for:.normal)
        save.addTarget(self, action:#selector(stage), for:.touchUpInside)
        cancel.setTitle("取消",for:.normal)
        cancel.addTarget(self, action:#selector(abort), for:.touchUpInside)
        let stack = UIStackView(arrangedSubviews:[heading,detail,save,cancel])
        stack.axis = .vertical
        stack.spacing = 20
        let scroll = UIScrollView()
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.translatesAutoresizingMaskIntoConstraints = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll)
        scroll.addSubview(stack)
        // Center the actions on tall screens, then let the content grow beyond
        // the viewport instead of compressing text or hiding the buttons.
        let content = scroll.contentLayoutGuide
        let frame = scroll.frameLayoutGuide
        let fit = content.heightAnchor.constraint(equalTo:frame.heightAnchor)
        fit.priority = UILayoutPriority(200)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo:view.safeAreaLayoutGuide.topAnchor),
            scroll.bottomAnchor.constraint(equalTo:view.safeAreaLayoutGuide.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo:view.layoutMarginsGuide.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo:view.layoutMarginsGuide.trailingAnchor),
            content.widthAnchor.constraint(equalTo:frame.widthAnchor),
            content.heightAnchor.constraint(greaterThanOrEqualTo:frame.heightAnchor),
            fit,
            stack.leadingAnchor.constraint(equalTo:content.leadingAnchor,constant:8),
            stack.trailingAnchor.constraint(equalTo:content.trailingAnchor,constant:-8),
            stack.topAnchor.constraint(greaterThanOrEqualTo:content.topAnchor,constant:16),
            stack.bottomAnchor.constraint(lessThanOrEqualTo:content.bottomAnchor,constant:-16),
            stack.centerYAnchor.constraint(equalTo:content.centerYAnchor),
            save.heightAnchor.constraint(greaterThanOrEqualToConstant:48),
            cancel.heightAnchor.constraint(greaterThanOrEqualToConstant:44)
        ])
    }

    private var providers: [NSItemProvider] {
        (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
    }

    @objc private func abort() {
        task?.cancel()
        extensionContext?.cancelRequest(withError:CocoaError(.userCancelled))
    }

    @objc private func stage() {
        guard task == nil else { return }
        save.isEnabled = false
        task = Task {
            do {
                let items = providers
                guard (1...50).contains(items.count) else { throw CocoaError(.fileReadTooLarge) }
                let dir = try ShareInbox.begin()
                var published = false
                defer { if !published { ShareInbox.discard(dir) } }
                var index = ShareInbox.Index()
                for (position,provider) in items.enumerated() {
                    try Task.checkCancellation()
                    detail.text = "正在暂存 \(position + 1) / \(items.count)"
                    let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
                    if !types.contains(where: { $0.conforms(to:.fileURL) }),
                       let textType = types.first(where: { $0 == .url || $0.conforms(to:.plainText) }),
                       !types.contains(where: { $0.conforms(to:.image) || $0.conforms(to:.movie) }) {
                        let value = try await readText(provider, type:textType.identifier)
                        if !index.text.isEmpty { index.text += "\n" }
                        index.text += value
                    } else {
                        let identifier = types.first { $0.conforms(to:.data) && !$0.conforms(to:.url) }?.identifier
                            ?? types.first?.identifier
                        guard let identifier else { throw CocoaError(.fileReadUnknown) }
                        let path = try await copy(provider, type:identifier, position:index.files.count, into:dir)
                        index.files.append(path)
                    }
                }
                try Task.checkCancellation()
                try ShareInbox.publish(index,directory:dir)
                published = true
                extensionContext?.completeRequest(returningItems:nil)
            } catch {
                if Task.isCancelled { return }
                detail.text = "无法暂存。请检查共享容器、空间和文件权限，或从 PaDesk 内选择文件。"
                save.isEnabled = true
                task = nil
            }
        }
    }

    private func readText(_ provider: NSItemProvider, type: String) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            provider.loadItem(forTypeIdentifier:type,options:nil) { item,error in
                if let error { continuation.resume(throwing:error); return }
                if let url = item as? URL, !url.isFileURL { continuation.resume(returning:url.absoluteString) }
                else if let value = item as? String { continuation.resume(returning:value) }
                else if let bytes = item as? Data, let value = String(data:bytes, encoding:.utf8) {
                    continuation.resume(returning:value)
                } else { continuation.resume(throwing:CocoaError(.fileReadUnknown)) }
            }
        }
    }

    private func copy(_ provider: NSItemProvider, type: String, position: Int, into directory: URL) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            let suggested = provider.suggestedName
            provider.loadFileRepresentation(forTypeIdentifier:type) { source,error in
                do {
                    if let error { throw error }
                    guard let source, source.isFileURL else { throw CocoaError(.fileReadUnknown) }
                    let attrs = try source.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey])
                    guard attrs.isRegularFile == true, attrs.isSymbolicLink != true else { throw CocoaError(.fileReadNoPermission) }
                    let slot = directory.appendingPathComponent(String(position),isDirectory:true)
                    try FileManager.default.createDirectory(at:slot,withIntermediateDirectories:false,
                        attributes:[.protectionKey:FileProtectionType.complete])
                    var name = source.lastPathComponent
                    if let suggested, !suggested.isEmpty, !suggested.contains("/"), !suggested.contains("\0"),
                       suggested != ".", suggested != ".." {
                        name = suggested
                        if (name as NSString).pathExtension.isEmpty && !source.pathExtension.isEmpty {
                            name += "." + source.pathExtension
                        }
                    }
                    let destination = slot.appendingPathComponent(name)
                    // NSItemProvider removes its temporary URL as soon as this completion returns.
                    try FileManager.default.copyItem(at:source,to:destination)
                    try FileManager.default.setAttributes([.protectionKey:FileProtectionType.complete],ofItemAtPath:destination.path)
                    continuation.resume(returning:"\(position)/\(name)")
                } catch { continuation.resume(throwing:error) }
            }
        }
    }
}
