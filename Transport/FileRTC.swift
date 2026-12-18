import Foundation
import WebRTC

/// Dedicated one-channel peer with no capture tracks or remote input. The
/// caller has already checked consent before constructing this object.
final class FileRTC: NSObject, FileTransport, @unchecked Sendable {
    private let pc: RTCPeerConnection
    private let requester: Bool
    private let history: Bool
    private let input: AsyncThrowingStream<FileFrame, Error>.Continuation
    let frames: AsyncThrowingStream<FileFrame, Error>
    private let gate = NSLock()
    private var channel: RTCDataChannel?
    private var terminated = false
    private var disposed = false
    private var gathered: [ICE] = []
    private var count = 0
    private var complete = false
    private var sentEnd = false

    init(requester: Bool, history: Bool = false) throws {
        self.requester = requester
        self.history = history
        let config = RTCConfiguration()
        config.iceServers = [RTCIceServer(urlStrings:["stun:stun.cloudflare.com:3478"])]
        config.sdpSemantics = .unifiedPlan
        config.bundlePolicy = .maxBundle
        config.tcpCandidatePolicy = .disabled
        guard let connection = RTCLine.factory.peerConnection(with:config,constraints:RTCLine.constraints(),delegate:nil)
        else { throw PaError.disconnected }
        pc = connection
        if requester {
            let options = RTCDataChannelConfiguration()
            options.isOrdered = true
            options.isNegotiated = false
            guard let dc = connection.dataChannel(forLabel:history ? DirectHistory.label : FileWire.label,
                                                   configuration:options) else {
                connection.close()
                throw PaError.disconnected
            }
            channel = dc
        }
        // 257 frames cover the largest encrypted block. An uploader only
        // accepts tiny read headers. Never accumulate a second full block.
        let stream = AsyncThrowingStream<FileFrame,Error>.makeStream(
            bufferingPolicy:.bufferingOldest(requester ? (history ? 1068 : 260) : 2))
        frames = stream.stream
        input = stream.continuation
        super.init()
        connection.delegate = self
        channel?.delegate = self
    }

    private func locked<T>(_ action: () -> T) -> T {
        gate.lock()
        defer { gate.unlock() }
        return action()
    }

    private var current: RTCDataChannel? { locked { terminated ? nil : channel } }
    var open: Bool { current?.readyState == .open }
    var failed: Bool { locked { terminated } }
    private func verify() throws {
        try Task.checkCancellation()
        if locked({ terminated }) { throw PaError.disconnected }
    }

    func offer() async throws -> String { try await local(offer:true) }
    func answer(_ offer: String) async throws -> String {
        guard !requester else { throw PaError.mismatch }
        try await remote(RTCSessionDescription(type:.offer,sdp:offer))
        return try await local(offer:false)
    }
    func accept(_ answer: String) async throws {
        guard requester else { throw PaError.mismatch }
        try await remote(RTCSessionDescription(type:.answer,sdp:answer))
    }

    private func local(offer: Bool) async throws -> String {
        try verify()
        guard offer == requester else { throw PaError.mismatch }
        let description: RTCSessionDescription = try await withCheckedThrowingContinuation { continuation in
            let done: (RTCSessionDescription?,Error?) -> Void = { value,error in
                guard error == nil, let value else {
                    continuation.resume(throwing:PaError.disconnected)
                    return
                }
                continuation.resume(returning:value)
            }
            if offer { pc.offer(for:RTCLine.constraints()) { done($0,$1) } }
            else { pc.answer(for:RTCLine.constraints()) { done($0,$1) } }
        }
        try verify()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void,Error>) in
            pc.setLocalDescription(description) { error in
                if error == nil { continuation.resume() }
                else { continuation.resume(throwing:PaError.disconnected) }
            }
        }
        try verify()
        return description.sdp
    }

    private func remote(_ description: RTCSessionDescription) async throws {
        try verify()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void,Error>) in
            pc.setRemoteDescription(description) { error in
                if error == nil { continuation.resume() }
                else { continuation.resume(throwing:PaError.disconnected) }
            }
        }
        try verify()
    }

    func nextCandidates() -> ICEBatch? {
        locked {
            guard !terminated, !sentEnd, !gathered.isEmpty || complete else { return nil }
            let values = Array(gathered.prefix(16))
            gathered.removeFirst(values.count)
            sentEnd = complete && gathered.isEmpty
            return ICEBatch(values:values,complete:sentEnd)
        }
    }
    func add(_ candidate: ICE) {
        guard FileWire.safe(candidate), !locked({ terminated }) else { return }
        let value = RTCIceCandidate(sdp:candidate.candidate,sdpMLineIndex:0,sdpMid:candidate.sdpMid)
        pc.add(value) { _ in }
    }

    func send(_ frame: FileFrame) async throws {
        guard let dc = current, dc.readyState == .open,
              !frame.data.isEmpty, frame.data.count <= Wire.frame else { throw PaError.disconnected }
        while dc.bufferedAmount > 384 * 1024 - UInt64(frame.data.count) {
            try verify()
            try await Task.sleep(for:.milliseconds(4))
        }
        try verify()
        guard dc.sendData(RTCDataBuffer(data:frame.data,isBinary:frame.binary)) else { throw PaError.disconnected }
    }

    private func fail() {
        locked { terminated = true }
        input.finish(throwing:PaError.disconnected)
    }
    func close() {
        gate.lock()
        guard !disposed else { gate.unlock(); return }
        disposed = true
        terminated = true
        let dc = channel
        channel = nil
        gate.unlock()
        input.finish()
        pc.delegate = nil
        dc?.delegate = nil
        dc?.close()
        pc.close()
    }
    deinit { close() }
}

extension FileRTC: RTCPeerConnectionDelegate, RTCDataChannelDelegate {
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {
        if stateChanged == .closed { fail() }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) { fail() }
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        if [.disconnected,.closed,.failed].contains(newState) { fail() }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {
        if newState == .complete { locked { complete = true } }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        let info = ICE(candidate:candidate.sdp,sdpMid:candidate.sdpMid,
                       sdpMLineIndex:Int(candidate.sdpMLineIndex))
        guard FileWire.safe(info) else { return }
        locked {
            if !terminated && !complete && count < 64 {
                gathered.append(info)
                count += 1
            }
        }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {
        // M159 RTCDataChannel.mm returns -1 in UInt16 getters for unset limits.
        guard !requester, dataChannel.label == (history ? DirectHistory.label : FileWire.label), dataChannel.isOrdered,
              !dataChannel.isNegotiated, dataChannel.maxPacketLifeTime == UInt16.max,
              dataChannel.maxRetransmits == UInt16.max else { return fail() }
        let accepted: Bool = locked {
            guard !terminated, channel == nil else { return false }
            channel = dataChannel
            return true
        }
        guard accepted else { return fail() }
        dataChannel.delegate = self
    }
    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        if dataChannel.readyState == .closing || dataChannel.readyState == .closed { fail() }
    }
    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        guard dataChannel === current, !buffer.data.isEmpty, buffer.data.count <= Wire.frame,
              requester || (history ? (buffer.isBinary && buffer.data.count <= 4096)
                                    : (!buffer.isBinary && buffer.data.count <= 80)) else { return fail() }
        if case .dropped = input.yield(FileFrame(data:buffer.data,binary:buffer.isBinary)) { fail() }
    }
}
