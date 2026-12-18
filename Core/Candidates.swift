import Foundation

struct ICE: Codable, Equatable, Sendable {
    let candidate: String
    let sdpMid: String?
    let sdpMLineIndex: Int
    func validate() throws {
        guard (0...1).contains(sdpMLineIndex), candidate.hasPrefix("candidate:"),
              candidate.utf8.count <= 2048, candidate.utf8.allSatisfy({ (32...126).contains($0) })
        else { throw PaError.mismatch }
        if let mid = sdpMid {
            guard (1...64).contains(mid.utf8.count), mid.utf8.allSatisfy({ (33...126).contains($0) })
            else { throw PaError.mismatch }
        }
        let words = candidate.split(separator:" ")
        guard words.count >= 8, words[6] == "typ", words[1] == "1",
              ["udp","tcp"].contains(words[2].lowercased()), Int(words[3]) != nil,
              let port = Int(words[5]), (1...65535).contains(port) else { throw PaError.mismatch }
    }
}

struct ICEBatch: Sendable {
    let values: [ICE]
    let complete: Bool
    func validate() throws {
        guard values.count <= 16, complete || !values.isEmpty else { throw PaError.mismatch }
        try values.forEach { try $0.validate() }
    }
}

struct ICEQueue: Sendable {
    private(set) var count = 0
    private(set) var closed = false
    private var pending: [ICE] = []
    mutating func accept(_ batch: ICEBatch) throws {
        try batch.validate()
        guard !closed, count + batch.values.count <= 64 else { throw PaError.mismatch }
        count += batch.values.count
        pending += batch.values
        closed = batch.complete
    }
    mutating func take() -> [ICE] {
        defer { pending.removeAll(keepingCapacity:true) }
        return pending
    }
}
