import Foundation

// Match PaCore's decimal units exactly, including odd default quotas. Never round
// through Double on a unit switch or when comparing a concurrent edit.
enum AllocationUnit: String, CaseIterable {
    case gb = "GB", mb = "MB"
    private var places: Int { self == .gb ? 9 : 6 }
    func format(_ bytes: Int) -> String {
        let digits = String(bytes)
        let padded = String(repeating:"0", count:max(0,places+1-digits.count)) + digits
        var tail = padded.suffix(places)
        while tail.last == "0" { tail.removeLast() }
        return String(padded.dropLast(places)) + (tail.isEmpty ? "" : "." + tail)
    }
    func parse(_ input: String) -> Int? {
        let value = input.trimmingCharacters(in:.whitespacesAndNewlines).replacingOccurrences(of:",",with:".")
        let parts = value.split(separator:".",omittingEmptySubsequences:false)
        guard value.utf8.count <= 28, (1...2).contains(parts.count),
              parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
        let fraction = parts.count == 2 ? String(parts[1]) : ""
        guard fraction.count <= places else { return nil }
        return Int(String(parts[0]) + fraction + String(repeating:"0",count:places-fraction.count))
    }
    static func exact(_ bytes: Int) -> String {
        if bytes < 1_000_000 { return "\(bytes) B" }
        let unit: Self = bytes < 1_000_000_000 ? .mb : .gb
        return unit.format(bytes) + " " + unit.rawValue
    }
}

struct MemberQuota: Decodable, Identifiable, Equatable {
    let id, username, role: String
    let used_bytes, reserved_bytes, default_bytes, quota_bytes: Int
    let chat_bytes, chat_quota_bytes: Int?
    let custom_quota: Bool
    var minimum: Int { used_bytes + reserved_bytes }
}

struct MemberPool: Decodable {
    let capacity_bytes, unassigned_bytes: Int
    let users: [MemberQuota]

    func validate(owner: User) throws {
        guard owner.role == "owner" else { throw PaError.noAccess }
        guard (1...(1<<50)).contains(capacity_bytes), (0...capacity_bytes).contains(unassigned_bytes)
        else { throw PaError.mismatch }
        var remaining = capacity_bytes - unassigned_bytes
        var seen = Set<String>()
        for member in users {
            guard Wire.validID(member.id), seen.insert(member.id).inserted, Wire.validName(member.username),
                  member.role == (member.id == owner.id ? "owner" : "member"),
                  member.id != owner.id || member.username == owner.username,
                  (0...remaining).contains(member.quota_bytes), (0...capacity_bytes).contains(member.default_bytes),
                  (0...member.quota_bytes).contains(member.used_bytes),
                  (0...(member.quota_bytes-member.used_bytes)).contains(member.reserved_bytes),
                  (0...member.used_bytes).contains(member.chat_bytes ?? 0),
                  (0...member.quota_bytes).contains(member.chat_quota_bytes ?? 0) else { throw PaError.mismatch }
            remaining -= member.quota_bytes
        }
        guard remaining == 0, seen.contains(owner.id) else { throw PaError.mismatch }
    }
    func range(_ member: MemberQuota) -> ClosedRange<Int> {
        member.minimum...(member.quota_bytes + unassigned_bytes)
    }
}

extension API {
    func memberCapacity(owner: User) async throws -> MemberPool {
        guard owner.role == "owner" else { throw PaError.noAccess }
        let pool: MemberPool = try await call("GET", "/admin/users")
        try pool.validate(owner:owner)
        return pool
    }

    func allocate(owner: User, pool: MemberPool, member: MemberQuota, bytes: Int, reset: Bool) async throws {
        try pool.validate(owner:owner)
        guard pool.users.contains(member), pool.range(member).contains(bytes),
              !reset || bytes == member.default_bytes else { throw PaError.mismatch }
        struct Update: Encodable { let quota_bytes, expected_quota_bytes: Int; let reset: Bool }
        try await action("/admin/users/\(member.id)/quota",
                         Update(quota_bytes:bytes, expected_quota_bytes:member.quota_bytes, reset:reset))
    }
}
