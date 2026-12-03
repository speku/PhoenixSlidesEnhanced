#import "DYMatroska.h"
#include <errno.h>
#include <stdatomic.h>
#include <unistd.h>

static const int PreviewFrameRate = 24;

BOOL DYVideoUsesFrameStream(NSString *resolvedPath) {
	return [resolvedPath.pathExtension.lowercaseString isEqualToString:@"mkv"];
}

@interface DYVideoFrameStream ()
@property (atomic, strong) NSTask *task;
@property (nonatomic, readonly, getter=isCancelled) BOOL cancelled;
- (BOOL)waitUntilPresentationTime:(dispatch_time_t)deadline;
- (void)deliverFrameData:(NSData *)data size:(NSSize)size handler:(void (^)(CGImageRef))handler;
@end

static CGImageRef CreateFrameImage(NSData *data, NSSize size) CF_RETURNS_RETAINED;

@implementation DYVideoFrameStream {
	_Atomic BOOL _cancelled;
	_Atomic BOOL _framePending;
	dispatch_semaphore_t _cancelSignal;
}

- (instancetype)init {
	if (self = [super init])
		_cancelSignal = dispatch_semaphore_create(0);
	return self;
}

- (BOOL)isCancelled {
	return atomic_load(&_cancelled);
}

- (void)cancel {
	if (atomic_exchange(&_cancelled, YES)) return;
	dispatch_semaphore_signal(_cancelSignal);
	NSTask *task = self.task;
	if (task.running) [task terminate];
}

- (BOOL)waitUntilPresentationTime:(dispatch_time_t)deadline {
	dispatch_semaphore_wait(_cancelSignal, deadline);
	return !self.isCancelled;
}

- (void)deliverFrameData:(NSData *)data size:(NSSize)size handler:(void (^)(CGImageRef))handler {
	// If AppKit is busy, keep one pending frame and drop incoming frames.
	if (atomic_exchange(&_framePending, YES)) return;
	CGImageRef image = CreateFrameImage(data, size);
	dispatch_async(dispatch_get_main_queue(), ^{
		atomic_store(&self->_framePending, NO);
		if (image) {
			if (!self.isCancelled) handler(image);
			CGImageRelease(image);
		}
	});
}
@end

static NSTask *StartHelper(NSString *name, NSArray<NSString *> *arguments, NSPipe *output, DYVideoFrameStream *stream) {
	if (stream.isCancelled) return nil;
	NSURL *helperURL = [NSBundle.mainBundle.bundleURL URLByAppendingPathComponent:@"Contents/Helpers" isDirectory:YES];
	helperURL = [helperURL URLByAppendingPathComponent:name isDirectory:NO];
	NSTask *task = [[NSTask alloc] init];
	task.executableURL = helperURL;
	task.arguments = arguments;
	task.standardInput = NSFileHandle.fileHandleWithNullDevice;
	task.standardError = NSFileHandle.fileHandleWithNullDevice;
	task.standardOutput = output;
	if (![task launchAndReturnError:NULL]) return nil;

	stream.task = task;
	if (stream.isCancelled && task.running) [task terminate];
	return task;
}

typedef struct {
	NSSize pixelSize;
	double duration;
	double videoDuration;
} MatroskaInfo;

static double StreamDuration(NSDictionary *video) {
	double duration = [video[@"duration"] doubleValue];
	if (duration > 0) return duration;

	// Matroska commonly keeps the stream duration in an HH:MM:SS tag.
	NSArray<NSString *> *parts = [video[@"tags"][@"DURATION"] componentsSeparatedByString:@":"];
	if (parts.count != 3) return 0;
	return 3600 * parts[0].doubleValue + 60 * parts[1].doubleValue + parts[2].doubleValue;
}

