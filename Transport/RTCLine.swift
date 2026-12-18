import Foundation
import WebRTC

enum Channel: String, Sendable {
    case archive = "pacore-files-v1"
    case control = "padesk-control-v1"
    case pointer = "padesk-pointer-v1"
    case screen = "padesk-screen-v1"
}

struct ChannelFrame: Sendable {
    let channel: Channel
    let data: Data
    let binary: Bool
}

/// A single offer, no audio or local capture tracks. Trickle and receive-only H.264 are opt-in.
/// Delegates only hand packets to a bounded queue and never perform disk I/O or decode an image.
final class RTCLine: NSObject, @unchecked Sendable {
    static let factory: RTCPeerConnectionFactory = {
        RTCSetMinDebugLogLevel(.none)
        precondition(RTCInitializeSSL())
        return RTCPeerConnectionFactory()
    }()
    static func constraints() -> RTCMediaConstraints {
        RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
    }
    static var supportsVideo: Bool { PaSupportsH264(factory) }
    private let video: RTCRtpTransceiver?
    var videoTrack: RTCVideoTrack? { video?.receiver.track as? RTCVideoTrack }
    private let connection: RTCPeerConnection
    private let channels: [Channel: RTCDataChannel]
    private let input: AsyncThrowingStream<ChannelFrame, Error>.Continuation
    let frames: AsyncThrowingStream<ChannelFrame, Error>
    private let gate = NSLock()
    private var terminated = false
    private var disposed = false
    private var gathered: [ICE] = []
    private var gatheredCount = 0
    private var gatheringComplete = false
    private var remoteICE = ICEQueue()
    private var remoteReady = false

    init(remote: Bool, h264: Bool = false) throws {
        let config = RTCConfiguration()
        config.iceServers = [RTCIceServer(urlStrings: ["stun:stun.cloudflare.com:3478"])]
        config.sdpSemantics = .unifiedPlan
        config.bundlePolicy = .maxBundle
        config.tcpCandidatePolicy = .disabled
        guard let pc = Self.factory.peerConnection(with: config, constraints: Self.constraints(), delegate: nil)
        else { throw PaError.disconnected }
        connection = pc
        if remote && h264 {
            guard let receiver = PaAddVideoReceiver(Self.factory,pc) else {
                pc.close()
                throw PaError.invalid("当前设备不支持此视频格式")
            }
            video = receiver
        } else { video = nil }
        let labels: [Channel] = remote ? [.control, .pointer, .screen] : [.archive]
        var result: [Channel: RTCDataChannel] = [:]
        for label in labels {
            let options = RTCDataChannelConfiguration()
            options.isOrdered = label == .archive || label == .control
            if label == .pointer { options.maxRetransmits = 0 }
            if label == .screen { options.maxRetransmits = 1 }
            guard let channel = pc.dataChannel(forLabel: label.rawValue, configuration: options) else {
                pc.close()
                throw PaError.disconnected
            }
            result[label] = channel
        }
        channels = result
        let stream = AsyncThrowingStream<ChannelFrame, Error>.makeStream(bufferingPolicy: .bufferingOldest(remote ? 160 : 320))
        input = stream.continuation
        frames = stream.stream
        super.init()
        pc.delegate = self
        for channel in channels.values { channel.delegate = self }
    }

    var isStopped: Bool {
        gate.lock()
        defer { gate.unlock() }
        return terminated
    }
    var isOpen: Bool { !isStopped && channels.values.allSatisfy { $0.readyState == .open } }
    private func fail() {
        gate.lock()
        terminated = true
        gate.unlock()
        input.finish(throwing: PaError.disconnected)
    }
    func close() {
        gate.lock()
        guard !disposed else { gate.unlock(); return }
        disposed = true
        terminated = true
        gate.unlock()
        input.finish()
        connection.delegate = nil
        for channel in channels.values { channel.close() }
        connection.close()
    }
    deinit { close() }

    func offer(trickle: Bool = false) async throws -> String {
        let description: RTCSessionDescription = try await withCheckedThrowingContinuation { continuation in
            connection.offer(for: Self.constraints()) { description, error in
                guard error == nil, let description else {
                    continuation.resume(throwing: PaError.disconnected)
                    return
                }
                continuation.resume(returning: description)
            }
        }
        guard !isStopped else { throw PaError.disconnected }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.setLocalDescription(description) { error in
                if error == nil { continuation.resume() } else { continuation.resume(throwing: PaError.disconnected) }
            }
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while !trickle && connection.iceGatheringState != .complete {
            guard !isStopped else { throw PaError.disconnected }
            guard ContinuousClock.now < deadline else { throw PaError.timedOut }
            try await Task.sleep(for: .milliseconds(40))
        }
        try Task.checkCancellation()
        guard !isStopped, let sdp = connection.localDescription?.sdp, !sdp.isEmpty, sdp.utf8.count <= 65_536
        else { throw PaError.mismatch }
        return sdp
    }

