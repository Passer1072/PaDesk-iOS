#import "PaVideo.h"
#import <Metal/Metal.h>

// Use negotiated native decoder capabilities. Do not rewrite SDP to advertise a higher
// profile/level than WebRTC can actually decode on this phone.
static NSArray<RTCRtpCodecCapability *> *PaH264(RTCPeerConnectionFactory *factory) {
    NSArray *capabilities = [factory rtpReceiverCapabilitiesForKind:kRTCMediaStreamTrackKindVideo].codecs;
    NSMutableArray<RTCRtpCodecCapability *> *selected = [NSMutableArray array];
    for (RTCRtpCodecCapability *codec in capabilities) {
        if (![codec.name.lowercaseString isEqualToString:@"h264"] || codec.clockRate.intValue != 90000) continue;
        NSString *profile = codec.parameters[@"profile-level-id"].lowercaseString;
        if (![codec.parameters[@"packetization-mode"] isEqualToString:@"1"] ||
            ![profile hasPrefix:@"42e0"] || profile.length != 6) continue;
        [selected addObject:codec];
    }
    // All selected profiles have identical prefixes and six hex digits. Prefer the
    // highest actual receive level, including 4.2 on devices that can decode 1080p60.
    [selected sortUsingComparator:^NSComparisonResult(RTCRtpCodecCapability *a, RTCRtpCodecCapability *b) {
        return [b.parameters[@"profile-level-id"] caseInsensitiveCompare:a.parameters[@"profile-level-id"]];
    }];
    return selected;
}

BOOL PaSupportsH264(RTCPeerConnectionFactory *factory) {
    return MTLCreateSystemDefaultDevice() != nil && PaH264(factory).count > 0;
}

RTCRtpTransceiver *PaAddVideoReceiver(RTCPeerConnectionFactory *factory, RTCPeerConnection *connection) {
    NSArray *codecs = PaH264(factory);
    if (codecs.count == 0) return nil;
    RTCRtpTransceiverInit *settings = [[RTCRtpTransceiverInit alloc] init];
    settings.direction = RTCRtpTransceiverDirectionRecvOnly;
    RTCRtpTransceiver *receiver = [connection addTransceiverOfType:RTCRtpMediaTypeVideo init:settings];
    NSError *error = nil;
    if (!receiver || ![receiver setCodecPreferences:codecs error:&error] || error) return nil;
    return receiver;
}
RTCRtpTransceiver *PaAddAudioReceiver(RTCPeerConnection *connection) {
    RTCRtpTransceiverInit *settings = [[RTCRtpTransceiverInit alloc] init];
    settings.direction = RTCRtpTransceiverDirectionRecvOnly;
    return [connection addTransceiverOfType:RTCRtpMediaTypeAudio init:settings];
}
void PaSetRemoteAudioEnabled(RTCPeerConnection *connection, BOOL enabled) {
    for (RTCRtpTransceiver *transceiver in connection.transceivers) {
        RTCMediaStreamTrack *track = transceiver.receiver.track;
        if ([track.kind isEqualToString:kRTCMediaStreamTrackKindAudio]) track.isEnabled = enabled;
    }
}
void PaAttachRenderer(RTCVideoTrack *track, id<RTCVideoRenderer> renderer) { [track addRenderer:renderer]; }
void PaDetachRenderer(RTCVideoTrack *track, id<RTCVideoRenderer> renderer) { [track removeRenderer:renderer]; }

// WebRTC exposes heterogeneous NSObject values. Missing or nonnumeric counters
// must not be messaged as numbers (including when a candidate pair changes).
static NSNumber *PaCounter(NSObject *value) {
    return [value isKindOfClass:NSNumber.class] ? (NSNumber *)value : @0;
}