static MatroskaInfo LoadMatroskaInfo(NSString *path, DYVideoFrameStream *stream) {
	NSPipe *output = [NSPipe pipe];
	NSTask *task = StartHelper(@"ffprobe", @[
		@"-v", @"error", @"-protocol_whitelist", @"file,pipe",
		@"-select_streams", @"V:0", @"-of", @"json",
		@"-show_entries", @"stream=width,height,sample_aspect_ratio,duration:stream_tags=rotate,DURATION:stream_side_data=rotation:format=duration",
		@"-f", @"matroska", @"-i", path,
	], output, stream);
	MatroskaInfo info = {0};
	if (!task) return info;

	NSData *data = [output.fileHandleForReading readDataToEndOfFile];
	[task waitUntilExit];
	stream.task = nil;
	if (task.terminationStatus || stream.isCancelled) return info;
	NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
	NSDictionary *video = [json[@"streams"] firstObject];
	double videoDuration = StreamDuration(video);
	double duration = [json[@"format"][@"duration"] doubleValue];
	if (!isfinite(duration) || duration <= 0) duration = videoDuration;

	double width = [video[@"width"] doubleValue];
	double height = [video[@"height"] doubleValue];
	NSArray<NSString *> *aspect = [video[@"sample_aspect_ratio"] componentsSeparatedByString:@":"];
	if (aspect.count == 2 && aspect[0].doubleValue > 0 && aspect[1].doubleValue > 0)
		width *= aspect[0].doubleValue / aspect[1].doubleValue;

	double rotation = [video[@"tags"][@"rotate"] doubleValue];
	for (NSDictionary *sideData in video[@"side_data_list"]) {
		if (sideData[@"rotation"]) {
			rotation = [sideData[@"rotation"] doubleValue];
			break;
		}
	}
	if (fabs(fmod(fabs(rotation), 180) - 90) < 1)
		info.pixelSize = NSMakeSize(height, width);
	else
		info.pixelSize = NSMakeSize(width, height);
	info.duration = isfinite(duration) && duration > 0 ? duration : 0;
	info.videoDuration = isfinite(videoDuration) && videoDuration > 0 ? MIN(videoDuration, info.duration) : info.duration;
	return info;
}

static NSSize FrameSize(NSSize pixelSize, NSSize maximumSize) {
	if (!isfinite(pixelSize.width) || !isfinite(pixelSize.height) || pixelSize.width <= 0 || pixelSize.height <= 0)
		return NSZeroSize;
	if (!isfinite(maximumSize.width) || !isfinite(maximumSize.height) || maximumSize.width <= 0 || maximumSize.height <= 0)
		maximumSize = NSMakeSize(160, 120);
	double scale = MIN(1, MIN(MIN(maximumSize.width, 2048) / pixelSize.width,
							  MIN(maximumSize.height, 2048) / pixelSize.height));
	return NSMakeSize(MAX(1, round(pixelSize.width * scale)), MAX(1, round(pixelSize.height * scale)));
}

static NSTask *StartDecoder(NSString *path, double startTime, NSSize size,
						   BOOL oneFrame, BOOL paced, NSPipe *output, DYVideoFrameStream *stream) {
	NSMutableString *filters = [NSMutableString string];
	// Round later samples up so the first frame survives conversion to the preview frame rate.
	if (paced) [filters appendFormat:@"fps=%d:start_time=0:round=up,", PreviewFrameRate];
	[filters appendFormat:@"scale=%.0f:%.0f,setsar=1,format=bgra", size.width, size.height];
	NSMutableArray<NSString *> *arguments = [@[
		@"-v", @"error", @"-nostdin", @"-protocol_whitelist", @"file,pipe", @"-filter_threads", @"1",
		@"-threads", @"2", @"-ss", [NSString stringWithFormat:@"%.6f", startTime], @"-f", @"matroska", @"-i", path,
		@"-map", @"0:V:0", @"-an", @"-sn", @"-dn", @"-vf", filters, @"-fps_mode", @"passthrough",
		@"-c:v", @"rawvideo", @"-threads", @"1", @"-f", @"rawvideo",
	] mutableCopy];
	if (oneFrame) [arguments addObjectsFromArray:@[@"-frames:v", @"1"]];
	[arguments addObject:@"pipe:1"];
	return StartHelper(@"ffmpeg", arguments, output, stream);
}

static NSData *ReadFrame(int descriptor, NSSize size) {
	NSUInteger remaining = (NSUInteger)size.width * (NSUInteger)size.height * 4;
	NSMutableData *data = [NSMutableData dataWithLength:remaining];
	uint8_t *destination = data.mutableBytes;
	while (remaining) {
		ssize_t count = read(descriptor, destination, remaining);
		if (count < 0 && errno == EINTR) continue;
		if (count <= 0) return nil;
		destination += count;
		remaining -= (NSUInteger)count;
	}
	return data;
}

