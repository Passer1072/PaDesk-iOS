import Foundation

struct RemoteSignal: Codable, Equatable {
    var v = 1
    let id, from, to: String
    var kind = "remote"
    let sid, t: String
    var at = Wire.now
    var control: Bool?
    var formats: [String]?
    var format, sdp: String?
    var trickle: Bool?
    var candidates: [ICE]?
    var complete: Bool?
    var home: Bool?
    var grant, key: String?
}

struct RemoteHandshake {
    enum State: Equatable { case requesting, accepted, offered, answered, viaHome, active, closed }
    let me, peer: Device
    let wantControl: Bool
    let allowVideo: Bool
    let sid: String
    private(set) var state: State = .requesting
    private(set) var granted = false
    private(set) var video = false
    private(set) var trickle = false
    private(set) var homeGrant: String?
    private var seen: Set<String> = []
    private let started: Int

    init(me: Device, peer: Device, control: Bool, video: Bool = false, start: Int = Wire.now) throws {
        try me.validate()
        try peer.validate()
        guard peer.canHost(for: me) else { throw PaError.invalid("需要同账号下已批准且在线的 Windows 主机") }
        self.me = me
        self.peer = peer
        wantControl = control
        allowVideo = video
        sid = Wire.id()
        started = start
    }

    func request() throws -> RemoteSignal {
        guard state == .requesting else { throw PaError.mismatch }
        return RemoteSignal(id: Wire.id(), from: me.id, to: peer.id, sid: sid, t: "request",
                            control: wantControl, formats: allowVideo ? ["h264-rtp-v1","jpeg-v1"] : ["jpeg-v1"],
                            trickle: true, home: true)
    }

    mutating func offer(_ sdp: String) throws -> RemoteSignal {
        guard state == .accepted, !sdp.isEmpty, sdp.utf8.count <= 65_536 else { throw PaError.mismatch }
        state = .offered
        return RemoteSignal(id: Wire.id(), from: me.id, to: peer.id, sid: sid, t: "offer", sdp: sdp)
    }
    mutating func activate() throws {
        guard state == .answered || state == .viaHome else { throw PaError.mismatch }
        state = .active
    }
    mutating func selectHome() throws -> (RemoteSignal, HomeRoute) {
        guard let grant = homeGrant, [.accepted,.offered,.answered].contains(state) else { throw PaError.mismatch }
        let key = Crypto.randomKey()
        let route = try HomeRoute(sid:sid,grant:grant,peer:peer.id,key:key)
        let signal = RemoteSignal(id:Wire.id(),from:me.id,to:peer.id,sid:sid,t:"home",
                                  grant:grant,key:key.base64EncodedString())
        state = .viaHome
        homeGrant = nil
        video = false
        trickle = false
        return (signal,route)
    }
    func ice(_ batch: ICEBatch) throws -> RemoteSignal {
        guard trickle, [.offered,.answered,.active].contains(state) else { throw PaError.mismatch }
        try batch.validate()
        return RemoteSignal(id: Wire.id(), from: me.id, to: peer.id, sid: sid, t: "ice",
                            candidates: batch.values, complete: batch.complete)
    }
    mutating func end() -> RemoteSignal {
        state = .closed
        granted = false
        return RemoteSignal(id: Wire.id(), from: me.id, to: peer.id, sid: sid, t: "end")
    }

