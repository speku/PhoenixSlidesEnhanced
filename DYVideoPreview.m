#import "DYVideoPreview.h"
#include <CommonCrypto/CommonDigest.h>
#include <errno.h>
#include <stdatomic.h>
#include <sys/stat.h>
#include <unistd.h>

@import AVFoundation;
@import ImageIO;
@import VideoToolbox;

static const int PreviewFrameRate = 24;
static const NSUInteger VideoThumbnailGIFCacheLimit = 256 * 1024 * 1024;
static NSString * const VideoThumbnailGIFType = @"com.compuserve.gif";

BOOL DYVideoUsesFrameStreamByDefault(NSString *resolvedPath) {
	NSString *extension = resolvedPath.pathExtension.lowercaseString;
	return ![extension isEqualToString:@"mp4"] && ![extension isEqualToString:@"mov"] &&
		![extension isEqualToString:@"m4v"];
}

@interface DYVideoFrameStream ()
@property (atomic, strong) NSTask *task;
@property (nonatomic, readonly, getter=isCancelled) BOOL cancelled;
- (BOOL)waitUntilPresentationTime:(dispatch_time_t)deadline;
- (void)wakePresentationWait;
- (void)deliverFrameData:(NSData *)data size:(NSSize)size handler:(void (^)(CGImageRef))handler;
@end

static CGImageRef CreateFrameImage(NSData *data, NSSize size) CF_RETURNS_RETAINED;

@implementation DYVideoFrameStream {
	_Atomic BOOL _cancelled;
	_Atomic BOOL _framePending;
	dispatch_semaphore_t _presentationSignal;
}

- (instancetype)init {
	if (self = [super init])
		_presentationSignal = dispatch_semaphore_create(0);
	return self;
}

- (BOOL)isCancelled {
	return atomic_load(&_cancelled);
}

- (void)cancel {
	if (atomic_exchange(&_cancelled, YES)) return;
	[self wakePresentationWait];
	NSTask *task = self.task;
	if (task.running) [task terminate];
}

- (BOOL)waitUntilPresentationTime:(dispatch_time_t)deadline {
	dispatch_semaphore_wait(_presentationSignal, deadline);
	return !self.isCancelled;
}

