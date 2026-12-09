#import <Foundation/Foundation.h>
#import "../CallbackPrototype/LTCallbackEngine.h"

NS_ASSUME_NONNULL_BEGIN
typedef NS_ENUM(NSInteger, LTExplicitStretchConfiguration) {
  LTExplicitStretchConfigurationLargeWindow = 1, // 4096 / 512, nonsplit
  LTExplicitStretchConfigurationShortWindow = 2 // 2304 / 576, nonsplit
};

/// Explicit-count core; receiver readiness requires the separate validated wrapper contract.
@interface LTExplicitStretchEngine : NSObject
/// Same mach host-time domain used by the render clock and RemoteIO timestamps.
+ (double)hostTimeSeconds;
- (instancetype)initWithCancellation:(LTCallbackCancellation *)cancellation configuration:(LTExplicitStretchConfiguration)configuration;
- (BOOL)prepareURLs:(NSArray<NSURL *> *)urls gains:(NSArray<NSNumber *> *)gains master:(double)master error:(NSError **)error;
- (BOOL)prepareDiagnosticFixtureURL:(NSURL *)url expectedFrames:(uint64_t)frames captureFrameCapacity:(uint64_t)capacity error:(NSError **)error;
- (nullable NSDictionary<NSString *, id> *)finishCaptureAtDirectory:(NSURL *)directory error:(NSError **)error;
- (void)renewLease:(double)lease deadline:(double)deadline;
- (BOOL)scheduleAt:(double)time rate:(double)rate error:(NSError **)error;
- (BOOL)enqueueRate:(double)rate at:(double)time error:(NSError **)error;
- (void)authorizeTail;
- (void)stop;
- (NSDictionary<NSString *, id> *)snapshot;
- (void)shutdown;
+ (NSDictionary<NSString *, id> *)testFinalBufferGate;
@end
NS_ASSUME_NONNULL_END
