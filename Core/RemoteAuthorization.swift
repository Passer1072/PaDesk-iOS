import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A slow cellular request must not monopolize the whole verification window.
/// Only verified HTTPS responses can update the window. ICE, TURN, signaling,
/// pongs and cached device lists are never authorization evidence.
struct RemoteAuthorization {
    static let freshnessMS = 13_000
    static let requestMS = 7_000
    static let resourceMS = 7_500
    enum Lane { case account, devices }
    enum Decision { case verified, retry, obsolete, denied, expired }
    private let began: Int
    private(set) var lastVerified: Int
    private var newestProof: Int
    private var pending: [Lane:Int] = [:]
    private var next: Int
    private var quietUntil = 0
    private var preferred = Lane.account
    private var terminal: Decision?
    private(set) var failures = 0
    init(start: Int) {
        began = start
        lastVerified = start
        newestProof = start - 1
        next = start
    }

    mutating func due(_ now: Int) -> Lane? {
        guard terminal == nil, Self.isFresh(since:lastVerified,at:now),
              now >= next, now >= quietUntil, pending.count < 2 else { return nil }
        let lane: Lane = pending[preferred] == nil ? preferred : (preferred == .account ? .devices : .account)
        preferred = lane == .account ? .devices : .account
        pending[lane] = now
        // The second read uses the other connection pool. No extra request
        // is sent when the first one finishes within the stagger.
        next = now + 1_500
        return lane
    }

    // nil lane is reserved for a newly fetched, separately verified device
    // roster from the same signed-in Desk, never a cached dictionary.
    mutating func complete(_ lane: Lane?, started: Int, now: Int, failure: Failure? = nil) -> Decision {
        if let terminal { return terminal }
        if let lane {
            guard pending[lane] == started else { return .obsolete }
            pending[lane] = nil
        }
        if failure == .invalid || failure == .tls {
            terminal = .denied
            return .denied
        }
        guard Self.isFresh(since:lastVerified,at:now) else {
            terminal = .expired
            return .expired
        }
        if failure == .rate { quietUntil = max(quietUntil, now + 3_000) }
        guard started >= began, started > newestProof, started <= now else { return .obsolete }
        if failure != nil {
            failures += 1
            let backoff = [250, 500, 1_000, 2_000][min(3,failures - 1)]
            next = now + backoff
            return .retry
        }
        guard now - started <= Self.resourceMS else { return .obsolete }
        newestProof = started
        // Keep the pre-existing maximum age contribution of an in-flight
        // response even though a slow transport now has time to finish.
        lastVerified = max(lastVerified, min(now, started + 4_500))
        failures = 0
        preferred = .account
        next = now + 2_000
        return .verified
    }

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
