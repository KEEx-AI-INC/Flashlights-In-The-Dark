// Explicit-count render core. The wrapper separately qualifies its returned program-coordinate evidence.
#import "LTExplicitStretchEngine.h"
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <mach/mach_time.h>
#include <atomic>
#include <vector>
#include <memory>
#include <algorithm>
#include <cmath>
#include <cstring>
#include "LTExplicitCapture.hpp"
#include "Vendor/signalsmith-stretch.h"

@interface LTCallbackCancellation ()
- (void *)atomicGeneration;
- (void *)atomicPendingStops;
@end


// Resolve before rendering. The shared receiver/wrapper provider and each State
// use precisely this scale, rather than assuming another uptime API's epoch.
static double nativeHostTimeScale() {
  mach_timebase_info_data_t base{};mach_timebase_info(&base);
  return double(base.numer)/base.denom/1e9;
}
namespace {
static double nativeHostTimeSeconds(double scale) {
  return static_cast<double>(mach_absolute_time())*scale;
}
constexpr double kSampleRate = 48000.0;
constexpr uint64_t kSourceFrames = 21208534;
constexpr uint32_t kMaxFrames = 4096;
constexpr uint32_t kProcessQuantum = 256;
constexpr uint32_t kInputCapacity = 8192;
constexpr uint32_t kProcessHistory = 256;
constexpr uint32_t kPresentationHistory = 32;
constexpr int kCommands = 16;
constexpr double kMinimumRate = 42.0/72.0-0.05, kMaximumRate = 82.0/72.0+0.05;
enum Failure { None=0, ExplicitStop=1, LeaseExpired=2, DeadlineExpired=3, MissingHostTime=4,
  RenderFailed=5, ShortRender=6, SourceBracket=7, SourceStale=8, RateLate=9,
  RateCallSlow=10, Completed=11, DrainUnknown=12, InvalidBuffer=13, CallbackLate=14, HostDiscontinuity=15 };
struct Track { const float *left; const float *right; float gain; };
struct ProcessingSpan {
  uint64_t start=0,end=0,inputStart=0,inputEnd=0;
  double sourceStart=0,sourceEnd=0;
};
struct PresentationBoundary {
  std::atomic<uint64_t> sequence{0},generation{0};
  std::atomic<double> presentationEnd{0},sourceFrame{0},capturedAt{0};
  std::atomic<bool> valid{false},active{false};
};
struct Command {
  std::atomic<int> state{0}; // 0 free; 1 producer writing; 2 ready; 3 consumer owns.
  std::atomic<double> at{0}, rate{1};
  std::atomic<uint64_t> generation{0};
};
struct Observation {
  // Every payload field is atomic: failed bounded reads cannot race the writer.
  std::atomic<uint64_t> sequence{0}, generation{0}, sourceFrames{0}, outputFrames{0}, callbacks{0},
    sourceCallbacks{0}, stoppedGeneration{0}, zeroBuffers{0}, renderErrors{0}, shortBuffers{0}, lastNonzeroOutputFrame{0}, returnedActiveFrames{0}, postEOFFrames{0};
  std::atomic<double> captured{0}, sourceCaptured{0}, sourceBracket{0}, outputHost{0},
    commandRate{1}, commandAt{0}, commandAccepted{0}, maxRenderDuration{0}, presentationEnd{0}, leaseAtCallback{0}, deadlineAtCallback{0},
    maxCallbackWorkDuration{0}, maximumSourceBracket{0}, returnedPeak{0}, maximumReturnedPeak{0}, lastNonzeroPresentation{0},
    finalReturnedPresentationEnd{0}, completionLatchedAt{0}, completionPresentedAt{0}, finalReturnedPeak{0};
  std::atomic<int> failure{0}, active{0}, renderStatus{0}, completionPending{0}, finalReturnedQuantumFrames{0};
  std::atomic<uint64_t> virtualInputFrames{0},processingFrames{0},processingInputFrames{0},wholeZeroInputFrames{0};
  std::atomic<double> processingSourceExact{0},mappedSourceFrame{0},actualSourceZero{0},reservedThrough{0},maximumPresentationAdvance{0};
  std::atomic<bool> drainProven{false};
};
struct State {
  LTExplicitCapture capture;
  LTExplicitChunk captureChunk;
  uint64_t hardwareOutputFrames=0,sourceEndFrameCount=kSourceFrames;
  bool captureGateAllowed=false;
  AudioBufferList *captureOutput=nullptr;
  uint64_t capturePriorReturnedFrames=0,capturePriorLastNonzeroFrame=0,capturePriorZeroBuffers=0;
  double capturePriorMaximumPeak=0,capturePriorLastNonzeroPresentation=0;
  bool capturePriorCompletionPending=false;
  std::atomic<uint64_t> *cancellation = nullptr;
  std::atomic<uint32_t> *pendingStops = nullptr;
  uint64_t expectedCancellation = 0;
  std::atomic<bool> stopped{false}, tailAuthorized{false};
  std::atomic<uint64_t> generation{1};
  std::atomic<double> lease{0}, deadline{0}, start{0};
  std::atomic<int> failure{0};
  Command commands[kCommands];
  Observation observed;
  std::vector<Track> tracks;
  signalsmith::stretch::SignalsmithStretch<float> stretch{20261111L};
  std::array<float,kInputCapacity> inputLeft{},inputRight{};
  std::array<ProcessingSpan,kProcessHistory> processingHistory{};
  std::array<PresentationBoundary,kPresentationHistory> presentationHistory{};
  uint64_t processingSpanCount=0;
  std::atomic<uint64_t> presentationBoundaryCount{0};
  uint64_t virtualInputCursor=0,processingOutputFrames=0,processingInputFrames=0,wholeZeroInputFrames=0;
  long double processingSourceExact=0;
  uint32_t blockFrames=0,intervalFrames=0,inputLatencyFrames=0,outputLatencyFrames=0,requiredIOFrames=256;
  bool processorStarted=false,drainProven=false;
  double actualProcessingStart=0,actualSourceZero=0,lastMappedSource=0,lastHardwareEnd=0;
  std::atomic<double> reservedPresentationThrough{0},maximumPresentationAdvance{0},latestEnqueuedOutputAt{0};
  double timeScale = 0, master = 0, pitchLatency = 0, pitchTail = 0;
  bool drainKnown = false, segmentActive = false, started = false, completionPending = false;
  uint64_t sourceCursor = 0, outputFrames = 0, callbacks = 0, sourceCallbacks = 0,
    zeroBuffers = 0, renderErrors = 0, shortBuffers = 0, eofOutputFrames = UINT64_MAX,
    returnedActiveFrames = 0, lastNonzeroOutputFrame = 0;
  double sourceCaptured = 0, sourceBracket = 0, currentRate = 1, commandAt = 0, commandAccepted = 0,
    maxRenderDuration = 0, presentationEnd = 0, presentationStart = 0, callbackBegan = 0,
    maximumCallbackWorkDuration = 0, maximumSourceBracket = 0, returnedPeak = 0, maximumReturnedPeak = 0,
    lastNonzeroPresentation = 0, finalReturnedPresentationEnd = 0, completionLatchedAt = 0, completionPresentedAt = 0, finalReturnedPeak = 0;
  UInt32 finalReturnedQuantumFrames = 0;
  int lastRenderStatus = 0;
  double now() const { return nativeHostTimeSeconds(timeScale); }
  void fail(int code) {
    int empty = None; failure.compare_exchange_strong(empty, code, std::memory_order_seq_cst);
    stopped.store(true, std::memory_order_seq_cst);
  }
};
static void zero(AudioBufferList *buffers) {
  if (!buffers) return;
  for (UInt32 b=0; b<buffers->mNumberBuffers; ++b)
    if (buffers->mBuffers[b].mData) memset(buffers->mBuffers[b].mData, 0, buffers->mBuffers[b].mDataByteSize);
}
static bool validStereo(AudioBufferList *buffers, UInt32 frames) {
  if (!buffers || buffers->mNumberBuffers != 2 || frames > kMaxFrames) return false;
  for (UInt32 b=0;b<2;++b) if (!buffers->mBuffers[b].mData || buffers->mBuffers[b].mNumberChannels != 1 ||
      buffers->mBuffers[b].mDataByteSize < frames*sizeof(float)) return false;
  return true;
}
static bool intentGate(State *s, uint64_t generation, AudioBufferList *buffers) {
  if(s->cancellation && s->cancellation->load(std::memory_order_seq_cst)!=s->expectedCancellation)s->fail(ExplicitStop);
  if(s->pendingStops && s->pendingStops->load(std::memory_order_seq_cst)>0)s->fail(ExplicitStop);
  if(s->stopped.load(std::memory_order_seq_cst) || generation!=s->generation.load(std::memory_order_seq_cst)) {zero(buffers);return false;}
  return true;
}
static bool gate(State *s, uint64_t generation, double now, AudioBufferList *buffers) {
  if(!intentGate(s,generation,buffers))return false;
  if (now >= s->lease.load(std::memory_order_seq_cst)) s->fail(LeaseExpired);
  if (now >= s->deadline.load(std::memory_order_seq_cst)) s->fail(DeadlineExpired);
  // Conservatively reject the entire final hardware quantum if any of its
  // presentation samples would extend beyond the current authorization.
  if(s->presentationEnd>s->lease.load(std::memory_order_seq_cst))s->fail(LeaseExpired);
  if(s->presentationEnd>s->deadline.load(std::memory_order_seq_cst))s->fail(DeadlineExpired);
  if(s->presentationStart>0 && now>s->presentationStart)s->fail(CallbackLate);
  if (s->stopped.load(std::memory_order_seq_cst) || generation != s->generation.load(std::memory_order_seq_cst)) {
    zero(buffers); return false;
  }
  return true;
}
static bool mappedSourceAt(State *s, double processingFrame, double &source) {
  if(processingFrame<=0){source=0;return true;}
  for(uint64_t back=0;back<std::min<uint64_t>(s->processingSpanCount,kProcessHistory);++back) {
    const auto &span=s->processingHistory[(s->processingSpanCount-1-back)%kProcessHistory];
    if(processingFrame>=span.start && processingFrame<=span.end && span.end>span.start) {
      const double fraction=(processingFrame-span.start)/double(span.end-span.start);
      source=std::min(double(s->sourceEndFrameCount),std::max(0.0,span.sourceStart+(span.sourceEnd-span.sourceStart)*fraction));
      return true;
    }
  }
  return false;
}
static void mixExplicitInput(State *s,uint32_t count) {
  std::fill_n(s->inputLeft.data(),count,0.0f);std::fill_n(s->inputRight.data(),count,0.0f);
  const uint64_t available=s->virtualInputCursor<s->sourceEndFrameCount?
    std::min<uint64_t>(count,s->sourceEndFrameCount-s->virtualInputCursor):0;
  for(const auto &track:s->tracks) for(uint64_t i=0;i<available;++i) {
    s->inputLeft[i]+=track.left[s->virtualInputCursor+i]*track.gain;
    s->inputRight[i]+=track.right[s->virtualInputCursor+i]*track.gain;
  }
  s->virtualInputCursor+=count;s->sourceCursor=std::min(s->virtualInputCursor,s->sourceEndFrameCount);
}
static bool beginExplicit(State *s,double processingHost) {
  const double before=s->now();const uint64_t cursor=s->sourceCursor;
  if(s->inputLatencyFrames>kInputCapacity){s->fail(InvalidBuffer);return false;}
  mixExplicitInput(s,s->inputLatencyFrames);
  float *input[]={s->inputLeft.data(),s->inputRight.data()};
  s->stretch.seek(input,int(s->inputLatencyFrames),float(s->currentRate));
  const double after=s->now();s->sourceCaptured=(before+after)/2;s->sourceBracket=after-before;
  s->maximumSourceBracket=std::max(s->maximumSourceBracket,s->sourceBracket);
  s->sourceCallbacks+=1;
  if(s->capture.enabled()) {
    LTExplicitSourceCall call;call.cursorBefore=cursor;call.cursorAfter=s->sourceCursor;call.requestedFrames=s->inputLatencyFrames;
    call.beforeSeconds=before;call.afterSeconds=after;call.active=true;call.seek=true;
    call.virtualCursorAfter=s->virtualInputCursor;s->capture.source(call);
  }
  if(s->sourceBracket>0.010){s->fail(SourceBracket);return false;}
  s->processorStarted=true;s->actualProcessingStart=processingHost;
  s->actualSourceZero=processingHost+s->outputLatencyFrames/kSampleRate;
  return true;
}
static bool processExplicit(State *s,uint32_t outputCount,AudioBufferList *out) {
  const double before=s->now();
  const uint64_t cursorBefore=s->sourceCursor,virtualBefore=s->virtualInputCursor,outputBefore=s->processingOutputFrames;
  const uint64_t inputBefore=s->processingInputFrames,zeroBefore=s->wholeZeroInputFrames;
  const long double targetExact=s->processingSourceExact+static_cast<long double>(s->currentRate)*outputCount;
  if(!std::isfinite(targetExact) || targetExact<0 || targetExact>static_cast<long double>(INT64_MAX)){s->fail(RenderFailed);return false;}
  const uint64_t target=static_cast<uint64_t>(std::llround(targetExact));
  if(target<inputBefore || target-inputBefore>kInputCapacity){s->fail(InvalidBuffer);return false;}
  const uint32_t inputCount=static_cast<uint32_t>(target-inputBefore);
  const bool wholeZero=virtualBefore>=s->sourceEndFrameCount;
  const bool knownBefore=zeroBefore>=2ULL*s->blockFrames;
  mixExplicitInput(s,inputCount);
  float *input[]={s->inputLeft.data(),s->inputRight.data()};
  float *output[]={static_cast<float *>(out->mBuffers[0].mData),static_cast<float *>(out->mBuffers[1].mData)};
  s->stretch.process(input,int(inputCount),output,int(outputCount));
  const double after=s->now();s->sourceCaptured=(before+after)/2;s->sourceBracket=after-before;
  s->maximumSourceBracket=std::max(s->maximumSourceBracket,s->sourceBracket);
  s->sourceCallbacks+=1;s->processingSourceExact=targetExact;s->processingInputFrames=target;s->processingOutputFrames+=outputCount;
  // Only wholly guaranteed post-EOF zero-input calls count. A mixed final
  // authored/zero call does not prove the library's silence counter advanced.
  s->wholeZeroInputFrames=wholeZero?zeroBefore+inputCount:0;
  auto &span=s->processingHistory[s->processingSpanCount++%kProcessHistory];
  span={outputBefore,s->processingOutputFrames,inputBefore,target,double(inputBefore),double(target)};
  bool zeroOutput=true;
  for(int channel=0;channel<2;++channel) for(uint32_t frame=0;frame<outputCount;++frame) {
    if(!std::isfinite(output[channel][frame])){s->fail(RenderFailed);return false;}
    zeroOutput=zeroOutput && output[channel][frame]==0;
  }
  if(knownBefore && wholeZero) {
    if(!zeroOutput){s->fail(DrainUnknown);return false;}
    s->drainProven=true;
  }
  if(s->capture.enabled()) {
    LTExplicitSourceCall call;call.cursorBefore=cursorBefore;call.cursorAfter=s->sourceCursor;call.requestedFrames=inputCount;
    call.beforeSeconds=before;call.afterSeconds=after;call.active=true;
    call.virtualCursorBefore=virtualBefore;call.virtualCursorAfter=s->virtualInputCursor;
    call.processingFrameStart=outputBefore;call.processingFrameEnd=s->processingOutputFrames;
    call.processingSourceBefore=inputBefore;call.processingSourceAfter=target;
    call.wholeZeroInputBefore=zeroBefore;call.wholeZeroInputAfter=s->wholeZeroInputFrames;
    call.guaranteedWholeZeroInput=wholeZero;call.knownDrainedBeforeCall=knownBefore;s->capture.source(call);
  }
  if(s->sourceBracket>0.010){s->fail(SourceBracket);return false;}
  return true;
}
static int earliest(State *s, uint64_t generation) {
  int result=-1; double time=INFINITY;
  for (int i=0;i<kCommands;++i) {
    if (s->commands[i].state.load(std::memory_order_seq_cst) != 2) continue;
    if (s->commands[i].generation.load(std::memory_order_seq_cst) != generation) {
      s->commands[i].state.store(0, std::memory_order_seq_cst); continue;
    }
    const double at=s->commands[i].at.load(std::memory_order_seq_cst);
    if (at<time) {time=at;result=i;}
  }
  return result;
}
static void publish(State *s, uint64_t generation, double host, bool active) {
  // One reader transaction covers tentative capture/history publication through
  // its final gate or rollback. No snapshot may export a tentative boundary.
  auto &o=s->observed;o.sequence.fetch_add(1,std::memory_order_seq_cst);
  const uint64_t captureIndex=s->capture.chunkCount;
  uint64_t publishedBoundary=UINT64_MAX;
  if(s->capture.enabled()) {
    auto chunk=s->captureChunk;chunk.sourceFramesAfter=s->sourceCursor;chunk.callbackCapturedAtSeconds=s->now();
    chunk.processingFrameEnd=s->processingOutputFrames;chunk.virtualInputFrames=s->virtualInputCursor;
    chunk.wholeZeroInputFrames=s->wholeZeroInputFrames;chunk.drainProven=s->drainProven;
    chunk.mappedSourceEnd=s->lastMappedSource;chunk.mappedSourceValid=s->captureGateAllowed;
    chunk.sourceLastCapturedAtSeconds=s->sourceCaptured;chunk.commandedRate=s->currentRate;chunk.commandEffectiveAtSeconds=s->commandAt;chunk.commandAcceptedAtSeconds=s->commandAccepted;
    chunk.gateAllowed=s->captureGateAllowed;chunk.stopped=s->stopped.load();chunk.renderStatus=s->lastRenderStatus;
    const uint64_t chunkIndex=s->capture.chunkCount;
    s->capture.commit(chunk);
    const bool committed=s->capture.chunkCount==chunkIndex+1;
    if(s->capture.overflow)s->fail(RenderFailed);
    // Capture copies are bounded but still consume the same hardware deadline.
    // Revalidate after the copy; a rejected quantum must be zero in BOTH the
    // hardware buffer and the recorded pre-master equivalent.
    if(s->capture.overflow || (chunk.gateAllowed && !gate(s,chunk.generation,s->now(),s->captureOutput))) {
      zero(s->captureOutput);active=false;s->captureGateAllowed=false;s->returnedPeak=0;
      s->returnedActiveFrames=s->capturePriorReturnedFrames;s->maximumReturnedPeak=s->capturePriorMaximumPeak;
      s->lastNonzeroOutputFrame=s->capturePriorLastNonzeroFrame;s->lastNonzeroPresentation=s->capturePriorLastNonzeroPresentation;
      if(!s->capturePriorCompletionPending) {s->completionPending=false;s->finalReturnedPresentationEnd=0;s->completionLatchedAt=0;s->finalReturnedPeak=0;s->finalReturnedQuantumFrames=0;}
      if(committed) {
        auto &saved=s->capture.chunks[chunkIndex];saved.gateAllowed=false;saved.stopped=true;saved.mappedSourceValid=false;
        std::fill_n(s->capture.output.data()+saved.captureOffsetFrames*2,saved.frameCount*2,0.0f);
      }
    }
  }
  // Commit playback-position evidence only after the last gate, including the
  // capture-copy recheck. Processing history may advance on failure; a
  // withheld quantum never enters this separately atomic presentation ring.
  if(s->captureGateAllowed && host>0) {
    const uint64_t index=s->presentationBoundaryCount.load();
    auto &boundary=s->presentationHistory[index%kPresentationHistory];
    boundary.sequence.fetch_add(1);
    boundary.generation.store(generation);boundary.presentationEnd.store(s->presentationEnd);
    boundary.sourceFrame.store(s->lastMappedSource);boundary.capturedAt.store(s->now());
    boundary.valid.store(true);boundary.active.store(active);boundary.sequence.fetch_add(1);
    s->presentationBoundaryCount.store(index+1);publishedBoundary=index;
  }
  s->maximumCallbackWorkDuration=std::max(s->maximumCallbackWorkDuration,s->now()-s->callbackBegan);
  o.generation.store(generation,std::memory_order_seq_cst);
  o.sourceFrames.store(s->sourceCursor,std::memory_order_seq_cst);
  o.outputFrames.store(s->outputFrames,std::memory_order_seq_cst);
  o.callbacks.store(s->callbacks,std::memory_order_seq_cst); o.sourceCallbacks.store(s->sourceCallbacks,std::memory_order_seq_cst);
  o.captured.store(s->now(),std::memory_order_seq_cst); o.sourceCaptured.store(s->sourceCaptured,std::memory_order_seq_cst);
  o.sourceBracket.store(s->sourceBracket,std::memory_order_seq_cst); o.outputHost.store(host,std::memory_order_seq_cst);
  o.commandRate.store(s->currentRate,std::memory_order_seq_cst); o.commandAt.store(s->commandAt,std::memory_order_seq_cst);
  o.commandAccepted.store(s->commandAccepted,std::memory_order_seq_cst); o.maxRenderDuration.store(s->maxRenderDuration,std::memory_order_seq_cst);
  o.presentationEnd.store(s->presentationEnd,std::memory_order_seq_cst);o.leaseAtCallback.store(s->lease.load(),std::memory_order_seq_cst);o.deadlineAtCallback.store(s->deadline.load(),std::memory_order_seq_cst);
  o.maxCallbackWorkDuration.store(s->maximumCallbackWorkDuration);o.maximumSourceBracket.store(s->maximumSourceBracket);
  o.returnedPeak.store(s->returnedPeak);o.maximumReturnedPeak.store(s->maximumReturnedPeak);o.lastNonzeroOutputFrame.store(s->lastNonzeroOutputFrame);
  o.returnedActiveFrames.store(s->returnedActiveFrames);o.lastNonzeroPresentation.store(s->lastNonzeroPresentation);
  o.finalReturnedPresentationEnd.store(s->finalReturnedPresentationEnd);o.completionLatchedAt.store(s->completionLatchedAt);
  o.completionPresentedAt.store(s->completionPresentedAt);o.completionPending.store(s->completionPending);
  o.finalReturnedPeak.store(s->finalReturnedPeak);o.finalReturnedQuantumFrames.store(s->finalReturnedQuantumFrames);
  o.virtualInputFrames.store(s->virtualInputCursor);o.processingFrames.store(s->processingOutputFrames);
  o.processingInputFrames.store(s->processingInputFrames);o.processingSourceExact.store(double(s->processingSourceExact));
  o.wholeZeroInputFrames.store(s->wholeZeroInputFrames);o.drainProven.store(s->drainProven);
  o.mappedSourceFrame.store(s->lastMappedSource);o.actualSourceZero.store(s->actualSourceZero);
  o.reservedThrough.store(s->reservedPresentationThrough.load());o.maximumPresentationAdvance.store(s->maximumPresentationAdvance.load());
  o.postEOFFrames.store(s->eofOutputFrames==UINT64_MAX?0:s->outputFrames-s->eofOutputFrames);
  o.failure.store(s->failure.load(std::memory_order_seq_cst),std::memory_order_seq_cst); o.active.store(active,std::memory_order_seq_cst);
  o.renderStatus.store(s->lastRenderStatus,std::memory_order_seq_cst); o.renderErrors.store(s->renderErrors,std::memory_order_seq_cst);
  o.shortBuffers.store(s->shortBuffers,std::memory_order_seq_cst); o.zeroBuffers.store(s->zeroBuffers,std::memory_order_seq_cst);
  if (s->stopped.load(std::memory_order_seq_cst)) o.stoppedGeneration.store(generation,std::memory_order_seq_cst);
  // Publication itself consumes callback time and can race STOP. Nothing that
  // was merely written into a diagnostic/ring record authorizes returned audio.
  // A failed last check retracts every record and zeros the real hardware buffer.
  if(s->captureGateAllowed && !gate(s,generation,s->now(),s->captureOutput)) {
    zero(s->captureOutput);s->captureGateAllowed=false;s->returnedPeak=0;
    s->zeroBuffers=std::max(s->zeroBuffers,s->capturePriorZeroBuffers+1);
    s->returnedActiveFrames=s->capturePriorReturnedFrames;s->maximumReturnedPeak=s->capturePriorMaximumPeak;
    s->lastNonzeroOutputFrame=s->capturePriorLastNonzeroFrame;s->lastNonzeroPresentation=s->capturePriorLastNonzeroPresentation;
    if(!s->capturePriorCompletionPending){s->completionPending=false;s->finalReturnedPresentationEnd=0;s->completionLatchedAt=0;s->finalReturnedPeak=0;s->finalReturnedQuantumFrames=0;}
    if(publishedBoundary!=UINT64_MAX) {
      auto &boundary=s->presentationHistory[publishedBoundary%kPresentationHistory];
      boundary.sequence.fetch_add(1);boundary.valid.store(false);boundary.sequence.fetch_add(1);
    }
    if(s->capture.enabled() && s->capture.chunkCount==captureIndex+1) {
      auto &saved=s->capture.chunks[captureIndex];saved.gateAllowed=false;saved.stopped=true;saved.mappedSourceValid=false;
      std::fill_n(s->capture.output.data()+saved.captureOffsetFrames*2,saved.frameCount*2,0.0f);
    }
    o.active.store(false);o.failure.store(s->failure.load());o.stoppedGeneration.store(s->generation.load());
    o.returnedPeak.store(0);o.returnedActiveFrames.store(s->returnedActiveFrames);o.maximumReturnedPeak.store(s->maximumReturnedPeak);
    o.lastNonzeroOutputFrame.store(s->lastNonzeroOutputFrame);o.lastNonzeroPresentation.store(s->lastNonzeroPresentation);
    o.completionPending.store(s->completionPending);o.finalReturnedPresentationEnd.store(s->finalReturnedPresentationEnd);
    o.completionLatchedAt.store(s->completionLatchedAt);o.finalReturnedPeak.store(s->finalReturnedPeak);o.finalReturnedQuantumFrames.store(s->finalReturnedQuantumFrames);
    o.zeroBuffers.store(s->zeroBuffers);
  }
  o.sequence.fetch_add(1,std::memory_order_seq_cst);
}
struct StereoList { UInt32 mNumberBuffers; AudioBuffer mBuffers[2]; };
static OSStatus outputRender(void *context,AudioUnitRenderActionFlags *flags,const AudioTimeStamp *timestamp,
                             UInt32 bus,UInt32 count,AudioBufferList *out) {
  auto *s=static_cast<State *>(context);const uint64_t generation=s->generation.load(std::memory_order_seq_cst);
  s->callbackBegan=s->now();s->returnedPeak=0;s->captureGateAllowed=false;
  s->captureOutput=out;s->capturePriorZeroBuffers=s->zeroBuffers;
  {
    s->capturePriorReturnedFrames=s->returnedActiveFrames;s->capturePriorMaximumPeak=s->maximumReturnedPeak;
    s->capturePriorLastNonzeroFrame=s->lastNonzeroOutputFrame;s->capturePriorLastNonzeroPresentation=s->lastNonzeroPresentation;
    s->capturePriorCompletionPending=s->completionPending;
    std::fill(s->capture.pending.begin(),s->capture.pending.end(),0.0f);
    s->captureChunk=LTExplicitChunk();s->captureChunk.frameCount=count;s->captureChunk.outputFrameStart=s->hardwareOutputFrames;
    s->captureChunk.sourceFramesBefore=s->sourceCursor;s->captureChunk.generation=generation;
    s->captureChunk.processingFrameStart=s->processingOutputFrames;
    mappedSourceAt(s,double(s->processingOutputFrames)-s->outputLatencyFrames,s->captureChunk.mappedSourceStart);
    s->hardwareOutputFrames+=count;if(s->capture.enabled() && !s->capture.canWrite(count))s->fail(RenderFailed);
  }
  s->callbacks+=1;
  if(!validStereo(out,count) || count!=s->requiredIOFrames) {
    zero(out);s->fail(InvalidBuffer);publish(s,generation,0,false);return kAudio_ParamError;
  }
  zero(out);
  const double now=s->now();
  if(!timestamp || !(timestamp->mFlags&kAudioTimeStampHostTimeValid))s->fail(MissingHostTime);
  const double host=timestamp&&(timestamp->mFlags&kAudioTimeStampHostTimeValid)?timestamp->mHostTime*s->timeScale:0;
  s->presentationStart=host;s->presentationEnd=host+count/kSampleRate;
  s->captureChunk.remoteIOHostStartSeconds=host;s->captureChunk.remoteIOHostEndSeconds=s->presentationEnd;
  if(host>0) {
    if(s->lastHardwareEnd>0 && std::abs(host-s->lastHardwareEnd)>2.0/kSampleRate)s->fail(HostDiscontinuity);
    s->lastHardwareEnd=s->presentationEnd;
    s->maximumPresentationAdvance.store(std::max(s->maximumPresentationAdvance.load(),host-s->callbackBegan));
  }
  if(!intentGate(s,generation,out)){s->zeroBuffers+=1;publish(s,s->generation.load(),host,false);return noErr;}
  if(s->completionPending) {
    s->zeroBuffers+=1;
    // DSP finishing is independent of tail authorization. The recorded final
    // zero quantum was already authorized; later silent intervals cannot erase
    // its presentation proof. Expired authorization must never be revived.
    if(s->tailAuthorized.load() && now>=s->finalReturnedPresentationEnd) {
      s->completionPresentedAt=now;s->fail(Completed);
    } else if(now>=s->lease.load())s->fail(LeaseExpired);
    else if(now>=s->deadline.load())s->fail(DeadlineExpired);
    else if(!s->tailAuthorized.load() && gate(s,generation,now,out))s->captureGateAllowed=true;
    publish(s,generation,host,false);return noErr;
  }
  if(!gate(s,generation,now,out)){s->zeroBuffers+=1;publish(s,s->generation.load(),host,false);return noErr;}
  const double sourceZero=s->start.load(std::memory_order_seq_cst);
  const double lookahead=s->outputLatencyFrames/kSampleRate;
  const double processingStart=sourceZero>0?sourceZero-lookahead:0;
  UInt32 offset=0,activeFrames=0,firstActiveOffset=count;bool renderedActive=false;
  while(offset<count && !s->stopped.load()) {
    const double segmentHost=host+offset/kSampleRate;
    UInt32 segment=std::min<UInt32>(kProcessQuantum,count-offset);
    const bool processing=processingStart>0 && segmentHost>=processingStart;
    if(processingStart>segmentHost && processingStart<segmentHost+segment/kSampleRate)
      segment=std::max<UInt32>(1,static_cast<UInt32>(ceil((processingStart-segmentHost)*kSampleRate)));
    int command=earliest(s,generation),plannedBoundaryCommand=-1;
    double plannedBoundaryOutputAt=0;
    if(command>=0) {
      const double outputAt=s->commands[command].at.load(),processingAt=outputAt-lookahead;
      if(processingAt<=segmentHost+0.5/kSampleRate) {
        if(segmentHost-processingAt>0.030){s->fail(RateLate);break;}
        int ready=2;
        if(s->commands[command].state.compare_exchange_strong(ready,3)) {
          s->currentRate=s->commands[command].rate.load();s->commandAt=outputAt;s->commandAccepted=s->now();
          if(s->capture.enabled()) {LTExplicitRateEvent event;event.outputFrame=s->captureChunk.outputFrameStart+offset+s->outputLatencyFrames;
            event.processingOutputFrame=s->processingOutputFrames;event.processingRenderHostSeconds=segmentHost;
            event.commandedRate=s->currentRate;event.effectiveAtSeconds=outputAt;event.acceptedAtSeconds=s->commandAccepted;
            event.remoteIOPresentationSeconds=segmentHost+lookahead;s->capture.event(event);}
          s->commands[command].state.store(0);
          if(s->commandAccepted-processingAt>0.030){s->fail(RateLate);break;}
          if(!gate(s,generation,s->now(),out))break;
        }
        continue;
      }
      if(processingAt<segmentHost+segment/kSampleRate) {
        segment=std::max<UInt32>(1,static_cast<UInt32>(ceil((processingAt-segmentHost)*kSampleRate)));
        // This already queued command deliberately takes effect on the first
        // sample at/after its time. Its planned split can end <1 sample later.
        plannedBoundaryCommand=command;plannedBoundaryOutputAt=outputAt;
      }
    }
    StereoList slice{};slice.mNumberBuffers=2;
    for(int channel=0;channel<2;++channel) {
      slice.mBuffers[channel]={1,segment*UInt32(sizeof(float)),static_cast<float *>(out->mBuffers[channel].mData)+offset};
    }
    if(processing) {
      // Reserve the processing lookahead before entering DSP. A newly arrived
      // command may not alter this interval, even though it is not presented yet.
      s->reservedPresentationThrough.store(segmentHost+segment/kSampleRate+lookahead);
      if(!s->processorStarted && !beginExplicit(s,segmentHost))break;
      if(!gate(s,generation,s->now(),out))break;
      const double before=s->now();
      if(!processExplicit(s,segment,reinterpret_cast<AudioBufferList *>(&slice))) {s->renderErrors+=1;break;}
      const double after=s->now();s->maxRenderDuration=std::max(s->maxRenderDuration,after-before);s->lastRenderStatus=0;
      const int arrived=earliest(s,generation);
      const bool samePlannedBoundary=arrived>=0 && arrived==plannedBoundaryCommand &&
        s->commands[arrived].at.load()==plannedBoundaryOutputAt;
      if(arrived>=0 && !samePlannedBoundary &&
         s->commands[arrived].at.load()-lookahead<segmentHost+segment/kSampleRate-0.5/kSampleRate) {
        s->fail(RateLate);break; // A newly arrived command cannot change reserved DSP.
      }
      if(after-s->sourceCaptured>0.050){s->fail(SourceStale);break;}
      if(!mappedSourceAt(s,double(s->processingOutputFrames)-s->outputLatencyFrames,s->lastMappedSource)) {s->fail(RenderFailed);break;}
      const double presentStart=std::max(sourceZero,s->actualSourceZero);
      for(UInt32 frame=0;frame<segment;++frame) {
        if(segmentHost+frame/kSampleRate<presentStart) {
          for(int channel=0;channel<2;++channel)static_cast<float *>(slice.mBuffers[channel].mData)[frame]=0;
        } else {activeFrames+=1;s->outputFrames+=1;renderedActive=true;firstActiveOffset=std::min(firstActiveOffset,offset+frame);}
      }
      s->started=renderedActive||s->started;
      if(s->sourceCursor==s->sourceEndFrameCount && s->eofOutputFrames==UINT64_MAX)s->eofOutputFrames=s->outputFrames;
    }
    offset+=segment;
  }
  bool allowed=gate(s,generation,s->now(),out);
  double candidatePeak=0;UInt32 lastNonzero=0;bool hasNonzero=false;
  if(!allowed){s->zeroBuffers+=1;renderedActive=false;}
  else {
    for(UInt32 channel=0;channel<out->mNumberBuffers;++channel) {
      auto *data=static_cast<float *>(out->mBuffers[channel].mData);
      for(UInt32 frame=0;frame<count;++frame) {
        if(!std::isfinite(data[frame]))s->fail(RenderFailed);
        candidatePeak=std::max(candidatePeak,std::abs(double(data[frame])));
        if(data[frame]!=0){lastNonzero=std::max(lastNonzero,frame);hasNonzero=true;}
        s->capture.stash(channel,frame,data[frame]);data[frame]*=float(s->master);
      }
    }
    const bool counted=!renderedActive||s->master==0;if(counted)s->zeroBuffers+=1;
    if(!gate(s,generation,s->now(),out)){if(!counted)s->zeroBuffers+=1;renderedActive=false;allowed=false;}
  }
  if(allowed) {
    s->captureGateAllowed=true;s->returnedPeak=candidatePeak;s->maximumReturnedPeak=std::max(s->maximumReturnedPeak,candidatePeak);
    s->returnedActiveFrames+=activeFrames;
    if(hasNonzero) {
      s->lastNonzeroPresentation=host+lastNonzero/kSampleRate;
      if(lastNonzero>=firstActiveOffset)s->lastNonzeroOutputFrame=s->outputFrames-activeFrames+lastNonzero-firstActiveOffset+1;
    }
    if(s->drainProven && candidatePeak==0) {
      s->completionPending=true;s->finalReturnedPresentationEnd=s->presentationEnd;s->completionLatchedAt=s->now();
      s->finalReturnedPeak=0;s->finalReturnedQuantumFrames=count;
    }
  }
  publish(s,allowed?generation:s->generation.load(),host,renderedActive);
  return noErr;
}
static BOOL fail(NSError **error,NSString *message) {
  if(error)*error=[NSError errorWithDomain:@"LTExplicitStretchPrototype" code:1 userInfo:@{NSLocalizedDescriptionKey:message}];return NO;
}
static bool liveAuthority(State *s) {
  if(!s)return false;
  if(s->stopped.load() || (s->cancellation && s->cancellation->load()!=s->expectedCancellation) ||
     (s->pendingStops && s->pendingStops->load()>0)){s->fail(ExplicitStop);return false;}
  const double now=s->now();
  if(now>=s->lease.load()){s->fail(LeaseExpired);return false;}
  if(now>=s->deadline.load()){s->fail(DeadlineExpired);return false;}
  return true;
}
struct PresentedRead {
  bool valid=false,active=false;
  uint64_t sequence=0,generation=0;
  double time=0,source=0,captured=0;
};
static PresentedRead pastPresentation(State *s,double requested) {
  const uint64_t count=s->presentationBoundaryCount.load(),currentGeneration=s->generation.load();
  const bool stopped=s->stopped.load();
  for(uint64_t back=0;back<std::min<uint64_t>(count,kPresentationHistory);++back) {
    const uint64_t index=count-1-back;auto &slot=s->presentationHistory[index%kPresentationHistory];
    const uint64_t first=slot.sequence.load();if(first&1)continue;
    PresentedRead result;result.valid=slot.valid.load();result.active=slot.active.load();
    result.generation=slot.generation.load();result.time=slot.presentationEnd.load();
    result.source=slot.sourceFrame.load();result.captured=slot.capturedAt.load();result.sequence=index+1;
    if(first!=slot.sequence.load() || !result.valid || result.time>requested)continue;
    if(!stopped && result.generation!=currentGeneration)continue;
    return result; // True completed endpoint; never refresh it to request time.
  }
  return {};
}
}