    /// Ignore other sessions and duplicate events. A malformed grant must never enable input.
    mutating func receive(_ envelope: SessionSignal, event: Event, identity: Identity,
                          now: Int = Wire.now) throws -> RemoteSignal? {
        guard state != .closed, event.type == "signal", event.peer == peer.id,
              Wire.validID(event.id), event.id == envelope.id, !seen.contains(event.id),
              envelope.from == peer.id, envelope.to == me.id, envelope.kind == "remote",
              envelope.payload.utf8.count <= 110_000,
              ((now - 120)...(now + 15)).contains(envelope.created_at) else { return nil }
        let sig = try identity.open(RemoteSignal.self, packet: envelope.payload, peerKey: peer.public_key)
        guard sig.v == 1, sig.kind == "remote", sig.id == event.id, sig.from == peer.id,
              sig.to == me.id, sig.sid == sid, ((now - 120)...(now + 15)).contains(sig.at),
              sig.at >= started - 15 else { return nil }
        switch sig.t {
        case "accept":
            guard state == .requesting else { return nil }
            guard now - started <= 45, sig.format == "jpeg-v1" || (sig.format == "h264-rtp-v1" && allowVideo),
                  let control = sig.control,
                  !control || wantControl else { throw PaError.invalid("远控授权不匹配或已过期") }
            granted = control
            video = sig.format == "h264-rtp-v1"
            trickle = sig.trickle == true
            homeGrant = sig.home == true ? sig.id : nil
            state = .accepted
        case "answer":
            guard state == .offered else { return nil }
            guard let sdp = sig.sdp, !sdp.isEmpty, sdp.utf8.count <= 65_536 else { throw PaError.mismatch }
            state = .answered
        case "ice":
            guard trickle, [.offered,.answered,.active].contains(state),
                  let values = sig.candidates, let complete = sig.complete else { return nil }
            try ICEBatch(values:values,complete:complete).validate()
        case "end","reject":
            granted = false
            state = .closed
        default: return nil
        }
        seen.insert(sig.id)
        return sig
    }
}

struct RemoteFrame: Sendable {
    let number, width, height: Int
    let jpeg: Data
}

/// Header fields are unsigned network byte order. Bound memory before allocating for a new frame.
struct FrameAssembler {
    static let fragment = 16_360
    private struct Partial {
        let number, width, height, stamp, count, first: Int
        var bytes: Data
        var seen: Set<Int> = []
    }
    private var pending: [Int: Partial] = [:]
    private(set) var latest = 0

    mutating func ingest(_ packet: Data, now: Int) -> RemoteFrame? {
        guard (25...16_384).contains(packet.count), packet.starts(with: [80,68,74,49]) else { return nil }
        func field(_ offset: Int, _ size: Int = 4) -> Int {
            let first = packet.startIndex + offset
            return packet[first..<(first + size)].reduce(0) { ($0 << 8) | Int($1) }
        }
        let n = field(4), stamp = field(8), w = field(12,2), h = field(14,2)
        let index = field(16,2), count = field(18,2), total = field(20)
        guard n > latest, (1...1920).contains(w), (1...1080).contains(h),
              (1...1_048_576).contains(total), count == (total + Self.fragment - 1) / Self.fragment,
              index < count, packet.count == 24 + min(Self.fragment, total - index * Self.fragment)
        else { return nil }
        pending = pending.filter { now - $0.value.first <= 800 }
        if pending[n] == nil {
            if pending.count >= 2, let oldest = pending.keys.min() {
                guard n > oldest else { return nil }
                pending.removeValue(forKey: oldest)
            }
            pending[n] = Partial(number: n, width: w, height: h, stamp: stamp, count: count,
                                 first: now, bytes: Data(count: total))
        }
        guard var frame = pending.removeValue(forKey: n) else { return nil }
        guard frame.width == w, frame.height == h, frame.stamp == stamp, frame.count == count,
              frame.bytes.count == total else { return nil }
        if frame.seen.insert(index).inserted {
            let start = index * Self.fragment
            frame.bytes.replaceSubrange(start..<(start + packet.count - 24), with: packet.dropFirst(24))
        }
        guard frame.seen.count == count else { pending[n] = frame; return nil }
        guard frame.bytes.starts(with: [0xff,0xd8]), frame.bytes.suffix(2).elementsEqual([0xff,0xd9]) else {
            return nil
        }
        latest = n
        pending = pending.filter { $0.key > n }
        return RemoteFrame(number: n, width: w, height: h, jpeg: frame.bytes)
    }
}

enum RemoteInput {
    static func textEvents(_ text: String) throws -> [String] {
        guard (1...256).contains(text.utf16.count), text.rangeOfCharacter(from: .controlCharacters) == nil
        else { throw PaError.invalid("一次可输入 1–256 个字符，换行请使用回车键") }
        var events: [String] = []
        var current = ""
        for scalar in text.unicodeScalars {
            if current.utf16.count + scalar.utf16.count > 8 {
                events.append(current)
                current = ""
            }
            current.unicodeScalars.append(scalar)
        }
        if !current.isEmpty { events.append(current) }
        return events
    }
}
