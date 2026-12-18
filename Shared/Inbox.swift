import Foundation

/// The share extension has no API client, session token or device key. A protected staging
/// directory is published atomically only after all NSItemProvider callbacks have finished.
struct InboxItem: Identifiable {
    let id: String
    let directory: URL
    let files: [URL]
    let text: String
}

enum ShareInbox {
    struct Index: Codable {
        var files: [String] = []
        var text: String = ""
    }

    private static let group = "group.com.passer1072.PaDesk"
    private static func groupRoot() -> URL? {
        #if SHARING
        let alt = (Bundle.main.object(forInfoDictionaryKey: "ALTAppGroups") as? [String]) ?? []
        let configured = Bundle.main.object(forInfoDictionaryKey: "PaDeskGroup") as? String ?? group
        // AltStore Classic re-signs the same group for the app and extension with the team suffix.
        for name in alt + [configured] where name == configured || name.hasPrefix(configured + ".") {
            if let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: name) {
                return container.appendingPathComponent("PaDeskInbox", isDirectory: true)
            }
        }
        #endif
        return nil
    }

    static func begin() throws -> URL {
        guard var root = groupRoot() else {
            throw NSError(domain: "PaDesk.Share", code: 1,
                          userInfo: [NSLocalizedDescriptionKey:"共享容器不可用，请从 PaDesk 内选择文件。"])
        }
        let stage = root.appendingPathComponent(UUID().uuidString.lowercased() + ".partial", isDirectory: true)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true,
                                                attributes: [.protectionKey: FileProtectionType.complete])
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try root.setResourceValues(flags)
        return stage
    }

    static func publish(_ index: Index, directory: URL) throws {
        guard let root = groupRoot(), directory.deletingLastPathComponent().path == root.path,
              directory.pathExtension == "partial", (!index.files.isEmpty || !index.text.isEmpty),
              index.files.count <= 50, index.text.utf8.count <= 1024 * 1024 else { throw CocoaError(.fileWriteUnknown) }
        try JSONEncoder().encode(index).write(to: directory.appendingPathComponent("items.json"),
                                             options: [.atomic,.completeFileProtection])
        try FileManager.default.moveItem(at: directory, to: directory.deletingPathExtension())
    }

    static func pending() -> [InboxItem] {
        guard let root = groupRoot(),
              let children = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys:nil)
        else { return [] }
        return children.compactMap { dir -> InboxItem? in
            let id = dir.lastPathComponent
            guard UUID(uuidString:id)?.uuidString.lowercased() == id,
                  let data = try? Data(contentsOf: dir.appendingPathComponent("items.json")),
                  let index = try? JSONDecoder().decode(Index.self,from:data),
                  index.files.count <= 50, index.text.utf8.count <= 1024 * 1024 else { return nil }
            var files: [URL] = []
            for (i,path) in index.files.enumerated() {
                let pieces = path.components(separatedBy:"/")
                guard pieces.count == 2, pieces[0] == String(i), !pieces[1].isEmpty,
                      pieces[1] != ".", pieces[1] != "..", !pieces[1].contains("\0") else { return nil }
                files.append(dir.appendingPathComponent(path))
            }
            return InboxItem(id:id, directory:dir, files:files, text:index.text)
        }
    }

    static func discard(_ directory: URL) {
        guard let root = groupRoot(), directory.deletingLastPathComponent().standardizedFileURL.path == root.path,
              UUID(uuidString:directory.deletingPathExtension().lastPathComponent) != nil else { return }
        try? FileManager.default.removeItem(at:directory)
    }
}
