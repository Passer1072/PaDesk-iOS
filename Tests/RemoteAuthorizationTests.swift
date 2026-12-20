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

    try expect(RemoteAuthorization.requestMS > 6_827)
    try expect(RemoteAuthorization.resourceMS >= RemoteAuthorization.requestMS)
    try expect(RemoteAuthorization.freshnessMS == 13_000)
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
    try testCellularAuthorizationRetry()
    try testAuthorizationOrdering()
    try testAuthorizationLimits()
    try testDeviceAuthorization()
    try testAuthorizationMetrics()
    print("PASS cellular authorization deadline, staggered checks, device binding and network diagnostics")
}

private func testCellularAuthorizationRetry() throws {
    typealias Auth = RemoteAuthorization
    // 4b2fa02e: the last successful check took 1,935 ms. R5's third
    // attempt had only 145 ms left once it started.
    let verified = 7_765 + 1_935
    try expect(Auth.isFresh(since:verified, at:22_555))
    try expect(!Auth.isFresh(since:verified, at:22_708))
    let trace = Auth.Timing(total:4_252, reused:true, sendEnd:2, failed:true, timedOut:true)
    try expect(Dictionary(uniqueKeysWithValues:trace.events(first:false)) ==
               ["remote_auth_wait_ttfb":4_250, "remote_auth_reuse_total_ms":4_252])
    // Cellular regressions 6d9df657 / ab8767d4: model a cold 6.827 s
    // response and the same path when a second warm read finishes first.
    var cold = Auth(start:0)
    try expect(cold.due(0) == .account)
    try expect(cold.due(1_499) == nil)
    try expect(cold.due(1_500) == .devices)
    try expect(cold.due(3_000) == nil && cold.due(6_826) == nil)
    try expect(cold.complete(.account, started:0, now:6_827) == .verified)
    try expect(cold.lastVerified == 4_500) // cap credit for time spent in flight
    try expect(cold.complete(.devices, started:1_500, now:8_500, failure:.timeout) == .retry)
    try expect(cold.lastVerified == 4_500)
    try expect(cold.due(8_749) == nil && cold.due(8_750) == .account)
    try expect(cold.complete(.account, started:8_750, now:9_250) == .verified)
    try expect(cold.lastVerified == 9_250 && cold.failures == 0)

    let lateResults: [Auth.Failure?] = [nil, .timeout, .lost]
    for late in lateResults {
        var warm = Auth(start:0)
        try expect(warm.due(0) == .account && warm.due(1_500) == .devices)
        try expect(warm.complete(.devices, started:1_500, now:1_880) == .verified)
        try expect(warm.due(3_879) == nil && warm.due(3_880) == .devices)
        try expect(warm.due(5_380) == nil)
        try expect(warm.complete(.account, started:0, now:6_827, failure:late) == .obsolete)
        try expect(warm.lastVerified == 1_880 && warm.failures == 0)
        try expect(warm.complete(.devices, started:3_880, now:6_950) == .verified)
    }
    for code in ["remote_auth_rebuild", "remote_auth_devices", "remote_auth_devices_ok"] {
        try expect(DiagnosticEvent(code, 6_827, 1) != nil)
    }
}

private func testAuthorizationOrdering() throws {
    typealias Auth = RemoteAuthorization
    var plan = Auth(start:1_000)
    try expect(plan.due(999) == nil && plan.due(1_000) == .account)
    try expect(plan.complete(.account, started:1_000, now:1_220) == .verified)
    try expect(plan.due(2_500) == nil && plan.due(3_220) == .account)
    // A duplicate callback cannot remove the newer request in the same lane.
    try expect(plan.complete(.account, started:1_000, now:3_300) == .obsolete)
    try expect(plan.complete(.devices, started:3_220, now:3_301) == .obsolete)
    try expect(plan.complete(.account, started:3_220, now:3_450) == .verified)
    try expect(plan.lastVerified == 3_450)

    // The foreground roster is independent. A pre-session snapshot,
    // future timestamp, duplicate or over-age read cannot renew the lease.
    try expect(plan.complete(nil, started:999, now:3_460) == .obsolete)
    try expect(plan.complete(nil, started:3_461, now:3_460) == .obsolete)
    try expect(plan.complete(nil, started:3_220, now:3_470) == .obsolete)
    try expect(plan.complete(nil, started:3_500, now:11_001) == .obsolete)
    try expect(plan.lastVerified == 3_450)
    try expect(plan.due(11_010) == .account)
    try expect(plan.complete(nil, started:11_100, now:11_300) == .verified)
    try expect(plan.complete(.account, started:11_010, now:11_490) == .obsolete)
    try expect(plan.complete(nil, started:11_100, now:12_300) == .obsolete)
    try expect(plan.lastVerified == 11_300)

    let denied: [Error] = [PaError.api(401,"expired"), PaError.api(403,"revoked"),
                           PaError.mismatch, PaError.noAccess, URLError(.serverCertificateUntrusted),
                           URLError(.secureConnectionFailed)]
    for error in denied {
        let failure = Auth.Failure(error)
        try expect(failure == (error is URLError ? .tls : .invalid))
        var session = Auth(start:0)
        try expect(session.due(0) == .account && session.due(1_500) == .devices)
        try expect(session.complete(.devices, started:1_500, now:1_800) == .verified)
        // An older, still outstanding authoritative denial overrides success.
        try expect(session.complete(.account, started:0, now:6_827, failure:failure) == .denied)
        try expect(session.due(7_000) == nil)
        try expect(session.complete(nil, started:7_000, now:7_200) == .denied)
        try expect(session.lastVerified == 1_800)
    }
}

