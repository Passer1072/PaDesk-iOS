import Clibsodium
import Foundation

enum Crypto {
    private static let initialized: Void = {
        // A missing secure random source is fatal. Never fall back to weak randomness.
        precondition(sodium_init() >= 0)
    }()
    static func start() { _ = initialized }

    static func randomKey() -> Data { Data(random(32)) }
    static func epoch(owner: String, id: String, secret: String, key: Data) throws -> Data {
        start()
        guard key.count == 32 else { throw PaError.mismatch }
        _ = try Wire.b64(secret, length: 32)
        var material = Array("padesk/epoch/v1:\(try Wire.checked(owner)):\(try Wire.checked(id)):\(secret)".utf8)
        var value = [UInt8](repeating: 0, count: 32), raw = Array(key)
        let length = material.count
        defer { sodium_memzero(&raw, 32); sodium_memzero(&material, length); sodium_memzero(&value, 32) }
        guard crypto_generichash(&value, 32, material, UInt64(length), raw, 32) == 0 else { throw PaError.mismatch }
        return Data(value)
    }
    private static func random(_ count: Int) -> [UInt8] {
        start()
        var bytes = [UInt8](repeating: 0, count: count)
        randombytes_buf(&bytes, count)
        return bytes
    }
    static func digest(_ data: Data) -> String {
        var sha = SHA256()
        sha.update(data)
        return sha.finish()
    }
    static func fingerprint(_ encoded: String) throws -> String {
        let digest = digest(try Wire.b64(encoded, length: 32)).uppercased()
        return stride(from: 0, to: 64, by: 8).map { String(digest.dropFirst($0).prefix(8)) }.joined(separator: " ")
    }

    struct SHA256 {
        private var state = crypto_hash_sha256_state()
        init() {
            Crypto.start()
            crypto_hash_sha256_init(&state)
        }
        mutating func update(_ data: Data) {
            if !data.isEmpty {
                _ = data.withUnsafeBytes { raw in
                    crypto_hash_sha256_update(&state, raw.bindMemory(to: UInt8.self).baseAddress!, UInt64(raw.count))
                }
            }
        }
        mutating func finish() -> String {
            var out = [UInt8](repeating: 0, count: 32)
            crypto_hash_sha256_final(&state, &out)
            return out.map { String(format: "%02x", $0) }.joined()
        }
    }

    /// Wire format for archive blocks and separately domain-bound local storage.
    static func encrypt(_ plain: Data, key: Data, context: String) throws -> Data {
        guard key.count == 32, !context.isEmpty else { throw PaError.mismatch }
        let nonce = random(24)
        let ad = Array(context.utf8)
        var encrypted = [UInt8](repeating: 0, count: plain.count + 16)
        let status = plain.withUnsafeBytes { raw in
            crypto_aead_xchacha20poly1305_ietf_encrypt(
                &encrypted, nil, raw.bindMemory(to: UInt8.self).baseAddress, UInt64(raw.count),
                ad, UInt64(ad.count), nil, nonce, Array(key)
            )
        }
        guard status == 0 else { throw PaError.mismatch }
        var packet = Data(nonce)
        packet.append(contentsOf: encrypted)
        return packet
    }

    static func decrypt(_ packet: Data, key: Data, context: String) throws -> Data {
        start()
        guard key.count == 32, !context.isEmpty, packet.count >= Wire.overhead else { throw PaError.mismatch }
        let ad = Array(context.utf8)
        var plain = Data(count: max(1, packet.count - Wire.overhead))
        let status = plain.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
            packet.withUnsafeBytes { input -> Int32 in
                let first = input.bindMemory(to: UInt8.self).baseAddress!
                return crypto_aead_xchacha20poly1305_ietf_decrypt(
                    output.bindMemory(to: UInt8.self).baseAddress, nil, nil,
                    first.advanced(by: 24), UInt64(input.count - 24), ad, UInt64(ad.count), first, Array(key)
                )
            }
        }
        guard status == 0 else { throw PaError.mismatch }
        return packet.count == Wire.overhead ? Data() : plain
    }

    static func box(_ data: Data, peer: Data, secret: Data) throws -> String {
        guard !data.isEmpty, data.count <= Wire.maxBody else { throw PaError.invalid("消息过长") }
        guard peer.count == 32, secret.count == 32 else { throw PaError.mismatch }
        let nonce = random(24)
        var encrypted = [UInt8](repeating: 0, count: data.count + 16)
        guard crypto_box_easy(&encrypted, Array(data), UInt64(data.count), nonce, Array(peer), Array(secret)) == 0
        else { throw PaError.mismatch }
        return Data(nonce + encrypted).base64EncodedString()
    }

    static func unbox(_ encoded: String, peer: Data, secret: Data) throws -> Data {
        start()
        guard peer.count == 32, secret.count == 32, encoded.utf8.count <= 8 * 1024 * 1024 else {
            throw PaError.mismatch
        }
        let packet = try Wire.b64(encoded)
        guard packet.count > Wire.overhead else { throw PaError.mismatch }
        var plain = Data(count: packet.count - Wire.overhead)
        let status = plain.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
            packet.withUnsafeBytes { input -> Int32 in
                let first = input.bindMemory(to: UInt8.self).baseAddress!
                return crypto_box_open_easy(output.bindMemory(to: UInt8.self).baseAddress!, first.advanced(by: 24),
                                            UInt64(input.count - 24), first, Array(peer), Array(secret))
            }
        }
        guard status == 0 else { throw PaError.mismatch }
        return plain
    }
}

