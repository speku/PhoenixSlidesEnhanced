#import "DYVideoPreview.h"
#include <errno.h>
#include <stdatomic.h>
#include <sys/stat.h>
#include <unistd.h>

@import VideoToolbox;

static const int PreviewFrameRate = 24;

BOOL DYVideoUsesFrameStreamByDefault(NSString *resolvedPath) {
	NSString *extension = resolvedPath.pathExtension.lowercaseString;
	return ![extension isEqualToString:@"mp4"] && ![extension isEqualToString:@"mov"] &&
		![extension isEqualToString:@"m4v"];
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

@interface DYVideoPreviewInfo : NSObject {
@public
	NSSize pixelSize;
	double duration;
	double videoDuration;
	NSInteger streamIndex;
	NSString *codecName;
	BOOL supportsHardwareDecode;
	BOOL isMPEGProgramStream;
}
@property (atomic) BOOL hardwareDecodeFailed;
@end

@implementation DYVideoPreviewInfo
@end

static BOOL VideoToolboxSupportsCodec(NSString *name) {
	static NSDictionary<NSString *, NSNumber *> *codecTypes;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		codecTypes = @{
			@"av1": @(kCMVideoCodecType_AV1),
			@"h263": @(kCMVideoCodecType_H263),
			@"h264": @(kCMVideoCodecType_H264),
			@"hevc": @(kCMVideoCodecType_HEVC),
			@"mpeg1video": @(kCMVideoCodecType_MPEG1Video),
			@"mpeg2video": @(kCMVideoCodecType_MPEG2Video),
			@"mpeg4": @(kCMVideoCodecType_MPEG4Video),
			@"prores": @(kCMVideoCodecType_AppleProRes422),
			@"vp9": @(kCMVideoCodecType_VP9),
		};
	});
	CMVideoCodecType type = [codecTypes[name] unsignedIntValue];
	if (!type) return NO;
	VTRegisterSupplementalVideoDecoderIfAvailable(type);
	return VTIsHardwareDecodeSupported(type);
}

static NSString *VideoInfoCacheKey(NSString *path) {
	struct stat attributes;
	if (stat(path.fileSystemRepresentation, &attributes) || !S_ISREG(attributes.st_mode)) return nil;
	return [NSString stringWithFormat:@"%@:%d:%llu:%lld:%lld:%ld", path, attributes.st_dev,
			(unsigned long long)attributes.st_ino, (long long)attributes.st_size,
			(long long)attributes.st_mtimespec.tv_sec, attributes.st_mtimespec.tv_nsec];
}

static double StreamDuration(NSDictionary *video) {
	double duration = [video[@"duration"] doubleValue];
	if (duration > 0) return duration;

	// Matroska commonly keeps the stream duration in an HH:MM:SS tag.
	NSArray<NSString *> *parts = [video[@"tags"][@"DURATION"] componentsSeparatedByString:@":"];
	if (parts.count != 3) return 0;
	return 3600 * parts[0].doubleValue + 60 * parts[1].doubleValue + parts[2].doubleValue;
}

static DYVideoPreviewInfo *LoadVideoInfo(NSString *path, DYVideoFrameStream *stream) {
	static NSCache<NSString *, DYVideoPreviewInfo *> *cache;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		cache = [[NSCache alloc] init];
		cache.countLimit = 128;
	});
	NSString *key = VideoInfoCacheKey(path);
	if (!key || stream.isCancelled) return nil;
	DYVideoPreviewInfo *info = [cache objectForKey:key];
	if (info) return info;

	NSPipe *output = [NSPipe pipe];
	NSTask *task = StartHelper(@"ffprobe", @[
		@"-v", @"error", @"-protocol_whitelist", @"file,pipe",
		@"-select_streams", @"V:0", @"-of", @"json",
		@"-show_entries", @"stream=index,codec_name,width,height,sample_aspect_ratio,duration:stream_tags=rotate,DURATION:stream_side_data=rotation:format=duration,format_name",
		@"-i", path,
	], output, stream);
	if (!task) return nil;

	NSData *data = [output.fileHandleForReading readDataToEndOfFile];
	[task waitUntilExit];
	stream.task = nil;
	if (task.terminationStatus || stream.isCancelled) return nil;
	NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
	NSDictionary *video = [json[@"streams"] firstObject];
	if (!video[@"index"] || !video[@"codec_name"]) return nil;
	double videoDuration = StreamDuration(video);
	double duration = [json[@"format"][@"duration"] doubleValue];
	if (!isfinite(duration) || duration <= 0) duration = videoDuration;
	if (!isfinite(duration) || duration <= 0) return nil;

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
	info = [[DYVideoPreviewInfo alloc] init];
	info->streamIndex = [video[@"index"] integerValue];
	info->codecName = video[@"codec_name"];
	info->supportsHardwareDecode = VideoToolboxSupportsCodec(info->codecName);
	info->isMPEGProgramStream = [json[@"format"][@"format_name"] isEqualToString:@"mpeg"];
	info->pixelSize = fabs(fmod(fabs(rotation), 180) - 90) < 1 ? NSMakeSize(height, width) : NSMakeSize(width, height);
	info->duration = duration;
	info->videoDuration = isfinite(videoDuration) && videoDuration > 0 ? MIN(videoDuration, duration) : duration;
	[cache setObject:info forKey:key];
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

