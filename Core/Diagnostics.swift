import Foundation
import Observation

/// One-way, explicitly enabled, short-lived diagnostic stream. Only structured
/// counters travel in an authenticated, device-encrypted signal.
struct DiagnosticEvent: Codable, Equatable {
    let code: String
    let ms, seq: Int
    let run: String?
    var line: String {
        let prefix = run.map { "[\($0)] " } ?? ""
        let unit = code == "remote_fps" ? " fps" : (code.hasSuffix("_code") || code.hasSuffix("_count") ? "" : " ms")
        return "\(prefix)iOS #\(seq)  \(code)  ·  \(ms)\(unit)"
    }

    static let allowed: Set<String> = [
        "debug_start", "debug_stop", "probe_api_ok", "probe_api_fail",
        "probe_bridge_ok", "probe_bridge_fail", "remote_start", "remote_accept",
        "remote_offer", "remote_answer", "remote_direct_fail", "remote_home",
        "remote_home_offer", "remote_home_ice", "remote_home_ice_fail", "remote_home_ready",
        "remote_home_fail", "remote_turn", "remote_turn_disabled", "remote_turn_offer",
        "remote_turn_answer", "remote_turn_fail", "remote_turn_expired", "remote_active",
        "remote_fps", "remote_screen_timeout",
        "remote_auth_start", "remote_auth_ms", "remote_auth_retry",
        "remote_auth_network", "remote_auth_http", "remote_auth_invalid",
        "remote_auth_timeout", "remote_home_sent", "remote_turn_lease",
        "remote_turn_no_lease", "remote_turn_sdp", "remote_turn_send",
        "remote_turn_timeout", "remote_turn_connect", "remote_ping_tx",
        "remote_control_rx", "remote_ping_rx", "remote_pong_tx",
        "remote_pong_rx", "remote_pong_late", "remote_rtt_ms",
        "remote_first_piece", "remote_first_frame", "remote_decode_fail",
        "remote_display", "remote_no_piece", "remote_no_screen",
        "remote_heartbeat_lost", "remote_channel_lost", "remote_send_fail",
        "remote_ice_lost", "remote_read_fail", "remote_bad_packet",
        "remote_host_end", "remote_ice_srflx", "remote_ice_v6",
        "remote_turn_relay", "remote_turn_early", "remote_turn_no_relay",
        "remote_turn_invalid", "remote_home_early", "remote_home_gather_limit",
        "remote_ice_connected", "remote_ice_failed", "remote_ice_rejected",
        "remote_channel_closed", "remote_queue_overflow",
        "remote_auth_request_timeout", "remote_auth_dns", "remote_auth_offline",
        "remote_auth_lost", "remote_auth_tls", "remote_auth_connect",
        "remote_auth_rate", "remote_auth_server",
        "remote_fast_answer", "remote_fast_ice", "remote_fast_retry",
        "remote_offer_sent", "remote_no_answer", "remote_ice_sent",
        "remote_ice_rx", "remote_ice_rx_end", "remote_ice_tx_end",
        "remote_auth_rebuild", "remote_auth_devices", "remote_auth_devices_ok",
        "remote_auth_parallel", "remote_auth_parallel_ok", "remote_auth_parallel_ms",
        "remote_auth_roster_ok", "remote_auth_obsolete", "remote_auth_age_ms",
        "remote_turn_test_tls443", "remote_turn_test_udp", "remote_turn_test_unavailable",
        "remote_ping_tx_count", "remote_ping_rx_count", "remote_pong_rx_count",
        "remote_piece_count", "remote_assembled_count", "remote_partial_drop_count",
        "remote_decode_fail_count", "remote_display_count", "remote_frame_ack_count",
        "remote_heartbeat_age_ms", "remote_piece_age_ms", "remote_display_age_ms",
        "remote_turn_test", "remote_turn_handoff", "remote_turn_handoff_ok", "remote_handoff_failed",
        "remote_home_stalled", "remote_turn_pending", "remote_turn_prepared", "remote_turn_prepare_fail",
        "remote_lease_dns_ms", "remote_lease_connect_ms", "remote_lease_tls_ms", "remote_lease_ttfb_ms",
        "remote_lease_new_total_ms", "remote_lease_reuse_total_ms", "remote_lease_total_ms",
        "remote_lease_wait_dns", "remote_lease_wait_connect", "remote_lease_wait_tls", "remote_lease_wait_send",
        "remote_lease_wait_ttfb", "remote_lease_wait_body", "remote_lease_wait_unknown",
        "remote_lease_http_code", "remote_lease_network", "remote_lease_invalid",
        "remote_exit", "remote_background", "remote_rejected", "remote_device_unavailable",
        "remote_request_failed", "remote_bad_signal", "remote_timeout", "remote_ice_tx",
        "remote_turn_prepare", "remote_turn_gather", "remote_turn_slow",
        "remote_turn_candidate", "remote_turn_udp", "remote_turn_tls",
        "remote_turn_udp_unreachable", "remote_turn_tls_unreachable",
        "remote_auth_dns_ms", "remote_auth_connect_ms", "remote_auth_tls_ms",
        "remote_auth_ttfb_ms", "remote_auth_new_total_ms", "remote_auth_reuse_total_ms",
        "remote_auth_total_ms", "remote_auth_wait_dns", "remote_auth_wait_connect",
        "remote_auth_wait_tls", "remote_auth_wait_send", "remote_auth_wait_ttfb",
        "remote_auth_wait_body", "remote_auth_wait_unknown", "remote_turn_udp3478_code",
        "remote_turn_udp443_code", "remote_turn_tls5349_code", "remote_turn_tls443_code",
        "remote_turn_unknown_code", "remote_turn_udp3478_ok", "remote_turn_udp443_ok",
        "remote_turn_tls5349_ok", "remote_turn_tls443_ok", "remote_turn_lease_ms",
        "remote_turn_config_udp", "remote_turn_config_tls", "remote_home_health",
        "remote_home_answer", "remote_home_ice_reply", "remote_turn_sdp_invalid",
        "remote_turn_ice_done", "remote_turn_gather_cut", "remote_turn_pick_udp",
        "remote_turn_pick_tls", "remote_turn_pick_tcp", "remote_turn_pair",
        "remote_turn_checks_out", "remote_turn_checks_in", "remote_turn_reply_in",
        "remote_turn_reply_out", "remote_turn_dtls", "remote_turn_dtls_failed",
        "remote_turn_control_open", "remote_turn_pointer_open", "remote_turn_screen_open",
        "remote_turn_checking", "remote_turn_applied", "remote_direct_applied",
        "remote_home_applied", "remote_direct_checking", "remote_home_checking",
        "remote_request_sent", "remote_turn_lease_denied", "remote_turn_lease_rate",
        "remote_turn_lease_network", "remote_turn_lease_invalid", "remote_turn_wait_permit",
        "remote_turn_gather_ms", "remote_turn_addr_v4", "remote_turn_addr_v6",
        "remote_turn_rejected", "remote_turn_capacity", "remote_turn_error",
        "remote_stun_failed", "remote_turn_sent", "remote_turn_no_answer",
        "remote_end", "archive_start", "archive_connected", "archive_timeout",
        "archive_disconnected", "archive_https", "archive_done", "archive_retry",
        "archive_error",
    ]
    init?(_ code: String, _ elapsed: Int, _ sequence: Int, run: String? = nil) {
        if let run {
            guard run.utf8.count == 8, run.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
            else { return nil }
        }
        guard !code.hasSuffix("_code") || (0...999).contains(elapsed) else { return nil }
        self.run = run
        guard Self.allowed.contains(code), (1...100000).contains(sequence) else { return nil }
        self.code = code
        ms = max(0,min(elapsed,900000))
        seq = sequence
    }
}

