import Foundation

/// The opt-in diagnostics subscriber receives stage names and elapsed milliseconds only.
enum RemoteTrace {
    @MainActor static var sink: ((String, Int) -> Void)?
}

/// Relative route deadlines never renew the separate authorization window.
enum RemoteRouteTiming {
    static func afterAnswer(now: Int, directDeadline: Int, canRelay: Bool) -> Int {
        // Late replies still need time for the last public candidates to arrive.
        canRelay ? max(now + 4_000, min(directDeadline, now + 4_500)) :
            min(directDeadline, now + 7_000)
    }

    static func stalledBridge(elapsed: Int, leaseReady: Bool, answered: Bool) -> Bool {
        // Preserve the full handshake budget after a bridge answer. In particular
        // never race a TURN offer against an authenticated home exchange.
        elapsed >= 7_500 && leaseReady && !answered
    }
}

/// PaCore grants one short-lived relay allocation to the viewer. Credentials stay
/// in memory and are never encoded in RemoteSignal, diagnostics or local storage.
struct RemoteTURN: Decodable, Sendable {
    let username, credential: String
    let urls: [String]
    let issued_at, expires_at: Int

    private static let allowed: Set<String> = [
        "turn:turn.cloudflare.com:3478?transport=udp",
        "turn:turn.cloudflare.com:443?transport=udp",
        "turns:turn.cloudflare.com:5349?transport=tcp",
        "turns:turn.cloudflare.com:443?transport=tcp"
    ]
    func lifetime(now: Int = Wire.now) throws -> Int {
        // Allow a small difference between the server and phone clocks. Never
        // grant more than the signed-in server's TTL, even if this clock is slow.
        guard (now-45...now+45).contains(issued_at),
              (issued_at + 10...issued_at + 86_400).contains(expires_at),
              expires_at > now + 5,
              (1...Self.allowed.count).contains(urls.count), Set(urls).count == urls.count,
              urls.allSatisfy(Self.allowed.contains),
              [username,credential].allSatisfy({ (1...1024).contains($0.utf8.count)
                  && $0.utf8.allSatisfy { (33...126).contains($0) } }) else { throw PaError.mismatch }
        return expires_at - max(issued_at, now) - 5
    }

    // One data-only offer and answer with complete ICE. Only the viewer gets
    // TURN credentials. The Windows responder uses its ordinary UDP candidates.
    static func validateSDP(_ sdp: String, viewer: Bool) throws {
        guard sdp.hasPrefix("v=0"), sdp.utf8.count <= 65536, !sdp.contains("\0") else { throw PaError.mismatch }
        let lines = sdp.split(whereSeparator: \.isNewline)
        let media = lines.filter { $0.hasPrefix("m=") }
        let addresses = lines.filter { $0.hasPrefix("a=candidate:") }
        guard media.count == 1, media[0].hasPrefix("m=application "),
              (1...64).contains(addresses.count) else { throw PaError.mismatch }
        for line in addresses {
            let candidate = String(line.dropFirst(2))
            try ICE(candidate:candidate,sdpMid:nil,sdpMLineIndex:0).validate()
            let fields = candidate.split(separator:" ")
            guard fields[2].lowercased() == "udp",
                  viewer ? fields[7] == "relay" : ["host","srflx","prflx"].contains(fields[7])
            else { throw PaError.mismatch }
        }
    }
}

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
    var turn: Bool?
    var reason: String?
    var diagnosticSeconds: Int?
}

struct RemoteHandshake {
    enum State: Equatable { case requesting, accepted, offered, answered, viaHome, turnOffered, active, closed }
    let me, peer: Device
    let wantControl: Bool
    let allowVideo: Bool
    let sid: String
    private(set) var state: State = .requesting
    private(set) var granted = false
    private(set) var video = false
    private(set) var trickle = false
    private(set) var homeGrant: String?
    private(set) var turnGrant: String?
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

    func request(diagnosticSeconds: Int = 0) throws -> RemoteSignal {
        guard state == .requesting else { throw PaError.mismatch }
        return RemoteSignal(id: Wire.id(), from: me.id, to: peer.id, sid: sid, t: "request",
                            control: wantControl, formats: allowVideo ? ["h264-rtp-v1","jpeg-v1"] : ["jpeg-v1"],
                            trickle: true, home: true, turn: true,
                            diagnosticSeconds: (1...900).contains(diagnosticSeconds) ? diagnosticSeconds : nil)
    }

