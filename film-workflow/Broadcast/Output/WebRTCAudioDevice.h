// WebRTC M156 includes the custom audio device implementation on macOS, but
// only forward declares RTCAudioDevice in its Mac headers. Declare the same
// device interface used by the iOS slice and its PCM callbacks.
#import <AudioToolbox/AudioToolbox.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef OSStatus (^RTCAudioDeviceRenderRecordedDataBlock)(
    AudioUnitRenderActionFlags *, const AudioTimeStamp *, NSInteger, UInt32,
    AudioBufferList *, void * _Nullable);
typedef OSStatus (^RTCAudioDeviceDeliverRecordedDataBlock)(
    AudioUnitRenderActionFlags *, const AudioTimeStamp *, NSInteger, UInt32,
    const AudioBufferList * _Nullable, void * _Nullable,
    NS_NOESCAPE RTCAudioDeviceRenderRecordedDataBlock _Nullable);

typedef OSStatus (^RTCAudioDeviceGetPlayoutDataBlock)(
    AudioUnitRenderActionFlags *, const AudioTimeStamp *, NSInteger, UInt32, AudioBufferList *);

@protocol RTCAudioDeviceDelegate <NSObject>
@property(readonly) RTCAudioDeviceGetPlayoutDataBlock getPlayoutData;
@property(readonly) RTCAudioDeviceDeliverRecordedDataBlock deliverRecordedData;
@end

@protocol RTCAudioDevice <NSObject>
@property(readonly) double deviceInputSampleRate, deviceOutputSampleRate;
@property(readonly) NSTimeInterval inputIOBufferDuration, outputIOBufferDuration;
@property(readonly) NSInteger inputNumberOfChannels, outputNumberOfChannels;
@property(readonly) NSTimeInterval inputLatency, outputLatency;
@property(readonly) BOOL isInitialized, isPlayoutInitialized, isRecordingInitialized, isPlaying, isRecording;
- (BOOL)initializeWithDelegate:(id<RTCAudioDeviceDelegate>)delegate;
- (BOOL)terminateDevice;
- (BOOL)initializePlayout;
- (BOOL)startPlayout;
- (BOOL)stopPlayout;
- (BOOL)initializeRecording;
- (BOOL)startRecording;
- (BOOL)stopRecording;
@end

NS_ASSUME_NONNULL_END