static NSTask *StartDecoder(NSString *path, DYVideoPreviewInfo *info, double startTime, NSSize size,
						   BOOL hardware, BOOL oneFrame, BOOL paced, NSPipe *output, DYVideoFrameStream *stream) {
	NSMutableString *filters = [NSMutableString string];
	// Round later samples up so the first frame survives conversion to the preview frame rate.
	if (paced) [filters appendFormat:@"fps=%d:start_time=0:round=up,", PreviewFrameRate];
	[filters appendFormat:@"scale=%.0f:%.0f,setsar=1,format=bgra", size.width, size.height];
	NSMutableArray<NSString *> *arguments = [@[
		@"-v", @"error", @"-nostdin", @"-protocol_whitelist", @"file,pipe", @"-filter_threads", @"1",
		@"-threads", @"2",
		[NSString stringWithFormat:@"-hwaccel:%ld", (long)info->streamIndex], hardware ? @"videotoolbox" : @"none",
	] mutableCopy];
	NSString *decoder = hardware ? info->codecName : [info->codecName isEqualToString:@"av1"] ? @"libdav1d" : nil;
	if (decoder)
		[arguments addObjectsFromArray:@[[NSString stringWithFormat:@"-c:%ld", (long)info->streamIndex], decoder]];
	if (hardware)
		[arguments addObject:@"-xerror"];
	// MPEG program streams can land inside a GOP after a byte seek. Decode a short preroll
	// and discard output until the requested timestamp without decoding the entire file.
	double preroll = info->isMPEGProgramStream ? MIN(startTime, 2.0) : 0;
	double inputSeekTime = startTime - preroll;
	if (!info->isMPEGProgramStream || inputSeekTime > 0)
		[arguments addObjectsFromArray:@[@"-ss", [NSString stringWithFormat:@"%.6f", inputSeekTime]]];
	[arguments addObjectsFromArray:@[@"-i", path]];
	if (preroll > 0)
		[arguments addObjectsFromArray:@[@"-ss", [NSString stringWithFormat:@"%.6f", preroll]]];
	[arguments addObjectsFromArray:@[
		@"-map", [NSString stringWithFormat:@"0:%ld", (long)info->streamIndex],
		@"-an", @"-sn", @"-dn", @"-vf", filters, @"-fps_mode", @"passthrough",
		@"-c:v", @"rawvideo", @"-threads", @"1", @"-f", @"rawvideo",
	]];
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

static BOOL ShouldTryHardwareDecode(DYVideoPreviewInfo *info) {
	return info->supportsHardwareDecode && !info.hardwareDecodeFailed;
}

static NSData *ReadPosterData(NSString *path, DYVideoPreviewInfo *info, double startTime, NSSize size,
							  BOOL lastFrame, BOOL hardware, DYVideoFrameStream *stream) {
	NSPipe *output = [NSPipe pipe];
	NSTask *task = StartDecoder(path, info, startTime, size, hardware, !lastFrame, NO, output, stream);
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
	// A partial decode does not establish that the last image was the final frame.
	if (lastFrame && task.terminationStatus != 0) return nil;
	return result;
}

static NSData *ReadPosterWithFallback(NSString *path, DYVideoPreviewInfo *info, double startTime,
									  NSSize size, BOOL lastFrame, DYVideoFrameStream *stream) {
	BOOL tryHardware = ShouldTryHardwareDecode(info);
	if (tryHardware) {
		NSData *frame = ReadPosterData(path, info, startTime, size, lastFrame, YES, stream);
		if (frame || stream.isCancelled) return frame;
	}
	NSData *frame = ReadPosterData(path, info, startTime, size, lastFrame, NO, stream);
	if (frame && tryHardware) info.hardwareDecodeFailed = YES;
	return frame;
}

static double VideoSeekTime(DYVideoPreviewInfo *info, double fraction) {
	return info->duration * MAX(0, MIN(1, fraction));
}

static NSData *ReadFrameAtFraction(NSString *path, DYVideoPreviewInfo *info, double fraction,
									 NSSize size, DYVideoFrameStream *stream) {
	double startTime = VideoSeekTime(info, fraction);
	NSData *frame;
	if (startTime < info->videoDuration)
		frame = ReadPosterWithFallback(path, info, startTime, size, NO, stream);
	// A seek at the end can be past the final frame's timestamp.
	if (!frame && !stream.isCancelled)
		frame = ReadPosterWithFallback(path, info, MAX(0, info->videoDuration - 2), size, YES, stream);
	return frame;
}

CGImageRef DYCreateVideoPoster(NSString *path, double fraction, NSSize maximumSize, NSSize *outPixelSize) {
	DYVideoPreviewInfo *info = LoadVideoInfo(path, nil);
	*outPixelSize = info ? info->pixelSize : NSZeroSize;
	NSSize size = FrameSize(*outPixelSize, maximumSize);
	if (NSEqualSizes(size, NSZeroSize)) return NULL;

	NSData *frame = ReadFrameAtFraction(path, info, fraction, size, nil);
	return frame ? CreateFrameImage(frame, size) : NULL;
}

static dispatch_queue_t VideoPreviewQueue(void) {
	static dispatch_queue_t queue;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		queue = dispatch_queue_create("net.blyt.phoenixslides.video-preview", DISPATCH_QUEUE_SERIAL);
	});
	return queue;
}

