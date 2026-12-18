import Foundation

/// The bridge sees only the two authenticated device identifiers and the recent approval id.
/// No desktop bytes, keys or input are ever sent to the signaling endpoint unencrypted.
struct HomeRoute: Sendable {
    let sid, grant, peer: String
    let key: Data
    static let label = "padesk-home-v1"
    init(sid: String, grant:String, peer: String, key: Data) throws {
        guard [sid,grant,peer].allSatisfy(Wire.validID), sid != grant, key.count == 32
        else { throw PaError.mismatch }
        self.sid = sid
        self.grant = grant
        self.peer = peer
        self.key = key
    }
    func hello() throws -> Data {
        struct Hello: Encodable {
            let v = 1, role = "viewer"
            let sid, grant, peer: String
        }
        return try JSONEncoder().encode(Hello(sid:sid,grant:grant,peer:peer))
    }
    func aad(host: Bool, n: UInt64) -> String {
        "\(Self.label):\(sid):\(grant):\(host ? "host" : "viewer"):\(n)"
    }
}

// Ordered and reliable SCTP: any missing, replayed or reflected packet ends the route.
// The receive counter belongs to the decoder task. Only the main actor writes the send counter.
struct HomePackets: Sendable {
    let route: HomeRoute
    private(set) var counter: UInt64 = 0
    init(_ route: HomeRoute) { self.route = route }
    mutating func send(_ bytes: Data, motion: Bool) throws -> Data {
        guard !bytes.isEmpty, bytes.count <= 4096, counter < .max else { throw PaError.mismatch }
        var plain = Data([motion ? 2 : 1])
        plain.append(bytes)
        let sealed = try Crypto.encrypt(plain, key:route.key, context:route.aad(host:false,n:counter+1))
        counter += 1
        return sealed
    }
    enum Packet {
        case control(Data), region(Data)
    }
    mutating func receive(_ bytes: Data) throws -> Packet {
        guard (42...16_384).contains(bytes.count), counter < .max else { throw PaError.mismatch }
        let plain = try Crypto.decrypt(bytes, key:route.key, context:route.aad(host:true,n:counter+1))
        counter += 1
        switch plain.first {
        case 1 where plain.count <= 4097: return .control(Data(plain.dropFirst()))
        case 3: return .region(Data(plain.dropFirst()))
        default: throw PaError.mismatch
        }
    }
}

struct HomeRegion: Sendable {
    let fullW, fullH, x, y: Int
    let frame: RemoteFrame
}
struct HomeRegions {
    private struct Header: Equatable {
        let n, width, height, x, y, w, h, bytes: Int
    }
    private var partial: Header?
    private var jpeg = Data()
    private var latest = 0, width = 0, height = 0
    mutating func ingest(_ packet: Data) throws -> HomeRegion? {
        guard (29...15_028).contains(packet.count), packet.starts(with:[80,68,84,49]) else { throw PaError.mismatch }
        func field(_ offset: Int,_ length: Int = 2) -> Int {
            let start = packet.startIndex + offset
            return packet[start..<(start+length)].reduce(0) { ($0 << 8) | Int($1) }
        }
        let value = Header(n:field(4,4),width:field(8),height:field(10),x:field(12),y:field(14),
                           w:field(16),h:field(18),bytes:field(20,4))
        let offset = field(24,4)
        guard value.n > latest, (1...1280).contains(value.width), (1...720).contains(value.height),
              value.w > 0, value.h > 0, value.x + value.w <= value.width, value.y + value.h <= value.height,
              (value.width == width && value.height == height) ||
                (value.w == value.width && value.h == value.height),
              (4...262_144).contains(value.bytes), offset == jpeg.count, offset < value.bytes,
              packet.count == 28 + min(15_000,value.bytes-offset), partial == nil || partial == value
        else { throw PaError.mismatch }
        if partial == nil {
            partial = value
            jpeg.reserveCapacity(value.bytes)
        }
        jpeg.append(contentsOf:packet.dropFirst(28))
        guard jpeg.count == value.bytes else { return nil }
        guard jpeg.starts(with:[255,216]), jpeg.suffix(2).elementsEqual([255,217]) else { throw PaError.mismatch }
        width = value.width
        height = value.height
        latest = value.n
        let frame = RemoteFrame(number:latest,width:value.w,height:value.h,jpeg:jpeg)
        partial = nil
        jpeg = Data()
        return HomeRegion(fullW:width,fullH:height,x:value.x,y:value.y,frame:frame)
    }
}