- (void)wakePresentationWait {
	dispatch_semaphore_signal(_presentationSignal);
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

static NSSize VideoMaximumSize(NSSize size) {
	if (!isfinite(size.width) || !isfinite(size.height) || size.width <= 0 || size.height <= 0)
		return NSMakeSize(160, 120);
	return NSMakeSize(MIN(size.width, 2048), MIN(size.height, 2048));
}

static NSSize FrameSize(NSSize pixelSize, NSSize maximumSize) {
	if (!isfinite(pixelSize.width) || !isfinite(pixelSize.height) || pixelSize.width <= 0 || pixelSize.height <= 0)
		return NSZeroSize;
	maximumSize = VideoMaximumSize(maximumSize);
	double scale = MIN(1, MIN(maximumSize.width / pixelSize.width, maximumSize.height / pixelSize.height));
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

static NSData *ReadDecoderData(int descriptor, NSUInteger length) {
	NSUInteger remaining = length;
	NSMutableData *data = [NSMutableData dataWithLength:remaining];
	uint8_t *destination = data.mutableBytes;
	while (remaining) {
		ssize_t count = read(descriptor, destination, remaining);
		if (count < 0 && errno == EINTR) continue;
		if (count <= 0) break;
		destination += count;
		remaining -= (NSUInteger)count;
	}
	data.length = length - remaining;
	return data;
}

static NSData *ReadFrame(int descriptor, NSSize size) {
	NSUInteger length = (NSUInteger)size.width * (NSUInteger)size.height * 4;
	NSData *data = ReadDecoderData(descriptor, length);
	return data.length == length ? data : nil;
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

static NSData *ReadFrameAtTime(NSString *path, DYVideoPreviewInfo *info, double startTime,
									 NSSize size, DYVideoFrameStream *stream) {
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

	NSData *frame = ReadFrameAtTime(path, info, VideoSeekTime(info, fraction), size, nil);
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
		NSData *data = NSEqualSizes(size, NSZeroSize) ? nil : ReadFrameAtTime(path, info, VideoSeekTime(info, fraction), size, stream);
		if (stream.isCancelled) return;
		CGImageRef frame = data ? CreateFrameImage(data, size) : NULL;
		dispatch_async(dispatch_get_main_queue(), ^{
			if (!stream.isCancelled) completion(frame);
			if (frame) CGImageRelease(frame);
		});
	});
	return stream;
}

static NSURL *VideoThumbnailGIFCacheDirectory(void) {
	NSURL *directory = [NSFileManager.defaultManager URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject;
	directory = [directory URLByAppendingPathComponent:NSBundle.mainBundle.bundleIdentifier ?: @"net.blyt.phoenixslides"
												 isDirectory:YES];
	return [directory URLByAppendingPathComponent:@"Video Thumbnail GIFs" isDirectory:YES];
}

static NSURL *VideoThumbnailGIFCacheURL(NSURL *directory, NSString *fingerprint, NSInteger seconds, NSInteger fps) {
	NSString *key = [NSString stringWithFormat:@"v1:%@:%ld:%ld", fingerprint, (long)seconds, (long)fps];
	NSData *data = [key dataUsingEncoding:NSUTF8StringEncoding];
	unsigned char digest[CC_SHA256_DIGEST_LENGTH];
	CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
	NSMutableString *name = [[NSMutableString alloc] initWithCapacity:2 * sizeof(digest) + 4];
	for (NSUInteger i = 0; i < sizeof(digest); ++i) [name appendFormat:@"%02x", (unsigned int)digest[i]];
	return [directory URLByAppendingPathComponent:[name stringByAppendingPathExtension:@"gif"] isDirectory:NO];
}

static BOOL IsCachedVideoThumbnailGIF(NSURL *url, NSUInteger frameCount) {
	if (![NSFileManager.defaultManager fileExistsAtPath:url.path]) return NO;
	CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
	if (!source) return NO;
	BOOL valid = CGImageSourceGetStatus(source) == kCGImageStatusComplete && CGImageSourceGetCount(source) == frameCount &&
		[(__bridge NSString *)CGImageSourceGetType(source) isEqualToString:VideoThumbnailGIFType];
	CFRelease(source);
	return valid;
}

static void TrimVideoThumbnailGIFCache(NSURL *directory, NSURL *newGIF) {
	NSFileManager *manager = NSFileManager.defaultManager;
	NSArray *keys = @[NSURLIsRegularFileKey, NSURLFileSizeKey, NSURLContentModificationDateKey];
	NSArray<NSURL *> *files = [manager contentsOfDirectoryAtURL:directory includingPropertiesForKeys:keys options:0 error:NULL];
	NSMutableArray<NSURL *> *GIFs = [[NSMutableArray alloc] init];
	NSUInteger totalSize = 0;
	NSDate *partialCutoff = [NSDate dateWithTimeIntervalSinceNow:-24 * 60 * 60];
	for (NSURL *file in files) {
		NSDictionary *values = [file resourceValuesForKeys:keys error:NULL];
		if (![values[NSURLIsRegularFileKey] boolValue]) continue;
		if ([file.pathExtension isEqualToString:@"gif"]) {
			totalSize += [values[NSURLFileSizeKey] unsignedIntegerValue];
			if (![file isEqual:newGIF]) [GIFs addObject:file];
		} else if ([file.pathExtension isEqualToString:@"partial"] &&
				   [values[NSURLContentModificationDateKey] compare:partialCutoff] == NSOrderedAscending) {
			[manager removeItemAtURL:file error:NULL];
		}
	}
	if (totalSize <= VideoThumbnailGIFCacheLimit) return;
	[GIFs sortUsingComparator:^NSComparisonResult(NSURL *first, NSURL *second) {
		NSDate *firstDate, *secondDate;
		[first getResourceValue:&firstDate forKey:NSURLContentModificationDateKey error:NULL];
		[second getResourceValue:&secondDate forKey:NSURLContentModificationDateKey error:NULL];
		return [(firstDate ?: NSDate.distantPast) compare:(secondDate ?: NSDate.distantPast)];
	}];
	for (NSURL *file in GIFs) {
		NSNumber *size;
		[file getResourceValue:&size forKey:NSURLFileSizeKey error:NULL];
		if ([manager removeItemAtURL:file error:NULL]) totalSize -= size.unsignedIntegerValue;
		if (totalSize <= VideoThumbnailGIFCacheLimit) break;
	}
}

static NSUInteger GIFWord(const uint8_t *bytes) {
	return bytes[0] | ((NSUInteger)bytes[1] << 8);
}

static BOOL SkipGIFSubBlocks(const uint8_t *bytes, NSUInteger length, NSUInteger *offset) {
	while (*offset < length) {
		NSUInteger count = bytes[(*offset)++];
		if (count == 0) return YES;
		if (count > length - *offset) return NO;
		*offset += count;
	}
	return NO;
}

static BOOL WriteGIFBytes(NSFileHandle *file, const void *bytes, NSUInteger length) {
	return [file writeData:[NSData dataWithBytes:bytes length:length] error:NULL];
}

// ImageIO encodes each frame separately. Copy its compressed image and palette into a single
// GIF89a stream so a long or high-resolution animation never retains every decoded frame.
static BOOL AppendGIFFrame(NSFileHandle *file, NSData *encoded, NSUInteger delay, NSSize *screenSize) {
	const uint8_t *bytes = encoded.bytes;
	NSUInteger length = encoded.length, offset = 13;
	if (length < offset || (memcmp(bytes, "GIF87a", 6) && memcmp(bytes, "GIF89a", 6))) return NO;
	NSSize size = NSMakeSize(GIFWord(bytes + 6), GIFWord(bytes + 8));
	if (!size.width || !size.height) return NO;

	uint8_t paletteSizeBits = bytes[10] & 7;
	NSRange palette = NSMakeRange(0, 0);
	if (bytes[10] & 0x80) {
		palette = NSMakeRange(offset, 3U << (paletteSizeBits + 1));
		if (palette.length > length - offset) return NO;
		offset += palette.length;
	}

	uint8_t transparencyFlag = 0, transparentIndex = 0;
	while (length - offset >= 2 && bytes[offset] == 0x21) {
		uint8_t label = bytes[offset + 1];
		offset += 2;
		if (label == 0xf9) {
			if (length - offset < 6 || bytes[offset] != 4 || bytes[offset + 5] != 0) return NO;
			transparencyFlag = bytes[offset + 1] & 1;
			transparentIndex = bytes[offset + 4];
		}
		if (!SkipGIFSubBlocks(bytes, length, &offset)) return NO;
	}

	uint8_t descriptor[10];
	if (length - offset < sizeof(descriptor) || bytes[offset] != 0x2c) return NO;
	memcpy(descriptor, bytes + offset, sizeof(descriptor));
	offset += sizeof(descriptor);
	NSUInteger width = GIFWord(descriptor + 5), height = GIFWord(descriptor + 7);
	if (!width || !height || GIFWord(descriptor + 1) + width > size.width || GIFWord(descriptor + 3) + height > size.height)
		return NO;
	if (descriptor[9] & 0x80) {
		paletteSizeBits = descriptor[9] & 7;
		palette = NSMakeRange(offset, 3U << (paletteSizeBits + 1));
		if (palette.length > length - offset) return NO;
		offset += palette.length;
	}
	if (!palette.length || (transparencyFlag && transparentIndex >= palette.length / 3)) return NO;
	descriptor[9] = 0x80 | (descriptor[9] & 0x40) | paletteSizeBits;
	NSUInteger raster = offset;
	if (offset == length || bytes[offset] < 2 || bytes[offset] > 8) return NO;
	++offset; // LZW minimum code size
	if (!SkipGIFSubBlocks(bytes, length, &offset) || offset != length - 1 || bytes[offset] != 0x3b)
		return NO;

	if (NSEqualSizes(*screenSize, NSZeroSize)) {
		uint8_t header[13];
		memcpy(header, bytes, sizeof(header));
		memcpy(header, "GIF89a", 6);
		header[10] &= 0x77; // Palette is local to each frame.
		header[11] = 0;
		const uint8_t loop[] = {0x21, 0xff, 11, 'N', 'E', 'T', 'S', 'C', 'A', 'P', 'E', '2', '.', '0', 3, 1, 0, 0, 0};
		if (!WriteGIFBytes(file, header, sizeof(header)) || !WriteGIFBytes(file, loop, sizeof(loop))) return NO;
		*screenSize = size;
	} else if (!NSEqualSizes(*screenSize, size)) {
		return NO;
	}

	// Restore the background each frame so transparent regions do not retain earlier pixels.
	const uint8_t control[] = {0x21, 0xf9, 4, 8 | transparencyFlag, delay & 0xff, delay >> 8, transparentIndex, 0};
	return WriteGIFBytes(file, control, sizeof(control)) && WriteGIFBytes(file, descriptor, sizeof(descriptor)) &&
		WriteGIFBytes(file, bytes + palette.location, palette.length) && WriteGIFBytes(file, bytes + raster, offset - raster);
}

static BOOL WriteVideoThumbnailGIF(NSURL *url, NSUInteger frameCount, NSInteger fps, DYVideoFrameStream *stream,
								   CGImageRef (^copyFrame)(NSUInteger index)) {
	if (![NSFileManager.defaultManager createFileAtPath:url.path contents:nil attributes:nil]) return NO;
	NSFileHandle *file = [NSFileHandle fileHandleForWritingToURL:url error:NULL];
	if (!file) return NO;
	NSSize screenSize = NSZeroSize;
	NSUInteger index = 0;
	for (; index < frameCount && !stream.isCancelled; ++index) {
		@autoreleasepool {
			CGImageRef image = copyFrame(index);
			if (!image) break;
			NSMutableData *encoded = [[NSMutableData alloc] init];
			CGImageDestinationRef destination = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)encoded,
				(__bridge CFStringRef)VideoThumbnailGIFType, 1, NULL);
			if (!destination) {
				CGImageRelease(image);
				break;
			}
			CGImageDestinationAddImage(destination, image, NULL);
			BOOL encodedFrame = CGImageDestinationFinalize(destination);
			CFRelease(destination);
			CGImageRelease(image);
			// Round cumulative centisecond boundaries to preserve the requested total duration.
			NSUInteger start = (100 * index + fps / 2) / fps;
			NSUInteger end = (100 * (index + 1) + fps / 2) / fps;
			unsigned long long fileSize;
			if (!encodedFrame || stream.isCancelled || !AppendGIFFrame(file, encoded, end - start, &screenSize) ||
				![file getOffset:&fileSize error:NULL] || fileSize >= VideoThumbnailGIFCacheLimit)
				break;
		}
	}
	const uint8_t trailer = 0x3b;
	BOOL written = index == frameCount && !stream.isCancelled && WriteGIFBytes(file, &trailer, sizeof(trailer));
	return [file closeAndReturnError:NULL] && written;
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static BOOL WriteNativeVideoThumbnailGIF(NSURL *output, NSString *path, NSSize maximumSize,
										  NSUInteger frameCount, NSInteger fps, DYVideoFrameStream *stream) {
	AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path isDirectory:NO]
		options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @YES}];
	AVAssetTrack *track;
	for (AVAssetTrack *candidate in [asset tracksWithMediaType:AVMediaTypeVideo]) {
		if (candidate.isEnabled) {
			track = candidate;
			break;
		}
	}
	if (!track || stream.isCancelled) return NO;
	CMTimeRange range = track.timeRange;
	if (!CMTIMERANGE_IS_VALID(range) || !CMTIME_IS_NUMERIC(range.duration) || CMTimeCompare(range.duration, kCMTimeZero) <= 0)
		return NO;
	AVAssetImageGenerator *generator = [[AVAssetImageGenerator alloc] initWithAsset:asset];
	generator.maximumSize = VideoMaximumSize(maximumSize);
	generator.appliesPreferredTrackTransform = YES;
	generator.requestedTimeToleranceBefore = kCMTimeZero;
	generator.requestedTimeToleranceAfter = kCMTimeZero;
	return WriteVideoThumbnailGIF(output, frameCount, fps, stream, ^CGImageRef(NSUInteger index) {
		CMTime offset = CMTimeMultiplyByRatio(range.duration, (int32_t)index, (int32_t)frameCount);
		CMTime time = CMTimeAdd(range.start, offset);
		CGImageRef image = [generator copyCGImageAtTime:time actualTime:NULL error:NULL];
		if (image || stream.isCancelled) return image;
		// A track may have gaps. Retry at the closest existing sample.
		AVSampleCursor *cursor = [track makeSampleCursorWithPresentationTimeStamp:time];
		CMTime sampleTime = cursor ? cursor.presentationTimeStamp : kCMTimeInvalid;
		return CMTIME_IS_NUMERIC(sampleTime) && CMTimeCompare(time, sampleTime) != 0
			? [generator copyCGImageAtTime:sampleTime actualTime:NULL error:NULL] : NULL;
	});
}
#pragma clang diagnostic pop

