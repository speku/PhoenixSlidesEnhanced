@import Cocoa;

NS_ASSUME_NONNULL_BEGIN

// Paths passed to these functions have already been resolved by the browser.
BOOL DYVideoUsesFrameStreamByDefault(NSString *resolvedPath);

// Call on a thumbnail worker.
CGImageRef _Nullable DYCreateVideoPoster(NSString *resolvedPath, double fraction,
									   NSSize maximumSize, NSSize *outPixelSize) CF_RETURNS_RETAINED;

@interface DYVideoFrameStream : NSObject
- (void)cancel;
@end

// Non-canceled requests complete on the main queue with a borrowed frame or NULL.
DYVideoFrameStream *DYRequestVideoFrame(NSString *resolvedPath, double fraction, NSSize maximumSize,
										void (^completion)(CGImageRef _Nullable frame));

// Reuses the cached animation across thumbnail sizes unless regenerate is set.
// Non-canceled requests complete on the main queue with a local GIF URL or nil.
DYVideoFrameStream *DYRequestVideoThumbnailGIF(NSString *resolvedPath, NSSize maximumSize,
											  NSInteger durationSeconds, NSInteger framesPerSecond, BOOL regenerate,
											  void (^completion)(NSURL * _Nullable gifURL));

// The frame is borrowed during the callback, which runs on the main queue.
DYVideoFrameStream *DYStartVideoFrameStream(NSString *resolvedPath, double fraction,
										   NSSize maximumSize, void (^frameHandler)(CGImageRef frame));

// Main-thread view for playing a video as a slide. A completed video stays visible until stopped.
@interface DYSlideshowVideoView : NSView
@property (nonatomic, readonly) NSTimeInterval playbackDuration; // 0 until known
@property (nonatomic, readonly) NSTimeInterval playbackTime;
@property (nonatomic, readonly) BOOL playbackPaused;
@property (nonatomic, readonly) BOOL playbackEnded;
- (void)playVideoAtPath:(NSString *)resolvedPath completion:(void (^)(BOOL success))completion;
- (void)setPlaybackPaused:(BOOL)paused;
- (void)seekToFraction:(double)fraction;
- (void)stopPlayback;
@end

NS_ASSUME_NONNULL_END
