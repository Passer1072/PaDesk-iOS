import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The only data channel on a file peer connection. It never receives a
/// bearer token, file key, path, URL, or login credential.
struct FileFrame: Sendable {
    let data: Data
    let binary: Bool
}

protocol FileTransport: AnyObject, Sendable {
    var open: Bool { get }
    var failed: Bool { get }
    var frames: AsyncThrowingStream<FileFrame, Error> { get }
    func offer() async throws -> String
    func answer(_ offer: String) async throws -> String
    func accept(_ answer: String) async throws
    func nextCandidates() -> ICEBatch?
    func add(_ candidate: ICE)
    func send(_ frame: FileFrame) async throws
    func close()
}

typealias FileTransportFactory = @Sendable (_ requester: Bool) throws -> any FileTransport

struct FileRoute: Equatable, Sendable {
    let peer, tid, mid: String
    var valid: Bool { [peer, tid, mid].allSatisfy(Wire.validID) }
}

struct FileGrant: Decodable {
    let id, message_id, from, to: String
    let size: Int
    func validate(_ route: FileRoute, sender: String, bytes: Int) throws {
        guard route.valid, Wire.validID(sender), sender != route.peer,
              id == route.tid, message_id == route.mid, from == sender,
              to == route.peer, size == bytes else { throw PaError.mismatch }
    }
}

struct FileSignal: Codable, Sendable {
    var v = 1
    let id, from, to: String
    var kind = "files"
    let sid, tid, mid, t: String
    var at = Wire.now
    var sdp: String?
    var candidates: [ICE]?
    var complete: Bool?

    static func read(_ notice: Event, signal: SessionSignal, me: Device, peer: Device,
                     identity: Identity, now: Int = Wire.now) throws -> FileSignal {
        let fresh = (now - 45)...(now + 15)
        guard notice.type == "signal", notice.peer == peer.id,
              notice.id == signal.id, Wire.validID(notice.id),
              signal.kind == "files", signal.from == peer.id, signal.to == me.id,
              signal.payload.utf8.count <= 110_000, fresh.contains(signal.created_at),
              me.public_key == identity.publicKey.base64EncodedString()
        else { throw PaError.mismatch }
        let msg = try identity.open(Self.self, packet: signal.payload, peerKey: peer.public_key)
        guard msg.v == 1, msg.kind == "files", msg.id == notice.id,
              msg.from == peer.id, msg.to == me.id, fresh.contains(msg.at),
              signal.transfer_id == nil || signal.transfer_id == msg.tid,
              [msg.mid,msg.sid,msg.tid].allSatisfy(Wire.validID), msg.sid != msg.id
        else { throw PaError.mismatch }
        switch msg.t {
        case "offer","answer":
            guard let sdp = msg.sdp, sdp.utf8.count <= 65_536,
                  msg.candidates == nil, msg.complete == nil else { throw PaError.mismatch }
        case "ice":
            guard msg.sdp == nil, let ice = msg.candidates, let complete = msg.complete,
                  ice.count <= 16, complete || !ice.isEmpty else { throw PaError.mismatch }
        case "end":
            guard msg.sdp == nil, msg.candidates == nil, msg.complete == nil else { throw PaError.mismatch }
        default: throw PaError.mismatch
        }
        return msg
    }
}

enum FileWire {
    static let capability = "files-direct-v1"
    static let label = "padesk-files-v1"

    /// Only a pinned same-account peer or an explicitly mutual contact can
    /// see an offer, answer or ICE address. A one-sided request is insufficient.
    static func eligible(me: Device, peer: Device) -> Bool {
        guard me.active, peer.active, me.id != peer.id, peer.online,
              peer.capabilities.contains(capability), peer.direct_allowed == true else { return false }
        // Older payloads can omit the local request flag. Without explicit
        // evidence, degrade a contact to archive-only mode.
        return me.user_id == peer.user_id || peer.direct_requested == true
    }