struct DiagnosticSignal: Encodable {
    var v = 1
    var kind = "remote"
    var t = "diag"
    let id = Wire.id()
    let at = Wire.now
    let from, to, sid: String
    let events: [DiagnosticEvent]
}

/// Restrict only the phone-to-relay transport for a single approved test.
/// TURN over TLS still allocates a UDP relay address for the Windows peer.
enum TURNProbePath: String, CaseIterable, Sendable {
    case tls443 = "TLS 443"
    case udp = "UDP"
    case automatic = "自动"

    func selecting(_ lease: RemoteTURN) throws -> RemoteTURN? {
        // Validate the entire signed-in response before filtering. A test
        // cannot introduce a new endpoint or hide a malformed lease.
        _ = try lease.lifetime()
        let urls = lease.urls.filter { url in
            switch self {
            case .tls443: return url == "turns:turn.cloudflare.com:443?transport=tcp"
            case .udp: return url.hasPrefix("turn:") && url.hasSuffix("?transport=udp")
            case .automatic: return true
            }
        }
        guard !urls.isEmpty else { return nil }
        return RemoteTURN(username:lease.username,credential:lease.credential,urls:urls,
                          issued_at:lease.issued_at,expires_at:lease.expires_at)
    }
}

@MainActor @Observable
final class DiagnosticMode {
    private(set) var destination: Device?
    private(set) var until: Date?
    private(set) var last: [DiagnosticEvent] = []
    private(set) var failed = false
    private(set) var sent = 0
    private(set) var turnTestPending = false
    private(set) var testPath: TURNProbePath = .tls443
    @ObservationIgnored private weak var source: Desk?
    @ObservationIgnored private var generation = ""
    @ObservationIgnored private var expires = ContinuousClock.now
    @ObservationIgnored private var seq = 0
    @ObservationIgnored private var pending: [DiagnosticEvent] = []
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var expiry: Task<Void, Never>?
    @ObservationIgnored private var probe: Task<Void, Never>?

