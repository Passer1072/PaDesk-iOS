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

private actor Thumbnails {
    static let shared = Thumbnails()
    // No persistent cleartext thumbnails. A single decoder bounds in-flight memory on scroll.
    func thumbnail(_ file: Manifest, store: ArchiveStore) throws -> CGImage? {
        guard file.size < 32 * 1024 * 1024, !file.isFolder else { return nil }
        try Task.checkCancellation()
        let source = try store.export(file)
        defer { store.release(source) }
        let options = [kCGImageSourceShouldCache:false] as CFDictionary
        guard let image = CGImageSourceCreateWithURL(source as CFURL,options),
              let uti = CGImageSourceGetType(image), let type = UTType(uti as String),
              [UTType.jpeg,.png,.heic,.heif,.gif,.webP,.tiff].contains(type),
              let attrs = CGImageSourceCopyPropertiesAtIndex(image,0,options) as? [CFString:Any],
              let w = attrs[kCGImagePropertyPixelWidth] as? Int,
              let h = attrs[kCGImagePropertyPixelHeight] as? Int,
              (1...16_384).contains(w), (1...16_384).contains(h), w * h <= 64_000_000
        else { return nil }
        let settings = [kCGImageSourceThumbnailMaxPixelSize:480,
                        kCGImageSourceCreateThumbnailFromImageAlways:true,
                        kCGImageSourceCreateThumbnailWithTransform:true] as CFDictionary
        return CGImageSourceCreateThumbnailAtIndex(image,0,settings)
    }
}

struct Thumbnail: View {
    let desk: Desk
    let item: DriveItem
    var height: CGFloat = 130
    var staged = false
    @Environment(\.deskStyle) private var style
    @State private var image: CGImage?
    var body: some View {
        let saved = desk.queue.find(item.id)?.phase == .done || (staged && desk.queue.staged.contains { $0.id == item.id })
        ZStack {
            RoundedRectangle(cornerRadius:style.radius).fill(style.selected)
            if let image { Image(decorative:image,scale:1).resizable().scaledToFit() }
            else { Image(systemName:item.kind.symbol).font(.largeTitle).foregroundStyle(style.accent) }
        }
        .frame(height:height)
        .task(id:saved) {
            guard saved, item.kind == .image else { image = nil; return }
            let result = try? await Thumbnails.shared.thumbnail(item.attachment,store:desk.queue.files)
            if !Task.isCancelled { image = result }
        }
        .onDisappear { image = nil }
    }
}
