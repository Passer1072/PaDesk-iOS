import Foundation
import SwiftUI
import UniformTypeIdentifiers
import ImageIO

extension TemporaryImports {
    static func dropped(_ providers:[NSItemProvider]) async throws -> ImportBatch {
        guard (1...50).contains(providers.count) else { throw PaError.invalid("每次最多添加 50 个文件") }
        let dir = try begin()
        var confirmed = false
        defer { if !confirmed { clean(dir) } }
        var urls: [URL] = []
        for (index,provider) in providers.enumerated() {
            let slot = dir.appendingPathComponent(String(index),isDirectory:true)
            try Paths.folder(slot)
            let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
            guard let uti = types.first(where:{ $0.conforms(to:.folder) || $0.conforms(to:.image) })
                    ?? types.first(where:{ $0.conforms(to:.data) && !$0.conforms(to:.url) && !$0.conforms(to:.text) })
                    ?? types.first(where:{ $0.conforms(to:.fileURL) })
                    ?? types.first(where:{ $0.conforms(to:.data) && !$0.conforms(to:.url) })
            else { throw PaError.noAccess }
            let suggestion = provider.suggestedName
            let saved: URL = try await withCheckedThrowingContinuation { continuation in
                let copy: @Sendable (URL?,Error?) -> Void = { source,error in
                    do {
                        if let error { throw error }
                        guard let source, source.isFileURL else { throw PaError.noAccess }
                        let scoped = source.startAccessingSecurityScopedResource()
                        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
                        let attrs = try source.resourceValues(forKeys:[.isRegularFileKey,.isDirectoryKey,.isSymbolicLinkKey])
                        guard attrs.isRegularFile == true || attrs.isDirectory == true,
                              attrs.isSymbolicLink != true else { throw PaError.noAccess }
                        var name = suggestion.flatMap { Paths.safeName($0) ? $0 : nil } ?? source.lastPathComponent
                        if attrs.isRegularFile == true && (name as NSString).pathExtension.isEmpty {
                            let ext = source.pathExtension.isEmpty ? uti.preferredFilenameExtension : source.pathExtension
                            if let ext, !ext.isEmpty, !uti.conforms(to:.fileURL) { name += "." + ext }
                        }
                        guard Paths.safeName(name) else { throw Paths.unsafeName }
                        let destination = slot.appendingPathComponent(name)
                        try FileManager.default.copyItem(at:source,to:destination)
                        try FileManager.default.setAttributes([.protectionKey:FileProtectionType.complete],
                                                              ofItemAtPath:destination.path)
                        continuation.resume(returning:destination)
                    } catch { continuation.resume(throwing:error) }
                }
                if uti.conforms(to:.fileURL) || uti.conforms(to:.folder) {
                    provider.loadInPlaceFileRepresentation(forTypeIdentifier:uti.identifier) { url,_,error in copy(url,error) }
                } else {
                    provider.loadFileRepresentation(forTypeIdentifier:uti.identifier) { url,error in copy(url,error) }
                }
            }
            urls.append(saved)
        }
        confirmed = true
        return ImportBatch(files:urls,temporary:dir)
    }
}

extension DriveItem {
    var isPhoto: Bool {
        !attachment.isFolder && (kind == .image || Kind.classify(URL(fileURLWithPath:attachment.name)) == .image)
    }
    @MainActor func localPhoto(in queue: TransferQueue) -> Bool {
        guard isPhoto, let job = queue.find(id), job.ticket.item == self else { return false }
        // Uploads already have a complete encrypted snapshot, even while waiting for acceptance.
        return job.ticket.upload || job.phase == .done
    }
    var inlineThumb: String? {
        guard isPhoto, let value = attachment.thumb, !value.isEmpty, value.utf8.count <= InlinePhoto.base64Limit else { return nil }
        return value
    }
}