static BOOL WriteBundledVideoThumbnailGIF(NSURL *output, NSString *path, NSSize maximumSize,
										   NSUInteger frameCount, NSInteger fps, DYVideoFrameStream *stream) {
	DYVideoPreviewInfo *info = LoadVideoInfo(path, stream);
	if (!info || stream.isCancelled) return NO;
	NSSize size = FrameSize(info->pixelSize, maximumSize);
	if (NSEqualSizes(size, NSZeroSize)) return NO;
	return WriteVideoThumbnailGIF(output, frameCount, fps, stream, ^CGImageRef(NSUInteger index) {
		double time = info->videoDuration * index / frameCount;
		NSData *data = ReadFrameAtTime(path, info, time, size, stream);
		return data ? CreateFrameImage(data, size) : NULL;
	});
}

static NSURL *LoadVideoThumbnailGIF(NSString *path, NSSize maximumSize, NSInteger seconds, NSInteger fps,
								   BOOL regenerate, DYVideoFrameStream *stream) {
	if (stream.isCancelled) return nil;
	NSString *fingerprint = VideoInfoCacheKey(path);
	NSURL *directory = VideoThumbnailGIFCacheDirectory();
	if (!fingerprint || !directory) return nil;
	NSUInteger frameCount = seconds * fps;
	NSURL *cached = VideoThumbnailGIFCacheURL(directory, fingerprint, seconds, fps);
	NSFileManager *manager = NSFileManager.defaultManager;
	if (!regenerate && IsCachedVideoThumbnailGIF(cached, frameCount)) {
		[manager setAttributes:@{NSFileModificationDate: NSDate.date} ofItemAtPath:cached.path error:NULL];
		return cached;
	}

	if (stream.isCancelled || ![manager createDirectoryAtURL:directory withIntermediateDirectories:YES attributes:nil error:NULL])
		return nil;
	NSURL *partial = [directory URLByAppendingPathComponent:[NSUUID.UUID.UUIDString stringByAppendingPathExtension:@"partial"] isDirectory:NO];
	BOOL written = NO;
	if (!DYVideoUsesFrameStreamByDefault(path)) {
		written = WriteNativeVideoThumbnailGIF(partial, path, maximumSize, frameCount, fps, stream);
		if (!written) [manager removeItemAtURL:partial error:NULL];
	}
	if (!written && !stream.isCancelled)
		written = WriteBundledVideoThumbnailGIF(partial, path, maximumSize, frameCount, fps, stream);
	NSNumber *byteCount;
	BOOL installed = written && !stream.isCancelled && [fingerprint isEqualToString:VideoInfoCacheKey(path)] &&
		[partial getResourceValue:&byteCount forKey:NSURLFileSizeKey error:NULL] &&
		byteCount.unsignedIntegerValue <= VideoThumbnailGIFCacheLimit &&
		rename(partial.fileSystemRepresentation, cached.fileSystemRepresentation) == 0;
	if (!installed) {
		[manager removeItemAtURL:partial error:NULL];
		return nil;
	}
	TrimVideoThumbnailGIFCache(directory, cached);
	return cached;
}

