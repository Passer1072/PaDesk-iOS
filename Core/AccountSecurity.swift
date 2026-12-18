import Foundation

#if os(iOS) || PADESK_ACCOUNT
@_silgen_name("padesk_account_run")
private func padeskAccountRun(_ input: UnsafePointer<UInt8>, _ length: Int,
                               _ output: UnsafeMutablePointer<UInt8>, _ capacity: Int) -> Int32
#endif

/// Never Codable and never added to the persisted session. Only the already-approved app
/// uses this export to verify or provision a recovery package. Clear it once enrollment completes.
final class RecoveryKey: @unchecked Sendable {
    private var bytes: Data
    init(_ base64: String) throws { bytes = try Wire.b64(base64, length: 32) }
    deinit { bytes.resetBytes(in: 0..<bytes.count) }

    func encode(_ raw: Data, owner: String, id: String) throws -> RecoveryBundle {
        guard raw.count == 32 else { throw PaError.mismatch }
        let ad = "padesk/recovery/v1:\(try Wire.checked(owner)):\(try Wire.checked(id))"
        let data = try Crypto.encrypt(raw, key: bytes, context: ad)
        return RecoveryBundle(key_id: id, body: data.base64EncodedString())
    }
    func decode(_ package: RecoveryBundle, owner: String, id: String) throws -> Data {
        guard package.key_id == id else { throw PaError.mismatch }
        let ad = "padesk/recovery/v1:\(try Wire.checked(owner)):\(try Wire.checked(id))"
        return try Crypto.decrypt(Wire.b64(package.body, length: 32 + Wire.overhead), key: bytes, context: ad)
    }
}

struct RecoveryBundle: Codable { let key_id, body: String }
struct RecoveryRequest: Decodable, Identifiable {
    let id, status: String
    let expires_at: Int
}
struct RecoveryReview: Decodable, Identifiable {
    let id, status, username, user_id, device_id, name, platform, public_key: String
    let created_at, expires_at: Int
    var fingerprint: String { (try? Crypto.fingerprint(public_key)) ?? "公钥无效" }
}

enum AccountEngine {
    typealias Fields = [String:String]
    struct Input: Encodable {
        let op: String
        let password: String
        let new_password: String?
        var mode, legacy_salt, state: String?
        var reply: Fields?
    }
    struct Begin: Decodable { let state: String; let request: Fields }
    struct Output: Decodable {
        let proof: Fields
        let key: String
        let old_key: String?
    }

    static func run<T: Decodable>(_ input: Input, result: T.Type) async throws -> T {
        #if os(iOS) || PADESK_ACCOUNT
        return try await offload {
            var request = try JSONEncoder().encode(input)
            var reply = Data(count: 16384)
            defer { request.resetBytes(in: 0..<request.count); reply.resetBytes(in: 0..<reply.count) }
            let length: Int32 = request.withUnsafeBytes { raw in
                reply.withUnsafeMutableBytes { target in
                    padeskAccountRun(raw.bindMemory(to: UInt8.self).baseAddress!, raw.count,
                                      target.bindMemory(to: UInt8.self).baseAddress!, target.count)
                }
            }
            guard length > 0, length <= reply.count else {
                throw PaError.invalid("账号或密码错误，或服务器身份验证失败")
            }
            return try Wire.decode(T.self, reply.prefix(Int(length)))
        }
        #else
        throw PaError.invalid("此构建缺少账号验证组件，无法继续登录")
        #endif
    }
}

extension API {
    struct AccountFinish: Encodable {
        let id: String
        let proof: AccountEngine.Fields
        var recovery: RecoveryBundle?
    }
    struct AuthProof {
        var finish: AccountFinish
        let key: RecoveryKey
    }

