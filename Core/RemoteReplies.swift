import Foundation

/// A second, read-only cursor during ICE negotiation. Start immediately AFTER
/// the verified approval. Never acknowledge, consume or advance the chat feed.
struct RemoteReplies {
    private(set) var cursor: Int
    let host: String
    let viewer: String

    mutating func take(_ page: Events) throws -> [Event] {
        var next = cursor
        var replies: [Event] = []
        guard page.events.count <= 50 else { throw PaError.mismatch }
        for event in page.events {
            guard event.seq > next else { throw PaError.mismatch }
            next = event.seq
            // Non-inline events stay on the ordinary feed. Do not overtake
            // a missing signal with a later end-of-candidates marker.
            guard event.type == "signal", event.peer == host else { continue }
            guard let box = event.signal else { throw PaError.mismatch }
            guard box.kind == "remote" else { continue }
            guard box.id == event.id, Wire.validID(event.id), box.from == host, box.to == viewer
            else { throw PaError.mismatch }
            replies.append(event)
        }
        guard page.cursor == next else { throw PaError.mismatch }
        cursor = next
        return replies
    }
}

/// Only the category leaves this device. 701 is per server URL and says
/// nothing about the other TURN transports or why that endpoint failed.
enum RemoteICEReport {
    static func endpoint(_ url: String) -> String {
        // libwebrtc may replace the host with a resolved address.
        let endpoint = url.lowercased().split(separator:"?").first ?? ""
        if endpoint.hasPrefix("turns:") {
            if endpoint.hasSuffix(":443") { return "tls443" }
            if endpoint.hasSuffix(":5349") { return "tls5349" }
        } else if endpoint.hasPrefix("turn:") {
            if endpoint.hasSuffix(":443") { return "udp443" }
            if endpoint.hasSuffix(":3478") { return "udp3478" }
        }
        return "unknown"
    }

    static func failure(url: String, code: Int, relay: Bool) -> String {
        guard relay else { return "remote_stun_failed" }
        switch code {
        case 701:
            if url.hasPrefix("turns:") { return "remote_turn_tls_unreachable" }
            if url.hasPrefix("turn:") { return "remote_turn_udp_unreachable" }
        case 401, 403, 438, 441: return "remote_turn_rejected"
        case 486, 508: return "remote_turn_capacity"
        default: break
        }
        return "remote_turn_error"
    }
}
