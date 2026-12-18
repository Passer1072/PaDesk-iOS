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
        if ([profile isEqualToString:@"42e033"]) [selected insertObject:codec atIndex:0];
        else [selected addObject:codec];
    }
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
void PaAttachRenderer(RTCVideoTrack *track, id<RTCVideoRenderer> renderer) { [track addRenderer:renderer]; }
void PaDetachRenderer(RTCVideoTrack *track, id<RTCVideoRenderer> renderer) { [track removeRenderer:renderer]; }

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
