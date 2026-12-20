import Foundation

func testRemoteRelay() throws {
    let jpeg = Data([255,216]) + Data(repeating: 3, count: 18_000) + Data([255,217])
    func piece(_ number: UInt8, _ index: Int) -> Data {
        var data = Data([80,68,74,49, 0,0,0,number, 0,0,0,0, 0,2, 0,1, 0,UInt8(index), 0,2, 0,0,70,84])
        data.append(jpeg.dropFirst(index * FrameAssembler.fragment).prefix(FrameAssembler.fragment))
        return data
    }

    // A cellular delay can exceed the direct-path freshness window.
    var direct = FrameAssembler()
    try expect(direct.ingest(piece(1,0), now: 0) == nil)
    try expect(direct.ingest(piece(1,1), now: 801) == nil)
    var relay = FrameAssembler()
    try expect(relay.ingest(piece(1,1), now: 0, relayRTT: 100) == nil)
    try expect(relay.ingest(piece(1,1), now: 500, relayRTT: 100) == nil)
    try expect(relay.ingest(piece(1,0), now: 1_500, relayRTT: 100)?.jpeg == jpeg)
    try expect(relay.ingest(piece(1,0), now: 1_510, relayRTT: 100) == nil)
    try expect(relay.assembledCount == 1 && relay.incompleteIfStopped == 0)
    try expect(relay.ingest(piece(2,0), now: 2_000, relayRTT: 3_159) == nil)
    try expect(relay.ingest(piece(2,1), now: 6_500, relayRTT: 50)?.number == 2)
    try expect(relay.ingest(piece(3,0), now: 7_000, relayRTT: 0) == nil)
    try expect(relay.ingest(piece(3,0), now: 11_000, relayRTT: 3_159) == nil)
    try expect(relay.ingest(piece(3,1), now: 11_501, relayRTT: 3_159) == nil)
    try expect(relay.ingest(piece(3,0), now: 11_502, relayRTT: 3_159) == nil)
    try expect(relay.assembledCount == 2 && relay.incompleteIfStopped == 1)

    // Two pending frames at most. A newer complete frame always wins.
    var gaps = FrameAssembler()
    try expect(gaps.ingest(piece(1,0), now: 0, relayRTT: 0) == nil)
    try expect(gaps.ingest(piece(2,0), now: 1, relayRTT: 0) == nil)
    try expect(gaps.ingest(piece(3,0), now: 2, relayRTT: 0) == nil)
    try expect(gaps.ingest(piece(1,1), now: 3, relayRTT: 0) == nil)
    try expect(gaps.ingest(piece(3,1), now: 4, relayRTT: 0)?.number == 3)
    try expect(gaps.ingest(piece(2,1), now: 5, relayRTT: 0) == nil)
    try expect(gaps.assembledCount == 1 && gaps.incompleteIfStopped == 2)

    var stats = RemoteRelayCounters()
    let empty = stats.events(now: 40_000, lastHeartbeat: 38_281)
    try expect(empty.count == 9 && empty.allSatisfy { $0.0.hasSuffix("_count") && $0.1 == 0 })
    stats.pingTx = 6
    stats.pongRx = 1
    stats.piece(at: 42_931, assembled: 1, partials: 0)
    stats.display(at: 42_942)
    stats.ackSent = 1
    stats.piece(at: 49_000, assembled: 2, partials: 1)
    stats.decodeFailures = 1
    let events = Dictionary(uniqueKeysWithValues: stats.events(now: 53_278, lastHeartbeat: 41_440))
    try expect(events.count == 12 && events.keys.allSatisfy { DiagnosticEvent.allowed.contains($0) })
    try expect(events["remote_heartbeat_age_ms"] == 11_838 && RemoteHeartbeat.timeout == 10_000)
    try expect(events["remote_piece_age_ms"] == 4_278 && events["remote_display_age_ms"] == 10_336)
    try expect(events["remote_ping_tx_count"] == 6 && events["remote_pong_rx_count"] == 1)
    try expect(events["remote_piece_count"] == 2 && events["remote_assembled_count"] == 2)
    try expect(events["remote_partial_drop_count"] == 1 && events["remote_decode_fail_count"] == 1)
    try expect(events["remote_display_count"] == 1 && events["remote_frame_ack_count"] == 1)
    print("PASS TURN bounded fragment assembly and isolated heartbeat, display and ACK diagnostics")
}
