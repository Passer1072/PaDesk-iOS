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
    @ObservationIgnored private var checks: [RemoteAuthorization.Lane:Task<Void,Never>] = [:]
    @ObservationIgnored private var accountAPI: API?
    @ObservationIgnored private var accountExpiry: Int?
    @ObservationIgnored private var authorizationMetrics: RemoteAuthorization.MetricsSink?
    @ObservationIgnored private var nextAuthSample = 0
    @ObservationIgnored private var replies: Task<Void, Never>?
    @ObservationIgnored private var approvalSequence = 0
    @ObservationIgnored private var preparedLease: Task<RemoteTURN, Error>?
    @ObservationIgnored private var leaseRequestedAt = 0
    @ObservationIgnored private var leaseReady = false
    @ObservationIgnored private var turnTest = false
    @ObservationIgnored private var testPath: TURNProbePath = .automatic
    @ObservationIgnored private var homeStarted = 0
    @ObservationIgnored private var homeAnswered = false
    @ObservationIgnored private var trickle: Task<Void, Never>?
    @ObservationIgnored private var track: RTCVideoTrack?
    @ObservationIgnored private var lastVideo = 0
    @ObservationIgnored private var lastIDR = 0
    @ObservationIgnored private var homeTime = 0
    @ObservationIgnored private var homePackets: HomePackets?
    @ObservationIgnored private var homeRequested = false
    @ObservationIgnored private var homeFailure = ""
    @ObservationIgnored private var turnUntil = 0
    @ObservationIgnored private var gatheringRelay = false
    @ObservationIgnored private var turnExpiresAt = 0
    @ObservationIgnored private let began = monotonicMS()
    @ObservationIgnored private var interruption = 0
    @ObservationIgnored private var authorization = RemoteAuthorization(start:monotonicMS())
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
    @ObservationIgnored private var heartbeat = RemoteHeartbeat()
    @ObservationIgnored private var relayCounters: RemoteRelayCounters?
    @ObservationIgnored private var traced: Set<String> = []
    @ObservationIgnored private var diagnostics: (@MainActor (String,Int) -> Void)?
    @ObservationIgnored private var nextRTTTrace = 0
    @ObservationIgnored private var openedAt = 0
    @ObservationIgnored private var sampleStart = 0
    @ObservationIgnored private var sampleFrames = 0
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

    private func trace(_ step: String, ms: Int? = nil) {
        diagnostics?(step,max(0,ms ?? (monotonicMS() - began)))
    }

    private func traceOnce(_ step: String) {
        if traced.insert(step).inserted { trace(step) }
    }

    func start() {
        guard timer == nil, stage == .requesting else { return }
        diagnostics = desk.diagnostics.viewerTrace(peer:peer.id,sid:handshake.sid)
        trace("remote_start")
        let pendingPath = desk.diagnostics.testPath
        turnTest = desk.diagnostics.consumeTURNTest(peer:peer.id)
        if turnTest {
            testPath = pendingPath
            trace("remote_turn_test")
            if testPath == .tls443 { trace("remote_turn_test_tls443") }
            if testPath == .udp { trace("remote_turn_test_udp") }
        }
        negotiation = Task { [weak self] in
            guard let self else { return }
            do {
                try await send(handshake.request(diagnosticSeconds: desk.diagnostics.remaining(for: peer.id)))
                if stage != .ended { trace("remote_request_sent") }
            } catch {
                if !Task.isCancelled && stage == .requesting {
                    trace("remote_request_failed")
                    stop(friendly(error), notify: false)
                }
            }
        }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, stage != .ended else { return }
                tick()
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
        }
        // Bind network measurements to this viewer and the original diagnostic
        // opt-in. Restarting diagnostics must never attach to an old request.
        let measurements: RemoteAuthorization.MetricsSink?
        if let until = desk.diagnostics.until, desk.diagnostics.remaining(for:peer.id) > 0 {
            measurements = { [weak self] timing in
                guard let self, self.stage != .ended, self.desk.diagnostics.until == until,
                      self.desk.diagnostics.remaining(for:self.peer.id) > 0 else { return }
                let first = self.traced.insert("authMetrics").inserted
                for (event, ms) in timing.events(first:first) { self.trace(event, ms:ms) }
            }
        } else { measurements = nil }
        authorizationMetrics = measurements
        checkIfDue(monotonicMS())
    }

    // The timer and both completions are isolated to MainActor. A slow
    // /auth/me never blocks the roster lane, and denial always wins even
    // when another request has already succeeded.
    private func checkIfDue(_ now: Int) {
        guard stage != .ended, let lane = authorization.due(now) else { return }
        if authorization.failures > 0 { trace("remote_auth_retry") }
        if lane == .account {
            if now >= nextAuthSample { trace("remote_auth_start") }
            if accountAPI == nil {
                accountAPI = desk.api.remoteCheckSession(authorizationMetrics: authorizationMetrics)
                if authorization.failures > 0 {
                    traced.remove("authMetrics")
                    trace("remote_auth_rebuild")
                }
            }
        } else {
            trace("remote_auth_devices")
            if checks[.account] != nil { trace("remote_auth_parallel") }
        }
        let api = lane == .account ? (accountAPI ?? desk.api) : desk.api
        checks[lane] = Task { [weak self] in
            do {
                try Task.checkCancellation()
                switch lane {
                case .account:
                    let account = try await api.me()
                    guard !Task.isCancelled, let self, stage != .ended else { return }
                    try RemoteAuthorization.verifyAccount(account,user:desk.user,viewer:handshake.me,
                                                          identity:desk.identity)
                    accountExpiry = account.expires_at
                    finishCheck(lane,started:now)
                case .devices:
                    let devices = try await api.remoteRoster()
                    guard !Task.isCancelled, let self, stage != .ended else { return }
                    try verifyRoster(devices)
                    finishCheck(lane,started:now)
                }
            } catch {
                guard !Task.isCancelled, let self, stage != .ended else { return }
                let failure = RemoteAuthorization.Failure(error)
                if lane == .account && [.timeout,.lost,.dns,.connect,.network].contains(failure) {
                    accountAPI = nil
                }
                finishCheck(lane,started:now,failure:failure)
            }
        }
    }

    private func verifyRoster(_ devices: [Device]) throws {
        try RemoteAuthorization.verifyDevices(devices,user:desk.user,viewer:handshake.me,
                                             host:peer,publicKey:desk.identity.publicKey,expires:accountExpiry)
    }

    // Called only for a new authenticated response whose request began
    // during this Viewer. check(_:) may be passed cached peers and cannot renew.
    func acceptRoster(_ devices: [Device], started: Int) {
        guard stage != .ended, started >= began else { return }
        do {
            try verifyRoster(devices)
            finishCheck(nil,started:started)
        } catch {
            finishCheck(nil,started:started,failure:.invalid)
        }
    }

    private func finishCheck(_ lane: RemoteAuthorization.Lane?, started: Int,
                             failure: RemoteAuthorization.Failure? = nil) {
        guard stage != .ended else { return }
        if let lane { checks[lane] = nil }
        let now = monotonicMS()
        if let failure { trace(failure.rawValue) }
        let retry = authorization.failures > 0
        switch authorization.complete(lane,started:started,now:now,failure:failure) {
        case .verified:
            if lane == .devices {
                trace("remote_auth_devices_ok")
                trace("remote_auth_parallel_ok")
                trace("remote_auth_parallel_ms",ms:now-started)
            } else if lane == nil {
                trace("remote_auth_roster_ok")
            }
            if retry || started >= nextAuthSample || now - started >= 2_000 {
                trace("remote_auth_ms",ms:now-started)
                nextAuthSample = now + 30_000
            }
            if interruption == 0 { recovering = false }
        case .retry:
            signalInterrupted()
        case .obsolete:
            traceOnce("remote_auth_obsolete")
        case .denied:
            stop(failure == .tls ? "无法验证 PaCore 安全连接" : "设备授权或身份校验未通过，远控已停止。")
        case .expired:
            _ = authorizationFresh(now)
        }
    }

    private func authorizationFresh(_ now: Int) -> Bool {
        if let expiry = accountExpiry, expiry <= Wire.now {
            trace("remote_auth_invalid")
            stop("登录已到期，请重新登录。")
            return false
        }
        guard RemoteAuthorization.isFresh(since:authorization.lastVerified, at:now) else {
            trace("remote_auth_age_ms", ms:now - authorization.lastVerified)
            trace("remote_auth_timeout")
            stop("13 秒内未能从 PaCore 复核设备，远控已安全停止。请检查网络后重试。")
            return false
        }
        return true
    }

    func signalInterrupted() {
        guard stage != .ended else { return }
        recovering = true
        releaseFocus()
    }

    func check(_ peers: [String:Device]) {
        guard let device = peers[peer.id], device.public_key == peer.public_key,
              device.canHost(for: desk.me) else {
            trace("remote_device_unavailable")
            stop("主机离线或授权已失效")
            return
        }
    }

    private func send(_ signal: RemoteSignal) async throws {
        let encrypted = try desk.identity.seal(signal, peerKey: peer.public_key)
        try await desk.api.sendSignal(id: signal.id, peer: peer.id, encrypted: encrypted)
    }

    // A slow roster/history refresh must not consume the ICE window.
    // PaCore serves a durable snapshot. Both readers use the same verified
    // handshake on the main actor, so a duplicate cannot apply twice.
    private func watchReplies() {
        guard approvalSequence > 0 else { return }
        replies?.cancel()
        var feed = RemoteReplies(cursor:approvalSequence,host:peer.id,viewer:desk.me.id)
        let api = desk.api.remoteReplySession()
        replies = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let page = try await api.events(after:feed.cursor,waitMS:1_500)
                    guard !Task.isCancelled, let self, stage == .connecting, !viaHome else { return }
                    var next = feed
                    let incoming = try next.take(page)
                    if page.events.contains(where: { $0.type == "device" }) {
                        try await desk.refreshDevices()
                        guard !Task.isCancelled, stage == .connecting else { return }
                    }
                    check(desk.peers)
                    for event in incoming {
                        guard !Task.isCancelled, stage == .connecting else { return }
                        await receive(event,priority:true)
                    }
                    feed = next
                } catch {
                    guard !Task.isCancelled, let self, stage == .connecting else { return }
                    if case PaError.api(let status, _) = error, [401,403].contains(status) {
                        trace("remote_auth_invalid")
                        stop("设备授权已失效")
                        return
                    }
                    traceOnce("remote_fast_retry")
                    if (error as? PaError)?.permanent == true { return }
                    do { try await Task.sleep(for:.milliseconds(650)) } catch { return }
                }
            }
        }
    }

    func receive(_ event: Event, priority: Bool = false) async {
        guard stage != .ended, event.peer == peer.id, event.type == "signal" else { return }
        do {
            let envelope: SessionSignal
            if let inline = event.signal { envelope = inline }
            else { envelope = try await desk.api.signal(event.id) }
            guard let signal = try handshake.receive(envelope, event: event, identity: desk.identity) else { return }
            switch signal.t {
            case "accept":
                approvalSequence = event.seq
                trace("remote_accept")
                granted = handshake.granted
                stage = .connecting
                if turnTest {
                    guard handshake.turnGrant != nil else {
                        trace("remote_turn_disabled")
                        stop("电脑没有为本次会话提供 TURN 中转。")
                        return
                    }
                    tryHome()
                    return
                }
                deadline = monotonicMS() + 35_000
                homeTime = handshake.homeGrant == nil ? 0 :
                    monotonicMS() + (handshake.turnGrant == nil ? 10_500 : 7_500)
                // No SDP, STUN or network candidates before explicit Windows consent.
                negotiation = Task { [weak self] in
                    guard let self else { return }
                    do {
                        let link = try RTCLine(remote:true,h264:handshake.video,trace:{ [weak self] in self?.trace($0) })
                        line = link
                        let sdp = try await link.offer(trickle:handshake.trickle)
                        try Task.checkCancellation()
                        guard stage == .connecting, line === link else { return }
                        trace("remote_offer")
                        let offer = try handshake.offer(sdp)
                        watchReplies()
                        // Windows buffers early ICE for this approved session.
                        // Let candidates travel while the POST is in flight.
                        if handshake.trickle { startTrickle(link) }
                        try await send(offer)
                        guard line === link, stage == .connecting else { return }
                        trace("remote_offer_sent")
                    } catch {
                        if !Task.isCancelled && stage == .connecting && !viaHome && !viaTURN && handshake.state != .answered {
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
                if priority { trace("remote_fast_answer") }
                // The host can reply before the POST completes. Do not gate
                // trickle on a delayed acknowledgement or start it twice.
                if !viaTURN && handshake.trickle { startTrickle(link) }
                if homeTime > 0 {
                    let now = monotonicMS()
                    // Preserve a short connectivity check even when the
                    // answer is late. A LAN answer can finish much sooner.
                    homeTime = RemoteRouteTiming.afterAnswer(now:now,directDeadline:homeTime,
                                                            canRelay:handshake.turnGrant != nil)
                }
                negotiation = Task { [weak self] in
                    guard let self else { return }
                    do {
                        try await link.connect(sdp)
                        try Task.checkCancellation()
                        guard stage == .connecting, line === link, !viaHome else { return }
                        try handshake.activate()
                        homeTime = 0
                        opened()
                        listen(link)
                        ping(openedAt)
                        if stage == .active && handshake.video { attachVideo(link) }
                    } catch {
                        if !Task.isCancelled && line === link && stage == .connecting {
                            if viaTURN {
                                trace("remote_turn_connect")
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
                    if priority { traceOnce("remote_fast_ice") }
                    traceOnce("remote_ice_rx")
                    if complete { traceOnce("remote_ice_rx_end") }
                    try line?.receiveICE(ICEBatch(values:values,complete:complete))
                }
            case "reject": trace("remote_rejected"); stop("主机已拒绝", notify: false)
            case "end": hostEnded(signal.reason)
            default: break
            }
        } catch {
            if !Task.isCancelled { trace("remote_bad_signal"); stop(friendly(error)) }
        }
    }

    private func tryHome() {
        guard !viaHome && !viaTURN && stage == .connecting else { return }
        if handshake.state == .offered { trace("remote_no_answer") }
        replies?.cancel()
        replies = nil
        if !turnTest { trace("remote_direct_fail") }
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
        trace(turnTest ? "remote_turn_handoff" : "remote_home")
        connectingHint = turnTest ? "正在请求 TURN 测试许可" : "正在连接家中 PaCore"
        homeFailure = "未能通知电脑切换线路。"
        homeStarted = monotonicMS()
        deadline = homeStarted + (handshake.turnGrant == nil ? 25_000 : 12_000)
        negotiation = Task { [weak self] in
            guard let self else { return }
            do {
                let (signal,route) = try handshake.selectHome()
                // The test still needs the approved handoff and a single-use
                // host permit. It never opens a phone-to-bridge media channel.
                if turnTest {
                    try await send(signal)
                    try Task.checkCancellation()
                    guard stage == .connecting, viaHome else { return }
                    homeRequested = true
                    trace("remote_turn_handoff_ok")
                    tryTURN("本次仅测试 TURN。")
                    return
                }
                // Set up the bridge while the encrypted notice is travelling.
                // Only send the join proof once the notice is acknowledged.
                async let bridge = self.connectHomeBridge()
                try await send(signal)
                try Task.checkCancellation()
                guard stage == .connecting, viaHome else { return }
                homeRequested = true
                trace("remote_home_sent")
                if !homeAnswered { prepareLease() }
                homeFailure = "家中 PaCore 网桥未响应。"
                let link = try await bridge
                try Task.checkCancellation()
                guard line === link, stage == .connecting else { return }
                trace("remote_home_ready")
                connectingHint = "等待电脑连接 PaCore"
                homeFailure = "手机已连到 PaCore，未等到电脑完成会合。"
                homePackets = HomePackets(route)
                try link.send(route.hello(),on:.home)
                readHome(link,route)
            } catch {
                if !Task.isCancelled && stage == .connecting && viaHome {
                    if !homeRequested { trace("remote_handoff_failed") }
                    if homeRequested, let failure = error as? PaError, case .api(404,_) = failure {
                        tryTURN(homeFailure)
                    } else if (error as? PaError)?.permanent == true { stop(friendly(error)) }
                    else { tryTURN(homeFailure) }
                }
            }
        }
    }

    private func connectHomeBridge() async throws -> RTCLine {
        struct Support: Decodable { let remote_home: Int? }
        let status: Support = try await desk.api.call("GET","/rtc/health")
        try Task.checkCancellation()
        guard stage == .connecting, viaHome else { throw CancellationError() }
        trace("remote_home_health")
        guard status.remote_home == 1 else { throw PaError.api(404,"home_disabled") }
        let link = try RTCLine(remote:false,home:true,trace:{ [weak self] event in
            guard let self, self.viaHome, self.stage != .ended else { return }
            if event == "remote_home_answer" { self.homeAnswered = true }
            self.trace(event)
        })
        line = link
        try await link.connectBridge(desk.api) { [weak self] progress in
            await self?.bridgeStage(progress)
        }
        return link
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

    // The host registers a single-use permit after the encrypted home
    // handoff. Overlap only credential retrieval with a stalled home ICE
    // attempt. No relay traffic or new PeerConnection until home fails.
    private func prepareLease() {
        guard preparedLease == nil, stage == .connecting, homeRequested,
              handshake.state == .viaHome, handshake.turnGrant != nil else { return }
        leaseRequestedAt = monotonicMS()
        trace("remote_turn_prepare")
        var metrics: RemoteAuthorization.MetricsSink?
        if diagnostics != nil {
            metrics = { [weak self] timing in
                for (phase, ms) in timing.events(first:true) {
                    self?.trace(phase.replacingOccurrences(of:"remote_auth_",with:"remote_lease_"),ms:ms)
                }
            }
        }
        let approved = handshake, api = desk.api.remoteLeaseSession(metrics:metrics)
        let start = leaseRequestedAt
        preparedLease = Task { [weak self] in
            do {
                try Task.checkCancellation()
                let lease = try await approved.relayCredentials(api)
                try Task.checkCancellation()
                _ = try lease.lifetime()
                self?.leaseReady = true
                self?.trace("remote_turn_lease_ms",ms:monotonicMS() - start)
                self?.trace("remote_turn_prepared")
                return lease
            } catch {
                guard !Task.isCancelled, let self, self.stage == .connecting else { throw error }
                self.traceOnce("remote_turn_prepare_fail")
                if case PaError.api(let status, _) = error {
                    self.trace("remote_lease_http_code",ms:status)
                    if status == 401 {
                        self.trace("remote_auth_invalid")
                        self.stop("设备授权已失效")
                    }
                } else if error is URLError { self.trace("remote_lease_network") }
                else { self.trace("remote_lease_invalid") }
                throw error
            }
        }
    }

    private func tryTURN(_ failure: String) {
        guard stage == .connecting, viaHome, !viaTURN else { return }
        if !turnTest { trace("remote_home_fail") }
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
        heartbeat = RemoteHeartbeat()
        // Host registration can itself be late. Do not spend ICE's time
        // allowance waiting for PaCore to return a short-lived credential.
        prepareLease()
        guard let request = preparedLease else { stop(failure); return }
        deadline = max(monotonicMS() + 1_000, leaseRequestedAt + 14_000)
        connectingHint = "正在申请 TURN 中转"
        negotiation = Task { [weak self] in
            guard let self else { return }
            do {
                let original = try await request.value
                try Task.checkCancellation()
                guard stage == .connecting, viaTURN else { return }
                preparedLease = nil
                guard let lease = try testPath.selecting(original) else {
                    trace("remote_turn_test_unavailable")
                    stop("本次凭据未提供所选的 TURN 测试线路。")
                    return
                }
                turnSeconds = try lease.lifetime()
                trace("remote_turn_lease")
                if lease.urls.contains(where:{ $0.hasPrefix("turn:") }) { trace("remote_turn_config_udp") }
                if lease.urls.contains(where:{ $0.hasPrefix("turns:") }) { trace("remote_turn_config_tls") }
                turnUntil = leaseRequestedAt + turnSeconds * 1000
                turnExpiresAt = lease.expires_at - 5
                guard monotonicMS() < turnUntil else { turnExpired(); return }
                deadline = min(turnUntil, monotonicMS() + 18_000)
                connectingHint = testPath == .automatic ? "正在连接 Cloudflare TURN" : "正在测试 TURN " + testPath.rawValue
                var measure: (@MainActor @Sendable (String,Int) -> Void)?
                if diagnostics != nil && desk.diagnostics.remaining(for:peer.id) > 0 {
                    measure = { [weak self] code,value in self?.trace(code,ms:value) }
                }
                let link = try RTCLine(remote:true,turn:lease,trace:{ [weak self] in self?.trace($0) },
                                       measurement:measure)
                line = link
                gatheringRelay = true
                let sdp = try await link.offer()
                gatheringRelay = false
                try Task.checkCancellation()
                guard line === link, stage == .connecting else { return }
                guard monotonicMS() < turnUntil, Wire.now < turnExpiresAt else { turnExpired(); return }
                let offer = try handshake.selectTURN(sdp)
                trace("remote_turn_offer")
                deadline = monotonicMS() + 25_000
                watchReplies()
                try await send(offer)
                if stage == .connecting && line === link { trace("remote_turn_sent") }
            } catch {
                guard !Task.isCancelled, stage == .connecting, handshake.state != .answered else { return }
                gatheringRelay = false
                if turnUntil == 0 {
                    trace("remote_turn_no_lease")
                    let explanation: String
                    switch error as? PaError {
                    case .api(_, "turn_disabled"), .api(404, _):
                        trace("remote_turn_disabled")
                        stop(failure + " PaCore 暂未提供 TURN 中转。")
                        return
                    case .api(401, _), .api(403, _):
                        trace("remote_turn_lease_denied")
                        explanation = "未获得本次中转授权，请重新发起远控。"
                    case .api(429, _):
                        trace("remote_turn_lease_rate")
                        explanation = "中转请求过于频繁，请稍后重试。"
                    case .mismatch:
                        trace("remote_turn_lease_invalid")
                        explanation = "TURN 凭据未通过校验，请检查设备时间。"
                    default:
                        if error is URLError { trace("remote_turn_lease_network") }
                        explanation = "暂时无法获取 TURN 凭据，请稍后重试。"
                    }
                    trace("remote_turn_fail")
                    stop(failure + " " + explanation)
                } else {
                    trace(handshake.state == .turnOffered ? "remote_turn_send" : "remote_turn_sdp")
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
        trace("remote_host_end")
        if viaTURN && cause == "turn_expired" {
            trace("remote_turn_expired")
            stop("本次 TURN 凭据已到期，请重新发起远控。",notify:false)
        } else { stop("主机已结束共享",notify:false) }
    }

    private func proveHome(_ link: RTCLine) throws {
        guard line === link, stage == .connecting, viaHome else { throw PaError.mismatch }
        let now = monotonicMS()
        let body = try JSONSerialization.data(withJSONObject:["t":"ping","n":now])
        guard let packet = try homePackets?.send(body,motion:false) else { throw PaError.mismatch }
        try link.send(packet,on:.home,binary:true)
        heartbeat.sent(now)
        trace("remote_ping_tx")
    }
    private func homeAuthenticated(_ link: RTCLine) throws {
        guard line === link, stage == .connecting, viaHome else { throw PaError.mismatch }
        try handshake.activate()
        opened()
    }

    private func opened() {
        replies?.cancel()
        replies = nil
        preparedLease?.cancel()
        preparedLease = nil
        stage = .active
        trace("remote_active")
        openedAt = monotonicMS()
        sampleStart = openedAt
        lastStats = openedAt
        lastReceived = openedAt
        if viaTURN && diagnostics != nil { relayCounters = RemoteRelayCounters() }
    }

    private func ping(_ now: Int) {
        guard heartbeat.isDue(now) else { return }
        command(["t":"ping","n":now])
        guard stage == .active else { return }
        heartbeat.sent(now)
        relayCounters?.pingTx += 1
        traceOnce("remote_ping_tx")
    }
    private func readHome(_ link: RTCLine, _ route: HomeRoute) {
        reader = Task.detached(priority:.userInitiated) { [weak self] in
            var packets = HomePackets(route), parts = HomeRegions(), canvas = HomeCanvas()
            var ready = false, active = false, receivedPiece = false, assembled = false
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
                        if !receivedPiece {
                            receivedPiece = true
                            await self?.traceOnce("remote_first_piece")
                        }
                        if let region = try parts.ingest(data) {
                            if !assembled {
                                assembled = true
                                await self?.traceOnce("remote_first_frame")
                            }
                            let image = try canvas.draw(region)
                            await self?.display(image,number:region.frame.number)
                        }
                    }
                }
            } catch PaError.mismatch {
                if !Task.isCancelled {
                    await self?.trace("remote_bad_packet")
                    await self?.stop("交互数据验证失败，会话已停止。")
                }
                return
            } catch { /* closed or cancelled */ }
            if !Task.isCancelled {
                if active {
                    await self?.trace("remote_read_fail")
                    await self?.stop("PaCore 交互连接已中断。")
                }
                else { await self?.tryTURN("手机已连到 PaCore，未能与电脑会合。") }
            }
        }
    }

    private func startTrickle(_ link: RTCLine) {
        guard trickle == nil else { return }
        trickle = Task { [weak self] in
            do {
                try await link.sendCandidates { [weak self] candidates in
                    guard let self, !Task.isCancelled, self.line === link else { return }
                    self.traceOnce("remote_ice_tx")
                    try await self.send(self.handshake.ice(candidates))
                    guard !Task.isCancelled, self.line === link else { return }
                    self.traceOnce("remote_ice_sent")
                    if candidates.complete { self.traceOnce("remote_ice_tx_end") }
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
        let relay = viaTURN, countRelay = relayCounters != nil
        reader = Task.detached(priority: .userInitiated) { [weak self] in
            var assembler = FrameAssembler()
            var pathRTT = 0
            var receivedPiece = false, assembled = false, decodeFailed = false
            do {
                for try await frame in link.frames {
                    try Task.checkCancellation()
                    switch frame.channel {
                    case .screen:
                        guard frame.binary else { throw PaError.mismatch }
                        let arrived = monotonicMS()
                        if !receivedPiece {
                            receivedPiece = true
                            await self?.traceOnce("remote_first_piece")
                        }
                        let packet = assembler.ingest(frame.data, now: arrived, relayRTT: relay ? pathRTT : nil)
                        if countRelay {
                            await self?.relayPiece(at: arrived, assembled: assembler.assembledCount,
                                                   partials: assembler.incompleteIfStopped)
                        }
                        guard let packet else { continue }
                        if !assembled {
                            assembled = true
                            await self?.traceOnce("remote_first_frame")
                        }
                        guard let image = JPEG.decode(packet) else {
                            if countRelay { await self?.relayDecodeFailed() }
                            if !decodeFailed {
                                decodeFailed = true
                                await self?.traceOnce("remote_decode_fail")
                            }
                            continue
                        }
                        await self?.display(image, number: packet.number)
                    case .control:
                        guard !frame.binary, frame.data.count <= 4096 else { throw PaError.mismatch }
                        pathRTT = try await self?.control(frame.data) ?? 0
                    default: throw PaError.mismatch
                    }
                }
            } catch {
                if !Task.isCancelled, let issue = error as? PaError, issue.permanent {
                    await self?.trace("remote_bad_packet")
                }
            }
            if !Task.isCancelled {
                await self?.trace("remote_read_fail")
                await self?.stop("连接已断开")
            }
        }
    }

    private func relayPiece(at now: Int, assembled: Int, partials: Int) {
        relayCounters?.piece(at: now, assembled: assembled, partials: partials)
    }
    private func relayDecodeFailed() {
        relayCounters?.decodeFailures += 1
    }
    private func display(_ value: CGImage, number: Int) {
        guard stage == .active, video == nil else { return }
        image = value
        dimensions = CGSize(width:value.width,height:value.height)
        traceOnce("remote_display")
        frames += 1
        relayCounters?.display(at: monotonicMS())
        command(["t":"frame", "n":number])
        if stage == .active { relayCounters?.ackSent += 1 }
    }
    @discardableResult
    private func control(_ packet: Data) throws -> Int {
        struct Control: Decodable { let t: String; let n: Int?; let format: String?; let reason: String? }
        let event = try Wire.decode(Control.self, packet)
        guard stage == .active else { return rtt }
        traceOnce("remote_control_rx")
        switch event.t {
        case "ping":
            guard let n = event.n else { throw PaError.mismatch }
            traceOnce("remote_ping_rx")
            relayCounters?.pingRx += 1
            lastReceived = monotonicMS()
            command(["t":"pong", "n":n])
            if stage == .active { traceOnce("remote_pong_tx") }
        case "pong":
            let now = monotonicMS()
            guard let n = event.n, let elapsed = heartbeat.acknowledge(n,now:now) else { return rtt }
            lastReceived = now
            rtt = elapsed
            relayCounters?.pongRx += 1
            traceOnce("remote_pong_rx")
            let late = n != heartbeat.lastSent
            if late { traceOnce("remote_pong_late") }
            if now >= nextRTTTrace {
                trace("remote_rtt_ms",ms:elapsed)
                nextRTTTrace = now + 10_000
            }
        case "end": hostEnded(event.reason)
        case "fallback": if event.format == "jpeg-v1" && video != nil { fallback(notify:false) }
        default: break
        }
        return rtt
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
        guard stage != .ended, authorizationFresh(now) else { return }
        checkIfDue(now)
        if stage == .active {
            if now - openedAt >= 6_000 && !traced.contains("remote_display") {
                if video == nil && !traced.contains("remote_first_piece") { traceOnce("remote_no_piece") }
                traceOnce("remote_no_screen")
            }
            guard line?.isOpen == true else {
                trace("remote_channel_lost")
                stop("远控通道已关闭，请重新连接")
                return
            }
            guard now - lastReceived <= RemoteHeartbeat.timeout else {
                trace("remote_heartbeat_lost")
                stop("主机心跳超时，请重新连接")
                return
            }
            if viaTURN && now - openedAt >= 18_000 && !traced.contains("remote_display") {
                trace("remote_screen_timeout")
                stop("TURN 已连接，但未收到可显示的主机画面，请重试")
                return
            }
            if line?.unstable == true {
                if interruption == 0 {
                    interruption = now
                    signalInterrupted()
                }
                if now - interruption > 3_000 {
                    trace("remote_ice_lost")
                    stop("网络连接中断，请重新发起远程桌面。")
                }
                return
            }
            if interruption != 0 {
                interruption = 0
                if now - authorization.lastVerified < 6_000 { recovering = false }
                command(["t":"focus","active":false])
                if video != nil { command(["t":"idr"]); lastIDR = now }
            }
            ping(now)
            if let video {
                let samples = video.decodedFrames
                if samples > sampleCount {
                    traceOnce("remote_display")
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
                sampleFrames += frames
                if now - sampleStart >= 10_000 {
                    let average = Double(sampleFrames) * 1000 / Double(now - sampleStart)
                    trace("remote_fps", ms:Int(average.rounded()))
                    sampleStart = now
                    sampleFrames = 0
                }
                if video != nil { reportVideo(frames) }
                frames = 0
                lastStats = now
            }
        } else if stage != .ended {
            if stage == .connecting && homeTime > 0 && now >= homeTime { tryHome(); return }
            if viaHome, !turnTest, homeRequested, homePackets == nil,
               RemoteRouteTiming.stalledBridge(elapsed:now-homeStarted,leaseReady:leaseReady,answered:homeAnswered) {
                trace("remote_home_stalled")
                tryTURN(homeFailure)
                return
            }
            if viaHome, deadline > now, deadline - now <= 5_000, homePackets == nil {
                prepareLease()
            }
            seconds = max(0, (deadline - now + 999) / 1000)
            if now >= deadline {
                if stage == .requesting { trace("remote_timeout"); stop("等待授权超时") }
                else if viaHome {
                    if !homeRequested { trace("remote_handoff_failed") }
                    tryTURN(homeFailure)
                }
                else if viaTURN {
                    if turnUntil == 0 { trace("remote_turn_wait_permit") }
                    if handshake.state == .turnOffered { trace("remote_turn_no_answer") }
                    trace("remote_turn_timeout")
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
        } catch {
            trace("remote_send_fail")
            stop("远控指令发送失败，请重新连接")
        }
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

    func stop(_ reason: String, notify: Bool = true, exit: Bool = false, background: Bool = false) {
        guard stage != .ended else { return }
        if background { trace("remote_background") }
        else if exit { trace("remote_exit") }
        if preparedLease != nil && !leaseReady && !traced.contains("remote_turn_prepare_fail") {
            trace("remote_turn_pending")
        }
        stage = .ended
        if gatheringRelay { trace("remote_turn_gather_cut") }
        if let counters = relayCounters {
            relayCounters = nil
            for (code, value) in counters.events(now: monotonicMS(), lastHeartbeat: lastReceived) {
                trace(code, ms: value)
            }
        }
        trace("remote_end")
        diagnostics = nil
        self.reason = reason
        timer?.cancel()
        reader?.cancel()
        negotiation?.cancel()
        for task in checks.values { task.cancel() }
        checks.removeAll()
        accountAPI = nil
        authorizationMetrics = nil
        replies?.cancel()
        preparedLease?.cancel()
        preparedLease = nil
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