actor Thumbnails {
    static let shared = Thumbnails()
    // Only visible cells retain decoded pixels. No persistent plaintext cache.
    func thumbnail(_ item: DriveItem, local: ArchiveStore?) -> CGImage? {
        if let local, let result = try? photo(item.attachment,store:local,limit:480) { return result }
        // The sender's small JPEG is part of the decrypted message. Never fetch an attachment here.
        guard !Task.isCancelled, let text = item.inlineThumb, !item.attachment.isFolder,
              let data = Data(base64Encoded:text), (4...InlinePhoto.byteLimit).contains(data.count),
              data.base64EncodedString() == text,
              data.starts(with:[0xff,0xd8]), data.suffix(2).elementsEqual([0xff,0xd9]),
              let image = CGImageSourceCreateWithData(data as CFData,[kCGImageSourceShouldCache:false] as CFDictionary),
              CGImageSourceGetStatus(image) == .statusComplete, CGImageSourceGetCount(image) == 1
        else { return nil }
        return decode(image,limit:384,embedded:true)
    }

    // Use ImageIO downsampling for the zoomable preview too. Never decode a full camera image
    // into a UIImage or hold on to a decrypted temporary file while the preview is open.
    func photo(_ file: Manifest, store: ArchiveStore, limit: Int = 2_560) throws -> CGImage? {
        guard file.size <= 64 * 1024 * 1024, !file.isFolder else { return nil }
        try Task.checkCancellation()
        let source = try store.export(file)
        defer { store.release(source) }
        try Task.checkCancellation()
        let options = [kCGImageSourceShouldCache:false] as CFDictionary
        guard let image = CGImageSourceCreateWithURL(source as CFURL,options) else { return nil }
        return decode(image,limit:limit,embedded:false)
    }

    private func decode(_ image: CGImageSource, limit: Int, embedded: Bool) -> CGImage? {
        let options = [kCGImageSourceShouldCache:false] as CFDictionary
        guard let uti = CGImageSourceGetType(image), let type = UTType(uti as String),
              embedded ? type == .jpeg : ([UTType.jpeg,.png,.heic,.heif,.gif,.webP,.tiff,.bmp].contains(type)
                  || type.identifier == "public.avif" || type.conforms(to:.rawImage)),
              let attrs = CGImageSourceCopyPropertiesAtIndex(image,0,options) as? [CFString:Any],
              let w = attrs[kCGImagePropertyPixelWidth] as? Int,
              let h = attrs[kCGImagePropertyPixelHeight] as? Int,
              (1...16_384).contains(w), (1...16_384).contains(h), w * h <= 64_000_000,
              !embedded || max(w,h) <= 384, !Task.isCancelled
        else { return nil }
        if let orientation = attrs[kCGImagePropertyOrientation] {
            guard let value = orientation as? Int, (1...8).contains(value) else { return nil }
        }
        let settings = [kCGImageSourceThumbnailMaxPixelSize:limit,
                        kCGImageSourceCreateThumbnailFromImageAlways:true,
                        kCGImageSourceShouldCacheImmediately:true,
                        kCGImageSourceCreateThumbnailWithTransform:true] as CFDictionary
        guard let result = CGImageSourceCreateThumbnailAtIndex(image,0,settings),
              max(result.width,result.height) <= limit, !Task.isCancelled else { return nil }
        return result
    }
}

struct Thumbnail: View {
    let desk: Desk
    let item: DriveItem
    var height: CGFloat = 130
    var staged = false
    var hideOnFailure = false
    @Environment(\.deskStyle) private var style
    private struct Request: Equatable {
        let device: String
        let item: DriveItem
        let inline: String?
        let local: Bool
    }
    @State private var result: (Request, CGImage?)?
    var body: some View {
        let local = item.localPhoto(in:desk.queue) || (staged && desk.queue.staged.contains { $0.item == item })
        let request = Request(device:desk.me.id,item:item,inline:item.inlineThumb,local:local)
        let current = result?.0 == request
        let image = current ? result?.1 : nil
        ZStack {
            RoundedRectangle(cornerRadius:style.radius).fill(style.selected)
            if let image { Image(decorative:image,scale:1).resizable().scaledToFit() }
            else { Image(systemName:item.kind.symbol).font(.largeTitle).foregroundStyle(style.accent) }
        }
        .frame(height:hideOnFailure && current && image == nil ? 0 : height)
        .clipShape(RoundedRectangle(cornerRadius:style.radius))
        .accessibilityHidden(true)
        .task(id:request) {
            result = nil
            guard item.isPhoto, local || item.inlineThumb != nil else { return }
            let pixels = await Thumbnails.shared.thumbnail(item,local:local ? desk.queue.files : nil)
            if !Task.isCancelled { result = (request,pixels) }
        }
        .onDisappear { result = nil }
    }
}