    static func canSend(_ desk: Desk, to pc: Device) -> Bool {
        pc.canHost(for: desk.me) && desk.peers[pc.id]?.public_key == pc.public_key &&
            desk.peers[pc.id]?.canHost(for: desk.me) == true
    }

    func remaining(for peerID: String) -> Int {
        guard destination?.id == peerID else { return 0 }
        return max(0, min(900, Int(ContinuousClock.now.duration(to: expires).components.seconds)))
    }

    func canTestTURN(peer: String) -> Bool {
        guard let source, source.online, let destination, remaining(for: peer) > 0 else { return false }
        return Self.canSend(source, to: destination)
    }

    func setTURNTest(_ enabled: Bool, peer: String, until deadline: Date) {
        // A delayed toggle from a previous sheet must not arm a new session.
        guard until == deadline, destination?.id == peer else { return }
        turnTestPending = enabled && canTestTURN(peer: peer)
        if !turnTestPending { testPath = .tls443 }
    }

    func setTestPath(_ path: TURNProbePath, peer: String, until deadline: Date) {
        guard turnTestPending, until == deadline, canTestTURN(peer:peer) else { return }
        testPath = path
    }

    // A temporary network interruption cancels only the next-route override.
    // Keep the diagnostic session and its existing event history intact.
    func cancelTURNTest() {
        turnTestPending = false
        testPath = .tls443
    }

    // Consume at request time. A rejection, failed handshake or change of
    // target must never make another attempt use the test route.
    func consumeTURNTest(peer: String) -> Bool {
        guard turnTestPending else { return false }
        cancelTURNTest()
        return canTestTURN(peer: peer)
    }