    mutating func offer(_ sdp: String) throws -> RemoteSignal {
        guard state == .accepted, !sdp.isEmpty, sdp.utf8.count <= 65_536 else { throw PaError.mismatch }
        state = .offered
        return RemoteSignal(id: Wire.id(), from: me.id, to: peer.id, sid: sid, t: "offer", sdp: sdp)
    }
    mutating func activate() throws {
        guard state == .answered || state == .viaHome else { throw PaError.mismatch }
        homeGrant = nil
        turnGrant = nil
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
    func relayCredentials(_ api: API) async throws -> RemoteTURN {
        guard state == .viaHome, let grant = turnGrant else { throw PaError.mismatch }
        return try await api.post("/sessions/turn", ["peer":peer.id,"sid":sid,"grant":grant])
    }
    mutating func selectTURN(_ sdp: String) throws -> RemoteSignal {
        guard state == .viaHome, let grant = turnGrant else { throw PaError.mismatch }
        try RemoteTURN.validateSDP(sdp,viewer:true)
        state = .turnOffered
        return RemoteSignal(id:Wire.id(),from:me.id,to:peer.id,sid:sid,t:"turn",sdp:sdp,grant:grant)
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
        homeGrant = nil
        turnGrant = nil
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
            turnGrant = sig.turn == true ? homeGrant : nil
            state = .accepted
        case "answer":
            guard state == .offered else { return nil }
            guard let sdp = sig.sdp, !sdp.isEmpty, sdp.utf8.count <= 65_536 else { throw PaError.mismatch }
            state = .answered
        case "turn-answer":
            guard state == .turnOffered else { return nil }
            guard let grant = turnGrant, sig.grant == grant, let sdp = sig.sdp else { throw PaError.mismatch }
            try RemoteTURN.validateSDP(sdp,viewer:false)
            turnGrant = nil
            state = .answered
        case "ice":
            guard trickle, [.offered,.answered,.active].contains(state),
                  let values = sig.candidates, let complete = sig.complete else { return nil }
            try ICEBatch(values:values,complete:complete).validate()
        case "end","reject":
            granted = false
            homeGrant = nil
            turnGrant = nil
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
        let number, width, height, stamp, count, first, budget: Int
        var bytes: Data
        var seen: Set<Int> = []
    }
    private var pending: [Int: Partial] = [:]
    private(set) var latest = 0
    private var expiredThrough = 0
    private var startedCount = 0
    private(set) var assembledCount = 0
    // Also count partials still waiting for a fragment when the session ends.
    var incompleteIfStopped: Int { startedCount - assembledCount }

    // Leave room for an ACK within the sender's six-second maximum. Pin
    // the budget to the first piece so duplicates cannot extend a frame.
    private static func budget(_ relayRTT: Int?) -> Int {
        guard let relayRTT else { return 800 }
        guard (1...4_500).contains(relayRTT) else { return 4_500 }
        return min(4_500, max(2_000, 2 * relayRTT + 450))
    }

    mutating func ingest(_ packet: Data, now: Int, relayRTT: Int? = nil) -> RemoteFrame? {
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
        for (number, frame) in pending where now - frame.first > frame.budget {
            pending.removeValue(forKey: number)
            expiredThrough = max(expiredThrough, number)
        }
        if pending[n] == nil {
            // A late duplicate must not restart a discarded relay frame.
            guard relayRTT == nil || n > expiredThrough else { return nil }
            if pending.count >= 2, let oldest = pending.keys.min() {
                guard n > oldest else { return nil }
                pending.removeValue(forKey: oldest)
                expiredThrough = max(expiredThrough, oldest)
            }
            startedCount += 1
            pending[n] = Partial(number: n, width: w, height: h, stamp: stamp, count: count,
                                 first: now, budget: Self.budget(relayRTT), bytes: Data(count: total))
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
        assembledCount += 1
        pending = pending.filter { $0.key > n }
        return RemoteFrame(number: n, width: w, height: h, jpeg: frame.bytes)
    }
}

/// TURN-only aggregate diagnostics. No payloads, screen contents, or peer
/// addresses. Receiving screen data never refreshes the control heartbeat.
struct RemoteRelayCounters {
    var pingTx = 0, pingRx = 0, pongRx = 0
    var decodeFailures = 0, ackSent = 0
    private var pieces = 0, assembled = 0, partials = 0, displayed = 0
    private var lastPiece: Int?, lastDisplay: Int?

    mutating func piece(at now: Int, assembled: Int, partials: Int) {
        pieces += 1
        lastPiece = now
        self.assembled = assembled
        self.partials = partials
    }

    mutating func display(at now: Int) {
        displayed += 1
        lastDisplay = now
    }

    func events(now: Int, lastHeartbeat: Int) -> [(String, Int)] {
        var samples = [
            ("remote_ping_tx_count", pingTx), ("remote_ping_rx_count", pingRx),
            ("remote_pong_rx_count", pongRx), ("remote_piece_count", pieces),
            ("remote_assembled_count", assembled), ("remote_partial_drop_count", partials),
            ("remote_decode_fail_count", decodeFailures), ("remote_display_count", displayed),
            ("remote_frame_ack_count", ackSent)
        ]
        if pingRx > 0 || pongRx > 0 { samples.append(("remote_heartbeat_age_ms", now - lastHeartbeat)) }
        if let lastPiece { samples.append(("remote_piece_age_ms", now - lastPiece)) }
        if let lastDisplay { samples.append(("remote_display_age_ms", now - lastDisplay)) }
        return samples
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
