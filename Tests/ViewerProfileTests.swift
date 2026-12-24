import Foundation

func checkViewerProfiles() throws {
    for video in [true,false] {
        for preset in ViewerPreset.allCases {
            let option = preset.settings(video:video)
            try expect((640...(video ? 2560 : 1920)).contains(option.width))
            try expect((3...(video ? 120 : 24)).contains(option.fps))
            try expect((35...85).contains(option.quality))
        }
    }
    var policy = ViewerAdaptation()
    for n in 1...10 {
        let requested = policy.sample(now:n*1000,rtt:n <= 5 ? 30 : 250,jitter:0,dropped:0,buffer:0)
        try expect(requested == (n == 5 ? .smooth : n == 10 ? .saver : nil))
    }
    try expect(policy.sample(now:22_000,rtt:0,jitter:0,dropped:0,buffer:0) == nil)
    try expect(policy.sample(now:23_000,rtt:100,jitter:10,dropped:0,buffer:80) == .balanced)
}