    func accountProof(username: String, password: String, newPassword: String?, challenge: Challenge,
                      name: String, identity: Identity, code: String?) async throws -> AuthProof {
        struct Options: Decodable { let legacy_salt: String? }
        struct Start: Encodable {
            let mode, username, public_key, name, platform, challenge_id, proof: String
            let code: String?
            let request: AccountEngine.Fields
        }
        struct Started: Decodable { let id: String; let reply: AccountEngine.Fields }
        guard challenge.opaque == 1 else { throw PaError.invalid("账号协议版本不兼容，请更新 PaDesk") }
        let proof = try identity.proof(challenge)
        let mode = newPassword != nil ? "change" : (code == nil ? "login" : "register")
        let user = username.lowercased()
        var salt: String?
        if mode == "login" {
            let options: Options = try await post("/auth/opaque/options", ["username": user])
            if let legacy = options.legacy_salt { _ = try Wire.b64(legacy, length: 16) }
            salt = options.legacy_salt
        }
        let local = try await AccountEngine.run(.init(op: "begin", password: password, new_password: newPassword,
                                                       mode: mode, legacy_salt: salt), result: AccountEngine.Begin.self)
        let start = Start(mode: mode, username: user, public_key: identity.publicKey.base64EncodedString(),
                          name: name, platform: "ios", challenge_id: challenge.id, proof: proof,
                          code: code, request: local.request)
        let reply: Started = try await post("/auth/opaque/start", start)
        guard Wire.validID(reply.id), reply.reply.count <= 4, reply.reply.values.allSatisfy({ $0.utf8.count < 8192 })
        else { throw PaError.mismatch }
        let output = try await AccountEngine.run(.init(op: "finish", password: password, new_password: newPassword,
                                                        state: local.state, reply: reply.reply), result: AccountEngine.Output.self)
        return AuthProof(finish: AccountFinish(id: reply.id, proof: output.proof), key: try RecoveryKey(output.key))
    }

    func changePassword(me: Device, identity: Identity, drive: DriveKey, old: String, new: String) async throws {
        guard me.active, me.user_id == drive.owner, me.public_key == identity.publicKey.base64EncodedString() else {
            throw PaError.mismatch
        }
        guard new != old, new.unicodeScalars.count >= 12, new.utf8.count <= 1024 else {
            throw PaError.invalid("新密码需不同于原密码，至少 12 个字符，最多 1024 字节")
        }
        let challenge: Challenge = try await post("/auth/challenge", ["public_key":me.public_key])
        var proof = try await accountProof(username: me.username, password: old, newPassword: new, challenge: challenge,
                                           name: me.name, identity: identity, code: nil)
        proof.finish.recovery = try drive.recovery(proof.key)
        try await action("/auth/opaque/finish", proof.finish)
    }

    func requestRecovery() async throws -> RecoveryRequest { try await post("/auth/recovery", [String:String]()) }
    func recoveryStatus() async throws -> RecoveryRequest? {
        struct Response: Decodable { let request: RecoveryRequest? }
        let page: Response = try await call("GET", "/auth/recovery")
        return page.request
    }
    func emergencyRecovery(_ code: String) async throws {
        struct Response: Decodable { let status: String }
        let response: Response = try await post("/auth/recovery", ["code":code])
        guard response.status == "approved" else { throw PaError.mismatch }
    }
    func recoveryCode() async throws -> String {
        struct Response: Decodable { let code: String }
        let response: Response = try await post("/admin/recovery/code", [String:String]())
        guard !response.code.isEmpty else { throw PaError.mismatch }
        return response.code
    }
    func recoveryQueue() async throws -> [RecoveryReview] {
        struct Response: Decodable { let requests: [RecoveryReview] }
        let response: Response = try await call("GET", "/admin/recovery")
        for request in response.requests {
            guard Wire.validID(request.id), Wire.validID(request.device_id), Wire.validID(request.user_id),
                  Wire.validName(request.username) else { throw PaError.mismatch }
            _ = try Wire.b64(request.public_key, length: 32)
        }
        return response.requests
    }
    func reviewRecovery(_ item: RecoveryReview, approve: Bool) async throws {
        guard item.status == "pending", item.expires_at > Wire.now else { throw PaError.invalid("申请已失效，请刷新") }
        try await action("/admin/recovery/\(Wire.checked(item.id))", ["approve":approve])
    }
}