DYVideoFrameStream *DYRequestVideoThumbnailGIF(NSString *path, NSSize maximumSize,
											  NSInteger durationSeconds, NSInteger framesPerSecond, BOOL regenerate,
											  void (^completion)(NSURL * _Nullable gifURL)) {
	static dispatch_queue_t queue;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		queue = dispatch_queue_create("net.blyt.phoenixslides.video-thumbnail-gifs",
			dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
	});
	NSInteger seconds = MAX(1, MIN(30, durationSeconds));
	NSInteger fps = MAX(1, MIN(6, framesPerSecond));
	DYVideoFrameStream *stream = [[DYVideoFrameStream alloc] init];
	dispatch_async(queue, ^{
		@autoreleasepool {
			NSURL *url = LoadVideoThumbnailGIF(path, maximumSize, seconds, fps, regenerate, stream);
			dispatch_async(dispatch_get_main_queue(), ^{
				if (!stream.isCancelled) completion(url);
			});
		}
	});
	return stream;
}

static BOOL DecodeVideoFrames(NSString *path, DYVideoPreviewInfo *info, double startTime, NSSize size, BOOL hardware,
							  DYVideoFrameStream *stream, BOOL (^consumeFrame)(NSData *, NSUInteger), NSUInteger *frameCount) {
	NSPipe *output = [NSPipe pipe];
	NSTask *task = StartDecoder(path, info, startTime, size, hardware, NO, YES, output, stream);
	if (!task) return NO;

	while (!stream.isCancelled) {
		@autoreleasepool {
			NSData *data = ReadFrame(output.fileHandleForReading.fileDescriptor, size);
			if (!data || !consumeFrame(data, *frameCount)) break;
			++*frameCount;
		}
	}
	[output.fileHandleForReading closeFile];
	[task waitUntilExit];
	stream.task = nil;
	return task.terminationStatus == 0;
}

