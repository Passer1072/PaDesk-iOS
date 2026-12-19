import Foundation

/// Allow another route to arrive shortly after the first usable one. A new
/// candidate must not keep moving the window, and a withdrawn one cannot win.
struct ICEOfferTiming {
    private var firstUsable: Int?
    private let start = DispatchTime.now().uptimeNanoseconds

    var elapsedMS: Int { Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000) }

    mutating func ready(elapsed: Int, usable: Bool) -> Bool {
        guard usable else {
            firstUsable = nil
            return false
        }
        if let firstUsable { return elapsed - firstUsable >= 350 }
        firstUsable = elapsed
        return false
    }
}