DYVideoFrameStream *DYRequestVideoFrame(NSString *path, double fraction, NSSize maximumSize,
										void (^completion)(CGImageRef _Nullable frame)) {
	DYVideoFrameStream *stream = [[DYVideoFrameStream alloc] init];
	dispatch_async(VideoPreviewQueue(), ^{
		DYVideoPreviewInfo *info = LoadVideoInfo(path, stream);
		if (stream.isCancelled) return;
		NSSize size = info ? FrameSize(info->pixelSize, maximumSize) : NSZeroSize;
		NSData *data = NSEqualSizes(size, NSZeroSize) ? nil : ReadFrameAtFraction(path, info, fraction, size, stream);
		if (stream.isCancelled) return;
		CGImageRef frame = data ? CreateFrameImage(data, size) : NULL;
		dispatch_async(dispatch_get_main_queue(), ^{
			if (!stream.isCancelled) completion(frame);
			if (frame) CGImageRelease(frame);
		});
	});
	return stream;
}

static BOOL PlayWithDecoder(NSString *path, DYVideoPreviewInfo *info, double startTime, NSSize size, BOOL hardware,
							DYVideoFrameStream *stream, void (^handler)(CGImageRef), NSUInteger *frameCount) {
	NSPipe *output = [NSPipe pipe];
	NSTask *task = StartDecoder(path, info, startTime, size, hardware, NO, YES, output, stream);
	if (!task) return NO;

	dispatch_time_t deadline = DISPATCH_TIME_NOW;
	while (!stream.isCancelled) {
		@autoreleasepool {
			NSData *data = ReadFrame(output.fileHandleForReading.fileDescriptor, size);
			if (!data || ![stream waitUntilPresentationTime:deadline]) break;
			[stream deliverFrameData:data size:size handler:handler];
			++*frameCount;
			deadline = dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / PreviewFrameRate);
		}
	}
	[output.fileHandleForReading closeFile];
	[task waitUntilExit];
	stream.task = nil;
	return task.terminationStatus == 0;
}

DYVideoFrameStream *DYStartVideoFrameStream(NSString *path, double fraction, NSSize maximumSize, void (^frameHandler)(CGImageRef)) {
	DYVideoFrameStream *stream = [[DYVideoFrameStream alloc] init];
	dispatch_async(VideoPreviewQueue(), ^{
		DYVideoPreviewInfo *info = LoadVideoInfo(path, stream);
		if (!info || stream.isCancelled) return;
		NSSize size = FrameSize(info->pixelSize, maximumSize);
		if (NSEqualSizes(size, NSZeroSize)) return;
		double startTime = VideoSeekTime(info, fraction);

		NSUInteger frameCount = 0;
		if (startTime < info->videoDuration) {
			BOOL tryHardware = ShouldTryHardwareDecode(info);
			if (tryHardware) {
				BOOL finished = PlayWithDecoder(path, info, startTime, size, YES, stream, frameHandler, &frameCount);
				if ((finished && frameCount) || stream.isCancelled) return;
				// Continue where the hardware decoder stopped if it already delivered frames.
				startTime += (double)frameCount / PreviewFrameRate;
			}
			if (startTime < info->videoDuration) {
				NSUInteger hardwareFrameCount = frameCount;
				PlayWithDecoder(path, info, startTime, size, NO, stream, frameHandler, &frameCount);
				if (tryHardware && frameCount > hardwareFrameCount) info.hardwareDecodeFailed = YES;
			}
		}
		if (!frameCount && !stream.isCancelled) {
			NSData *frame = ReadPosterWithFallback(path, info, MAX(0, info->videoDuration - 2), size, YES, stream);
			if (frame) [stream deliverFrameData:frame size:size handler:frameHandler];
		}
	});
	return stream;
}
