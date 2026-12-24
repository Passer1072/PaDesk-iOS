#import <Foundation/Foundation.h>
#import <WebRTC/WebRTC.h>

NS_ASSUME_NONNULL_BEGIN
FOUNDATION_EXPORT BOOL PaSupportsH264(RTCPeerConnectionFactory *factory);
FOUNDATION_EXPORT RTCRtpTransceiver * _Nullable PaAddVideoReceiver(RTCPeerConnectionFactory *factory,
                                                                   RTCPeerConnection *connection);
FOUNDATION_EXPORT RTCRtpTransceiver * _Nullable PaAddAudioReceiver(RTCPeerConnection *connection);
FOUNDATION_EXPORT void PaSetRemoteAudioEnabled(RTCPeerConnection *connection, BOOL enabled);
FOUNDATION_EXPORT void PaAttachRenderer(RTCVideoTrack *track, id<RTCVideoRenderer> renderer);
FOUNDATION_EXPORT void PaDetachRenderer(RTCVideoTrack *track, id<RTCVideoRenderer> renderer);
typedef void (^PaStatsHandler)(NSInteger drops, NSInteger bufferMS, NSInteger emitted,
                               NSInteger jitterMS, NSInteger pathMS);
FOUNDATION_EXPORT void PaReadRemoteStats(RTCPeerConnection *connection, PaStatsHandler completion);
FOUNDATION_EXPORT void PaReadTurnPath(RTCPeerConnection *connection, void (^completion)(NSUInteger flags));

@interface PaRTPDisplay : UIView <RTCVideoRenderer>
@property(nonatomic,readonly) CGSize videoSize;
@property(nonatomic,readonly) NSUInteger decodedFrames;
@end
NS_ASSUME_NONNULL_END
