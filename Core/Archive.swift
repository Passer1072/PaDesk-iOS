import Foundation

struct ArchiveRequest: Codable {
    let op, path, sha: String
    let size: Int

    init(id: String, index: Int, packet: Data?) throws {
        guard index >= 0, index <= Wire.maxArchive / Wire.chunk else { throw PaError.mismatch }
        path = "/transfers/\(try Wire.checked(id))/chunks/\(index)"
        if let packet {
            guard (Wire.overhead...(Wire.chunk + Wire.overhead)).contains(packet.count) else { throw PaError.mismatch }
            op = "PUT"
            size = packet.count
            sha = Crypto.digest(packet)
        } else {
            op = "GET"
            size = 0
            sha = ""
        }
    }
}

struct ArchiveResponse: Codable {
    let status: Int
    let size: Int
    let sha: String
}

/// One outstanding command per DataChannel. Text and binary frame boundaries are significant.
struct ArchiveDecoder {
    private let expected: Int
    private var header: ArchiveResponse?
    private var bytes = Data()
    private(set) var complete = false

    init(expected: Int) throws {
        guard expected == 0 || (Wire.overhead...(Wire.chunk + Wire.overhead)).contains(expected)
        else { throw PaError.mismatch }
        self.expected = expected
    }
    mutating func feed(_ frame: Data, binary: Bool) throws -> Data? {
        guard !complete, !frame.isEmpty else { throw PaError.mismatch }
        if header == nil {
            guard !binary, frame.count <= 4096 else { throw PaError.mismatch }
            let reply = try Wire.decode(ArchiveResponse.self, frame)
            guard (200...299).contains(reply.status) else {
                guard reply.size == 0 else { throw PaError.mismatch }
                throw PaError.api(reply.status, "archive")
            }
            guard reply.size == expected, expected == 0 || Wire.isDigest(reply.sha) else { throw PaError.mismatch }
            header = reply
            if expected == 0 { complete = true; return Data() }
            bytes.reserveCapacity(expected)
            return nil
        }
        guard binary, frame.count <= Wire.frame, frame.count <= expected - bytes.count else { throw PaError.mismatch }
        bytes.append(frame)
        guard bytes.count == expected else { return nil }
        complete = true
        guard Crypto.digest(bytes) == header?.sha else { throw PaError.mismatch }
        return bytes
    }
}

protocol ArchiveTransport: Sendable {
    /// GET responses return a nonce-prefixed packet. PUT returns empty data after the server ack.
    func exchange(_ request: ArchiveRequest, packet: Data?, expected: Int) async throws -> Data
    func stop() async
}

extension ArchiveTransport {
    func stop() async {}
}

struct TransferPipeline: Sendable {
    typealias Progress = @Sendable (Int) async -> Void
    let api: API
    let link: any ArchiveTransport
    let store: ArchiveStore

    func upload(_ file: Manifest, sender: String, to: String, progress: Progress) async throws {
        try file.validate()
        var remote = try await api.reserve(file, to: to)
        try remote.validate(file, sender: sender, recipient: to)
        let present = Set(remote.received)
        var done = try present.reduce(0) { try $0 + file.length(at: $1) }
        await progress(done)
        if remote.state == "committed" { return }
        for i in 0..<file.chunks where !present.contains(i) {
            try Task.checkCancellation()
            let packet = try store.authenticatedPacket(file, index: i)
            let request = try ArchiveRequest(id: file.id, index: i, packet: packet)
            let reply = try await link.exchange(request, packet: packet, expected: 0)
            guard reply.isEmpty else { throw PaError.mismatch }
            done += try file.length(at: i)
            await progress(done)
        }
        try Task.checkCancellation()
        remote = try await api.commit(file.id)
        try remote.validate(file, sender: sender, recipient: to)
        guard remote.state == "committed" else { throw PaError.mismatch }
    }

    func download(_ file: Manifest, sender: String, to: String,
                  message: String? = nil, direct: DirectFiles? = nil,
                  peerProgress: Progress? = nil, progress: Progress) async throws {
        try file.validate()
        let remote = try await api.transfer(file.id)
        try remote.validate(file, sender: sender, recipient: to)
        guard remote.state == "committed" else { throw PaError.invalid("附件尚未归档") }
        var sid: String?
        if let message, remote.message_id == message {
            sid = await direct?.begin(file,message:message,remote:remote)
        }
        do {
            var done = 0, fromPeer = 0
            for i in 0..<file.chunks {
                try Task.checkCancellation()
                let length = try file.length(at: i)
                if !store.hasPacket(file, index: i) {
                    if try await readBlock(file,index:i,length:length,direct:direct,sid:sid) {
                        fromPeer += length
                        await peerProgress?(fromPeer)
                    }
                }
                done += length
                await progress(done)
            }
        } catch {
            if let sid { await direct?.stop(sid) }
            throw error
        }
        if let sid { await direct?.stop(sid) }
        try Task.checkCancellation()
        try store.verify(file)
    }

    private func readBlock(_ file: Manifest, index: Int, length: Int,
                           direct: DirectFiles?, sid: String?) async throws -> Bool {
        // Never suspend the first archive GET for ICE. A closed, expired or
        // unauthenticated peer contributes no data to the persistent bitmap.
        if index > 0, let sid, let packet = await direct?.fetch(sid,index:index,bytes:length) {
            try Task.checkCancellation()
            do {
                try store.receive(packet,manifest:file,index:index)
                return true
            } catch PaError.mismatch { await direct?.stop(sid) }
        }
        try Task.checkCancellation()
        let request = try ArchiveRequest(id:file.id,index:index,packet:nil)
        let packet: Data
        do {
            packet = try await link.exchange(request,packet:nil,expected:length+Wire.overhead)
        } catch {
            // A network error can leave the peer as the only available path.
            // Never use the peer to override a denied, missing or invalid file.
            try Task.checkCancellation()
            guard let failure = error as? PaError, !failure.permanent, let sid,
                  let alternate = await direct?.fetch(sid,index:index,bytes:length) else { throw error }
            try Task.checkCancellation()
            try store.receive(alternate,manifest:file,index:index)
            return true
        }
        try Task.checkCancellation()
        try store.receive(packet,manifest:file,index:index)
        return false
    }
}