    static func validMid(_ value: String) -> Bool {
        (1...64).contains(value.utf8.count) && value.utf8.allSatisfy {
            (97...122).contains($0) || (65...90).contains($0) ||
            (48...57).contains($0) || [43,45,46,95].contains($0)
        }
    }

    // No hostname lookup, local service ports, TCP, relay, scoped, loopback,
    // multicast or IPv4-mapped endpoints. Browsers may still dial a numeric
    // candidate and complete ICE via a peer-reflexive pair.
    private static func address(_ value: String) -> Bool {
        guard !value.contains("%"), !value.contains("\0") else { return false }
        if value.contains(":") {
            var ip = in6_addr()
            guard !value.contains("."), inet_pton(AF_INET6, value, &ip) == 1 else { return false }
            return withUnsafeBytes(of: ip) { bytes in
                guard bytes[0] != 0xff, !(bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80) else { return false }
                if bytes.prefix(10).allSatisfy({ $0 == 0 }) {
                    return !(bytes[10] == 0 && bytes[11] == 0 || bytes[10] == 255 && bytes[11] == 255)
                }
                return true
            }
        }
        let words = value.split(separator: ".", omittingEmptySubsequences: false)
        let bytes = words.compactMap { UInt8($0) }
        guard bytes.count == 4, bytes.map(String.init).joined(separator: ".") == value else { return false }
        return (1..<224).contains(bytes[0]) && bytes[0] != 127 && !(bytes[0] == 169 && bytes[1] == 254)
    }

    static func safeCandidate(_ candidate: String) -> Bool {
        guard candidate.hasPrefix("candidate:"), candidate.utf8.count <= 1024,
              candidate.utf8.allSatisfy({ (32...126).contains($0) }), !candidate.contains("%") else { return false }
        let fields = candidate.split(separator: " ")
        guard fields.count >= 8, fields[0].count > 10, fields[1] == "1",
              fields[2].lowercased() == "udp", UInt32(fields[3]) != nil,
              let port = UInt16(fields[5]), port >= 1024, fields[6] == "typ",
              ["host","srflx","prflx"].contains(fields[7]), address(String(fields[4])) else { return false }
        if let related = fields.firstIndex(of: "raddr") {
            guard related + 1 < fields.count else { return false }
            let ip = String(fields[related+1])
            guard ip == "0.0.0.0" || ip == "::" || address(ip) else { return false }
        }
        return true
    }

    static func safe(_ value: ICE) -> Bool {
        value.sdpMLineIndex == 0 && value.sdpMid.map(validMid) == true && safeCandidate(value.candidate)
    }

    struct Description {
        let sdp, mid: String
        init(_ input: String, sending: Bool = false) throws {
            guard input.utf8.count <= 65_536, !input.contains("\0") else { throw PaError.mismatch }
            let lines = input.replacingOccurrences(of:"\r\n",with:"\n").components(separatedBy:"\n")
            guard lines.count <= 512, lines.first == "v=0" else { throw PaError.mismatch }
            var cleaned = [String](), count = 0
            for line in lines where !line.isEmpty {
                guard line.utf8.count <= 2048, line.utf8.allSatisfy({ (32...126).contains($0) }),
                      line == line.trimmingCharacters(in:.whitespaces) else { throw PaError.mismatch }
                let lower = line.lowercased()
                if lower.hasPrefix("a=candidate:") {
                    count += 1
                    guard count <= 64 else { throw PaError.mismatch }
                    if sending || !safeCandidate(String(line.dropFirst(2))) { continue }
                }
                if lower == "a=end-of-candidates" { continue }
                cleaned.append(line)
            }
            func single(_ prefix: String) throws -> String {
                let values = cleaned.filter { $0.hasPrefix(prefix) }
                guard values.count == 1 else { throw PaError.mismatch }
                return String(values[0].dropFirst(prefix.count))
            }
            let media = try single("m=").split(separator:" ")
            let fingerprint = try single("a=fingerprint:").split(separator:" ")
            let token = try single("a=mid:")
            guard media.count == 4, media[0] == "application", let port = UInt16(media[1]), port != 0,
                  media[2].uppercased() == "UDP/DTLS/SCTP", media[3] == "webrtc-datachannel",
                  validMid(token), fingerprint.count == 2,
                  let size = ["sha-256":32,"sha-384":48,"sha-512":64][fingerprint[0].lowercased()],
                  fingerprint[1].split(separator:":",omittingEmptySubsequences:false).count == size,
                  fingerprint[1].split(separator:":",omittingEmptySubsequences:false).allSatisfy({
                      $0.utf8.count == 2 && $0.allSatisfy { $0.isHexDigit }
                  }),
                  let sctp = UInt16(try single("a=sctp-port:")), sctp != 0,
                  (4...256).contains(try single("a=ice-ufrag:").utf8.count),
                  (22...256).contains(try single("a=ice-pwd:").utf8.count)
            else { throw PaError.mismatch }
            sdp = cleaned.joined(separator:"\r\n") + "\r\n"
            mid = token
        }
    }
}

