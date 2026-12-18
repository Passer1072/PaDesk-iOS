import Foundation
import ImageIO
import Observation
import UniformTypeIdentifiers
import WebRTC

private func monotonicMS() -> Int { Int(DispatchTime.now().uptimeNanoseconds / 1_000_000) }

private enum JPEG {
    static func decode(_ frame: RemoteFrame) -> CGImage? {
        let attrs = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let src = CGImageSourceCreateWithData(frame.jpeg as CFData, attrs),
              CGImageSourceGetCount(src) == 1, let uti = CGImageSourceGetType(src),
              (uti as String) == UTType.jpeg.identifier,
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, attrs) as? [CFString:Any],
              (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue == frame.width,
              (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue == frame.height else { return nil }
        let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard let image = CGImageSourceCreateImageAtIndex(src, 0, options),
              image.width == frame.width, image.height == frame.height else { return nil }
        return image
    }
}

@Observable @MainActor
final class Viewer: Identifiable {
    enum Stage { case requesting, connecting, active, ended }
    nonisolated let id = Wire.id()
    let peer: Device
    @ObservationIgnored private let desk: Desk
    @ObservationIgnored private var handshake: RemoteHandshake
    @ObservationIgnored private var line: RTCLine?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var negotiation: Task<Void, Never>?
    @ObservationIgnored private var reader: Task<Void, Never>?
    @ObservationIgnored private var sessionGuard: Task<Void, Never>?
    @ObservationIgnored private var trickle: Task<Void, Never>?
    @ObservationIgnored private var track: RTCVideoTrack?
    @ObservationIgnored private var lastVideo = 0
    @ObservationIgnored private var sampleCount: UInt = 0
    @ObservationIgnored private var deadline = monotonicMS() + 45_000
    @ObservationIgnored private var lastReceived = 0
    @ObservationIgnored private var lastPing = 0
    @ObservationIgnored private var lastStats = 0
    @ObservationIgnored private var frames = 0
    @ObservationIgnored private var number = 0
    private(set) var stage: Stage = .requesting
    private(set) var seconds = 45
    private(set) var image: CGImage?
    private(set) var video: PaRTPDisplay?
    private(set) var dimensions = CGSize.zero
    private(set) var granted = false
    private(set) var focused = false
    private(set) var reason = ""
    private(set) var fps = 0
    private(set) var rtt = 0
    var profileWidth = 1280
    var profileFPS = 12
    var quality = 62

    init(desk: Desk, peer: Device, control: Bool) throws {
        guard desk.online, desk.peers[peer.id]?.public_key == peer.public_key,
              desk.peers[peer.id]?.active == true else { throw PaError.mismatch }
        self.desk = desk
        self.peer = peer
        handshake = try RemoteHandshake(me: desk.me, peer: peer, control: control,video:RTCLine.supportsVideo)
    }

