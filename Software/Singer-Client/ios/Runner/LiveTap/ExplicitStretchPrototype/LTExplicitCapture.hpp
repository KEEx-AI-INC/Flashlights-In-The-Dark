#pragma once
#include <array>
#include <vector>
#include <cstdint>
#include <algorithm>

// Diagnostic-only bounded storage. Allocate before RemoteIO starts. The audio
// callback performs indexed POD/float writes only; export after quiescence.
struct LTExplicitChunk {
  uint64_t captureOffsetFrames=0, outputFrameStart=0, sourceFramesBefore=0, sourceFramesAfter=0, generation=0;
  uint32_t frameCount=0;
  double remoteIOHostStartSeconds=0, remoteIOHostEndSeconds=0, callbackCapturedAtSeconds=0,
    sourceLastCapturedAtSeconds=0, commandedRate=1, commandEffectiveAtSeconds=0, commandAcceptedAtSeconds=0;
  double mappedSourceStart=0, mappedSourceEnd=0;
  uint64_t processingFrameStart=0,processingFrameEnd=0,virtualInputFrames=0,wholeZeroInputFrames=0;
  bool mappedSourceValid=false,drainProven=false;
  bool gateAllowed=false, stopped=false;
  int renderStatus=0;
};
struct LTExplicitRateEvent {
  uint64_t outputFrame=0, processingOutputFrame=0;
  double commandedRate=1, effectiveAtSeconds=0, acceptedAtSeconds=0, remoteIOPresentationSeconds=0, processingRenderHostSeconds=0;
};
struct LTExplicitSourceCall {
  uint64_t cursorBefore=0,cursorAfter=0,hostTimeTicks=0;
  uint32_t requestedFrames=0,timestampFlags=0;
  double beforeSeconds=0,afterSeconds=0,sampleTime=0,hostTimeSeconds=0,rateScalar=0;
  bool active=false;
  uint64_t virtualCursorBefore=0,virtualCursorAfter=0,processingFrameStart=0,processingFrameEnd=0,wholeZeroInputBefore=0,wholeZeroInputAfter=0;
  double processingSourceBefore=0,processingSourceAfter=0;
  bool guaranteedWholeZeroInput=false,knownDrainedBeforeCall=false,seek=false;
};
struct LTExplicitCapture {
  std::vector<float> output;
  std::vector<LTExplicitChunk> chunks;
  std::vector<LTExplicitRateEvent> rateEvents;
  std::vector<LTExplicitSourceCall> sourceCalls;
  std::array<float,8192> pending{};
  uint64_t capacityFrames=0, writtenFrames=0, chunkCount=0, rateEventCount=0,sourceCallCount=0;
  bool overflow=false;
  void prepare(uint64_t capacity) {
    capacityFrames=capacity;
    if(!capacity)return;
    output.resize(capacity*2);chunks.resize(32768);rateEvents.resize(128);sourceCalls.resize(32768);
  }
  bool enabled() const {return capacityFrames>0;}
  bool canWrite(uint32_t count) const {return count<=4096 && writtenFrames+count<=capacityFrames && chunkCount<chunks.size();}
  void stash(uint32_t channel,uint32_t frame,float value) {if(enabled())pending[frame*2+channel]=value;}
  void event(const LTExplicitRateEvent &event) {
    if(!enabled())return;
    if(rateEventCount>=rateEvents.size()){overflow=true;return;}
    rateEvents[rateEventCount++]=event;
  }
  void source(const LTExplicitSourceCall &call) {
    if(!enabled())return;
    if(sourceCallCount>=sourceCalls.size()){overflow=true;return;}
    sourceCalls[sourceCallCount++]=call;
  }
  void commit(LTExplicitChunk chunk) {
    if(!enabled())return;
    if(!canWrite(chunk.frameCount)){overflow=true;return;}
    chunk.captureOffsetFrames=writtenFrames;
    float *destination=output.data()+writtenFrames*2;
    if(chunk.gateAllowed)std::copy_n(pending.data(),chunk.frameCount*2,destination);
    else std::fill_n(destination,chunk.frameCount*2,0.0f);
    chunks[chunkCount++]=chunk;writtenFrames+=chunk.frameCount;
  }
};