static BOOL DecodeVideoFramesWithFallback(NSString *path, DYVideoPreviewInfo *info, double startTime, NSSize size,
										  DYVideoFrameStream *stream, BOOL (^consumeFrame)(NSData *, NSUInteger), NSUInteger *frameCount) {
	if (startTime >= info->videoDuration || stream.isCancelled) return NO;
	BOOL tryHardware = ShouldTryHardwareDecode(info);
	if (tryHardware) {
		BOOL finished = DecodeVideoFrames(path, info, startTime, size, YES, stream, consumeFrame, frameCount);
		if (finished && *frameCount) return YES;
		// Continue where the hardware decoder stopped if it already delivered frames.
		startTime += (double)*frameCount / PreviewFrameRate;
	}
	if (startTime >= info->videoDuration || stream.isCancelled) return NO;
	NSUInteger hardwareFrameCount = *frameCount;
	BOOL finished = DecodeVideoFrames(path, info, startTime, size, NO, stream, consumeFrame, frameCount);
	if (tryHardware && *frameCount > hardwareFrameCount) info.hardwareDecodeFailed = YES;
	return finished && *frameCount;
}

DYVideoFrameStream *DYStartVideoFrameStream(NSString *path, double fraction, NSSize maximumSize, void (^frameHandler)(CGImageRef)) {
	DYVideoFrameStream *stream = [[DYVideoFrameStream alloc] init];
	dispatch_async(VideoPreviewQueue(), ^{
		DYVideoPreviewInfo *info = LoadVideoInfo(path, stream);
		if (!info || stream.isCancelled) return;
		NSSize size = FrameSize(info->pixelSize, maximumSize);
		if (NSEqualSizes(size, NSZeroSize)) return;
		double startTime = VideoSeekTime(info, fraction);

		__block dispatch_time_t deadline = DISPATCH_TIME_NOW;
		NSUInteger frameCount = 0;
		DecodeVideoFramesWithFallback(path, info, startTime, size, stream, ^BOOL(NSData *data, NSUInteger index) {
			if (![stream waitUntilPresentationTime:deadline]) return NO;
			[stream deliverFrameData:data size:size handler:frameHandler];
			deadline = dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / PreviewFrameRate);
			return YES;
		}, &frameCount);
		if (!frameCount && !stream.isCancelled) {
			NSData *frame = ReadPosterWithFallback(path, info, MAX(0, info->videoDuration - 2), size, YES, stream);
			if (frame) [stream deliverFrameData:frame size:size handler:frameHandler];
		}
	});
	return stream;
}

static const int SlideshowAudioSampleRate = 48000;
static const int SlideshowAudioChannels = 2;
static const int SlideshowAudioFrameBytes = SlideshowAudioChannels * sizeof(int16_t);

static BOOL WaitForSlideshowTime(AVSampleBufferRenderSynchronizer *clock, double time, DYVideoFrameStream *stream) {
	while (!stream.isCancelled) {
		double remaining = time - CMTimeGetSeconds(clock.currentTime);
		if (remaining <= 0) return YES;
		// UI rate changes wake both workers immediately. Poll slowly during an audio interruption.
		double delay = clock.rate == 0 ? 0.25 : MIN(remaining, 0.01);
		dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW, delay * NSEC_PER_SEC);
		[stream waitUntilPresentationTime:deadline];
	}
	return NO;
}

static CMSampleBufferRef CreateSlideshowAudioBuffer(NSData *data, CMAudioFormatDescriptionRef format,
												   int64_t firstSample) CF_RETURNS_RETAINED {
	size_t samples = data.length / SlideshowAudioFrameBytes;
	if (!samples) return NULL;
	size_t size = samples * SlideshowAudioFrameBytes;
	CMBlockBufferRef block = NULL;
	if (CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, size, kCFAllocatorDefault, NULL,
										   0, size, kCMBlockBufferAssureMemoryNowFlag, &block)) return NULL;
	CMSampleBufferRef buffer = NULL;
	if (!CMBlockBufferReplaceDataBytes(data.bytes, block, 0, size)) {
		CMAudioSampleBufferCreateReadyWithPacketDescriptions(kCFAllocatorDefault, block, format, samples,
														  CMTimeMake(firstSample, SlideshowAudioSampleRate), NULL, &buffer);
	}
	CFRelease(block);
	return buffer;
}

