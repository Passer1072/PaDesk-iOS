import CoreMotion
import Observation
import SwiftUI

@Observable @MainActor
final class MotionState {
    var tiltX: Double = 0
    var tiltY: Double = 0
    private let manager = CMMotionManager()
    private var running = false

    func setEnabled(_ enabled: Bool) {
        guard enabled != running else { return }
        if !enabled {
            running = false
            manager.stopDeviceMotionUpdates()
            tiltX = 0
            tiltY = 0
            return
        }
        guard manager.isDeviceMotionAvailable else { return }
        running = true
        manager.deviceMotionUpdateInterval = 1.0 / 30.0
        manager.startDeviceMotionUpdates(to: .main) { [weak self] data, _ in
            guard let self, self.running, let data else { return }
            let rx = max(-1.0, min(1.0, data.attitude.roll / 0.55))
            let ry = max(-1.0, min(1.0, (data.attitude.pitch - 0.5) / 0.55))
            self.tiltX = self.tiltX * 0.78 + rx * 0.22
            self.tiltY = self.tiltY * 0.78 + ry * 0.22
        }
    }
}

struct TouchBurst: Identifiable {
    let id = UUID()
    let nx: CGFloat
    let ny: CGFloat
    let created: TimeInterval
}

@Observable @MainActor
final class BurstBus {
    var items: [TouchBurst] = []

    func emit(nx: CGFloat, ny: CGFloat) {
        let now = Date().timeIntervalSinceReferenceDate
        items.removeAll { now - $0.created > 0.55 }
        items.append(TouchBurst(nx: nx, ny: ny, created: now))
    }
}

private struct ParticleSeed {
    let x0: Double
    let y0: Double
    let vx: Double
    let vy: Double
    let radius: Double
    let alpha: Double
    let phase: Double
    let depth: Double
}

struct AmbientCanvas: View {
    var paused: Bool = false

    @Environment(\.deskStyle) private var style
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(MotionState.self) private var motion
    @Environment(BurstBus.self) private var bursts

    private let seeds: [ParticleSeed]

    init(paused: Bool = false) {
        self.paused = paused
        var s: UInt64 = 0x517cc1b727220a95
        func next() -> Double {
            s = s &* 6364136223846793005 &+ 1442695040888963407
            return Double((s >> 33) & 0xffffffff) / Double(UInt32.max)
        }
        var items: [ParticleSeed] = []
        items.reserveCapacity(26)
        for _ in 0..<26 {
            let depth = 0.45 + next() * 0.85
            items.append(ParticleSeed(
                x0: next(),
                y0: next(),
                vx: (next() - 0.5) * 0.022 * depth,
                vy: (next() - 0.5) * 0.020 * depth,
                radius: 1.0 + next() * 1.9,
                alpha: 0.18 + next() * 0.36,
                phase: next() * .pi * 2,
                depth: depth
            ))
        }
        self.seeds = items
    }

