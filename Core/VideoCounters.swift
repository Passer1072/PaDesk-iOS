import Foundation

/// WebRTC reports cumulative values. Report only the current interval and ignore
/// a reset (e.g. a changed source). The jitter buffer average is per emitted frame.
struct VideoCounters {
    private var dropped = 0
    private var buffer = 0
    private var emitted = 0
    struct Sample: Equatable {
        let lost: Int, wait: Int
    }
    mutating func measure(dropped: Int, buffer: Int, emitted: Int) -> Sample {
        let drops = max(0,dropped), total = max(0,buffer), frames = max(0,emitted)
        defer {
            self.dropped = drops
            self.buffer = total
            self.emitted = frames
        }
        guard drops >= self.dropped, total >= self.buffer, frames >= self.emitted else {
            return Sample(lost:0,wait:0)
        }
        let count = frames - self.emitted
        return Sample(lost:min(180,drops - self.dropped),wait:count > 0 ? (total - self.buffer) / count : 0)
    }
}