private func testAuthorizationLimits() throws {
    typealias Auth = RemoteAuthorization
    var stalled = Auth(start:0)
    try expect(stalled.due(0) == .account && stalled.due(1_500) == .devices)
    try expect(stalled.due(6_999) == nil)
    try expect(stalled.complete(.account, started:0, now:7_000, failure:.timeout) == .retry)
    try expect(stalled.due(7_249) == nil && stalled.due(7_250) == .account)
    try expect(stalled.complete(.devices, started:1_500, now:8_500, failure:.timeout) == .retry)
    try expect(stalled.due(8_999) == nil && stalled.due(9_000) == .devices)
    try expect(stalled.lastVerified == 0 && stalled.due(12_999) == nil)
    try expect(stalled.complete(.account, started:7_250, now:13_000) == .expired)
    try expect(stalled.complete(.devices, started:9_000, now:13_001) == .expired)
    try expect(stalled.due(13_002) == nil && stalled.lastVerified == 0)

    var limited = Auth(start:0)
    try expect(limited.due(0) == .account && limited.due(1_500) == .devices)
    try expect(limited.complete(.devices, started:1_500, now:1_700) == .verified)
    try expect(limited.complete(.account, started:0, now:2_000, failure:.rate) == .obsolete)
    try expect(limited.due(4_999) == nil && limited.due(5_000) == .account)
    try expect(limited.complete(.account, started:5_000, now:5_100, failure:.rate) == .retry)
    try expect(limited.due(8_099) == nil && limited.due(8_100) == .devices)
    try expect(limited.lastVerified == 1_700)

    // Even an instantaneous server error backs off, and cannot fund retries
    // beyond the deadline. No sleeps or network access are used here.
    var rapid = Auth(start:0)
    var attempts = 0
    for now in 0...13_000 {
        guard let lane = rapid.due(now) else { continue }
        attempts += 1
        try expect(rapid.complete(lane, started:now, now:now, failure:.server) == .retry)
    }
    try expect(attempts == 9 && rapid.lastVerified == 0)
}

private func testDeviceAuthorization() throws {
    let identity = try Identity.generate()
    let user = User(id:Wire.id(), username:"fixture", role:"member", quota_bytes:1_000, used_bytes:0)
    // Preserve the bound IDs when changing just one authenticated field.
    func device(_ d: Device, owner: String? = nil, name: String? = nil, platform: String? = nil,
                key: String? = nil, status: String = "active", online: Bool = true,
                caps: [String]? = nil) -> Device {
        Device(id:d.id, user_id:owner ?? d.user_id, username:name ?? d.username, name:d.name,
               platform:platform ?? d.platform, public_key:key ?? d.public_key, status:status,
               online:online, last_seen:Wire.now - (online ? 0 : 100),
               capabilities:caps ?? d.capabilities, direct_allowed:true)
    }
    let phone = device(testDevice(identity, user:user.id), caps:["chat", "remote-viewer-v1"])
    let pc = testDevice(try Identity.generate(), user:user.id, platform:"windows")
    let other = testDevice(try Identity.generate(), user:Wire.id())
    func primary(_ profile: User, _ caller: Device, expires: Int = Wire.now + 60) throws {
        let response = Account(user:profile, device:caller, token:nil, expires_at:expires)
        try RemoteAuthorization.verifyAccount(response, user:user, viewer:phone, identity:identity)
    }
    try primary(user,phone)
    var updated = user
    updated.chat_bytes = 321
    try primary(updated,phone)
    let changedRole = User(id:user.id, username:user.username, role:"owner", quota_bytes:1_000, used_bytes:0)
    try reject { try primary(changedRole,phone) }
    try reject { try primary(user,phone,expires:Wire.now) }
    try reject { try primary(user,testDevice(identity,user:user.id)) }
    try reject { try primary(user,device(phone,status:"pending")) }
    try reject { try primary(user,device(phone,status:"revoked")) }
    try reject { try primary(user,device(phone,key:other.public_key)) }
    func verify(_ roster: [Device], expires: Int? = Wire.now + 60) throws {
        try RemoteAuthorization.verifyDevices(roster, user:user, viewer:phone, host:pc,
                                              publicKey:identity.publicKey, expires:expires)
    }
    // Presence may lag behind while both devices remain authorized.
    try verify([phone, other, pc])
    try verify([device(phone, online:false), device(pc, online:false)], expires:nil)
    try reject { try verify([phone,pc], expires:Wire.now) }
    let missingOrDuplicate: [[Device]] = [[], [phone], [pc], [pc,phone], [phone,pc,phone], [phone,pc,pc], [phone,other]]
    for roster in missingOrDuplicate {
        try reject { try verify(roster) }
    }
    for peer in [phone, pc] {
        for invalid in [device(peer, owner:other.user_id), device(peer, name:"different"),
                        device(peer, platform:"web"), device(peer, key:other.public_key),
                        device(peer, key:"bad"), device(peer, status:"pending"),
                        device(peer, status:"revoked"), device(peer, caps:[])] {
            try reject { try verify(peer.id == phone.id ? [invalid,pc] : [phone,invalid]) }
        }
    }
    try reject {
        try RemoteAuthorization.verifyDevices([phone,pc], user:user, viewer:phone, host:pc,
                                              publicKey:Data(repeating:0,count:32), expires:nil)
    }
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