static void DecodeSlideshowAudio(NSString *path, double startTime, BOOL needsPreroll, AVSampleBufferRenderSynchronizer *clock,
								 AVSampleBufferAudioRenderer *renderer, DYVideoFrameStream *stream,
								 dispatch_semaphore_t firstAudio) {
	NSMutableArray<NSString *> *arguments = [@[@"-v", @"error", @"-nostdin", @"-protocol_whitelist", @"file,pipe"] mutableCopy];
	// Use the same input seek and discard as the video decoder for MPEG program streams.
	double preroll = needsPreroll ? MIN(startTime, 2.0) : 0;
	double inputSeekTime = startTime - preroll;
	if (inputSeekTime > 0)
		[arguments addObjectsFromArray:@[@"-ss", [NSString stringWithFormat:@"%.6f", inputSeekTime]]];
	[arguments addObjectsFromArray:@[@"-i", path]];
	if (preroll > 0)
		[arguments addObjectsFromArray:@[@"-ss", [NSString stringWithFormat:@"%.6f", preroll]]];
	[arguments addObjectsFromArray:@[@"-map", @"0:a:0", @"-vn", @"-sn", @"-dn",
		@"-af", @"aresample=async=1:first_pts=0", @"-ac", @"2", @"-ar", @"48000",
		@"-c:a", @"pcm_s16le", @"-f", @"s16le", @"pipe:1"]];
	AudioStreamBasicDescription description = {
		.mSampleRate = SlideshowAudioSampleRate,
		.mFormatID = kAudioFormatLinearPCM,
		.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
		.mBytesPerPacket = SlideshowAudioFrameBytes,
		.mFramesPerPacket = 1,
		.mBytesPerFrame = SlideshowAudioFrameBytes,
		.mChannelsPerFrame = SlideshowAudioChannels,
		.mBitsPerChannel = 16,
	};
	CMAudioFormatDescriptionRef format = NULL;
	if (CMAudioFormatDescriptionCreate(kCFAllocatorDefault, &description, 0, NULL, 0, NULL, NULL, &format)) {
		dispatch_semaphore_signal(firstAudio);
		return;
	}
	NSPipe *output = [NSPipe pipe];
	NSTask *task = StartHelper(@"ffmpeg", arguments, output, stream);
	int64_t sample = 0;
	while (task && !stream.isCancelled) {
		@autoreleasepool {
			NSData *data = ReadDecoderData(output.fileHandleForReading.fileDescriptor,
										   SlideshowAudioSampleRate * SlideshowAudioFrameBytes / 20);
			CMSampleBufferRef buffer = CreateSlideshowAudioBuffer(data, format, sample);
			if (!buffer) break;
			// Keep at most a quarter second queued so buffering stays bounded during long videos.
			BOOL ready = WaitForSlideshowTime(clock, (double)sample / SlideshowAudioSampleRate - 0.2, stream);
			if (ready) [renderer enqueueSampleBuffer:buffer];
			CFRelease(buffer);
			if (!ready) break;
			if (!sample) dispatch_semaphore_signal(firstAudio);
			sample += data.length / SlideshowAudioFrameBytes;
		}
	}
	if (!sample) dispatch_semaphore_signal(firstAudio);
	CFRelease(format);
	[output.fileHandleForReading closeFile];
	[task waitUntilExit];
	stream.task = nil;
	if (sample) WaitForSlideshowTime(clock, (double)sample / SlideshowAudioSampleRate, stream);
}

static void StartSlideshowFrameStream(NSString *path, double fraction, NSSize maximumSize,
									  DYVideoFrameStream *video, DYVideoFrameStream *audio,
									  AVSampleBufferRenderSynchronizer *clock, AVSampleBufferAudioRenderer *renderer,
									  void (^metadataHandler)(double duration, double startTime),
									  void (^frameHandler)(CGImageRef, BOOL firstFrame), void (^completion)(BOOL)) {
	// Keep long-running playback off the thumbnail worker queue.
	dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
	dispatch_async(queue, ^{
		@autoreleasepool {
			DYVideoPreviewInfo *info = LoadVideoInfo(path, video);
			NSSize size = info ? FrameSize(info->pixelSize, maximumSize) : NSZeroSize;
			if (NSEqualSizes(size, NSZeroSize) || video.isCancelled) {
				dispatch_async(dispatch_get_main_queue(), ^{ if (!video.isCancelled) completion(NO); });
				return;
			}
			double startTime = VideoSeekTime(info, fraction);
			dispatch_async(dispatch_get_main_queue(), ^{
				if (!video.isCancelled) metadataHandler(info->duration, startTime);
			});
			if (!clock) {
				// A seek to 100% displays the last frame without advancing the slideshow.
				NSData *lastFrame = ReadFrameAtTime(path, info, startTime, size, video);
				if (lastFrame) [video deliverFrameData:lastFrame size:size handler:^(CGImageRef frame) { frameHandler(frame, YES); }];
				return;
			}
			dispatch_semaphore_t firstAudio = dispatch_semaphore_create(0);
			dispatch_group_t audioFinished = dispatch_group_create();
			dispatch_group_async(audioFinished, queue, ^{
				DecodeSlideshowAudio(path, startTime, info->isMPEGProgramStream, clock, renderer, audio, firstAudio);
			});
			BOOL (^presentFirstFrame)(NSData *) = ^BOOL(NSData *data) {
				// A missing or slow audio track must not stall video startup.
				dispatch_semaphore_wait(firstAudio, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2));
				if (video.isCancelled) return NO;
				[video deliverFrameData:data size:size handler:^(CGImageRef frame) { frameHandler(frame, YES); }];
				return YES;
			};
			void (^presentFrame)(CGImageRef) = ^(CGImageRef frame) { frameHandler(frame, NO); };
			NSUInteger frameCount = 0;
			BOOL success = DecodeVideoFramesWithFallback(path, info, startTime, size, video, ^BOOL(NSData *data, NSUInteger index) {
				if (!index) return presentFirstFrame(data);
				if (!WaitForSlideshowTime(clock, (double)index / PreviewFrameRate, video)) return NO;
				[video deliverFrameData:data size:size handler:presentFrame];
				return YES;
			}, &frameCount);
			if (!frameCount && startTime > 0 && !video.isCancelled) {
				// A seek into an audio tail can start after the last video frame.
				NSData *lastFrame = ReadFrameAtTime(path, info, startTime, size, video);
				success = lastFrame && presentFirstFrame(lastFrame);
				if (success) frameCount = 1;
			}
			if (success) WaitForSlideshowTime(clock, (double)frameCount / PreviewFrameRate, video);
			else [audio cancel];
			dispatch_group_notify(audioFinished, dispatch_get_main_queue(), ^{
				if (!video.isCancelled) completion(success);
			});
		}
	});
}

static void *SlideshowVideoStatusContext = &SlideshowVideoStatusContext;