    private var lowPower: Bool { ProcessInfo.processInfo.isLowPowerModeEnabled }
    private var activeEffects: Bool {
        !paused && !reduceMotion && scenePhase == .active && !lowPower
    }
    private var needsTick: Bool {
        guard activeEffects else { return false }
        let hasParticles = style.fxParticles && style.particle != 3
        let hasBursts = style.fxTouch && !bursts.items.isEmpty
        return hasParticles || hasBursts || style.fxMesh
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !needsTick)) { timeline in
            Canvas { context, size in
                context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(style.background))
                guard size.width > 10, size.height > 10 else { return }

                let t = timeline.date.timeIntervalSinceReferenceDate
                let gx = style.fxGyro ? motion.tiltX : 0
                let gy = style.fxGyro ? motion.tiltY : 0

                if style.fxMesh {
                    let dx1 = sin(t * 0.17) * size.width * 0.05 + gx * 18
                    let dy1 = cos(t * 0.13) * size.height * 0.04 + gy * 14
                    let c1 = CGPoint(x: size.width * 0.18 + dx1, y: size.height * 0.16 + dy1)
                    let r1 = max(size.width, size.height) * 0.62
                    context.fill(
                        Path(CGRect(origin: .zero, size: size)),
                        with: .radialGradient(Gradient(colors: [style.mesh1, .clear]),
                                              center: c1, startRadius: 0, endRadius: r1)
                    )
                    let c2 = CGPoint(x: size.width * 0.84 - dx1 * 0.7, y: size.height * 0.34 - dy1 * 0.7)
                    let r2 = max(size.width, size.height) * 0.56
                    context.fill(
                        Path(CGRect(origin: .zero, size: size)),
                        with: .radialGradient(Gradient(colors: [style.mesh2, .clear]),
                                              center: c2, startRadius: 0, endRadius: r2)
                    )
                }

                let pSpec = style.spec
                if activeEffects, style.fxParticles, style.particle != 3 {
                    let count = style.motion == 1 ? 12 : 24
                    var pts: [CGPoint] = []
                    pts.reserveCapacity(count)
                    for i in 0..<min(count, seeds.count) {
                        let seed = seeds[i]
                        let rawX = seed.x0 + t * seed.vx
                        let rawY = seed.y0 + t * (style.particle == 1 ? -abs(seed.vy) - 0.012 : seed.vy)
                        let nx = rawX - floor(rawX)
                        let ny = rawY - floor(rawY)
                        let px = nx * size.width + gx * 16 * seed.depth
                        let py = ny * size.height + gy * 12 * seed.depth
                        let pt = CGPoint(x: px, y: py)
                        pts.append(pt)
                        let r = seed.radius * (style.particle == 2 ? 1.25 : 0.9) * seed.depth
                        let a = seed.alpha * (0.7 + 0.3 * sin(t * 1.4 + seed.phase))
                        let color = Color(.sRGB, red: pSpec.pR, green: pSpec.pG, blue: pSpec.pB, opacity: a)
                        context.fill(Path(ellipseIn: CGRect(x: px - r, y: py - r, width: r * 2, height: r * 2)),
                                     with: .color(color))
                    }
                    if style.particle == 0 && style.motion == 2 {
                        for i in 0..<pts.count {
                            for j in (i + 1)..<pts.count {
                                let dx = pts[i].x - pts[j].x
                                let dy = pts[i].y - pts[j].y
                                let d = hypot(dx, dy)
                                if d < 92 {
                                    var line = Path()
                                    line.move(to: pts[i])
                                    line.addLine(to: pts[j])
                                    let la = (1.0 - d / 92.0) * 0.14
                                    let lc = Color(.sRGB, red: pSpec.pR, green: pSpec.pG, blue: pSpec.pB, opacity: la)
                                    context.stroke(line, with: .color(lc), lineWidth: 0.7)
                                }
                            }
                        }
                    }
                }

                if activeEffects, style.fxTouch {
                    for b in bursts.items {
                        let age = t - b.created
                        guard age >= 0, age <= 0.55 else { continue }
                        let prog = age / 0.55
                        let cx = b.nx * size.width
                        let cy = b.ny * size.height
                        let fade = 1.0 - prog
                        let c = Color(.sRGB, red: pSpec.pR, green: pSpec.pG, blue: pSpec.pB, opacity: fade * 0.55)
                        if style.particle == 2 {
                            let rad = 6 + prog * 46
                            context.stroke(Path(ellipseIn: CGRect(x: cx - rad, y: cy - rad, width: rad * 2, height: rad * 2)),
                                           with: .color(c), lineWidth: 1.5)
                        } else {
                            for k in 0..<6 {
                                let ang = Double(k) * (.pi / 3.0) + 0.3
                                let dist = 6 + (1.0 - pow(1.0 - prog, 2)) * 34
                                let sx = cx + cos(ang) * dist
                                let sy = cy + sin(ang) * dist
                                let sr = max(0.8, 2.5 * fade)
                                context.fill(Path(ellipseIn: CGRect(x: sx - sr, y: sy - sr, width: sr * 2, height: sr * 2)),
                                             with: .color(c))
                            }
                        }
                    }
                }
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .onAppear { syncGyro() }
        .onDisappear { motion.setEnabled(false) }
        .onChange(of: style.fxGyro) { _, _ in syncGyro() }
        .onChange(of: paused) { _, _ in syncGyro() }
        .onChange(of: scenePhase) { _, _ in syncGyro() }
    }

    private func syncGyro() {
        motion.setEnabled(activeEffects && style.fxGyro)
    }
}
