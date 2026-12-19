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

/// The bridge accepts one follow-up per authenticated session. Wait for the
/// channel to open, observing failures from both jobs, then cancel unused work.
enum BridgeICE {
    enum Stage: Sendable { case offer, ice, iceFailed }
    private struct Offer: Encodable {
        let type = "offer", trickle = true
        let sdp: String
    }
    private struct Answer: Decodable { let type,sid,sdp: String }
    private struct Finish: Encodable {
        let type = "ice"
        let sid,sdp: String
    }
    private struct Candidates: Decodable {
        let type,sid: String
        let complete: Bool
        let candidates: [ICE]
    }

    static func connect(_ api: API, sdp: String,
                        open: @escaping @Sendable (String) async throws -> Void,
                        gather: @escaping @Sendable () async throws -> String?,
                        accept: @escaping @Sendable (ICEBatch) throws -> Void,
                        progress: @escaping @Sendable (Stage) async -> Void) async throws {
        await progress(.offer)
        let reply: Answer = try await api.post("/rtc/offer",Offer(sdp:sdp))
        guard reply.type == "answer", Wire.isDigest(reply.sid) else { throw PaError.mismatch }
        try await withThrowingTaskGroup(of: Bool.self) { group in
            defer { group.cancelAll() }
            group.addTask {
                try await open(reply.sdp)
                return true
            }
            group.addTask {
                do {
                    guard let full = try await gather() else { return false }
                    try Task.checkCancellation()
                    guard !full.isEmpty, full.utf8.count <= 65_536 else { throw PaError.mismatch }
                    await progress(.ice)
                    let extra: Candidates = try await api.post("/rtc/offer",Finish(sid:reply.sid,sdp:full))
                    guard extra.type == "ice", extra.sid == reply.sid, extra.complete,
                          extra.candidates.count <= 64 else { throw PaError.mismatch }
                    for item in extra.candidates {
                        try item.validate()
                        guard item.sdpMLineIndex == 0 else { throw PaError.mismatch }
                    }
                    for start in stride(from:0,to:extra.candidates.count,by:16) {
                        let items = Array(extra.candidates.dropFirst(start).prefix(16))
                        try accept(ICEBatch(values:items,complete:start + items.count == extra.candidates.count))
                    }
                    return false
                } catch {
                    if !Task.isCancelled { await progress(.iceFailed) }
                    throw error
                }
            }
            while let opened = try await group.next() {
                if opened { return }
            }
            throw PaError.disconnected
        }
        try Task.checkCancellation()
    }
}