struct Identity: Codable {
    let publicKey: Data
    private let secret: Data
    let localKey: Data

    static func generate() throws -> Identity {
        Crypto.start()
        var publicKey = [UInt8](repeating: 0, count: 32)
        var secret = publicKey
        defer { sodium_memzero(&secret, 32) }
        guard crypto_box_keypair(&publicKey, &secret) == 0 else { throw PaError.mismatch }
        return Identity(publicKey: Data(publicKey), secret: Data(secret), localKey: Crypto.randomKey())
    }

    func validate() throws {
        Crypto.start()
        var check = [UInt8](repeating: 0, count: 32)
        guard localKey.count == 32, secret.count == 32,
              crypto_scalarmult_base(&check, Array(secret)) == 0, Data(check) == publicKey else {
            throw PaError.mismatch
        }
    }

    func proof(_ challenge: Challenge) throws -> String {
        try validate()
        _ = try Wire.checked(challenge.id)
        let packet = try Wire.b64(challenge.box, length: 80)
        var answer = [UInt8](repeating: 0, count: 32)
        defer { sodium_memzero(&answer, 32) }
        guard crypto_box_seal_open(&answer, Array(packet), 80, Array(publicKey), Array(secret)) == 0 else {
            throw PaError.invalid("登录挑战验证失败")
        }
        return Data(answer).base64EncodedString()
    }

    func seal<T: Encodable>(_ payload: T, peerKey: String) throws -> String {
        var plain = try JSONEncoder().encode(payload)
        defer { plain.resetBytes(in: 0..<plain.count) }
        return try Crypto.box(plain, peer: Wire.b64(peerKey, length: 32), secret: secret)
    }

    func open<T: Decodable>(_ kind: T.Type, packet: String, peerKey: String) throws -> T {
        var plain = try Crypto.unbox(packet, peer: Wire.b64(peerKey, length: 32), secret: secret)
        defer { plain.resetBytes(in: 0..<plain.count) }
        return try Wire.decode(kind, plain)
    }

    func read(_ message: Message, me: String, peer: Device) throws -> Payload {
        guard try message.peer(me) == peer.id, !message.retracted, message.history == nil else { throw PaError.mismatch }
        let body = try open(Payload.self, packet: message.body, peerKey: peer.public_key)
        try body.validate(message)
        return body
    }

    /// Backfill never serializes the decoded Payload again. Preserve unknown fields from newer clients.
    func archive(_ message: Message, me: Device, peer: Device, targets: [HistoryTarget],
                 local: ChatRow? = nil) throws -> [HistoryEntry] {
        guard message.history == nil, !message.retracted, me.active, peer.active,
              me.public_key == publicKey.base64EncodedString(), try message.peer(me.id) == peer.id,
              !targets.isEmpty, targets.count <= 2 else { throw PaError.mismatch }
        var raw: Data
        if message.body.isEmpty {
            guard message.delivery_expired == true, let local, let payload = local.body,
                  !local.projected, !local.message.retracted, local.imported != true,
                  local.id == message.id, local.message.seq == message.seq, message.seq > 0,
                  local.message.created_at == message.created_at, local.originalFrom == message.from,
                  local.originalTo == message.to, local.message.transfer_id == message.transfer_id
            else { throw PaError.mismatch }
            try payload.validate(message)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            raw = try encoder.encode(payload)
        } else {
            // A present but unreadable packet must never be papered over with a different local copy.
            raw = try Crypto.unbox(message.body, peer: Wire.b64(peer.public_key, length: 32), secret: secret)
        }
        defer { raw.resetBytes(in: 0..<raw.count) }
        try Wire.decode(Payload.self, raw).validate(message)
        return try targets.map { target in
            let owner = try Wire.checked(target.owner), keyID = try Wire.checked(target.key_id)
            guard owner == me.user_id || (message.from == me.id && owner == peer.user_id) else {
                throw PaError.mismatch
            }
            var wrapper = Data(#"{"v":1,"kind":"chat-history","owner":"\#(owner)","key_id":"\#(keyID)","author":"\#(try Wire.checked(me.id))","message":"#.utf8)
            wrapper.append(raw)
            wrapper.append(125)
            defer { wrapper.resetBytes(in: 0..<wrapper.count) }
            return HistoryEntry(id: message.id, owner: owner, key_id: keyID,
                                body: try Crypto.box(wrapper, peer: Wire.b64(target.public_key, length: 32), secret: secret))
        }
    }
}

/// Keep trust independent of a mutable nickname or a freshly downloaded device list.
struct Pins: Codable, Equatable {
    private struct Pin: Codable, Equatable { let user, key: String }
    private var known: [String: Pin] = [:]

    mutating func verify(_ device: Device) throws {
        try device.validate()
        let pin = Pin(user: device.user_id, key: device.public_key)
        guard known[device.id] == nil || known[device.id] == pin else {
            throw PaError.invalid("设备公钥或账号已更改，已阻止连接")
        }
        known[device.id] = pin
    }

    /// Historical grants can outlive the issuing device. A fresh response must not replace an earlier pin.
    func historicalPublicKey(_ id: String, owner: String, hint: String?, user: String?) throws -> String {
        _ = try Wire.checked(id)
        if let pin = known[id] {
            guard pin.user == owner, hint == nil || hint == pin.key, user == nil || user == owner
            else { throw PaError.mismatch }
            return pin.key
        }
        guard user == owner, let hint else { throw PaError.mismatch }
        _ = try Wire.b64(hint, length: 32)
        return hint
    }
}
