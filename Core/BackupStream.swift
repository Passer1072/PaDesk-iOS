import Foundation

enum BackupStream {
    static let maxRecord = 8 * 1024 * 1024
    private struct Footer: Codable { let end: Bool; let count: Int }
    private static var encoder: JSONEncoder {
        let value = JSONEncoder()
        value.outputFormatting = [.withoutEscapingSlashes]
        return value
    }

    static func write(to url: URL, drive: DriveKey,
                      produce: ((_ append: (ChatRecord) throws -> Void) throws -> Void)) throws -> Int {
        let header = BackupHeader(owner: drive.owner, key_id: drive.currentID, id: Wire.id())
        let encoder = self.encoder
        try (encoder.encode(header) + Data([10])).write(to: url, options: .withoutOverwriting)
        var complete = false
        defer { if !complete { try? FileManager.default.removeItem(at: url) } }
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.seekToEnd()
        var index = 0
        func append(_ data: Data) throws {
            try Task.checkCancellation()
            guard data.count <= maxRecord else { throw PaError.invalid("单条备份记录超过 8 MiB") }
            let packet = try drive.backupLine(data, header: header, index: index, decoding: false)
            try file.write(contentsOf: packet.base64EncodedData())
            try file.write(contentsOf: Data([10]))
        }
        try produce { record in
            try append(encoder.encode(record))
            index += 1
        }
        try append(encoder.encode(Footer(end: true, count: index)))
        try file.synchronize()
        try file.close()
        complete = true
        return index
    }

    static func read(from url: URL, drive: DriveKey, process: (ChatRecord) throws -> Void) throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var header: BackupHeader?
        var index = 0, line = Data(), ended = false
        let maxEncoded = ((maxRecord + Wire.overhead + 2) / 3) * 4
        func consume() throws {
            try Task.checkCancellation()
            guard !line.isEmpty, !ended, line.last != 13 else { throw PaError.mismatch }
            guard let current = header else {
                guard line.count <= 1024, !line.starts(with: [239,187,191]) else { throw PaError.mismatch }
                let first = try Wire.decode(BackupHeader.self, line)
                guard first.kind == "padesk-backup", first.v == 1, Wire.validID(first.id),
                      first.owner == drive.owner, drive.knows(first.key_id) else {
                    throw PaError.invalid("备份版本、所属账号或密钥不匹配")
                }
                header = first
                return
            }
            guard line.count <= maxEncoded, let packet = Data(base64Encoded: line),
                  packet.base64EncodedData() == line else { throw PaError.mismatch }
            var raw = try drive.backupLine(packet, header: current, index: index, decoding: true)
            defer { raw.resetBytes(in: 0..<raw.count) }
            guard raw.count <= maxRecord else { throw PaError.mismatch }
            if let footer = try? Wire.decode(Footer.self, raw) {
                guard footer.end, footer.count == index,
                      let fields = try JSONSerialization.jsonObject(with: raw) as? [String: Any],
                      fields.count == 2 else { throw PaError.mismatch }
                ended = true
            } else {
                try process(Wire.decode(ChatRecord.self, raw))
                index += 1
            }
        }
        while let block = try file.read(upToCount: 65536), !block.isEmpty {
            var start = block.startIndex
            for i in block.indices where block[i] == 10 {
                line.append(block[start..<i])
                try consume()
                line.removeAll(keepingCapacity: true)
                start = i + 1
            }
            line.append(block[start...])
            guard line.count <= (header == nil ? 1024 : maxEncoded) else { throw PaError.mismatch }
        }
        if !line.isEmpty { try consume() }
        guard ended else { throw PaError.invalid("备份不完整，已取消导入") }
    }
}