    func connect(_ answer: String) async throws {
        guard !isStopped, answer.utf8.count <= 65_536, answer.hasPrefix("v=0"), !answer.contains("\0")
        else { throw PaError.mismatch }
        let media = answer.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("m=") }
        guard media.filter({ $0.hasPrefix("m=application ") }).count == 1,
              media.filter({ $0.hasPrefix("m=video ") }).count == (video == nil ? 0 : 1),
              media.count == (video == nil ? 1 : 2) else { throw PaError.mismatch }
        if video != nil {
            guard answer.contains("a=sendonly"), answer.uppercased().contains("H264/90000") else { throw PaError.mismatch }
        }
        let description = RTCSessionDescription(type: .answer, sdp: answer)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.setRemoteDescription(description) { error in
                if error == nil { continuation.resume() } else { continuation.resume(throwing: PaError.disconnected) }
            }
        }
        applyQueuedICE()
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while !isOpen {
            guard !isStopped else { throw PaError.disconnected }
            guard ContinuousClock.now < deadline else { throw PaError.timedOut }
            try await Task.sleep(for: .milliseconds(40))
        }
        try Task.checkCancellation()
    }

    private func batch() -> ICEBatch? {
        gate.lock()
        defer { gate.unlock() }
        guard !gathered.isEmpty || gatheringComplete else { return nil }
        let values = Array(gathered.prefix(16))
        gathered.removeFirst(values.count)
        return ICEBatch(values:values,complete:gatheringComplete && gathered.isEmpty)
    }

    func sendCandidates(_ send: (ICEBatch) async throws -> Void) async throws {
        let deadline = ContinuousClock.now.advanced(by:.seconds(20))
        while !isStopped && ContinuousClock.now < deadline {
            try await Task.sleep(for:.milliseconds(50))
            guard let pending = batch() else { continue }
            try await send(pending)
            if pending.complete { return }
        }
    }

    func receiveICE(_ batch: ICEBatch) throws {
        gate.lock()
        do { try remoteICE.accept(batch) }
        catch { gate.unlock(); throw error }
        let candidates = remoteReady ? remoteICE.take() : []
        gate.unlock()
        add(candidates)
    }
    private func applyQueuedICE() {
        gate.lock()
        remoteReady = true
        let pending = remoteICE.take()
        gate.unlock()
        add(pending)
    }
    private func add(_ values: [ICE]) {
        for value in values where !isStopped {
            let candidate = RTCIceCandidate(sdp:value.candidate, sdpMLineIndex:Int32(value.sdpMLineIndex),
                                            sdpMid:value.sdpMid)
            connection.add(candidate) { _ in }
        }
    }

    func send(_ data: Data, on label: Channel, binary: Bool = false) throws {
        guard let channel = channels[label], !isStopped, channel.readyState == .open,
              !data.isEmpty, data.count <= Wire.frame else { throw PaError.disconnected }
        if label == .pointer && channel.bufferedAmount > 4096 { return } // Stale moves are disposable.
        guard channel.bufferedAmount <= 512 * 1024,
              channel.sendData(RTCDataBuffer(data: data, isBinary: binary)) else { throw PaError.disconnected }
    }

    func sendPacket(_ data: Data) async throws {
        guard let channel = channels[.archive] else { throw PaError.mismatch }
        let deadline = ContinuousClock.now.advanced(by: .seconds(90))
        for offset in stride(from: 0, to: data.count, by: Wire.frame) {
            try Task.checkCancellation()
            while channel.bufferedAmount > 512 * 1024 - UInt64(Wire.frame) {
                guard isOpen else { throw PaError.disconnected }
                guard ContinuousClock.now < deadline else { throw PaError.timedOut }
                try await Task.sleep(for: .milliseconds(4))
            }
            try send(data.dropFirst(offset).prefix(Wire.frame), on: .archive, binary: true)
        }
    }
}

extension RTCLine: RTCPeerConnectionDelegate, RTCDataChannelDelegate {
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {
        if stateChanged == .closed { fail() }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {
        if video == nil || !stream.audioTracks.isEmpty || stream.videoTracks.count > 1 { fail() }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        if [.disconnected, .failed, .closed].contains(newState) { fail() }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {
        if newState == .complete {
            gate.lock()
            gatheringComplete = true
            gate.unlock()
        }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        let info = ICE(candidate:candidate.sdp, sdpMid:candidate.sdpMid,
                       sdpMLineIndex:Int(candidate.sdpMLineIndex))
        do { try info.validate() } catch { return }
        gate.lock()
        if !gatheringComplete && gatheredCount < 64 {
            gathered.append(info)
            gatheredCount += 1
        }
        gate.unlock()
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) { fail() }
    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        if dataChannel.readyState == .closing || dataChannel.readyState == .closed { fail() }
    }
    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        guard let label = Channel(rawValue: dataChannel.label), channels[label] === dataChannel,
              !buffer.data.isEmpty, buffer.data.count <= Wire.frame else { fail(); return }
        let frame = ChannelFrame(channel: label, data: buffer.data, binary: buffer.isBinary)
        if case .dropped = input.yield(frame) { fail() }
    }
}
