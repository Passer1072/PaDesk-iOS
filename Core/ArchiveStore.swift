import Foundation

/// Only authenticated ciphertext lives in the queue. A transfer id never becomes a filesystem
/// component until it has been checked. Names from another device are used only in a fresh export.
struct ArchiveStore {
    let base: URL
    private var packets: URL { base.appendingPathComponent("Packets", isDirectory: true) }
    private var previews: URL { base.appendingPathComponent("Preview", isDirectory: true) }
    private var backups: URL { base.appendingPathComponent("Backups", isDirectory: true) }

    init(base: URL) throws {
        self.base = base
        try Paths.folder(packets)
        try Paths.folder(previews)
        try Paths.folder(backups)
    }

    struct Backup: Identifiable {
        let id: String
        let url: URL
        let bytes, created: Int
    }
    struct Usage {
        var media = 0, files = 0, pending = 0, previewBytes = 0
        var backups = [Backup]()
        var backupBytes: Int { backups.reduce(0) { $0 + $1.bytes } }
    }
    func backupURL(_ id: String) throws -> URL {
        backups.appendingPathComponent(try Wire.checked(id)).appendingPathExtension("padesk-backup")
    }
    func removeBackup(_ file: Backup) throws {
        guard file.url == (try backupURL(file.id)) else { throw PaError.mismatch }
        try FileManager.default.removeItem(at:file.url)
    }