@implementation DYSlideshowVideoView {
	NSString *_path;
	void (^_completion)(BOOL);
	AVPlayer *_player;
	AVPlayerLayer *_playerLayer;
	CALayer *_frameLayer;
	id _endObserver, _failedObserver;
	DYVideoFrameStream *_videoStream, *_audioStream;
	AVSampleBufferRenderSynchronizer *_playbackClock;
	AVSampleBufferAudioRenderer *_audioRenderer;
	BOOL _playbackFailed, _fallbackReady;
	NSUInteger _nativeSeekID;
	double _nativeSeekTime, _fallbackDuration, _streamStartTime;
	CFTimeInterval _nativeSeekCompletedAt;
}
@synthesize playbackPaused = _playbackPaused, playbackEnded = _playbackEnded;

- (NSView *)hitTest:(NSPoint)point {
	// Navigation and gestures are handled by the slideshow's image view.
	return nil;
}

- (NSTimeInterval)playbackDuration {
	double duration = _player ? CMTimeGetSeconds(_player.currentItem.duration) : _fallbackDuration;
	return isfinite(duration) && duration > 0 ? duration : 0;
}

- (NSTimeInterval)playbackTime {
	double duration = self.playbackDuration;
	if (_playbackEnded) return duration;
	double time;
	if (_player) {
		time = isfinite(_nativeSeekTime) ? _nativeSeekTime : CMTimeGetSeconds(_player.currentTime);
	} else {
		double elapsed = _fallbackReady ? CMTimeGetSeconds(_playbackClock.currentTime) : 0;
		time = _streamStartTime + (isfinite(elapsed) ? elapsed : 0);
	}
	return isfinite(time) ? MIN(duration, MAX(0, time)) : 0;
}

- (void)playVideoAtPath:(NSString *)path completion:(void (^)(BOOL))completion {
	[self stopPlayback];
	_path = [path copy];
	_completion = [completion copy];
	_playbackPaused = NO;
	self.wantsLayer = YES;
	AVPlayerItem *item = [AVPlayerItem playerItemWithURL:[NSURL fileURLWithPath:path isDirectory:NO]];
	_player = [AVPlayer playerWithPlayerItem:item];
	_playerLayer = [AVPlayerLayer playerLayerWithPlayer:_player];
	_playerLayer.videoGravity = AVLayerVideoGravityResizeAspect;
	_playerLayer.frame = self.bounds;
	_playerLayer.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
	[self.layer addSublayer:_playerLayer];
	__weak typeof(self) weakSelf = self;
	NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
	_endObserver = [center addObserverForName:AVPlayerItemDidPlayToEndTimeNotification object:item
		queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *notification) {
			DYSlideshowVideoView *view = weakSelf;
			if (!view || view->_player.currentItem != item || isfinite(view->_nativeSeekTime) || view->_playbackEnded) return;
			// An EOF notification can be queued before a seek that has since completed.
			if (CACurrentMediaTime() - view->_nativeSeekCompletedAt < 0.25 &&
				view.playbackTime + 0.1 < view.playbackDuration) return;
			if (view->_playerLayer.readyForDisplay) [view finishPlayback:YES];
			else [view fallBackFromItem:item];
		}];
	_failedObserver = [center addObserverForName:AVPlayerItemFailedToPlayToEndTimeNotification object:item
		queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *notification) {
			[weakSelf fallBackFromItem:item];
		}];
	[item addObserver:self forKeyPath:@"status" options:NSKeyValueObservingOptionInitial context:SlideshowVideoStatusContext];
	[_player play];
}

- (void)setPlaybackPaused:(BOOL)paused {
	if (!_path || _playbackFailed || _playbackPaused == paused) return;
	if (!paused && _playbackEnded) [self seekToFraction:0];
	_playbackPaused = paused;
	if (_player) [self updateNativePlaybackRate];
	else [self updateFallbackPlaybackRate];
}

- (void)seekToFraction:(double)fraction {
	double duration = self.playbackDuration;
	if (!_path || _playbackFailed || !duration || !isfinite(fraction)) return;
	fraction = MAX(0, MIN(1, fraction));
	_playbackEnded = fraction == 1;
	if (_playbackEnded) _playbackPaused = YES;
	if (_player) [self seekNativeToTime:duration * fraction];
	else [self startFallbackAtFraction:fraction];
}

- (void)seekNativeToTime:(double)time {
	// Seeking right to the end can leave the layer with no frame to draw.
	double displayTime = _playbackEnded ? MAX(0, time - 1.0 / 120) : time;
	_nativeSeekTime = time;
	NSUInteger seekID = ++_nativeSeekID;
	AVPlayerItem *item = _player.currentItem;
	[_player pause];
	[item cancelPendingSeeks];
	__weak typeof(self) weakSelf = self;
	[_player seekToTime:CMTimeMakeWithSeconds(displayTime, 60000) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero
		completionHandler:^(BOOL finished) {
			dispatch_async(dispatch_get_main_queue(), ^{
				DYSlideshowVideoView *view = weakSelf;
				if (!view || view->_nativeSeekID != seekID || view->_player.currentItem != item) return;
				if (!finished) {
					[view fallBackFromItem:item];
					return;
				}
				view->_nativeSeekTime = NAN;
				view->_nativeSeekCompletedAt = CACurrentMediaTime();
				[view updateNativePlaybackRate];
				if (view->_playbackPaused) [view checkFirstFrameOfItem:item afterPausedSeek:YES];
			});
		}];
}

- (void)updateNativePlaybackRate {
	if (_playbackPaused || isfinite(_nativeSeekTime)) {
		[_player pause];
	} else {
		[_player play];
		[self checkFirstFrameOfItem:_player.currentItem afterPausedSeek:NO];
	}
}

