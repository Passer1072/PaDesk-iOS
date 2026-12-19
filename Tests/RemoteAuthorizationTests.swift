import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

func testRemoteAuthorization() throws {
    typealias Failure = RemoteAuthorization.Failure
    let verified = 27_329
    // The field trace stopped at 40,389 ms during a late authorization retry.
    try expect(RemoteAuthorization.isFresh(since:verified, at:40_328))
    try expect(!RemoteAuthorization.isFresh(since:verified, at:40_329))
    try expect(!RemoteAuthorization.isFresh(since:verified, at:40_389))
    try expect(!RemoteAuthorization.isFresh(since:verified, at:verified - 1))

    var schedule = RemoteAuthorization()
    try expect(RemoteAuthorization.requestMS > 4_000)
    try expect(RemoteAuthorization.resourceMS >= RemoteAuthorization.requestMS)
    let timeout = verified + schedule.waitMS + RemoteAuthorization.resourceMS
    try expect(schedule.retry(.timeout))
    let renewed = timeout + schedule.waitMS + RemoteAuthorization.resourceMS
    try expect(RemoteAuthorization.isFresh(since:verified, at:renewed))

    // Instant failures still allow recovery after the third error, with a
    // bounded request count before the independent freshness guard expires.
    schedule = RemoteAuthorization()
    var next = verified + schedule.waitMS
    while RemoteAuthorization.isFresh(since:verified, at:next) {
        try expect(schedule.retry(.server))
        try expect(schedule.waitMS >= 400 && schedule.failures <= 8)
        next += schedule.waitMS
    }
    try expect(schedule.failures > 3)
    try expect(schedule.retry(.rate) && schedule.waitMS >= 3_000)
    for error in [PaError.api(401,"expired"), .api(403,"revoked"), .mismatch, .noAccess] {
        try expect(Failure(error) == .invalid && !schedule.retry(Failure(error)))
    }
    try expect(!schedule.retry(Failure(URLError(.serverCertificateUntrusted))))
    let events: [(Error, Failure)] = [
        (URLError(.timedOut), .timeout), (URLError(.cannotFindHost), .dns),
        (URLError(.notConnectedToInternet), .offline), (URLError(.networkConnectionLost), .lost),
        (URLError(.secureConnectionFailed), .tls), (URLError(.cannotConnectToHost), .connect),
        (PaError.api(429,"rate"), .rate), (PaError.api(524,"gateway"), .server)
    ]
    for (error, expected) in events {
        try expect(Failure(error) == expected)
        try expect(DiagnosticEvent(expected.rawValue, 100, 1) != nil)
    }
    try testAuthorizationMetrics()
    print("PASS remote authorization deadlines, bounded retries, invalidation and network diagnostics")
}

private func testAuthorizationMetrics() throws {
    typealias Timing = RemoteAuthorization.Timing
    let fresh = Timing(total: 1_200, reused: false, dnsStart: 20, dnsEnd: 60,
                       connectStart: 65, connectEnd: 400, tlsStart: 150, tlsEnd: 395,
                       sendStart: 420, sendEnd: 430, responseStart: 1_000, responseEnd: 1_190)
    let initial = Dictionary(uniqueKeysWithValues: fresh.events(first: true))
    try expect(initial == ["remote_auth_dns_ms":40, "remote_auth_connect_ms":335,
                           "remote_auth_tls_ms":245, "remote_auth_ttfb_ms":570,
                           "remote_auth_new_total_ms":1_200])
    try expect(fresh.events(first: false).isEmpty)
    var reused = Timing(total: 2_030, reused: true, sendEnd: 30, responseStart: 2_000)
    try expect(Dictionary(uniqueKeysWithValues: reused.events(first: false)) ==
               ["remote_auth_ttfb_ms":1_970, "remote_auth_reuse_total_ms":2_030])
    reused.total = 999
    reused.failed = true
    // A server rejection is still reported, without any invalid clock deltas.
    try expect(Dictionary(uniqueKeysWithValues: reused.events(first: false)) ==
               ["remote_auth_reuse_total_ms":999])
    let stalls: [(Timing, String, Int)] = [
        (Timing(total: 4_250, dnsStart: 50), "remote_auth_wait_dns", 4_200),
        (Timing(total: 4_250, connectStart: 30), "remote_auth_wait_connect", 4_220),
        (Timing(total: 4_250, connectStart: 30, tlsStart: 80), "remote_auth_wait_tls", 4_170),
        (Timing(total: 4_250, sendStart: 110), "remote_auth_wait_send", 4_140),
        (Timing(total: 4_250, sendEnd: 140), "remote_auth_wait_ttfb", 4_110),
        (Timing(total: 4_250, responseStart: 220), "remote_auth_wait_body", 4_030),
        (Timing(total: 4_250), "remote_auth_wait_unknown", 4_250)
    ]
    for (sample, code, milliseconds) in stalls {
        var timeout = sample
        timeout.timedOut = true
        let report = Dictionary(uniqueKeysWithValues: timeout.events(first: false))
        try expect(report[code] == milliseconds && report["remote_auth_total_ms"] == 4_250)
        try expect(report.keys.allSatisfy { DiagnosticEvent.allowed.contains($0) })
    }
    try expect(initial.keys.allSatisfy { DiagnosticEvent.allowed.contains($0) })
    try expect(DiagnosticEvent.allowed.contains("remote_auth_reuse_total_ms"))
}
