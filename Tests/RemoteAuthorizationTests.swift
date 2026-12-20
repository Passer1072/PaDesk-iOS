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
    try testCellularAuthorizationRetry()
    try testDeviceAuthorization()
    try testAuthorizationMetrics()
    print("PASS cellular authorization deadline, session rotation, device binding and network diagnostics")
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
    var plan = Auth()
    try expect(!plan.rebuild && !plan.useDevices)
    var elapsed = plan.waitMS + trace.total
    try expect(plan.retry(.timeout) && plan.rebuild && plan.useDevices)
    elapsed += plan.waitMS + trace.total
    try expect(plan.retry(.timeout) && plan.rebuild && !plan.useDevices)
    elapsed += plan.waitMS
    try expect(Auth.isFresh(since:verified, at:verified + elapsed + 1_935))
    try expect(!Auth.isFresh(since:verified, at:verified + elapsed + Auth.resourceMS))
    try expect(plan.retry(.lost) && !plan.rebuild && !plan.useDevices)
    for failure in [Auth.Failure.timeout, .lost, .connect, .dns, .network] {
        var fresh = Auth()
        try expect(fresh.retry(failure) && fresh.rebuild && fresh.useDevices)
        try expect(!fresh.retry(.invalid) && !fresh.retry(.tls))
    }
    for failure in [Auth.Failure.offline, .server, .rate, .http] {
        var fresh = Auth()
        try expect(fresh.retry(failure) && !fresh.rebuild && !fresh.useDevices)
    }
    for code in ["remote_auth_rebuild", "remote_auth_devices", "remote_auth_devices_ok"] {
        try expect(DiagnosticEvent(code, elapsed, 1) != nil)
    }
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