struct FileReader {
    private struct Header: Codable { let index, size: Int; let sha: String }
    private let index, size: Int
    private var digest: String?
    private var body = Data()
    private(set) var done = false
    init(index: Int, bytes: Int) throws {
        guard (0...Wire.maxArchive/Wire.chunk).contains(index), (1...Wire.chunk).contains(bytes)
        else { throw PaError.mismatch }
        self.index = index
        size = bytes + Wire.overhead
    }
    mutating func feed(_ frame: FileFrame) throws -> Data? {
        guard !done, !frame.data.isEmpty, frame.data.count <= Wire.frame else { throw PaError.mismatch }
        if let digest {
            guard frame.binary, frame.data.count <= size - body.count else { throw PaError.mismatch }
            body.append(frame.data)
            guard body.count == size else { return nil }
            done = true
            guard Crypto.digest(body) == digest else { throw PaError.mismatch }
            return body
        }
        guard !frame.binary, frame.data.count <= 256 else { throw PaError.mismatch }
        let header = try Wire.decode(Header.self,frame.data)
        guard header.index == index, header.size == size, Wire.isDigest(header.sha)
        else { throw PaError.mismatch }
        digest = header.sha
        body.reserveCapacity(size)
        return nil
    }
    static func requestedIndex(_ frame: FileFrame) throws -> Int {
        guard !frame.binary, (1...80).contains(frame.data.count) else { throw PaError.mismatch }
        let values = try Wire.decode([String:Int].self, frame.data)
        guard values.count == 1, let i = values["get"], (0...Wire.maxArchive/Wire.chunk).contains(i)
        else { throw PaError.mismatch }
        return i
    }
    static func read(_ line: any FileTransport, index: Int, bytes: Int) async throws -> Data {
        var decoder = try Self(index:index, bytes:bytes)
        try await line.send(FileFrame(data: JSONEncoder().encode(["get":index]), binary:false))
        for try await frame in line.frames {
            try Task.checkCancellation()
            if let value = try decoder.feed(frame) { return value }
        }
        throw PaError.disconnected
    }
    static func write(_ line: any FileTransport, index: Int, packet: Data) async throws {
        guard (Wire.overhead+1...Wire.chunk+Wire.overhead).contains(packet.count) else { throw PaError.mismatch }
        let header = Header(index:index,size:packet.count,sha:Crypto.digest(packet))
        try Task.checkCancellation()
        try await line.send(FileFrame(data: JSONEncoder().encode(header),binary:false))
        for offset in stride(from:0,to:packet.count,by:Wire.frame) {
            try Task.checkCancellation()
            try await line.send(FileFrame(data: packet.dropFirst(offset).prefix(Wire.frame),binary:true))
        }
    }
}