@interface LTExplicitStretchEngine ()
- (BOOL)prepareURLs:(NSArray<NSURL *> *)urls gains:(NSArray<NSNumber *> *)gains master:(double)master expectedFrames:(uint64_t)frames captureFrames:(uint64_t)captureFrames error:(NSError **)error;
@end
@implementation LTExplicitStretchEngine {
  std::unique_ptr<State> _state;
  LTCallbackCancellation *_cancellation;
  BOOL _prepared;
  LTExplicitStretchConfiguration _configuration;
  NSMutableArray<AVAudioPCMBuffer *> *_buffers;
  AudioUnit _io;
  double _outputLatency,_ioDuration;
  uint64_t _decodedBytes;
  NSMutableArray<NSNumber *> *_inputChannels;
  NSMutableArray<NSNumber *> *_decoderReadCounts;
}
+ (double)hostTimeSeconds {
  static const double scale=nativeHostTimeScale();
  return nativeHostTimeSeconds(scale);
}
- (instancetype)initWithCancellation:(LTCallbackCancellation *)cancellation configuration:(LTExplicitStretchConfiguration)configuration {
  if((self=[super init])) {
    _cancellation=cancellation;_configuration=configuration;_state.reset(new State());
    if(configuration==LTExplicitStretchConfigurationLargeWindow){_state->blockFrames=4096;_state->intervalFrames=512;}
    else if(configuration==LTExplicitStretchConfigurationShortWindow){_state->blockFrames=2304;_state->intervalFrames=576;}
    _state->cancellation=static_cast<std::atomic<uint64_t> *>([cancellation atomicGeneration]);
    _state->pendingStops=static_cast<std::atomic<uint32_t> *>([cancellation atomicPendingStops]);
    _state->expectedCancellation=cancellation.generation;
    _state->timeScale=nativeHostTimeScale();
  }return self;
}
- (BOOL)prepareURLs:(NSArray<NSURL *> *)urls gains:(NSArray<NSNumber *> *)gains master:(double)master error:(NSError **)error {
  return [self prepareURLs:urls gains:gains master:master expectedFrames:kSourceFrames captureFrames:0 error:error];
}
- (BOOL)prepareDiagnosticFixtureURL:(NSURL *)url expectedFrames:(uint64_t)frames captureFrameCapacity:(uint64_t)capacity error:(NSError **)error {
  // Explicit test-only capture extent; the production entry keeps kSourceFrames.
  if(frames==0 || frames>120*48000 || capacity<frames || capacity>128*48000)return fail(error,@"Invalid bounded diagnostic fixture/capture size");
  return [self prepareURLs:@[url] gains:@[@1] master:0 expectedFrames:frames captureFrames:capacity error:error];
}
- (BOOL)prepareURLs:(NSArray<NSURL *> *)urls gains:(NSArray<NSNumber *> *)gains master:(double)master expectedFrames:(uint64_t)frames captureFrames:(uint64_t)captureFrames error:(NSError **)error {
  if(!_state || _prepared || urls.count==0 || urls.count!=gains.count || !std::isfinite(master) || master<0 || master>1)return fail(error,@"Invalid prototype preparation");
  _prepared=YES;State *s=_state.get();
  if(!s->blockFrames || !s->cancellation || !s->pendingStops)return fail(error,@"Invalid explicit processor configuration");
  for(NSNumber *gain in gains)if(!std::isfinite(gain.doubleValue) || gain.doubleValue<0 || gain.doubleValue>1)return fail(error,@"Invalid component gain");
  s->sourceEndFrameCount=frames;s->capture.prepare(captureFrames);
  if(!s->generation.is_lock_free() || !s->lease.is_lock_free())return fail(error,@"Lock-free atomics unavailable");
  s->master=master;s->lease.store(s->now()+180);s->deadline.store(s->now()+180);
  _buffers=[NSMutableArray array];_inputChannels=[NSMutableArray array];_decoderReadCounts=[NSMutableArray array];_decodedBytes=0;
  for(NSUInteger i=0;i<urls.count;++i) {
    AVAudioFile *file=[[AVAudioFile alloc] initForReading:urls[i] commonFormat:AVAudioPCMFormatFloat32 interleaved:NO error:error];if(!file)return NO;
    AVAudioFormat *format=file.processingFormat;
    if(format.sampleRate!=kSampleRate || file.length!=frames || format.channelCount<1 || format.channelCount>2)return fail(error,@"Unexpected original PCM frame or channel format");
    const uint64_t bytes=uint64_t(file.length)*format.channelCount*sizeof(float);
    if(_decodedBytes+bytes>768ULL*1024*1024)return fail(error,@"Decoded prototype PCM exceeds 768 MiB payload cap");
    AVAudioPCMBuffer *buffer=[[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:static_cast<AVAudioFrameCount>(file.length)];
    if(!buffer || ![file readIntoBuffer:buffer frameCount:static_cast<AVAudioFrameCount>(file.length) error:error])return NO;
    if(!buffer.floatChannelData)return fail(error,@"Missing decoded Float32 channels");
    // AVAudioFile may return a successful short read before EOF, including for
    // uncompressed Float32 WAV. Accumulate only actual progress, bounded by the
    // exact verified length; never pad, trim or request beyond the remainder.
    uint64_t decoded=buffer.frameLength,reads=1;
    AVAudioPCMBuffer *remainder=nil;
    while(decoded<frames) {
      if(s->cancellation->load()!=s->expectedCancellation || s->pendingStops->load()>0)return fail(error,@"PCM preparation cancelled");
      if(!remainder)remainder=[[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:4096];
      const AVAudioFrameCount request=static_cast<AVAudioFrameCount>(std::min<uint64_t>(4096,frames-decoded));
      if(!remainder || ![file readIntoBuffer:remainder frameCount:request error:error])return NO;
      reads+=1;
      if(remainder.frameLength==0 || remainder.frameLength>request || !remainder.floatChannelData)return fail(error,@"Decoder ended without exact frame progress");
      for(AVAudioChannelCount channel=0;channel<format.channelCount;++channel)
        memcpy(buffer.floatChannelData[channel]+decoded,remainder.floatChannelData[channel],remainder.frameLength*sizeof(float));
      decoded+=remainder.frameLength;
    }
    buffer.frameLength=static_cast<AVAudioFrameCount>(decoded);
    if(decoded!=frames || file.framePosition!=frames)return fail(error,@"Decoded total frame count mismatch");
    [_buffers addObject:buffer];_decodedBytes+=bytes;
    [_inputChannels addObject:@(format.channelCount)];
    [_decoderReadCounts addObject:@(reads)];
    s->tracks.push_back({buffer.floatChannelData[0],buffer.floatChannelData[format.channelCount==1?0:1],gains[i].floatValue});
  }
  s->stretch.configure(2,int(s->blockFrames),int(s->intervalFrames),false);
  s->inputLatencyFrames=s->stretch.inputLatency();s->outputLatencyFrames=s->stretch.outputLatency();
  s->pitchLatency=(s->inputLatencyFrames+s->outputLatencyFrames)/kSampleRate;s->pitchTail=0;
  s->drainKnown=s->inputLatencyFrames>0 && s->outputLatencyFrames>0;
  AVAudioFormat *stereo=[[AVAudioFormat alloc] initStandardFormatWithSampleRate:kSampleRate channels:2];
  AVAudioSession *session=[AVAudioSession sharedInstance];_outputLatency=session.outputLatency;_ioDuration=session.IOBufferDuration;
  const auto measuredIOFrames=std::llround(_ioDuration*kSampleRate);
  if(session.sampleRate!=kSampleRate || (measuredIOFrames!=256 && measuredIOFrames!=480) ||
     std::abs(_ioDuration-measuredIOFrames/kSampleRate)>1e-9)
    return fail(error,@"Explicit renderer requires measured 48kHz with supported 256 or 480-frame session IO");
  // Freeze the measured hardware quantum before starting RemoteIO. Every
  // callback must match it; the bounded internal DSP chunks remain independent.
  s->requiredIOFrames=static_cast<uint32_t>(measuredIOFrames);
  AudioComponentDescription description={kAudioUnitType_Output,kAudioUnitSubType_RemoteIO,kAudioUnitManufacturer_Apple,0,0};
  AudioComponent component=AudioComponentFindNext(NULL,&description);
  if(!component || AudioComponentInstanceNew(component,&_io)!=noErr)return fail(error,@"RemoteIO creation failed");
  AudioStreamBasicDescription format=*stereo.streamDescription;
  UInt32 maximum=kMaxFrames;
  if(AudioUnitSetProperty(_io,kAudioUnitProperty_StreamFormat,kAudioUnitScope_Input,0,&format,sizeof(format))!=noErr ||
     AudioUnitSetProperty(_io,kAudioUnitProperty_MaximumFramesPerSlice,kAudioUnitScope_Global,0,&maximum,sizeof(maximum))!=noErr)return fail(error,@"RemoteIO format failed");
  AURenderCallbackStruct callback={outputRender,s};
  if(AudioUnitSetProperty(_io,kAudioUnitProperty_SetRenderCallback,kAudioUnitScope_Input,0,&callback,sizeof(callback))!=noErr ||
     AudioUnitInitialize(_io)!=noErr || AudioOutputUnitStart(_io)!=noErr)return fail(error,@"RemoteIO start failed");
  return YES;
}
- (void)renewLease:(double)lease deadline:(double)deadline {
  if(!_state)return;
  const double now=_state->now();
  if(_state->stopped.load() || now>=_state->lease.load() || now>=_state->deadline.load() ||
     (_state->cancellation && _state->cancellation->load()!=_state->expectedCancellation) ||
     (_state->pendingStops && _state->pendingStops->load()>0)) {_state->fail(LeaseExpired);return;}
  if(!std::isfinite(lease) || !std::isfinite(deadline) || lease<=now || lease>deadline ||
     (_state->start.load()>0 && deadline!=_state->deadline.load())) {_state->fail(LeaseExpired);return;}
  _state->deadline.store(deadline,std::memory_order_seq_cst);_state->lease.store(lease,std::memory_order_seq_cst);
}
- (BOOL)enqueueRate:(double)rate at:(double)time error:(NSError **)error {
  if(!_state || !liveAuthority(_state.get()))return fail(error,@"Explicit processor authorization is not live");
  State *s=_state.get();const uint64_t generation=s->generation.load();
  const double requiredLead=std::max(0.060,s->outputLatencyFrames/kSampleRate+
    std::max(0.0,s->maximumPresentationAdvance.load())+s->requiredIOFrames/kSampleRate+0.010);
  if(!std::isfinite(rate) || !std::isfinite(time) || rate<kMinimumRate || rate>kMaximumRate ||
     time-s->now()<requiredLead || time<=s->reservedPresentationThrough.load()+2.0/kSampleRate ||
     time<=s->latestEnqueuedOutputAt.load()) {
    return fail(error,@"Rate command lacks causal processing lookahead or monotonic order");
  }
  for(auto &command:_state->commands) {int empty=0;if(command.state.compare_exchange_strong(empty,1,std::memory_order_seq_cst)) {
    command.at.store(time);command.rate.store(rate);command.generation.store(generation);command.state.store(2);
    if(!liveAuthority(s) || s->generation.load()!=generation || time<=s->reservedPresentationThrough.load()+2.0/kSampleRate) {
      s->fail(RateLate);return fail(error,@"Command publication crossed cancellation or processed lookahead");
    }
    s->latestEnqueuedOutputAt.store(time);return YES;
  }}return fail(error,@"Explicit rate queue full");
}
- (BOOL)scheduleAt:(double)time rate:(double)rate error:(NSError **)error {
  if(!_state || !liveAuthority(_state.get()) || _state->start.load()!=0)return fail(error,@"Explicit processor not available for scheduling");
  const uint64_t generation=_state->generation.load();
  if(!std::isfinite(time) || time<=_state->now()+0.100 || time>=_state->lease.load())return fail(error,@"Invalid prototype source-zero lead");
  if(![self enqueueRate:rate at:time error:error])return NO;
  if(!liveAuthority(_state.get()) || generation!=_state->generation.load() || time<=_state->now()+0.100) {
    _state->fail(CallbackLate);return fail(error,@"Scheduled start admission expired during publication");
  }
  _state->start.store(time,std::memory_order_seq_cst);return YES;
}
- (void)authorizeTail {if(_state && liveAuthority(_state.get()))_state->tailAuthorized.store(true,std::memory_order_seq_cst);}
- (void)stop {if(_state){_state->fail(ExplicitStop);_state->generation.fetch_add(1,std::memory_order_seq_cst);}}
- (NSDictionary<NSString *,id> *)snapshot {
  if(!_state)return @{@"valid":@NO};State *s=_state.get();auto &o=s->observed;
  for(int attempt=0;attempt<8;++attempt) {
    const uint64_t first=o.sequence.load(std::memory_order_seq_cst);if(first==0 || first&1)continue;
    const double requested=s->now();const auto presented=pastPresentation(s,requested);
    NSDictionary *result=@{@"valid":@YES,@"snapshotKind":@"observed-returned-boundary",@"sequence":@(first/2),@"generation":@(o.generation.load()),
      @"engineKind":@"signalsmith-explicit-count-diagnostic",@"timingAdmissible":@NO,@"nativeHostTickSeconds":@(s->timeScale),@"renderSampleRate":@(kSampleRate),@"configuredIOFrames":@(s->requiredIOFrames),
      @"mappingUncertaintySeconds":[NSNull null],@"programCountRoundingBoundSourceFrames":@0.5,
      @"mappingQualification":@"Count-rounding bound only; host-clock, processor waveform feature and acoustic uncertainty are not qualified",
      @"commandedRateScope":@"Latest processing command; must not be interpreted as the rate of a past presented endpoint",
      @"readRequestedAtSeconds":@(requested),@"presentedBoundaryValid":@(presented.valid),
      @"presentedSourceFrame":presented.valid?@(presented.source):(id)[NSNull null],
      @"presentedAtSeconds":presented.valid?@(presented.time):(id)[NSNull null],
      @"presentedBoundaryAgeSeconds":presented.valid?@(requested-presented.time):(id)[NSNull null],
      @"presentedBoundaryCaptureSeconds":presented.valid?@(presented.captured):(id)[NSNull null],
      @"presentedBoundarySequence":@(presented.sequence),@"presentedBoundaryGeneration":@(presented.generation),
      @"presentedBoundaryActive":@(presented.active),
      @"processingOutputFrames":@(o.processingFrames.load()),@"processingInputFrames":@(o.processingInputFrames.load()),
      @"processingSourceExactFrames":@(o.processingSourceExact.load()),@"virtualInputFramesIncludingZeroPadding":@(o.virtualInputFrames.load()),
      @"wholePostEOFZeroInputFrames":@(o.wholeZeroInputFrames.load()),@"algorithmDrainProven":@(o.drainProven.load()),
      @"latestProcessingMappedSourceFrame":@(o.mappedSourceFrame.load()),@"actualOutputSourceZeroSeconds":@(o.actualSourceZero.load()),
      @"reservedOutputPresentationThroughSeconds":@(o.reservedThrough.load()),@"maximumCallbackPresentationAdvanceSeconds":@(o.maximumPresentationAdvance.load()),
      @"blockFrames":@(s->blockFrames),@"intervalFrames":@(s->intervalFrames),@"splitComputation":@NO,
      @"inputLatencyFrames":@(s->inputLatencyFrames),@"outputLatencyFrames":@(s->outputLatencyFrames),
      @"sourceFrames":@(o.sourceFrames.load()),@"outputFrames":@(o.outputFrames.load()),@"callbacks":@(o.callbacks.load()),@"sourceCallbacks":@(o.sourceCallbacks.load()),
      @"capturedAtSeconds":@(o.captured.load()),@"sourceCapturedAtSeconds":@(o.sourceCaptured.load()),@"sourceBracketSeconds":@(o.sourceBracket.load()),@"outputPresentationHostSeconds":@(o.outputHost.load()),
      @"commandedRate":@(o.commandRate.load()),@"commandEffectiveAtSeconds":@(o.commandAt.load()),@"commandAcceptedAtSeconds":@(o.commandAccepted.load()),
      @"maximumRenderDurationSeconds":@(o.maxRenderDuration.load()),@"observedFailureCode":@(o.failure.load()),@"failureCode":@(s->failure.load()),@"renderingSource":@(o.active.load()!=0),@"renderStatus":@(o.renderStatus.load()),
      @"outputPresentationEndSeconds":@(o.presentationEnd.load()),@"leaseAtCallbackSeconds":@(o.leaseAtCallback.load()),@"deadlineAtCallbackSeconds":@(o.deadlineAtCallback.load()),
      @"maximumCallbackWorkDurationSeconds":@(o.maxCallbackWorkDuration.load()),@"callbackDurationScope":@"callback entry through capture and history publication; final snapshot/return gate is additionally enforced",
      @"maximumSourceBracketSeconds":@(o.maximumSourceBracket.load()),@"returnedPreMasterPeak":@(o.returnedPeak.load()),@"maximumReturnedPreMasterPeak":@(o.maximumReturnedPeak.load()),
      @"returnedActiveOutputFrames":@(o.returnedActiveFrames.load()),@"lastNonzeroOutputFrame":@(o.lastNonzeroOutputFrame.load()),@"lastNonzeroPresentationHostSeconds":@(o.lastNonzeroPresentation.load()),
      @"postEOFRenderedOutputFrames":@(o.postEOFFrames.load()),@"completionPendingPresentation":@(o.completionPending.load()!=0),
      @"finalReturnedPresentationEndSeconds":@(o.finalReturnedPresentationEnd.load()),@"completionLatchedAtSeconds":@(o.completionLatchedAt.load()),@"completionPresentationObservedAtSeconds":@(o.completionPresentedAt.load()),
      @"finalReturnedPreMasterPeak":@(o.finalReturnedPeak.load()),@"finalReturnedQuantumFrames":@(o.finalReturnedQuantumFrames.load()),
      @"renderErrors":@(o.renderErrors.load()),@"shortBuffers":@(o.shortBuffers.load()),@"zeroOutputBuffers":@(o.zeroBuffers.load()),@"observedStoppedGeneration":@(o.stoppedGeneration.load()),
      @"controlGeneration":@(s->generation.load()),@"controlStopped":@(s->stopped.load()),
      @"controlLeaseSeconds":@(s->lease.load()),@"controlDeadlineSeconds":@(s->deadline.load()),
      @"cancellationPendingStops":@(s->pendingStops?s->pendingStops->load():0),@"decodedPCMBytes":@(_decodedBytes),
      @"expectedCancellationGeneration":@(s->expectedCancellation),@"cancellationGeneration":@(s->cancellation?s->cancellation->load():0),
      @"configuredInputLatencySeconds":@(s->inputLatencyFrames/kSampleRate),@"configuredOutputLatencySeconds":@(s->outputLatencyFrames/kSampleRate),
      @"drainRule":@"At least twice configured block length of whole guaranteed post-EOF zero-input calls, then a later exact-zero process call and returned quantum",
      @"deviceOutputLatencySeconds":@(_outputLatency),@"ioBufferDurationSeconds":@(_ioDuration),
      @"originalChannelCounts":_inputChannels?:@[],@"decoderReadCounts":_decoderReadCounts?:@[],@"decodedFramesPerTrack":@(s->sourceEndFrameCount),@"PCMChannelMapping":@"mono copied equally to left/right; stereo left/right preserved; no normalization",
      @"timingDomain":@"authored read, explicit processing-center counts, and actually past returned-output endpoints remain separate; no acoustic qualification",
      @"rateEvidence":@"actual supplied integer input counts and completed output counts, with cumulative rounding; no native rate-getter claim",
      @"expiryQualification":@"RemoteIO presentation-end conservative whole-quantum gate; acoustic timing unqualified"};
    if(first==o.sequence.load(std::memory_order_seq_cst))return result;
  }
  // A bounded copy miss must not hide fresh STOP/failure/expiry intent. These
  // atomic controls carry no new playback position or renewed observation time.
  const bool observed=s->observed.sequence.load()!=0;
  return @{@"valid":@NO,@"snapshotKind":observed?@"control-only-contention":@"control-only-not-yet-observed",
    @"reason":@"Snapshot changed during bounded copy",@"readRequestedAtSeconds":@(s->now()),@"nativeHostTickSeconds":@(s->timeScale),@"renderSampleRate":@(kSampleRate),
    @"failureCode":@(s->failure.load()),@"controlStopped":@(s->stopped.load()),@"controlGeneration":@(s->generation.load()),
    @"cancellationGeneration":@(s->cancellation?s->cancellation->load():0),@"expectedCancellationGeneration":@(s->expectedCancellation),
    @"cancellationPendingStops":@(s->pendingStops?s->pendingStops->load():0),
    @"controlLeaseSeconds":@(s->lease.load()),@"controlDeadlineSeconds":@(s->deadline.load())};
}
- (NSDictionary<NSString *,id> *)finishCaptureAtDirectory:(NSURL *)directory error:(NSError **)error {
  if(!_state || !_state->capture.enabled() || !_state->stopped.load() ||
     _state->observed.stoppedGeneration.load()!=_state->generation.load()) {
    fail(error,@"Capture export requires a callback-observed stopped generation");return nil;
  }
  [self shutdown]; // No capture/PCM reader can race export after hardware quiescence.
  State *s=_state.get();auto &capture=s->capture;
  if(capture.overflow){fail(error,@"Bounded capture storage overflowed");return nil;}
  if(![[NSFileManager defaultManager] createDirectoryAtURL:directory withIntermediateDirectories:YES attributes:nil error:error])return nil;
  NSMutableArray *chunks=[NSMutableArray arrayWithCapacity:capture.chunkCount];
  for(uint64_t i=0;i<capture.chunkCount;++i) {
    const auto &c=capture.chunks[i];
    [chunks addObject:@{@"captureOffsetFrames":@(c.captureOffsetFrames),@"frameCount":@(c.frameCount),@"outputFrameStart":@(c.outputFrameStart),
      @"remoteIOHostStartSeconds":@(c.remoteIOHostStartSeconds),@"remoteIOHostEndSeconds":@(c.remoteIOHostEndSeconds),@"callbackCapturedAtSeconds":@(c.callbackCapturedAtSeconds),
      @"sourceFramesBefore":@(c.sourceFramesBefore),@"sourceFramesAfter":@(c.sourceFramesAfter),@"sourceLastCapturedAtSeconds":@(c.sourceLastCapturedAtSeconds),
      @"commandedRate":@(c.commandedRate),@"commandEffectiveAtSeconds":@(c.commandEffectiveAtSeconds),@"commandAcceptedAtSeconds":@(c.commandAcceptedAtSeconds),
      @"processingFrameStart":@(c.processingFrameStart),@"processingFrameEnd":@(c.processingFrameEnd),
      @"virtualInputFramesIncludingZeroPadding":@(c.virtualInputFrames),@"wholePostEOFZeroInputFrames":@(c.wholeZeroInputFrames),
      @"mappedSourceStartFrame":@(c.mappedSourceStart),@"mappedSourceEndFrame":@(c.mappedSourceEnd),@"mappedSourceValid":@(c.mappedSourceValid),@"algorithmDrainProven":@(c.drainProven),
      @"generation":@(c.generation),@"gateAllowed":@(c.gateAllowed),@"stopped":@(c.stopped),@"renderStatus":@(c.renderStatus)}];
  }
  NSMutableArray *events=[NSMutableArray arrayWithCapacity:capture.rateEventCount];
  for(uint64_t i=0;i<capture.rateEventCount;++i) {
    const auto &e=capture.rateEvents[i];[events addObject:@{@"outputFrame":@(e.outputFrame),@"commandedRate":@(e.commandedRate),@"effectiveAtSeconds":@(e.effectiveAtSeconds),@"acceptedAtSeconds":@(e.acceptedAtSeconds),@"remoteIOPresentationSeconds":@(e.remoteIOPresentationSeconds),
      @"processingOutputFrame":@(e.processingOutputFrame),@"processingRenderHostSeconds":@(e.processingRenderHostSeconds)}];
  }
  NSMutableArray *sourceCalls=[NSMutableArray arrayWithCapacity:capture.sourceCallCount];
  for(uint64_t i=0;i<capture.sourceCallCount;++i) {
    const auto &c=capture.sourceCalls[i];
    [sourceCalls addObject:@{@"sequence":@(i+1),@"inputFrames":@(c.requestedFrames),@"authoredCursorBefore":@(c.cursorBefore),@"authoredCursorAfter":@(c.cursorAfter),
      @"processingBeforeSeconds":@(c.beforeSeconds),@"processingAfterSeconds":@(c.afterSeconds),@"seek":@(c.seek),
      @"virtualCursorBefore":@(c.virtualCursorBefore),@"virtualCursorAfter":@(c.virtualCursorAfter),
      @"processingFrameStart":@(c.processingFrameStart),@"processingFrameEnd":@(c.processingFrameEnd),
      @"processingSourceBefore":@(c.processingSourceBefore),@"processingSourceAfter":@(c.processingSourceAfter),
      @"wholeZeroInputBefore":@(c.wholeZeroInputBefore),@"wholeZeroInputAfter":@(c.wholeZeroInputAfter),
      @"guaranteedWholeZeroInput":@(c.guaranteedWholeZeroInput),@"knownDrainedBeforeCall":@(c.knownDrainedBeforeCall)}];
  }
  NSDictionary *report=@{@"schema":@"explicit-stretch-marker-capture-v1",@"sampleRate":@48000,@"channels":@2,@"sampleFormat":@"float32-le-interleaved",
    @"audioFile":@"output-pre-master.f32le",@"capturedFrames":@(capture.writtenFrames),@"capacityFrames":@(capture.capacityFrames),@"overflow":@(capture.overflow),
    @"sourceFrameCount":@(s->sourceEndFrameCount),@"sourceStartScheduledSeconds":@(s->start.load()),
    @"blockFrames":@(s->blockFrames),@"intervalFrames":@(s->intervalFrames),@"splitComputation":@NO,
    @"inputLatencyFrames":@(s->inputLatencyFrames),@"outputLatencyFrames":@(s->outputLatencyFrames),@"deviceOutputLatencySeconds":@(_outputLatency),@"ioBufferDurationSeconds":@(_ioDuration),
    @"chunks":chunks,@"rateEvents":events,@"sourceCallbacks":sourceCalls,@"terminalObservation":[self snapshot],
    @"timingAdmissible":@NO,@"scope":@"Generated muted diagnostic fixture; actual authorized pre-master samples, never acoustic capture",
    @"sourceFrameMeaning":@"Authored read cursor excludes zero padding and is separate from exact processing-center counts and gate-committed returned source mapping",
    @"mappingMeaning":@"Algorithm-defined program-source coordinate from actual input/output count spans shifted by documented output latency; waveform feature timing and acoustic timing remain separately unqualified",
    @"rateEventMeaning":@"Command applied at processingRenderHostSeconds; corresponding future output coordinate is remoteIOPresentationSeconds. The command is not a native rate readback."};
  NSData *audio=[NSData dataWithBytesNoCopy:capture.output.data() length:capture.writtenFrames*2*sizeof(float) freeWhenDone:NO];
  if(![audio writeToURL:[directory URLByAppendingPathComponent:@"output-pre-master.f32le"] options:NSDataWritingAtomic error:error])return nil;
  NSData *json=[NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingSortedKeys error:error];
  if(!json || ![json writeToURL:[directory URLByAppendingPathComponent:@"capture.json"] options:NSDataWritingAtomic error:error])return nil;
  return report;
}
- (void)shutdown {
  if(_state)_state->fail(ExplicitStop);
  // Quiesce hardware callbacks before releasing blocks, PCM pointers or state.
  if(_io){AudioOutputUnitStop(_io);AudioUnitUninitialize(_io);AudioComponentInstanceDispose(_io);_io=NULL;}
  _buffers=nil;
  if(_state)_state->tracks.clear();
}
- (void)dealloc {[self shutdown];}
+ (NSDictionary<NSString *,id> *)testFinalBufferGate {
  State state;state.lease.store(100);state.deadline.store(100);
  float a[16],b[16];StereoList list{};list.mNumberBuffers=2;
  list.mBuffers[0]={1,sizeof(a),a};list.mBuffers[1]={1,sizeof(b),b};
  auto fill=[&](){std::fill_n(a,16,1.0f);std::fill_n(b,16,-1.0f);};
  auto silent=[&](){for(int i=0;i<16;++i)if(a[i]!=0 || b[i]!=0)return false;return true;};
  fill();state.stopped.store(true);bool before=!gate(&state,1,1,reinterpret_cast<AudioBufferList *>(&list))&&silent();
  state.stopped.store(false);fill();bool allowed=gate(&state,1,1,reinterpret_cast<AudioBufferList *>(&list));
  // Simulates a generation flip after rendering wrote a known nonzero buffer.
  state.generation.store(2);bool after=allowed&&!gate(&state,1,1,reinterpret_cast<AudioBufferList *>(&list))&&silent();
  fill();state.generation.store(1);state.lease.store(0.5);bool lease=!gate(&state,1,1,reinterpret_cast<AudioBufferList *>(&list))&&silent();
  return @{@"scope":@"Known nonzero in-memory final buffer, no audio output",@"stopBeforeRenderZeros":@(before),@"generationFlipAfterRenderZeros":@(after),@"expiredLeaseZeros":@(lease)};
}
@end