// Extract only counters. No ICE addresses, credentials or raw reports leave WebRTC.
void PaReadRemoteStats(RTCPeerConnection *connection, PaStatsHandler completion) {
    [connection statisticsWithCompletionHandler:^(RTCStatisticsReport *report) {
        NSInteger drops = 0, bufferMS = 0, emitted = 0, jitterMS = 0, pathMS = 0;
        for (RTCStatistics *item in report.statistics.allValues) {
            NSDictionary<NSString *, NSObject *> *fields = item.values;
            if ([item.type isEqualToString:@"inbound-rtp"] &&
                [fields[@"kind"] isEqual:@"video"]) {
                drops += [PaCounter(fields[@"framesDropped"]) integerValue];
                bufferMS += (NSInteger)(1000.0 * [PaCounter(fields[@"jitterBufferDelay"]) doubleValue]);
                emitted += [PaCounter(fields[@"jitterBufferEmittedCount"]) integerValue];
                jitterMS = (NSInteger)llround(1000.0 * [PaCounter(fields[@"jitter"]) doubleValue]);
            } else if ([item.type isEqualToString:@"transport"]) {
                NSObject *selected = fields[@"selectedCandidatePairId"];
                if ([selected isKindOfClass:NSString.class]) {
                    RTCStatistics *pair = report.statistics[(NSString *)selected];
                    pathMS = (NSInteger)llround(1000.0 * [PaCounter(pair.values[@"currentRoundTripTime"]) doubleValue]);
                }
            }
        }
        completion(drops, bufferMS, emitted, jitterMS, pathMS);
    }];
}

// This is a relay-only connection. Checks describe all pairs, but a route
// and its first-hop protocol come only from the selected transport.
void PaReadTurnPath(RTCPeerConnection *connection, void (^completion)(NSUInteger)) {
    [connection statisticsWithCompletionHandler:^(RTCStatisticsReport *report) {
        NSUInteger flags = 0;
        for (RTCStatistics *item in report.statistics.allValues) {
            NSDictionary<NSString *, NSObject *> *v = item.values;
            if ([item.type isEqualToString:@"candidate-pair"]) {
                if (PaCounter(v[@"requestsSent"]).unsignedLongLongValue) flags |= 1u << 0;
                if (PaCounter(v[@"requestsReceived"]).unsignedLongLongValue) flags |= 1u << 1;
                if (PaCounter(v[@"responsesReceived"]).unsignedLongLongValue) flags |= 1u << 2;
                if (PaCounter(v[@"responsesSent"]).unsignedLongLongValue) flags |= 1u << 3;
            } else if ([item.type isEqualToString:@"transport"]) {
                if ([v[@"dtlsState"] isEqual:@"connected"]) flags |= 1u << 5;
                if ([v[@"dtlsState"] isEqual:@"failed"]) flags |= 1u << 6;
                NSObject *selected = v[@"selectedCandidatePairId"];
                if (![selected isKindOfClass:NSString.class]) continue;
                RTCStatistics *pair = report.statistics[(NSString *)selected];
                if (![pair.type isEqualToString:@"candidate-pair"]) continue;
                flags |= 1u << 4;
                NSObject *local = pair.values[@"localCandidateId"];
                if (![local isKindOfClass:NSString.class]) continue;
                RTCStatistics *candidate = report.statistics[(NSString *)local];
                if (![candidate.values[@"candidateType"] isEqual:@"relay"]) continue;
                NSObject *proto = candidate.values[@"relayProtocol"];
                if ([proto isEqual:@"udp"]) flags |= 1u << 7;
                if ([proto isEqual:@"tls"]) flags |= 1u << 8;
                if ([proto isEqual:@"tcp"]) flags |= 1u << 9;
            }
        }
        completion(flags);
    }];
}

@implementation PaRTPDisplay {
    RTCMTLVideoView *_canvas;
    NSUInteger _count;
    CGSize _videoSize;
}
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _canvas = [[RTCMTLVideoView alloc] initWithFrame:self.bounds];
        _canvas.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _canvas.videoContentMode = UIViewContentModeScaleAspectFit;
        [self addSubview:_canvas];
    }
    return self;
}
- (void)setSize:(CGSize)size { [_canvas setSize:size]; }
- (void)renderFrame:(RTCVideoFrame *)frame {
    if (!frame || frame.width <= 0 || frame.height <= 0 || frame.width > 2560 || frame.height > 1440) return;
    @synchronized (self) {
        _videoSize = CGSizeMake(frame.width,frame.height);
        ++_count;
    }
    [_canvas renderFrame:frame];
}
- (NSUInteger)decodedFrames { @synchronized(self) { return _count; } }
- (CGSize)videoSize { @synchronized(self) { return _videoSize; } }
@end
