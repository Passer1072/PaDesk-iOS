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

// Decoded on the reader task. Only a completed image crosses over to the main actor.
private struct HomeCanvas {
    private var buffer: CGContext?
    mutating func draw(_ region: HomeRegion) throws -> CGImage {
        let frame = region.frame
        guard let image = JPEG.decode(frame) else { throw PaError.mismatch }
        if buffer?.width != region.fullW || buffer?.height != region.fullH {
            guard frame.width == region.fullW, frame.height == region.fullH,
                  let space = CGColorSpace(name:CGColorSpace.sRGB) else { throw PaError.mismatch }
            buffer = CGContext(data:nil,width:region.fullW,height:region.fullH,bitsPerComponent:8,
                               bytesPerRow:0,space:space,bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue)
        }
        guard let buffer else { throw PaError.noSpace }
        buffer.interpolationQuality = .none
        buffer.draw(image,in:CGRect(x:region.x,y:region.fullH-region.y-frame.height,
                                    width:frame.width,height:frame.height))
        guard let raster = buffer.makeImage() else { throw PaError.mismatch }
        return raster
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
    @ObservationIgnored private var lastIDR = 0
    @ObservationIgnored private var homeTime = 0
    @ObservationIgnored private var homePackets: HomePackets?
    @ObservationIgnored private var homeRequested = false
    @ObservationIgnored private var homeFailure = ""
    @ObservationIgnored private var turnUntil = 0
    @ObservationIgnored private var turnExpiresAt = 0
    @ObservationIgnored private let began = monotonicMS()
    @ObservationIgnored private var interruption = 0
    @ObservationIgnored private var lastVerified = monotonicMS()
    @ObservationIgnored private var lastCounters = VideoCounters()
    @ObservationIgnored private var pollingStats = false
    private(set) var jitter = 0
    private(set) var bufferedMS = 0
    private(set) var dropped = 0
    private(set) var viaHome = false
    private(set) var viaTURN = false
    private(set) var turnSeconds = 0
    var routeTitle: String { viaTURN ? "Cloudflare TURN" : (viaHome ? "PaCore 交互" : "P2P 直连") }
    private(set) var recovering = false
    private(set) var connectingHint = "正在直连"
    private(set) var directFailure = ""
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

    private func trace(_ step: String) {
        RemoteTrace.sink?(step,max(0,monotonicMS() - began))
    }

    func start() {
        guard timer == nil, stage == .requesting else { return }
        trace("remote_start")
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
                    lastVerified = monotonicMS()
                    if interruption == 0 { recovering = false }
                } catch {
                    if Task.isCancelled { return }
                    if authorizationFailure(error) { stop("设备授权已失效"); return }
                    signalInterrupted()
                    if monotonicMS() - lastVerified > 12_000 {
                        stop("无法验证设备授权，请检查网络后重试")
                        return
                    }
                    continue
                }
            }
        }
    }

    private func authorizationFailure(_ error: Error) -> Bool {
        if let issue = error as? PaError { return issue.permanent }
        return !(error is URLError)
    }

    func signalInterrupted() {
        guard stage != .ended else { return }
        recovering = true
        releaseFocus()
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
                trace("remote_accept")
                granted = handshake.granted
                stage = .connecting
                deadline = monotonicMS() + 35_000
                homeTime = handshake.homeGrant == nil ? 0 : monotonicMS() + 10_500
                // No SDP, STUN or network candidates before explicit Windows consent.
                negotiation = Task { [weak self] in
                    guard let self else { return }
                    do {
                        let link = try RTCLine(remote:true,h264:handshake.video)
                        line = link
                        let sdp = try await link.offer(trickle:handshake.trickle)
                        try Task.checkCancellation()
                        guard stage == .connecting, line === link else { return }
                        trace("remote_offer")
                        try await send(handshake.offer(sdp))
                        if handshake.trickle && line === link && stage == .connecting { startTrickle(link) }
                    } catch {
                        if !Task.isCancelled && stage == .connecting && !viaHome && !viaTURN {
                            if let issue = error as? PaError, issue == .disconnected || issue == .timedOut {
                                tryHome()
                            } else { stop(friendly(error)) }
                        }
                    }
                }
            case "answer", "turn-answer":
                guard (signal.t == "turn-answer") == viaTURN, let sdp = signal.sdp, let link = line
                else { throw PaError.mismatch }
                trace(viaTURN ? "remote_turn_answer" : "remote_answer")
                if homeTime > 0 { homeTime = min(homeTime,monotonicMS()+7_000) }
                negotiation = Task { [weak self] in
                    guard let self else { return }
                    do {
                        try await link.connect(sdp)
                        try Task.checkCancellation()
                        guard stage == .connecting, line === link, !viaHome else { return }
                        try handshake.activate()
                        homeTime = 0
                        stage = .active
                        trace("remote_active")
                        lastStats = monotonicMS()
                        lastReceived = lastStats
                        if handshake.video { attachVideo(link) }
                        listen(link)
                    } catch {
                        if !Task.isCancelled && line === link && stage == .connecting {
                            if viaTURN {
                                trace("remote_turn_fail")
                                stop(homeFailure + " TURN 连接未建立。")
                            } else if let issue = error as? PaError, issue == .disconnected || issue == .timedOut {
                                tryHome()
                            } else { stop(friendly(error)) }
                        }
                    }
                }
            case "ice":
                if let values = signal.candidates, let complete = signal.complete {
                    try line?.receiveICE(ICEBatch(values:values,complete:complete))
                }
            case "reject": stop("主机已拒绝", notify: false)
            case "end": hostEnded(signal.reason)
            default: break
            }
        } catch { if !Task.isCancelled { stop(friendly(error)) } }
    }

    private func tryHome() {
        guard !viaHome && !viaTURN && stage == .connecting else { return }
        trace("remote_direct_fail")
        directFailure = line?.failureHint ?? "双方未建立直连"
        guard handshake.homeGrant != nil else {
            stop(directFailure + "。主机未启用 PaCore 交互模式，请更新 Windows 端或切换网络后重试。")
            return
        }
        homeTime = 0
        negotiation?.cancel()
        trickle?.cancel()
        line?.close()
        line = nil
        viaHome = true
        trace("remote_home")
        connectingHint = "正在连接家中 PaCore"
        homeFailure = "未能通知电脑切换至 PaCore。"
        deadline = monotonicMS() + 25_000
        negotiation = Task { [weak self] in
            guard let self else { return }
            do {
                let (signal,route) = try handshake.selectHome()
                try await send(signal)
                try Task.checkCancellation()
                guard stage == .connecting else { return }
                homeRequested = true
                homeFailure = "家中 PaCore 网桥未响应。"
                struct Support: Decodable { let remote_home: Int? }
                let support: Support = try await desk.api.call("GET","/rtc/health")
                try Task.checkCancellation()
                guard support.remote_home == 1 else {
                    tryTURN("家中的 PaCore 尚未升级交互通道。")
                    return
                }
                let link = try RTCLine(remote:false,home:true)
                line = link
                try await link.connectBridge(desk.api) { [weak self] progress in
                    await self?.bridgeStage(progress)
                }
                try Task.checkCancellation()
                guard line === link, stage == .connecting else { return }
                trace("remote_home_ready")
                connectingHint = "等待电脑连接 PaCore"
                homeFailure = "手机已连到 PaCore，未等到电脑完成会合。"
                homePackets = HomePackets(route)
                try link.send(route.hello(),on:.home)
                readHome(link,route)
            } catch {
                if !Task.isCancelled && stage != .ended {
                    if homeRequested, let failure = error as? PaError, case .api(404,_) = failure {
                        tryTURN(homeFailure)
                    } else if (error as? PaError)?.permanent == true { stop(friendly(error)) }
                    else { tryTURN(homeFailure) }
                }
            }
        }
    }

    private func bridgeStage(_ progress: BridgeICE.Stage) {
        guard viaHome, stage == .connecting else { return }
        switch progress {
        case .offer:
            trace("remote_home_offer")
            homeFailure = "手机未能与 PaCore 建立数据通道。"
        case .ice:
            trace("remote_home_ice")
        case .iceFailed:
            trace("remote_home_ice_fail")
            homeFailure = "手机向 PaCore 补交连接地址失败。"
        }
    }

    private func tryTURN(_ failure: String) {
        guard stage == .connecting, viaHome, !viaTURN else { return }
        trace("remote_home_fail")
        guard homeRequested, handshake.turnGrant != nil else { stop(failure); return }
        homeFailure = failure
        viaHome = false
        viaTURN = true
        trace("remote_turn")
        negotiation?.cancel()
        reader?.cancel()
        line?.close()
        line = nil
        homePackets = nil
        // Host registration can itself be late. Do not spend ICE's time
        // allowance waiting for PaCore to return a short-lived credential.
        deadline = monotonicMS() + 12_000
        connectingHint = "正在申请 TURN 中转"
        negotiation = Task { [weak self] in
            guard let self else { return }
            do {
                let requestedAt = monotonicMS()
                let lease = try await handshake.relayCredentials(desk.api)
                try Task.checkCancellation()
                guard stage == .connecting, viaTURN else { return }
                turnSeconds = try lease.lifetime()
                turnUntil = requestedAt + turnSeconds * 1000
                turnExpiresAt = lease.expires_at - 5
                guard monotonicMS() < turnUntil else { turnExpired(); return }
                deadline = min(turnUntil, monotonicMS() + 18_000)
                connectingHint = "正在连接 Cloudflare TURN"
                let link = try RTCLine(remote:true,turn:lease)
                line = link
                let sdp = try await link.offer()
                try Task.checkCancellation()
                guard line === link, stage == .connecting else { return }
                guard monotonicMS() < turnUntil, Wire.now < turnExpiresAt else { turnExpired(); return }
                let offer = try handshake.selectTURN(sdp)
                trace("remote_turn_offer")
                deadline = monotonicMS() + 25_000
                try await send(offer)
            } catch {
                guard !Task.isCancelled, stage == .connecting else { return }
                if turnUntil == 0 {
                    let explanation: String
                    switch error as? PaError {
                    case .api(_, "turn_disabled"), .api(404, _):
                        trace("remote_turn_disabled")
                        stop(failure + " PaCore 暂未提供 TURN 中转。")
                        return
                    case .api(401, _), .api(403, _): explanation = "未获得本次中转授权，请重新发起远控。"
                    case .api(429, _): explanation = "中转请求过于频繁，请稍后重试。"
                    case .mismatch: explanation = "TURN 凭据未通过校验，请检查设备时间。"
                    default: explanation = "暂时无法获取 TURN 凭据，请稍后重试。"
                    }
                    trace("remote_turn_fail")
                    stop(failure + " " + explanation)
                } else {
                    trace("remote_turn_fail")
                    stop(failure + " TURN 连接未建立。")
                }
            }
        }
    }

    private func turnExpired() {
        trace("remote_turn_expired")
        stop("本次 TURN 凭据已到期，请重新发起远控。")
    }
    private func hostEnded(_ cause: String?) {
        if viaTURN && cause == "turn_expired" {
            trace("remote_turn_expired")
            stop("本次 TURN 凭据已到期，请重新发起远控。",notify:false)
        } else { stop("主机已结束共享",notify:false) }
    }

    private func proveHome(_ link: RTCLine) throws {
        guard line === link, stage == .connecting, viaHome else { throw PaError.mismatch }
        lastPing = monotonicMS()
        let body = try JSONSerialization.data(withJSONObject:["t":"ping","n":lastPing])
        guard let packet = try homePackets?.send(body,motion:false) else { throw PaError.mismatch }
        try link.send(packet,on:.home,binary:true)
    }
    private func homeAuthenticated(_ link: RTCLine) throws {
        guard line === link, stage == .connecting, viaHome else { throw PaError.mismatch }
        try handshake.activate()
        stage = .active
        trace("remote_active")
        lastStats = monotonicMS()
        lastReceived = lastStats
    }
    private func readHome(_ link: RTCLine, _ route: HomeRoute) {
        reader = Task.detached(priority:.userInitiated) { [weak self] in
            var packets = HomePackets(route), parts = HomeRegions(), canvas = HomeCanvas()
            var ready = false, active = false
            do {
                for try await frame in link.frames {
                    try Task.checkCancellation()
                    guard frame.channel == .home else { throw PaError.mismatch }
                    if !ready {
                        guard !frame.binary, frame.data == Data("ready".utf8) else { throw PaError.mismatch }
                        ready = true
                        try await self?.proveHome(link)
                        continue
                    }
                    guard frame.binary else { throw PaError.mismatch }
                    let packet = try packets.receive(frame.data)
                    if !active {
                        try await self?.homeAuthenticated(link)
                        active = true
                    }
                    switch packet {
                    case .control(let data): try await self?.control(data)
                    case .region(let data):
                        if let region = try parts.ingest(data) {
                            let image = try canvas.draw(region)
                            await self?.display(image,number:region.frame.number)
                        }
                    }
                }
            } catch PaError.mismatch {
                if !Task.isCancelled { await self?.stop("交互数据验证失败，会话已停止。") }
                return
            } catch { /* closed or cancelled */ }
            if !Task.isCancelled {
                if active { await self?.stop("PaCore 交互连接已中断。") }
                else { await self?.tryTURN("手机已连到 PaCore，未能与电脑会合。") }
            }
        }
    }

    private func startTrickle(_ link: RTCLine) {
        trickle = Task { [weak self] in
            do {
                try await link.sendCandidates { [weak self] candidates in
                    guard let self else { return }
                    try await self.send(self.handshake.ice(candidates))
                }
            } catch {
                if !Task.isCancelled, let self, self.line === link && self.stage == .connecting {
                    if let issue = error as? PaError, issue.permanent { self.stop(friendly(error)) }
                    else { self.tryHome() }
                }
            }
        }
    }
    private func attachVideo(_ link: RTCLine) {
        guard let source = link.videoTrack else { fallback(notify:true); return }
        let layer = PaRTPDisplay(frame:.zero)
        track = source
        video = layer
        lastVideo = monotonicMS()
        profileWidth = 1920
        profileFPS = 60
        quality = 68
        PaAttachRenderer(source,layer)
        profile()
    }
    private func detachVideo() {
        if let video, let track { PaDetachRenderer(track,video) }
        video = nil
        track = nil
        dimensions = .zero
    }
    func fallback(notify: Bool) {
        guard stage == .active, !viaHome, !viaTURN else { return }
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
        struct Control: Decodable { let t: String; let n: Int?; let format: String?; let reason: String? }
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
        case "end": hostEnded(event.reason)
        case "fallback": if event.format == "jpeg-v1" && video != nil { fallback(notify:false) }
        default: break
        }
    }
    private func reportVideo(_ count: Int) {
        guard let link = line, video != nil, !pollingStats else { return }
        pollingStats = true
        link.videoStats { [weak self,weak link] drops, delay, emitted, variation, path in
            Task { @MainActor in
                guard let self, let link, self.line === link, self.stage == .active else { return }
                self.pollingStats = false
                guard self.video != nil, !self.recovering else { return }
                let stats = self.lastCounters.measure(dropped:drops,buffer:delay,emitted:emitted)
                self.dropped = stats.lost
                self.bufferedMS = stats.wait
                self.jitter = variation
                if path > 0 && self.rtt == 0 { self.rtt = path }
                self.command(["t":"video-receiver","frames":min(180,count),"dropped":stats.lost,
                              "buffer_ms":min(5000,stats.wait),"jitter_ms":min(5000,max(0,variation))])
            }
        }
    }
    private func tick() {
        let now = monotonicMS()
        if viaTURN && turnUntil > 0 {
            // Uptime may not include device sleep. Wall-clock corrections can
            // shorten a lease but must not extend the monotonic deadline.
            let remaining = min((turnUntil - now + 999) / 1000, turnExpiresAt - Wire.now)
            if remaining <= 0 { turnExpired(); return }
            turnSeconds = remaining
        }
        if stage != .ended && now - lastVerified > 13_000 {
            stop("无法继续验证设备授权，请检查网络后重试。")
            return
        }
        if stage == .active {
            guard now - lastReceived <= 10_000, line?.isOpen == true else { stop("连接已中断"); return }
            if line?.unstable == true {
                if interruption == 0 {
                    interruption = now
                    signalInterrupted()
                }
                if now - interruption > 3_000 { stop("连接中断，请重新发起远程桌面。") }
                return
            }
            if interruption != 0 {
                interruption = 0
                if now - lastVerified < 6_000 { recovering = false }
                command(["t":"focus","active":false])
                if video != nil { command(["t":"idr"]); lastIDR = now }
            }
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
                } else if now - lastVideo >= 5_200 { fallback(notify:true) }
                else if now - lastVideo >= 1_500 && now - lastIDR >= 1_500 {
                    lastIDR = now
                    command(["t":"idr"])
                }
            }
            if now - lastStats >= 1_000 {
                fps = Int((Double(frames * 1000) / Double(now - lastStats)).rounded())
                if video != nil { reportVideo(frames) }
                frames = 0
                lastStats = now
            }
        } else if stage != .ended {
            if stage == .connecting && homeTime > 0 && now >= homeTime { tryHome(); return }
            seconds = max(0, (deadline - now + 999) / 1000)
            if now >= deadline {
                if stage == .requesting { stop("等待授权超时") }
                else if viaHome { tryTURN(homeFailure) }
                else if viaTURN {
                    trace("remote_turn_fail")
                    stop(homeFailure + " TURN 中转连接超时。")
                }
                else { stop((line?.failureHint ?? "主机没有回复") + "，请检查网络后重试。") }
            }
        }
    }

    private func command(_ object: [String:Any], motion: Bool = false) {
        guard stage == .active, let line else { return }
        do {
            let data = try JSONSerialization.data(withJSONObject: object)
            guard data.count <= 4096 else { throw PaError.mismatch }
            if viaHome {
                guard let packet = try homePackets?.send(data,motion:motion) else { throw PaError.mismatch }
                try line.send(packet,on:.home,binary:true)
            } else {
                try line.send(data, on: motion ? .pointer : .control)
            }
        } catch { stop("连接已中断") }
    }

    func focus() {
        guard stage == .active, granted, dimensions.width > 0, !focused, !recovering else { return }
        focused = true
        command(["t":"focus","active":true])
    }
    func releaseFocus() {
        guard focused else { return }
        focused = false
        command(["t":"focus","active":false])
    }
    func profile() {
        guard !viaHome, !viaTURN else { return }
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
        trace("remote_end")
        self.reason = reason
        timer?.cancel()
        reader?.cancel()
        negotiation?.cancel()
        sessionGuard?.cancel()
        trickle?.cancel()
        if let line, line.isOpen, viaHome {
            if notify, let packet = try? homePackets?.send(Data(#"{"t":"end"}"#.utf8),motion:false) {
                try? line.send(packet,on:.home,binary:true)
            }
        } else if let line, line.isOpen {
            if focused { try? line.send(Data(#"{"t":"focus","active":false}"#.utf8), on: .control) }
            if notify { try? line.send(Data(#"{"t":"end"}"#.utf8), on: .control) }
        }
        granted = false
        focused = false
        image = nil
        detachVideo()
        line?.close()
        line = nil
        homePackets = nil
        let message = handshake.end()
        if notify { Task { [self] in try? await send(message) } }
    }
}