    func start() {
        guard timer == nil, stage == .requesting else { return }
        negotiation = Task { [weak self] in
            guard let self else { return }
            do {
                try await send(handshake.request())
            } catch {
                if !Task.isCancelled { stop(friendly(error), notify: false) }
            }
        }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, stage != .ended else { return }
                tick()
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
        }
        sessionGuard = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                guard let self, stage != .ended else { return }
                do {
                    let account = try await desk.api.me()
                    try account.validate(name: desk.user.username, identity: desk.identity, prior: desk.me)
                    guard account.device.active else { throw PaError.mismatch }
                } catch {
                    if !Task.isCancelled { stop("已失去授权") }
                    return
                }
            }
        }
    }

    func check(_ peers: [String:Device]) {
        guard let device = peers[peer.id], device.public_key == peer.public_key,
              device.canHost(for: desk.me) else { stop("主机离线或授权已失效"); return }
    }

    private func send(_ signal: RemoteSignal) async throws {
        let encrypted = try desk.identity.seal(signal, peerKey: peer.public_key)
        try await desk.api.sendSignal(id: signal.id, peer: peer.id, encrypted: encrypted)
    }

    func receive(_ event: Event) async {
        guard stage != .ended, event.peer == peer.id, event.type == "signal" else { return }
        do {
            let envelope: SessionSignal
            if let inline = event.signal { envelope = inline }
            else { envelope = try await desk.api.signal(event.id) }
            guard let signal = try handshake.receive(envelope, event: event, identity: desk.identity) else { return }
            switch signal.t {
            case "accept":
                granted = handshake.granted
                stage = .connecting
                deadline = monotonicMS() + 45_000
                // No SDP, STUN or network candidates before explicit Windows consent.
                negotiation = Task { [weak self] in
                    guard let self else { return }
                    do {
                        let link = try RTCLine(remote:true,h264:handshake.video)
                        line = link
                        let sdp = try await link.offer(trickle:handshake.trickle)
                        try await send(handshake.offer(sdp))
                        if handshake.trickle { startTrickle(link) }
                    } catch { if !Task.isCancelled { stop(friendly(error)) } }
                }
            case "answer":
                guard let sdp = signal.sdp, let link = line else { throw PaError.mismatch }
                negotiation = Task { [weak self] in
                    guard let self else { return }
                    do {
                        try await link.connect(sdp)
                        try handshake.activate()
                        stage = .active
                        lastStats = monotonicMS()
                        lastReceived = lastStats
                        if handshake.video { attachVideo(link) }
                        listen(link)
                    } catch { if !Task.isCancelled { stop(friendly(error)) } }
                }
            case "ice":
                if let values = signal.candidates, let complete = signal.complete {
                    try line?.receiveICE(ICEBatch(values:values,complete:complete))
                }
            case "reject": stop("主机已拒绝", notify: false)
            case "end": stop("主机已结束共享", notify: false)
            default: break
            }
        } catch { if !Task.isCancelled { stop(friendly(error)) } }
    }

    private func startTrickle(_ link: RTCLine) {
        trickle = Task { [weak self] in
            do {
                try await link.sendCandidates { [weak self] candidates in
                    guard let self else { return }
                    try await self.send(self.handshake.ice(candidates))
                }
            } catch { if !Task.isCancelled { self?.stop(friendly(error)) } }
        }
    }
    private func attachVideo(_ link: RTCLine) {
        guard let source = link.videoTrack else { fallback(notify:true); return }
        let layer = PaRTPDisplay(frame:.zero)
        track = source
        video = layer
        lastVideo = monotonicMS()
        profileWidth = 1920
        profileFPS = 30
        quality = 70
        PaAttachRenderer(source,layer)
    }
    private func detachVideo() {
        if let video, let track { PaDetachRenderer(track,video) }
        video = nil
        track = nil
        dimensions = .zero
    }
    func fallback(notify: Bool) {
        guard stage == .active else { return }
        releaseFocus()
        detachVideo()
        if notify { command(["t":"fallback","format":"jpeg-v1"]) }
        profileWidth = 1280
        profileFPS = 12
        quality = 62
    }

    private func listen(_ link: RTCLine) {
        reader = Task.detached(priority: .userInitiated) { [weak self] in
            var assembler = FrameAssembler()
            do {
                for try await frame in link.frames {
                    try Task.checkCancellation()
                    switch frame.channel {
                    case .screen:
                        guard frame.binary else { throw PaError.mismatch }
                        if let packet = assembler.ingest(frame.data, now: monotonicMS()),
                           let image = JPEG.decode(packet) {
                            await self?.display(image, number: packet.number)
                        }
                    case .control:
                        guard !frame.binary, frame.data.count <= 4096 else { throw PaError.mismatch }
                        try await self?.control(frame.data)
                    default: throw PaError.mismatch
                    }
                }
            } catch { /* stop below; no frame contents are logged */ }
            if !Task.isCancelled { await self?.stop("连接已断开") }
        }
    }

    private func display(_ value: CGImage, number: Int) {
        guard stage == .active, video == nil else { return }
        image = value
        dimensions = CGSize(width:value.width,height:value.height)
        frames += 1
        command(["t":"frame", "n":number])
    }
    private func control(_ packet: Data) throws {
        struct Control: Decodable { let t: String; let n: Int?; let format: String? }
        let event = try Wire.decode(Control.self, packet)
        switch event.t {
        case "ping":
            guard let n = event.n else { throw PaError.mismatch }
            lastReceived = monotonicMS()
            command(["t":"pong", "n":n])
        case "pong":
            guard let n = event.n, n == lastPing else { return }
            lastReceived = monotonicMS()
            rtt = max(1, lastReceived - n)
        case "end": stop("主机已停止共享", notify: false)
        case "fallback": if event.format == "jpeg-v1" && video != nil { fallback(notify:false) }
        default: break
        }
    }
    private func tick() {
        let now = monotonicMS()
        if stage == .active {
            guard now - lastReceived <= 10_000, line?.isOpen == true else { stop("连接已中断"); return }
            if now - lastPing >= 2_000 {
                lastPing = now
                command(["t":"ping", "n":now])
            }
            if let video {
                let samples = video.decodedFrames
                if samples > sampleCount {
                    frames += Int(samples - sampleCount)
                    sampleCount = samples
                    lastVideo = now
                    if video.videoSize != dimensions { dimensions = video.videoSize }
                } else if now - lastVideo >= 4_000 { fallback(notify:true) }
            }
            if now - lastStats >= 1_000 {
                fps = Int((Double(frames * 1000) / Double(now - lastStats)).rounded())
                frames = 0
                lastStats = now
            }
        } else if stage != .ended {
            seconds = max(0, (deadline - now + 999) / 1000)
            if now >= deadline { stop(stage == .requesting ? "等待授权超时" : "无法建立直连") }
        }
    }

    private func command(_ object: [String:Any], motion: Bool = false) {
        guard stage == .active, let line else { return }
        do {
            let data = try JSONSerialization.data(withJSONObject: object)
            guard data.count <= 4096 else { throw PaError.mismatch }
            try line.send(data, on: motion ? .pointer : .control)
        } catch { stop("连接已中断") }
    }

    func focus() {
        guard stage == .active, granted, dimensions.width > 0, !focused else { return }
        focused = true
        command(["t":"focus","active":true])
    }
    func releaseFocus() {
        guard focused else { return }
        focused = false
        command(["t":"focus","active":false])
    }
    func profile() {
        command(["t":"quality","width":min(video == nil ? 1920 : 2560,max(640,profileWidth)),
                 "fps":min(video == nil ? 24 : 60,max(3,profileFPS)),
                 "quality":min(85,max(35,quality))])
    }
    func pointer(_ action: String, at point: CGPoint, button: Int = 1, steps: Int = 0) {
        guard focused, granted, stage == .active, point.x.isFinite, point.y.isFinite,
              ["move","down","up","wheel"].contains(action), (0...1).contains(point.x), (0...1).contains(point.y)
        else { return }
        number += 1
        var object: [String:Any] = ["t":action,"n":number,"x":Double(point.x),"y":Double(point.y)]
        if action != "move" { object["button"] = button; object["steps"] = max(-10,min(10,steps)) }
        command(object, motion: action == "move")
    }
    func click(_ point: CGPoint, right: Bool = false) {
        pointer("down", at: point, button: right ? 2 : 1)
        pointer("up", at: point, button: right ? 2 : 1)
    }
    func keys(_ codes: [String]) {
        guard focused, granted, stage == .active, codes.count <= 4 else { return }
        for code in codes { command(["t":"key","code":code,"down":true]) }
        for code in codes.reversed() { command(["t":"key","code":code,"down":false]) }
    }
    func text(_ text: String) throws {
        guard focused, granted, stage == .active else { throw PaError.invalid("请先恢复控制") }
        for part in try RemoteInput.textEvents(text) { command(["t":"text","text":part]) }
    }

    func stop(_ reason: String, notify: Bool = true) {
        guard stage != .ended else { return }
        stage = .ended
        self.reason = reason
        timer?.cancel()
        reader?.cancel()
        negotiation?.cancel()
        sessionGuard?.cancel()
        trickle?.cancel()
        if let line, line.isOpen {
            if focused { try? line.send(Data(#"{"t":"focus","active":false}"#.utf8), on: .control) }
            if notify { try? line.send(Data(#"{"t":"end"}"#.utf8), on: .control) }
        }
        granted = false
        focused = false
        image = nil
        detachVideo()
        line?.close()
        line = nil
        let message = handshake.end()
        if notify { Task { [self] in try? await send(message) } }
    }
}
