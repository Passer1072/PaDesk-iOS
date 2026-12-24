import Foundation

/// The keychain item doubles as the login preference. Earlier tickets have no
/// automatic flag and used automatic login. No password or cross-origin fallback.
struct TicketSession: Codable {
    let origin, name, token, device: String
    var label: String?
    var automatic: Bool?
    var autoLogin: Bool { automatic ?? true }

    func validate(on server: PaCoreOrigin) throws {
        guard origin == server.address, Wire.validName(name), Wire.validID(device), Wire.isDigest(token)
        else { throw PaError.mismatch }
    }
    func matches(_ account: String, on server: PaCoreOrigin) -> Bool {
        origin == server.address && name == account.trimmingCharacters(in:.whitespacesAndNewlines).lowercased()
    }
}
