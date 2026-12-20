import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// One request at a time. Even after two complete request timeouts the
/// original 13 s deadline leaves 1.75 s for another check (before scheduling jitter).
struct RemoteAuthorization {
    static let freshnessMS = 13_000
    static let requestMS = 4_250
    static let resourceMS = 4_500
    private(set) var waitMS = 2_000
    private(set) var failures = 0
    private(set) var rebuild = false
    private(set) var useDevices = false
    private var replacements = 0

    static func isFresh(since verified: Int, at now: Int) -> Bool {
        now >= verified && now - verified < freshnessMS
    }

    static func verifyAccount(_ account: Account, user: User, viewer: Device, identity: Identity) throws {
        try account.validate(name:user.username, identity:identity, prior:viewer)
        guard account.device.active, account.user.id == user.id, account.user.role == user.role
        else { throw PaError.mismatch }
    }

    /// PaCore's authenticated GET /devices lists the calling device first.
    /// A stale presence heartbeat must not be mistaken for a revocation.
    static func verifyDevices(_ devices: [Device], user: User, viewer: Device, host: Device,
                              publicKey: Data, expires: Int?) throws {
        guard let phone = devices.first, phone.id == viewer.id, host.id != phone.id,
              let pc = devices.first(where: { $0.id == host.id }),
              Set(devices.map(\.id)).count == devices.count,
              expires.map({ $0 > Wire.now }) ?? true else { throw PaError.mismatch }
        try phone.validate()
        try pc.validate()
        guard viewer.active, host.active, phone.active, pc.active,
              viewer.user_id == user.id, host.user_id == user.id,
              phone.user_id == user.id, pc.user_id == user.id,
              viewer.username == user.username, host.username == user.username,
              phone.username == user.username, pc.username == user.username,
              viewer.platform == "ios", phone.platform == "ios",
              host.platform == "windows", pc.platform == "windows",
              phone.public_key == publicKey.base64EncodedString(), phone.public_key == viewer.public_key,
              pc.public_key == host.public_key, pc.public_key != phone.public_key,
              phone.capabilities.contains("remote-viewer-v1"), pc.capabilities.contains("remote-host-v1")
        else { throw PaError.mismatch }
    }

    enum Failure: String {
        case invalid = "remote_auth_invalid"
        case timeout = "remote_auth_request_timeout"
        case dns = "remote_auth_dns"
        case offline = "remote_auth_offline"
        case lost = "remote_auth_lost"
        case tls = "remote_auth_tls"
        case connect = "remote_auth_connect"
        case network = "remote_auth_network"
        case rate = "remote_auth_rate"
        case server = "remote_auth_server"
        case http = "remote_auth_http"

        // Never transmit a URL, server error string or system error description.
        init(_ error: Error) {
            if let url = error as? URLError {
                switch url.code {
                case .timedOut: self = .timeout
                case .cannotFindHost, .dnsLookupFailed: self = .dns
                case .notConnectedToInternet, .dataNotAllowed: self = .offline
                case .networkConnectionLost: self = .lost
                case .cannotConnectToHost: self = .connect
                case .secureConnectionFailed, .serverCertificateHasBadDate,
                     .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
                     .serverCertificateNotYetValid, .clientCertificateRejected,
                     .clientCertificateRequired: self = .tls
                default: self = .network
                }
            } else if let issue = error as? PaError, !issue.permanent {
                switch issue {
                case .timedOut, .api(408, _): self = .timeout
                case .disconnected: self = .lost
                case .api(429, _): self = .rate
                case .api(let status, _) where (500...599).contains(status): self = .server
                default: self = .http
                }
            } else {
                self = .invalid
            }
        }
    }

    /// Only transient failures retry. Rate limits keep at least the normal
    /// cadence. Repeated fast failures back off until the independent deadline.
    mutating func retry(_ failure: Failure) -> Bool {
        guard failure != .invalid, failure != .tls else { return false }
        failures += 1
        // Replace at most two pools per window. Only the first replacement
        // uses the independent active-session route. Never race two answers.
        switch failure {
        case .timeout, .lost, .dns, .connect, .network: rebuild = replacements < 2
        default: rebuild = false
        }
        useDevices = rebuild && replacements == 0
        if rebuild { replacements += 1 }
        switch (failure, failures) {
        case (.rate, _): waitMS = 3_000
        case (.timeout, 1): waitMS = 100
        case (.timeout, 2): waitMS = 150
        case (_, 1): waitMS = 400
        case (_, 2): waitMS = 800
        default: waitMS = 2_000
        }
        return true
    }
}

extension RemoteAuthorization {
    typealias MetricsSink = @MainActor @Sendable (Timing) -> Void

    /// Only task-relative milliseconds and flags cross the delegate boundary.
    /// When the network stack repeats a transaction, report phases from its
    /// last attempt and the total across the whole task.
    struct Timing: Sendable {
        var total: Int
        var reused: Bool?
        var dnsStart, dnsEnd, connectStart, connectEnd, tlsStart, tlsEnd: Int?
        var sendStart, sendEnd, responseStart, responseEnd: Int?
        var failed = false
        var timedOut = false

        func events(first: Bool) -> [(String, Int)] {
            guard first || total >= 2_000 || failed || timedOut else { return [] }
            var events: [(String, Int)] = []
            func phase(_ code: String, _ start: Int?, _ end: Int?) {
                if let start, let end, start >= 0, start <= end, end <= total {
                    events.append((code, end - start))
                }
            }
            if reused != true {
                phase("remote_auth_dns_ms", dnsStart, dnsEnd)
                // URLSession's connect interval includes the TLS handshake.
                phase("remote_auth_connect_ms", connectStart, connectEnd)
                phase("remote_auth_tls_ms", tlsStart, tlsEnd)
            }
            phase("remote_auth_ttfb_ms", sendEnd, responseStart)
            if timedOut { events.append(timeoutStage) }
            if let reused {
                events.append((reused ? "remote_auth_reuse_total_ms" : "remote_auth_new_total_ms", total))
            } else {
                events.append(("remote_auth_total_ms", total))
            }
            return events
        }

        // A missing timestamp alone is not proof a phase stalled. Require a
        // start marker, no completion, and no evidence of a later phase.
        private var timeoutStage: (String, Int) {
            let phases = [
                ("remote_auth_wait_body", responseStart, responseEnd),
                ("remote_auth_wait_ttfb", sendEnd, responseStart),
                ("remote_auth_wait_send", sendStart, sendEnd),
                ("remote_auth_wait_tls", tlsStart, tlsEnd),
                ("remote_auth_wait_connect", connectStart, connectEnd),
                ("remote_auth_wait_dns", dnsStart, dnsEnd)
            ]
            for (code, start, end) in phases {
                if end != nil { break }
                if let start, start >= 0, start <= total { return (code, total - start) }
            }
            return ("remote_auth_wait_unknown", total)
        }
    }
}