    func start(_ desk: Desk, pc: Device) {
        guard destination == nil, Self.canSend(desk, to: pc) else { return }
        let session = Wire.id()
        generation = session
        source = desk
        turnTestPending = false
        destination = pc
        seq = 0
        failed = false
        sent = 0
        expires = .now.advanced(by: .seconds(900))
        until = Date().addingTimeInterval(900)
        RemoteTrace.sink = { [weak self] code,ms in
            guard let self, self.generation == session else { return }
            self.record(code,ms)
        }
        expiry = Task { [weak self] in
            do { try await Task.sleep(for:.seconds(900)) } catch { return }
            if self?.generation == session { self?.stop() }
        }
        worker = Task { [weak self, weak desk] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(900)) } catch { return }
                guard let self, self.generation == session else { return }
                guard let desk, ContinuousClock.now < self.expires, Self.canSend(desk, to: pc) else {
                    self.stop()
                    return
                }
                guard !self.pending.isEmpty else { continue }
                let events = Array(self.pending.prefix(12))
                self.pending.removeFirst(events.count)
                do {
                    let signal = DiagnosticSignal(from:desk.me.id,to:pc.id,sid:session,events:events)
                    let box = try desk.identity.seal(signal,peerKey:pc.public_key)
                    // Retry the identical encrypted envelope once. The host filters duplicate IDs.
                    do {
                        try await desk.api.sendSignal(id:signal.id,peer:pc.id,encrypted:box)
                    } catch {
                        guard !Task.isCancelled, self.generation == session else { return }
                        guard self.remaining(for:pc.id) > 1, Self.canSend(desk,to:pc) else { self.stop(); return }
                        try await Task.sleep(for:.milliseconds(500))
                        guard self.generation == session else { return }
                        guard ContinuousClock.now < self.expires, Self.canSend(desk,to:pc) else { self.stop(); return }
                        try await desk.api.sendSignal(id:signal.id,peer:pc.id,encrypted:box)
                    }
                    guard self.generation == session else { return }
                    self.sent += events.count
                    self.failed = false
                } catch {
                    guard self.generation == session, !Task.isCancelled else { return }
                    self.failed = true
                }
            }
        }
        record("debug_start",0)
        check(desk)
    }

    func check(_ desk: Desk) {
        struct Health: Decodable { let ok: Bool; let remote_home: Int? }
        guard destination != nil, probe == nil else { return }
        let session = generation
        probe = Task { [weak self, weak desk] in
            guard let desk else { return }
            for (path, code) in [("/health","probe_api"),("/rtc/health","probe_bridge")] {
                let start = ProcessInfo.processInfo.systemUptime
                let health: Health? = try? await desk.api.call("GET",path)
                guard let self, self.generation == session, !Task.isCancelled else { return }
                let good = health?.ok == true && (path == "/health" || health?.remote_home == 1)
                self.record(code + (good ? "_ok" : "_fail"),Int((ProcessInfo.processInfo.systemUptime - start)*1000))
            }
            if self?.generation == session { self?.probe = nil }
        }
    }

    func viewerTrace(peer: String, sid: String) -> (@MainActor (String,Int) -> Void)? {
        guard remaining(for:peer) > 0 else { return nil }
        let run = String(Crypto.digest(Data(sid.utf8)).prefix(8)).lowercased()
        let session = generation
        return { [weak self] code, elapsed in
            guard let self, generation == session, destination?.id == peer else { return }
            record(code,elapsed,run:run)
        }
    }

    private func record(_ code: String,_ ms: Int,run: String? = nil) {
        guard destination != nil, ContinuousClock.now < expires,
              let event = DiagnosticEvent(code,ms,seq+1,run:run) else { return }
        seq += 1
        if pending.count == 240 { pending.removeFirst(); failed = true }
        pending.append(event)
        last.insert(event, at:0)
        if last.count > 240 { last.removeLast() }
    }

    func stop() {
        guard destination != nil else { return }
        cancelTURNTest()
        source = nil
        RemoteTrace.sink = nil
        generation = ""
        worker?.cancel()
        worker = nil
        expiry?.cancel()
        expiry = nil
        probe?.cancel()
        probe = nil
        until = nil
        destination = nil
        pending = []
        last = []
        failed = false
        sent = 0
    }

    deinit {
        worker?.cancel()
        expiry?.cancel()
        probe?.cancel()
    }
}
