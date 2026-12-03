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

// The frame is borrowed during the callback, which runs on the main queue.
DYVideoFrameStream *DYStartVideoFrameStream(NSString *resolvedPath, double fraction,
										   NSSize maximumSize, void (^frameHandler)(CGImageRef frame));

NS_ASSUME_NONNULL_END