- (void)updateFallbackPlaybackRate {
	if (!_fallbackReady) return;
	[_playbackClock setRate:_playbackPaused ? 0 : 1 time:kCMTimeInvalid];
	[_videoStream wakePresentationWait];
	[_audioStream wakePresentationWait];
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
	if (context != SlideshowVideoStatusContext) {
		[super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
		return;
	}
	AVPlayerItem *item = object;
	__weak typeof(self) weakSelf = self;
	dispatch_async(dispatch_get_main_queue(), ^{
		DYSlideshowVideoView *view = weakSelf;
		if (!view || view->_player.currentItem != item) return;
		if (item.status == AVPlayerItemStatusFailed) [view fallBackFromItem:item];
		else if (item.status == AVPlayerItemStatusReadyToPlay) [view checkFirstFrameOfItem:item afterPausedSeek:NO];
	});
}

- (void)checkFirstFrameOfItem:(AVPlayerItem *)item afterPausedSeek:(BOOL)pausedSeek {
	if (item.status != AVPlayerItemStatusReadyToPlay || (!pausedSeek && _playbackPaused) ||
		isfinite(_nativeSeekTime) || _playerLayer.readyForDisplay) return;
	__weak typeof(self) weakSelf = self;
	NSUInteger seekID = _nativeSeekID;
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
		DYSlideshowVideoView *view = weakSelf;
		if (view && view->_player.currentItem == item && view->_nativeSeekID == seekID &&
			(pausedSeek || !view->_playbackPaused) &&
			!isfinite(view->_nativeSeekTime) && !view->_playerLayer.readyForDisplay)
			[view fallBackFromItem:item];
	});
}

- (void)fallBackFromItem:(AVPlayerItem *)item {
	if (_player.currentItem != item || _playbackFailed) return;
	double duration = self.playbackDuration;
	double fraction = duration && (_playerLayer.readyForDisplay || isfinite(_nativeSeekTime) || _nativeSeekCompletedAt > 0)
		? self.playbackTime / duration : 0;
	[self stopNativePlayback];
	_fallbackDuration = duration;
	[self startFallbackAtFraction:fraction];
}

- (void)startFallbackAtFraction:(double)fraction {
	[self stopFramePlayback];
	_streamStartTime = _fallbackDuration * fraction;
	if (!_frameLayer) {
		_frameLayer = [CALayer layer];
		_frameLayer.contentsGravity = kCAGravityResizeAspect;
		_frameLayer.frame = self.bounds;
		_frameLayer.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
		[self.layer addSublayer:_frameLayer];
	}
	NSSize maximumSize = [self convertRectToBacking:self.bounds].size;
	_videoStream = [[DYVideoFrameStream alloc] init];
	if (!_playbackEnded) {
		_audioStream = [[DYVideoFrameStream alloc] init];
		_playbackClock = [[AVSampleBufferRenderSynchronizer alloc] init];
		_playbackClock.delaysRateChangeUntilHasSufficientMediaData = NO;
		_audioRenderer = [[AVSampleBufferAudioRenderer alloc] init];
		[_playbackClock addRenderer:_audioRenderer];
		[_playbackClock setRate:0 time:kCMTimeZero];
	}
	__weak typeof(self) weakSelf = self;
	StartSlideshowFrameStream(_path, fraction, maximumSize, _videoStream, _audioStream, _playbackClock, _audioRenderer,
		^(double duration, double startTime) {
			DYSlideshowVideoView *view = weakSelf;
			if (view) {
				view->_fallbackDuration = duration;
				view->_streamStartTime = startTime;
			}
		}, ^(CGImageRef frame, BOOL firstFrame) {
			DYSlideshowVideoView *view = weakSelf;
			if (!view) return;
			[CATransaction begin];
			[CATransaction setDisableActions:YES];
			view->_frameLayer.contents = (__bridge id)frame;
			[CATransaction commit];
			if (firstFrame) {
				view->_fallbackReady = YES;
				[view updateFallbackPlaybackRate];
			}
		}, ^(BOOL success) {
			[weakSelf finishPlayback:success];
		});
}

- (void)finishPlayback:(BOOL)success {
	if (_playbackFailed || (_playbackEnded && success)) return;
	BOOL notifyCompletion = !success || !_playbackPaused;
	void (^completion)(BOOL) = _completion;
	_playbackPaused = YES;
	_playbackEnded = success;
	_playbackFailed = !success;
	[_player pause];
	[self stopFramePlayback];
	if (notifyCompletion && completion) completion(success);
}

- (void)stopNativePlayback {
	if (!_player) return;
	_nativeSeekTime = NAN;
	++_nativeSeekID;
	NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
	[center removeObserver:_endObserver];
	[center removeObserver:_failedObserver];
	_endObserver = _failedObserver = nil;
	[_player.currentItem removeObserver:self forKeyPath:@"status" context:SlideshowVideoStatusContext];
	[_player.currentItem cancelPendingSeeks];
	[_player pause];
	_playerLayer.player = nil;
	[_playerLayer removeFromSuperlayer];
	_playerLayer = nil;
	_player = nil;
}

- (void)stopPlayback {
	_completion = nil;
	[self stopNativePlayback];
	[self stopFramePlayback];
	_path = nil;
	_nativeSeekTime = NAN;
	_nativeSeekCompletedAt = 0;
	_fallbackDuration = _streamStartTime = 0;
	_playbackPaused = YES;
	_playbackEnded = _playbackFailed = NO;
	[_frameLayer removeFromSuperlayer];
	_frameLayer = nil;
}

- (void)stopFramePlayback {
	[_videoStream cancel];
	[_audioStream cancel];
	[_playbackClock setRate:0 time:kCMTimeInvalid];
	[_audioRenderer flush];
	_playbackClock = nil;
	_audioRenderer = nil;
	_videoStream = nil;
	_audioStream = nil;
	_fallbackReady = NO;
}

- (void)dealloc {
	[self stopPlayback];
}

@end
