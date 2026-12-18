import Foundation

/// The harness runs an unmodified earlier PaCore, then replaces only its binary while retaining
/// the isolated database. The credentials and client device identity never leave this local fixture.
func migrationIntegration() async throws {
    guard let code = readLine(), !code.isEmpty else { throw PaError.noAccess }
    let transport = TestHarness(), key = try Identity.generate()
    let guest = API(transport), secret = Wire.id()
    let previous = try await guest.signIn("fixture_migrate",password:secret,name:"A",code:code,identity:key)
    try expect(previous.unlock == nil)
    let account = try guest.authenticated(previous.token!)
    let drive = try await activeDrive(previous,api:account,identity:key)
    try await account.logout()
    FileHandle.standardOutput.write(Data("SWITCH fixture\n".utf8))
    guard readLine() == "READY fixture" else { throw PaError.disconnected }
    for _ in 0..<2 {
        let current = try await guest.signIn(previous.user.username,password:secret,name:"A",code:nil,identity:key)
        try expect(current.unlock != nil && current.user.id == previous.user.id && current.device.id == previous.device.id)
        let fresh = try guest.authenticated(current.token!)
        let after = try await activeDrive(current,api:fresh,identity:key,prior:drive.fingerprint)
        try expect(after.fingerprint == drive.fingerprint)
        try await fresh.logout()
    }
    let starts = await transport.opaqueStarts
    try expect(starts == 2)
}

private func activeDrive(_ account: Account, api: API, identity: Identity,
                         prior: DriveKey.Fingerprint? = nil) async throws -> DriveKey {
    var pins = Pins()
    for device in try await api.devices() { try pins.verify(device) }
    let issuer = DriveBroker(api:api,me:account.device,identity:identity,pins:pins,unlock:account.unlock)
    guard let (key,_) = try await issuer.resolve(prior:prior) else { throw PaError.mismatch }
    return key
}
private func requireSignedOut(_ api: API) async throws {
    do { _ = try await api.me(); throw CheckFailure(line:#line) }
    catch PaError.api(let status,_) where [401,403].contains(status) {}
}

func accountIntegration(_ root: URL, transport: TestHarness, guest: API, owner: Account, old: String,
                        identity: Identity, api: API, secondary: Identity, secondaryID: String,
                        first: Identity, memberSecret: String) async throws {
    let user = owner.user.username
    let negotiated = await transport.opaqueStarts
    try expect(negotiated >= 3)
    let key = try await activeDrive(owner,api:api,identity:identity)
    try expect(key.currentID != key.id)
    let archive = BackupHeader(owner:owner.user.id,key_id:key.id,id:Wire.id())
    let content = Data("合成测试".utf8)
    let ciphertext = try key.backupLine(content,header:archive,index:0,decoding:false)
    let current = key.currentID
    try await api.historyKey(key.history().target)
    // Losing authorization requires fresh approval even when the original iPhone identity is preserved.
    let pending = try await guest.signIn(user,password:old,name:"B",code:nil,identity:secondary)
    try expect(!pending.device.active && pending.device.id == secondaryID)
    let pendingAPI = try guest.authenticated(pending.token!)
    try await api.decide(secondaryID,.approve)
    var approved = try await pendingAPI.me()
    approved.unlock = pending.unlock
    let recovered = try await activeDrive(approved,api:pendingAPI,identity:secondary,prior:key.fingerprint)
    try expect(recovered.currentID == current)
    try await api.decide(secondaryID,.logout)
    try await requireSignedOut(pendingAPI)
    let back = try await guest.signIn(user,password:old,name:"B",code:nil,identity:secondary)
    try expect(back.device.active && back.device.id == secondaryID && back.unlock != nil)
    let backAPI = try guest.authenticated(back.token!)
    let fresh = Wire.id()
    try await api.changePassword(me:owner.device,identity:identity,drive:key,old:old,new:fresh)
    try await requireSignedOut(backAPI)
    do {
        _ = try await guest.signIn(user,password:old,name:"B",code:nil,identity:secondary)
        throw CheckFailure(line:#line)
    } catch is PaError {}
    let currentOwner = try await guest.signIn(user,password:fresh,name:"A",code:nil,identity:identity)
    let active = try guest.authenticated(currentOwner.token!)
    let after = try await activeDrive(currentOwner,api:active,identity:identity,prior:key.fingerprint)
    try expect(after.currentID == current)
    // Independent member, past devices revoked, new applicant must sign in again on the same keypair.
    let lost = try Identity.generate()
    let original = try await guest.signIn("fixture_two",password:memberSecret,name:"C",code:nil,identity:first)
    let firstAPI = try guest.authenticated(original.token!)
    let initial = try await activeDrive(original,api:firstAPI,identity:first)
    let replacement = try await guest.signIn(original.user.username,password:memberSecret,name:"D",code:nil,identity:lost)
    try expect(!replacement.device.active)
    let requestAPI = try guest.authenticated(replacement.token!)
    let asked = try await requestAPI.requestRecovery()
    let status = try await requestAPI.recoveryStatus()
    try expect(asked.status == "pending" && status?.id == asked.id)
    let requests = try await active.recoveryQueue()
    guard let approval = requests.first(where: { $0.id == asked.id }) else { throw PaError.mismatch }
    try expect(approval.device_id == replacement.device.id && approval.fingerprint == replacement.device.fingerprint)
    try await active.reviewRecovery(approval,approve:true)
    try await requireSignedOut(firstAPI)
    try await requireSignedOut(requestAPI)
    let renewed = try await guest.signIn(original.user.username,password:memberSecret,name:"D",code:nil,identity:lost)
    try expect(renewed.device.active && renewed.device.id == replacement.device.id)
    let restoredAPI = try guest.authenticated(renewed.token!)
    let restored = try await activeDrive(renewed,api:restoredAPI,identity:lost,prior:initial.fingerprint)
    try expect(restored.currentID != initial.currentID)
    do { _ = try await restoredAPI.recoveryCode(); throw CheckFailure(line:#line) }
    catch PaError.api(403,_) {}
    try await restoredAPI.logout()

    let emergency = try await active.recoveryCode()
    let newOwner = try Identity.generate()
    let applicant = try await guest.signIn(user,password:fresh,name:"Z",code:nil,identity:newOwner)
    try expect(!applicant.device.active)
    let applicantAPI = try guest.authenticated(applicant.token!)
    try await applicantAPI.emergencyRecovery(emergency)
    try await requireSignedOut(active)
    try await requireSignedOut(applicantAPI)
    let final = try await guest.signIn(user,password:fresh,name:"Z",code:nil,identity:newOwner)
    let finalAPI = try guest.authenticated(final.token!)
    let finalKey = try await activeDrive(final,api:finalAPI,identity:newOwner,prior:key.fingerprint)
    try expect(final.device.active && finalKey.currentID != current && finalKey.knows(current))
    try expect(try finalKey.backupLine(ciphertext,header:archive,index:0,decoding:true) == content)
    try await finalAPI.logout()
}
