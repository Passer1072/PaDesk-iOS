import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

enum Paths {
    static let unsafeName = PaError.invalid("名称无法安全跨平台保存，请检查同名文件、路径或特殊字符")
    static let maxEntries = 10_000
    static func safeName(_ value: String) -> Bool {
        guard !value.isEmpty, value != ".", value != "..", value.utf8.count <= 255,
              !value.hasSuffix(" "), !value.hasSuffix("."),
              !value.unicodeScalars.contains(where: { scalar in
                  CharacterSet.controlCharacters.contains(scalar) || "<>:\"/\\|?*".unicodeScalars.contains(scalar)
                      || (0x202a...0x202e).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value)
              }) else { return false }
        let stem = String(value.prefix { $0 != "." }).uppercased()
        if ["AUX", "CON", "NUL", "PRN", "CONIN$", "CONOUT$"].contains(stem) { return false }
        if stem.count == 4, stem.hasPrefix("COM") || stem.hasPrefix("LPT"),
           "0123456789¹²³".contains(stem.last!) { return false }
        return true
    }
    static func components(_ path: String) throws -> [String] {
        guard path.utf8.count <= 4096 else { throw unsafeName }
        let parts = path.components(separatedBy: "/")
        guard parts.count <= 97, parts.allSatisfy(safeName) else { throw unsafeName }
        return parts
    }
    static func folder(_ url: URL) throws {
        let fm = FileManager.default
        #if os(iOS)
        try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
        #else
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        #endif
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw unsafeName }
    }
    static func protectedWrite(_ data: Data, to url: URL) throws {
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtection])
        #else
        try data.write(to: url, options: [.atomic])
        #endif
    }
    static func ensureSpace(_ required: Int, at url: URL) throws {
        let attrs = try FileManager.default.attributesOfFileSystem(forPath: url.path)
        if let available = (attrs[.systemFreeSize] as? NSNumber)?.int64Value,
           available < Int64(required) + 16 * 1024 * 1024 { throw PaError.noSpace }
    }

    /// Traverse by open descriptor. A symlink swapped into a directory after listing is never followed.
    static func walk(_ source: URL, visit: (String, FileHandle?, Int) throws -> Void) throws {
        guard source.isFileURL, safeName(source.lastPathComponent) else { throw unsafeName }
        var count = 0
        let flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK
        func visitFD(_ fd: Int32, _ path: String) throws {
            guard fd >= 0 else { throw PaError.noAccess }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            try Task.checkCancellation()
            _ = try components(path)
            count += 1
            guard count <= maxEntries else { throw PaError.invalid("文件夹超过 10,000 项，请分批发送") }
            var state = stat()
            guard fstat(fd, &state) == 0 else { throw PaError.noAccess }
            let type = state.st_mode & mode_t(S_IFMT)
            if type == mode_t(S_IFREG) {
                guard state.st_size >= 0, state.st_size <= Int64(Wire.maxArchive) else {
                    throw PaError.invalid("文件过大")
                }
                try visit(path, handle, Int(state.st_size))
                var after = stat()
                guard fstat(fd, &after) == 0, state.st_size == after.st_size else { throw PaError.noAccess }
                #if canImport(Darwin)
                guard state.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
                      state.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec else { throw PaError.noAccess }
                #else
                guard state.st_mtim.tv_sec == after.st_mtim.tv_sec,
                      state.st_mtim.tv_nsec == after.st_mtim.tv_nsec else { throw PaError.noAccess }
                #endif
                return
            }
            guard type == mode_t(S_IFDIR) else { throw PaError.noAccess }
            try visit(path, nil, 0)
            let duplicate = dup(fd)
            guard duplicate >= 0 else { throw PaError.noAccess }
            guard let directory = fdopendir(duplicate) else { close(duplicate); throw PaError.noAccess }
            defer { closedir(directory) }
            var names: [String] = []
            while true {
                errno = 0
                guard let row = readdir(directory) else {
                    guard errno == 0 else { throw PaError.noAccess }
                    break
                }
                let name = withUnsafePointer(to: &row.pointee.d_name) {
                    String(validatingUTF8: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
                }
                guard let name else { throw unsafeName }
                if name == "." || name == ".." { continue }
                guard safeName(name) else { throw unsafeName }
                guard names.count < maxEntries - count else {
                    throw PaError.invalid("文件夹超过 10,000 项，请分批发送")
                }
                names.append(name)
            }
            for name in names.sorted() {
                let child = name.withCString { openat(fd, $0, flags) }
                try visitFD(child, "\(path)/\(name.precomposedStringWithCanonicalMapping)")
            }
        }
        let fd = source.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path, flags)
        }
        try visitFD(fd, source.lastPathComponent.precomposedStringWithCanonicalMapping)
    }
}

extension Manifest {
    func validate() throws {
        _ = try Wire.checked(id)
        _ = try Wire.b64(key, length: 32)
        guard Paths.safeName(name), (0...Wire.maxArchive).contains(size),
              (1...Paths.maxEntries).contains(entries.count),
              isFolder || entries[0].path == name else { throw PaError.mismatch }
        var total = 0
        var seen: Set<String> = []
        var files: Set<String> = []
        var dirs: Set<String> = []
        for entry in entries {
            guard entry.size >= 0, entry.size <= size - total,
                  entry.dir ? entry.size == 0 && entry.sha256.isEmpty : Wire.isDigest(entry.sha256)
            else { throw PaError.mismatch }
            let parts = try Paths.components(entry.path)
            guard parts.first == name else { throw Paths.unsafeName }
            var path = ""
            for (index, part) in parts.enumerated() {
                let normalized = part.precomposedStringWithCanonicalMapping.folding(
                    options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX")
                )
                if !path.isEmpty { path += "/" }
                path += normalized
                guard !files.contains(path) else { throw Paths.unsafeName }
                if index + 1 < parts.count || entry.dir { dirs.insert(path) }
            }
            guard seen.insert(path).inserted else { throw Paths.unsafeName }
            if !entry.dir {
                guard !dirs.contains(path) else { throw Paths.unsafeName }
                files.insert(path)
            }
            total += entry.size
        }
        guard total == size else { throw PaError.mismatch }
    }
}
