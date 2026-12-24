import Foundation

/// Presets shared with the desktop viewer; manual settings remain session-local.
enum ViewerPreset: String, CaseIterable, Identifiable {
    case saver = "省流", balanced = "均衡", office = "办公", smooth = "流畅", high = "2K 60"
    var id: String { rawValue }
    func settings(video: Bool) -> (width:Int, fps:Int, quality:Int) {
        switch (video,self) {
        case (true,.saver): return (960,20,45)
        case (true,.balanced): return (1920,30,68)
        case (true,.office): return (2560,30,84)
        case (true,.smooth): return (1920,90,68)
        case (true,.high): return (2560,120,70)
        case (false,.saver): return (800,8,45)
        case (false,.balanced): return (1280,12,62)
        case (false,.office), (false,.high): return (1920,15,82)
        case (false,.smooth): return (1280,24,62)
        }
    }
}

struct ViewerAdaptation {
    private var lastChange = 0
    private var good = 0
    private var bad = 0
    private var current: ViewerPreset = .balanced

    mutating func sample(now: Int, rtt: Int, jitter: Int, dropped: Int, buffer: Int) -> ViewerPreset? {
        guard rtt > 0 else { return nil }
        let overloaded = rtt >= 180 || jitter >= 65 || dropped >= 4 || buffer >= 170
        let clear = rtt < 65 && jitter <= 20 && dropped == 0 && buffer < 85
        good = clear ? min(5,good+1) : 0
        bad = overloaded ? min(2,bad+1) : 0
        guard now - lastChange >= 5_000 else { return nil }
        let target: ViewerPreset
        if bad == 2 { target = .saver }
        else if good == 5 { target = .smooth }
        else if !clear && !overloaded && now - lastChange >= 10_000 { target = .balanced }
        else { return nil }
        guard target != current else { return nil }
        current = target
        lastChange = now
        good = 0; bad = 0
        return target
    }
}