    /// Count only content under this device's protected container. Never enumerate external exports.
    func usage(_ jobs: [Ticket], drafts: [StagedAttachment] = []) throws -> Usage {
        let fm = FileManager.default
        func bytes(_ directory: URL) throws -> Int {
            var total = 0
            guard let enumerator = fm.enumerator(at:directory,includingPropertiesForKeys:[.fileSizeKey,.isRegularFileKey]) else {
                return 0
            }
            for case let file as URL in enumerator {
                try Task.checkCancellation()
                guard let meta = try? file.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey]),
                      meta.isRegularFile == true, meta.isSymbolicLink != true else { continue }
                total += meta.fileSize ?? 0
            }
            return total
        }
        var totals = Usage()
        totals.previewBytes = try bytes(previews)
        for draft in drafts { totals.pending += try bytes(directory(draft.id)) }
        for ticket in jobs {
            let size = try bytes(directory(ticket.id))
            if !ticket.completed { totals.pending += size }
            else if [.image,.video,.voice].contains(ticket.item.kind) { totals.media += size }
            else { totals.files += size }
        }
        for url in try fm.contentsOfDirectory(at:backups,includingPropertiesForKeys:nil) {
            let id = url.deletingPathExtension().lastPathComponent
            guard Wire.validID(id), try url == backupURL(id) else { continue }
            let meta = try url.resourceValues(forKeys:[.creationDateKey,.fileSizeKey,.isRegularFileKey,.isSymbolicLinkKey])
            guard meta.isRegularFile == true, meta.isSymbolicLink != true else { continue }
            totals.backups.append(Backup(id:id,url:url,bytes:meta.fileSize ?? 0,
                                         created:Int(meta.creationDate?.timeIntervalSince1970 ?? 0)))
        }
        totals.backups.sort { $0.created > $1.created }
        return totals
    }

    private func directory(_ id: String) throws -> URL {
        packets.appendingPathComponent(try Wire.checked(id), isDirectory: true)
    }

    func prunePreviews() throws {
        let fm = FileManager.default
        for url in try fm.contentsOfDirectory(at: previews, includingPropertiesForKeys: nil)
        where Wire.validID(url.deletingPathExtension().lastPathComponent) {
            try fm.removeItem(at: url)
        }
    }

    func pruneOrphans(keep: Set<String>) throws {
        let fm = FileManager.default
        for url in try fm.contentsOfDirectory(at: packets, includingPropertiesForKeys: nil)
        where Wire.validID(url.lastPathComponent) && !keep.contains(url.lastPathComponent) {
            try fm.removeItem(at: url)
        }
    }

    func remove(_ id: String) throws {
        let target = try directory(id)
        if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
    }

    private func write(_ packet: Data, id: String, index: Int) throws {
        let dir = try directory(id)
        try Paths.folder(dir)
        try Paths.ensureSpace(packet.count, at: dir)
        try Paths.protectedWrite(packet, to: dir.appendingPathComponent("\(index).block"))
    }

    func packet(_ manifest: Manifest, index: Int) throws -> Data {
        let expected = try manifest.length(at: index) + Wire.overhead
        let url = try directory(manifest.id).appendingPathComponent("\(index).block")
        let attrs = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard attrs.isRegularFile == true, attrs.isSymbolicLink != true,
              attrs.fileSize == expected else { throw PaError.mismatch }
        let data = try Data(contentsOf: url)
        guard data.count == expected else { throw PaError.mismatch }
        return data
    }

    private func open(_ packet: Data, _ manifest: Manifest, index: Int) throws -> Data {
        guard try packet.count == manifest.length(at: index) + Wire.overhead else { throw PaError.mismatch }
        return try Crypto.decrypt(packet, key: Wire.b64(manifest.key, length: 32), context: "\(manifest.id):\(index)")
    }

    func hasPacket(_ manifest: Manifest, index: Int) -> Bool {
        do {
            _ = try open(packet(manifest, index: index), manifest, index: index)
            return true
        } catch { return false }
    }

    func authenticatedPacket(_ manifest: Manifest, index: Int) throws -> Data {
        let data = try packet(manifest, index: index)
        _ = try open(data, manifest, index: index)
        return data
    }

    /// Only the immutable, authenticated local snapshot is served. Use a new
    /// nonce on the peer leg, without reopening an external file provider.
    func peerPacket(_ manifest: Manifest, index: Int) throws -> Data {
        var plain = try open(packet(manifest,index:index),manifest,index:index)
        defer { plain.resetBytes(in:0..<plain.count) }
        try Task.checkCancellation()
        return try Crypto.encrypt(plain,key:Wire.b64(manifest.key,length:32),
                                  context:"\(manifest.id):\(index)")
    }

    func receive(_ packet: Data, manifest: Manifest, index: Int) throws {
        _ = try open(packet, manifest, index: index)
        try write(packet, id: manifest.id, index: index)
    }

    /// Snapshot a file or directory only once. The sealed 4 MiB stream crosses file boundaries.
    /// A retry after a lost PUT response must preserve exactly the original nonce and packet.
    func prepare(source: URL, id: String, progress: (Int) -> Void = { _ in }) throws -> Manifest {
        let dir = try directory(id)
        guard !FileManager.default.fileExists(atPath: dir.path) else { throw PaError.mismatch }
        try Paths.folder(dir)
        var success = false
        defer { if !success { try? remove(id) } }
        var block = Data()
        var entries: [Entry] = []
        let key = Crypto.randomKey()
        var index = 0
        var size = 0
        func sealBlock() throws {
            guard !block.isEmpty else { return }
            let packet = try Crypto.encrypt(block, key: key, context: "\(id):\(index)")
            try write(packet, id: id, index: index)
            block.removeAll(keepingCapacity: true)
            index += 1
            progress(size)
        }
        var photo: Data?
        try Paths.walk(source) { path, handle, length in
            guard let handle else {
                entries.append(Entry(path: path, size: 0, sha256: "", dir: true))
                return
            }
            guard length <= Wire.maxArchive - size else { throw PaError.invalid("总大小超过归档上限") }
            try Paths.ensureSpace(length + block.count, at: dir)
            if entries.isEmpty { photo = InlinePhoto.collect(name: path, size: length) }
            var sha = Crypto.SHA256()
            var left = length
            while left > 0 {
                try Task.checkCancellation()
                let count = min(512 * 1024, left, Wire.chunk - block.count)
                guard let data = try handle.read(upToCount: count), !data.isEmpty else { throw PaError.noAccess }
                sha.update(data)
                photo?.append(data)
                block.append(data)
                left -= data.count
                size += data.count
                if block.count == Wire.chunk { try sealBlock() }
            }
            entries.append(Entry(path: path, size: length, sha256: sha.finish(), dir: false))
        }
        try sealBlock()
        let file = Manifest(id: id, key: key.base64EncodedString(),
                            name: source.lastPathComponent.precomposedStringWithCanonicalMapping,
                            size: size, entries: entries, thumb: InlinePhoto.encode(photo))
        try file.validate()
        success = true
        return file
    }

    /// Forwarding creates a fresh key, nonce sequence and transfer, even to the same peer.
    func duplicate(_ manifest: Manifest, id: String) throws -> Manifest {
        try manifest.validate()
        let dir = try directory(id)
        guard !FileManager.default.fileExists(atPath: dir.path) else { throw PaError.mismatch }
        try Paths.folder(dir)
        var success = false
        defer { if !success { try? remove(id) } }
        try Paths.ensureSpace(manifest.size, at: dir)
        let key = Crypto.randomKey()
        var photo = manifest.isFolder ? nil : InlinePhoto.collect(name:manifest.name, size:manifest.size)
        for i in 0..<manifest.chunks {
            try Task.checkCancellation()
            let clear = try open(packet(manifest, index: i), manifest, index: i)
            photo?.append(clear)
            try write(Crypto.encrypt(clear, key: key, context: "\(id):\(i)"), id: id, index: i)
        }
        let copy = Manifest(id: id, key: key.base64EncodedString(), name: manifest.name,
                            size: manifest.size, entries: manifest.entries, thumb: InlinePhoto.encode(photo))
        try verify(copy)
        success = true
        return copy
    }

    /// Verify every file (including empty files) before marking it saved or publishing any bytes.
    func verify(_ manifest: Manifest) throws { try stream(manifest, output: nil) }

    func export(_ manifest: Manifest) throws -> URL {
        try manifest.validate()
        let destination = previews.appendingPathComponent(Wire.id(), isDirectory: true)
        let stage = destination.appendingPathExtension("partial")
        try Paths.ensureSpace(manifest.size, at: previews)
        try Paths.folder(stage)
        do {
            try stream(manifest, output: stage)
            try FileManager.default.moveItem(at: stage, to: destination)
            return destination.appendingPathComponent(manifest.name, isDirectory: manifest.isFolder)
        } catch {
            try? FileManager.default.removeItem(at: stage)
            throw error
        }
    }

    func release(_ url: URL) {
        let parent = url.deletingLastPathComponent()
        guard parent.deletingLastPathComponent().standardizedFileURL.path == previews.standardizedFileURL.path,
              Wire.validID(parent.lastPathComponent) else { return }
        try? FileManager.default.removeItem(at: parent)
    }

    private func stream(_ manifest: Manifest, output: URL?) throws {
        try manifest.validate()
        var block = Data()
        var pos = 0
        var i = 0
        for entry in manifest.entries {
            try Task.checkCancellation()
            let file = output?.appendingPathComponent(entry.path, isDirectory: entry.dir)
            if let file { try Paths.folder(entry.dir ? file : file.deletingLastPathComponent()) }
            if entry.dir { continue }
            var handle: FileHandle?
            if let file {
                #if os(iOS)
                try Data().write(to: file, options: [.withoutOverwriting, .completeFileProtection])
                #else
                try Data().write(to: file, options: .withoutOverwriting)
                #endif
                handle = try FileHandle(forWritingTo: file)
            }
            defer { try? handle?.close() }
            var sha = Crypto.SHA256()
            var left = entry.size
            while left > 0 {
                try Task.checkCancellation()
                if pos == block.count {
                    block = try open(packet(manifest, index: i), manifest, index: i)
                    pos = 0
                    i += 1
                }
                let length = min(block.count - pos, left)
                let range = block[pos..<(pos + length)]
                sha.update(range)
                try handle?.write(contentsOf: range)
                left -= length
                pos += length
            }
            guard sha.finish() == entry.sha256 else { throw PaError.mismatch }
            try handle?.close()
            handle = nil
        }
        guard pos == block.count, i == manifest.chunks else { throw PaError.mismatch }
    }
}
