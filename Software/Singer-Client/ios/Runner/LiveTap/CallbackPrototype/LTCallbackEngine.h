#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
/// Permanent lock-free cancellation intent, published before any wrapper lock.
@interface LTCallbackCancellation : NSObject
@property(nonatomic, readonly) uint64_t generation;
@property(nonatomic, readonly) BOOL hasPendingStop;
- (void)invalidate;
- (void)beginStop;
- (void)finishStop;
@end
/// Diagnostic prototype. No production receiver selects this implementation.
@interface LTCallbackEngine : NSObject
- (instancetype)initWithCancellation:(LTCallbackCancellation *)cancellation;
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