static CGImageRef CreateFrameImage(NSData *data, NSSize size) {
	CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)data);
	CGColorSpaceRef colorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
	CGImageRef image = CGImageCreate(size.width, size.height, 8, 32, (size_t)size.width * 4, colorSpace,
									kCGBitmapByteOrder32Little | kCGImageAlphaNoneSkipFirst,
									provider, NULL, true, kCGRenderingIntentDefault);
	CGColorSpaceRelease(colorSpace);
	CGDataProviderRelease(provider);
	return image;
}

static NSData *ReadPosterData(NSString *path, double startTime, NSSize size, BOOL lastFrame, DYVideoFrameStream *stream) {
	NSPipe *output = [NSPipe pipe];
	NSTask *task = StartDecoder(path, startTime, size, !lastFrame, NO, output, stream);
	if (!task) return nil;

	NSData *result;
	while (!stream.isCancelled) {
		@autoreleasepool {
			NSData *data = ReadFrame(output.fileHandleForReading.fileDescriptor, size);
			if (!data) break;
			result = data;
			if (!lastFrame) break;
		}
	}
	[output.fileHandleForReading closeFile];
	[task waitUntilExit];
	stream.task = nil;
	return result;
}

static double VideoSeekTime(MatroskaInfo info, double fraction) {
	return info.duration * MAX(0, MIN(1, fraction));
}

CGImageRef DYCreateMatroskaPoster(NSString *path, double fraction, NSSize maximumSize, NSSize *outPixelSize) {
	MatroskaInfo info = LoadMatroskaInfo(path, nil);
	*outPixelSize = info.pixelSize;
	NSSize size = FrameSize(info.pixelSize, maximumSize);
	if (info.duration <= 0 || NSEqualSizes(size, NSZeroSize)) return NULL;

	double startTime = VideoSeekTime(info, fraction);
	NSData *frame;
	if (startTime < info.videoDuration)
		frame = ReadPosterData(path, startTime, size, NO, nil);
	// A seek at the end can be past the final frame's timestamp.
	if (!frame)
		frame = ReadPosterData(path, MAX(0, info.videoDuration - 2), size, YES, nil);
	return frame ? CreateFrameImage(frame, size) : NULL;
}

DYVideoFrameStream *DYStartVideoFrameStream(NSString *path, double fraction, NSSize maximumSize, void (^frameHandler)(CGImageRef)) {
	DYVideoFrameStream *stream = [[DYVideoFrameStream alloc] init];
	static dispatch_queue_t playbackQueue;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		playbackQueue = dispatch_queue_create("net.blyt.phoenixslides.video-preview", DISPATCH_QUEUE_SERIAL);
	});
	dispatch_async(playbackQueue, ^{
		MatroskaInfo info = LoadMatroskaInfo(path, stream);
		NSSize size = FrameSize(info.pixelSize, maximumSize);
		if (stream.isCancelled || info.duration <= 0 || NSEqualSizes(size, NSZeroSize)) return;
		double startTime = VideoSeekTime(info, fraction);

		BOOL deliveredFrame = NO;
		if (startTime < info.videoDuration) {
			NSPipe *output = [NSPipe pipe];
			NSTask *task = StartDecoder(path, startTime, size, NO, YES, output, stream);
			if (!task) return;
			dispatch_time_t deadline = DISPATCH_TIME_NOW;
			while (!stream.isCancelled) {
				@autoreleasepool {
					NSData *data = ReadFrame(output.fileHandleForReading.fileDescriptor, size);
					if (!data || ![stream waitUntilPresentationTime:deadline]) break;
					[stream deliverFrameData:data size:size handler:frameHandler];
					deliveredFrame = YES;
					deadline = dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / PreviewFrameRate);
				}
			}
			[output.fileHandleForReading closeFile];
			[task waitUntilExit];
			stream.task = nil;
		}
		if (!deliveredFrame && !stream.isCancelled) {
			NSData *frame = ReadPosterData(path, MAX(0, info.videoDuration - 2), size, YES, stream);
			if (frame) [stream deliverFrameData:frame size:size handler:frameHandler];
		}
	});
	return stream;
}
