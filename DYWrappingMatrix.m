//Copyright 2005-2023 Dominic Yu. Some rights reserved.
//This work is licensed under the Creative Commons
//Attribution-NonCommercial-ShareAlike License. To view a copy of this
//license, visit http://creativecommons.org/licenses/by-nc-sa/2.0/ or send
//a letter to Creative Commons, 559 Nathan Abbott Way, Stanford,
//California 94305, USA.

#import "DYWrappingMatrix.h"
#import "NSIndexSetSymDiffExtension.h"
#import "CreeveyMainWindowController.h"
#import "DYCarbonGoodies.h"
#import "DYImageCache.h"
#import "DYVideoPreview.h"
#import "NSMutableArray+DYMovable.h"
#import "NSColor+TextColor.h"

@import AVFoundation;
@import ImageIO;

#define MAX_EXIF_WIDTH  160
#define MIN_CELL_WIDTH  40
#define PADDING 16
#define DEFAULT_TEXTHEIGHT 12

static NSRect ScaledCenteredRect(NSSize sourceSize, NSRect boundsRect) {
	NSRect destinationRect;
	
	// size
	if (sourceSize.width <= boundsRect.size.width
		&& sourceSize.height <= boundsRect.size.height) {
		destinationRect.size = sourceSize;
	} else {
		float w_ratio, h_ratio;
		w_ratio = boundsRect.size.width/sourceSize.width;
		h_ratio = boundsRect.size.height/sourceSize.height;
		if (w_ratio < h_ratio) { // the side w/ bigger ratio needs to be shrunk
			destinationRect.size.height = sourceSize.height*w_ratio;
			destinationRect.size.width = boundsRect.size.width;
		} else {
			destinationRect.size.width = sourceSize.width*h_ratio;
			destinationRect.size.height = boundsRect.size.height;
		}
	}
	
	// origin
	destinationRect.origin.x = round(NSMidX(boundsRect) - destinationRect.size.width/2);
	destinationRect.origin.y = round(NSMidY(boundsRect) - destinationRect.size.height/2);
	return destinationRect;
}

@implementation DYMatrixFileInfo
- (instancetype)initWithPath:(NSString *)aPath index:(NSUInteger)i {
	if (self = [super init]) {
		path = aPath;
		idx = i;
	}
	return self;
}
@end

@interface DYMatrixState () {
	@public
	NSUInteger numCells;
	int numCols;
	float area_w, area_h;
	NSRect visibleRect;
}
@property (nonatomic, copy) NSArray *filenames;
@end

@implementation DYMatrixState
- (BOOL)imageWithFileInfoNeedsDisplay:(DYMatrixFileInfo *)d {
	NSUInteger i = d->idx;
	if (i < numCells && [_filenames[i] isEqualToString:d->path]) {
		NSUInteger row = i/numCols, col = i%numCols;
		NSPoint p = NSMakePoint(area_w*col,area_h*row);
		if (NSPointInRect(p, visibleRect)) return YES;
		// adjust these values by one point to make sure NSPointInRect handles the bottom right corner correctly
		p.x += area_w - 1;
		p.y += area_h - 1;
		return NSPointInRect(p, visibleRect);
	}
	return NO;
}
@end


#pragma mark - DYWrappingMatrix -

@interface DYThumbnailVideoView : NSView
@property (nonatomic, readonly) AVPlayerLayer *playerLayer;
@end

@implementation DYThumbnailVideoView
- (CALayer *)makeBackingLayer { return [AVPlayerLayer layer]; }
- (AVPlayerLayer *)playerLayer { return (AVPlayerLayer *)self.layer; }
- (NSView *)hitTest:(NSPoint)point { return nil; }
@end

@interface DYThumbnailImageView : NSImageView
@end

@implementation DYThumbnailImageView
- (NSView *)hitTest:(NSPoint)point { return nil; }
@end

@interface DYVisibleVideoGIF : NSObject
@property (nonatomic, copy) NSString *path;
@property (nonatomic) NSRect rect;
@property (nonatomic) NSSize regenerationSize;
@property (nonatomic) BOOL failed;
@property (nonatomic, strong) DYThumbnailImageView *view;
@end

@implementation DYVisibleVideoGIF
@end

static void *VideoPreviewStatusContext = &VideoPreviewStatusContext;
static void *VideoGIFSettingsContext = &VideoGIFSettingsContext;

static NSArray<NSString *> *VideoGIFSettingsPaths(void) {
	return @[@"values.videoThumbnailAutoplay", @"values.videoThumbnailGIFDuration", @"values.videoThumbnailGIFFrameRate"];
}

static BOOL VideoGIFAutoplayEnabled(void) {
	return [NSUserDefaults.standardUserDefaults boolForKey:@"videoThumbnailAutoplay"];
}

static NSEventModifierFlags VideoScrubModifier(void) {
	NSEventModifierFlags modifier = [NSUserDefaults.standardUserDefaults integerForKey:@"videoThumbnailScrubModifier"];
	return modifier == NSEventModifierFlagOption || modifier == NSEventModifierFlagShift
		? modifier : NSEventModifierFlagCommand;
}

@interface DYWrappingMatrix () <NSDraggingSource,NSMenuItemValidation>
- (void)resize:(id)anObject; // called to recalc, set frame height
@property (nonatomic, strong) NSArray *openWithAppURLs; // saved in mouseDown for subsequent use by the context menu
@end

@implementation DYWrappingMatrix
{
	NSColor *bgColor;
	BOOL autoRotate;
	NSImageCell *myCell;           // one cell, reused for efficiency
	NSTextFieldCell *myTextCell; // for drawing the file name
	NSMutableArray<NSImage *> *images;
	NSMutableArray *filenames;
	NSMutableSet *requestedFilenames; // keep track of which files we've requested images for
	float cellWidth;
	NSUInteger numCells;
	NSMutableIndexSet *selectedIndexes;
	
	BOOL dragEntered;
	
	// vars used for repeated calculations
	int numCols;
	float layoutCellWidth, cellHeight, columnSpacing, area_w, area_h;
	unsigned int textHeight;
	
	float _maxCellWidth;
	float _hPadding, _vPadding;
	NSSize _contentSize;
	BOOL _respondsToLoadImageForFile, _respondsToSelectionDidChange;
	NSMutableArray *_movedUrls, *_originPaths;
	id __weak _appDelegate;

	NSTrackingArea *_thumbnailTrackingArea;
	NSString *_gifPreviewFilename;
	NSUInteger _gifPreviewIndex;
	DYThumbnailImageView *_gifPreviewView;
	NSString *_videoCandidateFilename, *_videoCandidatePath;
	NSString *_videoPreviewFilename, *_videoPreviewPath;
	NSUInteger _videoPreviewIndex;
	double _videoPreviewFraction;
	NSUInteger _videoPreviewSeekGeneration;
	BOOL _videoPreviewScrubbing, _videoScrubFramePending;
	id _videoScrubModifierMonitor;
	NSEvent *_videoMouseDownEvent;
	NSString *_videoMouseDownFilename;
	NSUInteger _videoMouseDownIndex;
	BOOL _videoMouseDidDrag;
	AVPlayer *_videoPreviewPlayer;
	DYVideoFrameStream *_videoPreviewFrameStream;
	NSView *_videoPreviewView;
	NSMutableDictionary<NSString *, DYVisibleVideoGIF *> *_visibleVideoGIFs;
	DYVideoFrameStream *_videoGIFRequest;
	NSString *_videoGIFRequestFilename;
	NSUInteger _videoGIFRequestGeneration;
	BOOL _videoGIFRefreshScheduled;
}
@synthesize delegate, loadingImage;

+ (Class)cellClass { return [NSActionCell class]; }
	// NSActionCell or subclass required for target/action

#pragma mark services stuff
+ (void)initialize
{
	if (self != [DYWrappingMatrix class]) return;
	// prefs stuff
	[NSUserDefaults.standardUserDefaults registerDefaults:@{
		@"DYWrappingMatrixBgColor": [NSKeyedArchiver archivedDataWithRootObject:NSColor.controlBackgroundColor requiringSecureCoding:YES error:NULL],
		@"DYWrappingMatrixAllowMove": @NO,
		@"DYWrappingMatrixMaxCellWidth": @"320",
		@"thumbPadding": @(PADDING),
	}];
	
    id sendTypes = @[NSPasteboardTypeFileURL];
    [NSApp registerServicesMenuSendTypes:sendTypes returnTypes:@[]];
}
+ (NSSize)maxCellSize {
	NSInteger w = [NSUserDefaults.standardUserDefaults integerForKey:@"DYWrappingMatrixMaxCellWidth"];
	return NSMakeSize(w, w*3/4);
}

- (id)validRequestorForSendType:(NSString *)sendType
					 returnType:(NSString *)returnType {
    if (!returnType && [sendType isEqual:NSPasteboardTypeFileURL]) {
		if (selectedIndexes.count > 0)
			return self;
	}
    return [super validRequestorForSendType:sendType
								 returnType:returnType];
}
- (BOOL)writeSelectionToPasteboard:(NSPasteboard *)pboard
							 types:(NSArray *)types {
	if (![types containsObject:NSPasteboardTypeFileURL])
        return NO;
	return [pboard writeObjects:[filenames objectsAtIndexes:selectedIndexes].asFileURLs];
}

#pragma mark init stuff
- (instancetype)initWithFrame:(NSRect)frameRect
{
	if ((self = [super initWithFrame:frameRect]) != nil) {
		myCell = [[NSImageCell alloc] initImageCell:nil];
		myTextCell = [[NSTextFieldCell alloc] init];
		myTextCell.alignment = NSTextAlignmentCenter;
		images = [[NSMutableArray alloc] initWithCapacity:100];
		filenames = [[NSMutableArray alloc] initWithCapacity:100];
		selectedIndexes = [[NSMutableIndexSet alloc] init];
		requestedFilenames = [[NSMutableSet alloc] init];
		_movedUrls = [[NSMutableArray alloc] init];
		_originPaths = [[NSMutableArray alloc] init];
		// cellWidth should be initialized by an external controller during awakeFromNib
		_maxCellWidth = FLT_MAX;
		textHeight = DEFAULT_TEXTHEIGHT;
		autoRotate = YES;
		
		[self registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
	}
	return self;
}

- (void)awakeFromNib {
	[self.enclosingScrollView setPostsFrameChangedNotifications:YES];
	[NSNotificationCenter.defaultCenter addObserver:self
											 selector:@selector(resize:)
												 name:NSViewFrameDidChangeNotification
											   object:self.enclosingScrollView];
	NSUserDefaults *udf = NSUserDefaults.standardUserDefaults;
	float padding = [udf floatForKey:@"thumbPadding"];
	_vPadding = _hPadding = padding < 0 ? 0 : padding > PADDING ? PADDING : padding;
	NSData *colorData = [udf dataForKey:@"DYWrappingMatrixBgColor"];
	NSColor *aColor = [NSKeyedUnarchiver unarchivedObjectOfClass:[NSColor class] fromData:colorData error:NULL];
	if (aColor == nil) {
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wdeprecated-declarations"
		aColor = [NSUnarchiver unarchiveObjectWithData:colorData];
#pragma GCC diagnostic pop
		NSData *migratedData = [NSKeyedArchiver archivedDataWithRootObject:aColor requiringSecureCoding:YES error:NULL];
		[udf setObject:migratedData forKey:@"DYWrappingMatrixBgColor"];
	}
	bgColor = aColor;
	[NSUserDefaultsController.sharedUserDefaultsController addObserver:self
															  forKeyPath:@"values.DYWrappingMatrixMaxCellWidth"
																 options:NSKeyValueObservingOptionNew
																 context:NULL];
	[NSUserDefaultsController.sharedUserDefaultsController addObserver:self
															  forKeyPath:@"values.DYWrappingMatrixBgColor"
																 options:NSKeyValueObservingOptionNew
																 context:NULL];
	for (NSString *keyPath in VideoGIFSettingsPaths())
		[NSUserDefaultsController.sharedUserDefaultsController addObserver:self forKeyPath:keyPath
																	  options:0 context:VideoGIFSettingsContext];
	_respondsToLoadImageForFile = [delegate respondsToSelector:@selector(wrappingMatrixWantsImageForFile:atIndex:)];
	_respondsToSelectionDidChange = [delegate respondsToSelector:@selector(wrappingMatrixSelectionDidChange:)];
	_appDelegate = NSApp.delegate;
}

- (void)setMaxCellWidth:(float)w {
	if (w < _maxCellWidth) {
		_maxCellWidth = w; // this has to be set before we do the resizing
		self.cellWidth = cellWidth < w ? cellWidth : w;
	} else {
		_maxCellWidth = w;
		// tell delegate to reload anything we've loaded already
		// the delay is to wait for all the other windows to have emptied the thumbs cache before we start repopulating it
		NSUInteger n = filenames.count;
		if (n && _respondsToLoadImageForFile) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
			for (NSUInteger i = 0; i < n; ++i) {
				if (images[i] != loadingImage)
					[delegate wrappingMatrixWantsImageForFile:filenames[i] atIndex:i];
			}
		});
	}
}
- (void)observeValueForKeyPath:(NSString *)keyPath
					  ofObject:(id)object 
                        change:(NSDictionary *)c
                       context:(void *)context
{
	if (context == VideoPreviewStatusContext) {
		__weak typeof(self) weakSelf = self;
		dispatch_async(dispatch_get_main_queue(), ^{
			DYWrappingMatrix *matrix = weakSelf;
			if (!matrix) return;
			AVPlayer *player = matrix->_videoPreviewPlayer;
			AVPlayerItem *item = player.currentItem;
			if (object != player && object != item) return;
			if (player.status == AVPlayerStatusFailed || item.status == AVPlayerItemStatusFailed)
				[matrix fallBackToVideoFrameStream];
			else if (object == item && item.status == AVPlayerItemStatusReadyToPlay)
				[matrix seekVideoPreview];
		});
	} else if (context == VideoGIFSettingsContext) {
		__weak typeof(self) weakSelf = self;
		dispatch_async(dispatch_get_main_queue(), ^{
			[weakSelf clearVideoThumbnailGIFs];
			[weakSelf scheduleVideoGIFRefresh];
		});
	} else if ([keyPath isEqual:@"values.DYWrappingMatrixMaxCellWidth"]) {
		self.maxCellWidth = [NSUserDefaults.standardUserDefaults integerForKey:@"DYWrappingMatrixMaxCellWidth"];
	} else if ([keyPath isEqualToString:@"values.DYWrappingMatrixBgColor"]) {
		bgColor = [NSKeyedUnarchiver unarchivedObjectOfClass:[NSColor class] fromData:[NSUserDefaults.standardUserDefaults dataForKey:@"DYWrappingMatrixBgColor"] error:NULL];
		self.needsDisplay = YES;
	}
}

- (void)dealloc {
	[_videoGIFRequest cancel];
	if (_videoScrubModifierMonitor) [NSEvent removeMonitor:_videoScrubModifierMonitor];
	[_videoPreviewFrameStream cancel];
	[_videoPreviewPlayer removeObserver:self forKeyPath:@"status" context:VideoPreviewStatusContext];
	[_videoPreviewPlayer.currentItem removeObserver:self forKeyPath:@"status" context:VideoPreviewStatusContext];
	NSUserDefaultsController *u = NSUserDefaultsController.sharedUserDefaultsController;
	[u removeObserver:self forKeyPath:@"values.DYWrappingMatrixMaxCellWidth"];
	[u removeObserver:self forKeyPath:@"values.DYWrappingMatrixBgColor"];
	for (NSString *keyPath in VideoGIFSettingsPaths())
		[u removeObserver:self forKeyPath:keyPath context:VideoGIFSettingsContext];
	[NSNotificationCenter.defaultCenter removeObserver:self];
}

- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)canBecomeKeyView { return YES; }
- (BOOL)isFlipped { return YES; }

#pragma mark thumbnail previews

- (void)updateTrackingAreas {
	[super updateTrackingAreas];
	if (_thumbnailTrackingArea) return;
	NSTrackingAreaOptions options = NSTrackingMouseEnteredAndExited | NSTrackingMouseMoved |
		NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect;
	_thumbnailTrackingArea = [[NSTrackingArea alloc] initWithRect:NSZeroRect options:options owner:self userInfo:nil];
	[self addTrackingArea:_thumbnailTrackingArea];
}

- (void)viewWillMoveToWindow:(NSWindow *)newWindow {
	if (self.window != newWindow) {
		_videoMouseDownEvent = nil;
		[self stopThumbnailPreviews];
		[self clearVideoThumbnailGIFs];
		[NSNotificationCenter.defaultCenter removeObserver:self name:NSWindowDidResignKeyNotification object:self.window];
		[NSNotificationCenter.defaultCenter removeObserver:self name:NSWindowDidChangeOcclusionStateNotification object:self.window];
		[NSNotificationCenter.defaultCenter removeObserver:self name:NSViewBoundsDidChangeNotification object:self.enclosingScrollView.contentView];
	}
	[super viewWillMoveToWindow:newWindow];
}

- (void)viewDidMoveToWindow {
	[super viewDidMoveToWindow];
	if (!self.window) return;
	[NSNotificationCenter.defaultCenter addObserver:self selector:@selector(videoPreviewWindowDidResignKey:)
												 name:NSWindowDidResignKeyNotification object:self.window];
	[NSNotificationCenter.defaultCenter addObserver:self selector:@selector(videoGIFWindowVisibilityDidChange:)
												 name:NSWindowDidChangeOcclusionStateNotification object:self.window];
	NSClipView *clipView = self.enclosingScrollView.contentView;
	if (clipView) {
		clipView.postsBoundsChangedNotifications = YES;
		[NSNotificationCenter.defaultCenter addObserver:self selector:@selector(videoPreviewClipViewDidScroll:)
													 name:NSViewBoundsDidChangeNotification object:clipView];
	}
	[self scheduleVideoGIFRefresh];
}

- (void)viewDidHide {
	[super viewDidHide];
	_videoMouseDownEvent = nil;
	[self stopThumbnailPreviews];
	[self clearVideoThumbnailGIFs];
}

- (void)viewDidUnhide {
	[super viewDidUnhide];
	[self scheduleVideoGIFRefresh];
}

- (void)videoPreviewWindowDidResignKey:(NSNotification *)notification {
	_videoMouseDownEvent = nil;
	[self stopThumbnailPreviews];
}

- (void)videoPreviewClipViewDidScroll:(NSNotification *)notification {
	[self refreshThumbnailPreviewGeometry];
	[self scheduleVideoGIFRefresh];
}

- (NSString *)videoPathForIndex:(NSUInteger)index {
	NSString *filename = filenames[index];
	if (![_videoCandidateFilename isEqualToString:filename]) {
		_videoCandidateFilename = filename;
		NSString *resolvedPath = ResolveAliasToPath(filename);
		_videoCandidatePath = FileIsPreviewableVideo(resolvedPath) ? resolvedPath : nil;
	}
	return _videoCandidatePath;
}

- (BOOL)point:(NSPoint)point isInsideThumbnailAtIndex:(NSUInteger)index {
	return index < numCells && NSPointInRect(point, self.visibleRect) &&
		NSPointInRect(point, [self imageRectForIndex:index]);
}

- (void)stopThumbnailPreviews {
	[self stopGIFPreview];
	[self stopVideoPreview];
}

- (void)refreshThumbnailPreviewGeometry {
	[self refreshGIFPreviewGeometry];
	[self refreshVideoPreviewGeometry];
}

#pragma mark GIF hover preview

- (void)showGIFPreviewAtIndex:(NSUInteger)index {
	NSString *filename = filenames[index];
	if (_gifPreviewIndex != index || ![_gifPreviewFilename isEqualToString:filename]) [self stopGIFPreview];
	if (_gifPreviewView) return;

	NSImage *thumbnail = images[index];
	if (thumbnail == loadingImage) {
		_gifPreviewIndex = index;
		_gifPreviewFilename = filename;
		return;
	}
	if (![thumbnail isKindOfClass:DYAnimatedGIFThumbnail.class]) {
		[self stopGIFPreview];
		return;
	}

	NSString *path = ResolveAliasToPath(filename);
	if (!path) {
		[self stopGIFPreview];
		return;
	}
	_gifPreviewIndex = index;
	_gifPreviewFilename = filename;
	_gifPreviewView = [[DYThumbnailImageView alloc] initWithFrame:[self imageRectForIndex:index]];
	_gifPreviewView.imageScaling = NSImageScaleProportionallyDown;
	[self addSubview:_gifPreviewView];

	// Render ImageIO frames individually so playback cannot change the cached thumbnail's frame.
	__weak DYThumbnailImageView *weakPreview = _gifPreviewView;
	NSURL *url = [NSURL fileURLWithPath:path isDirectory:NO];
	OSStatus status = CGAnimateImageAtURLWithBlock((__bridge CFURLRef)url, NULL, ^(size_t frameIndex, CGImageRef frame, bool *stop) {
		DYThumbnailImageView *preview = weakPreview;
		NSView *matrix = preview.superview;
		if (!matrix) {
			*stop = true;
			return;
		}
		if (!preview.image) [matrix setNeedsDisplayInRect:preview.frame];
		preview.image = [[NSImage alloc] initWithCGImage:frame size:NSZeroSize];
	});
	if (status != noErr) [self stopGIFPreview];
}

- (void)stopGIFPreview {
	_gifPreviewFilename = nil;
	if (!_gifPreviewView) return;
	NSRect rect = _gifPreviewView.frame;
	[_gifPreviewView removeFromSuperview];
	_gifPreviewView = nil;
	[self setNeedsDisplayInRect:rect];
}

- (void)refreshGIFPreviewGeometry {
	if (!_gifPreviewFilename) return;
	NSPoint mouseLocation = [self convertPoint:self.window.mouseLocationOutsideOfEventStream fromView:nil];
	if (![self point:mouseLocation isInsideThumbnailAtIndex:_gifPreviewIndex] ||
		![_gifPreviewFilename isEqualToString:filenames[_gifPreviewIndex]]) {
		[self stopGIFPreview];
	} else {
		_gifPreviewView.frame = [self imageRectForIndex:_gifPreviewIndex];
	}
}

- (void)resumeGIFPreviewAfterLoadingIndex:(NSUInteger)index {
	if (!_gifPreviewFilename || _gifPreviewIndex != index) return;
	[self refreshGIFPreviewGeometry];
	if (_gifPreviewFilename) [self showGIFPreviewAtIndex:index];
}

#pragma mark video thumbnail autoplay

- (BOOL)canShowVideoGIFs {
	NSWindow *window = self.window;
	return VideoGIFAutoplayEnabled() && window.visible && !window.miniaturized &&
		(window.occlusionState & NSWindowOcclusionStateVisible) && !self.hiddenOrHasHiddenAncestor;
}

- (void)videoGIFWindowVisibilityDidChange:(NSNotification *)notification {
	if ([self canShowVideoGIFs]) [self scheduleVideoGIFRefresh];
	else [self clearVideoThumbnailGIFs];
}

- (void)scheduleVideoGIFRefresh {
	if (_videoGIFRefreshScheduled || !VideoGIFAutoplayEnabled()) return;
	_videoGIFRefreshScheduled = YES;
	__weak typeof(self) weakSelf = self;
	dispatch_async(dispatch_get_main_queue(), ^{
		DYWrappingMatrix *matrix = weakSelf;
		if (!matrix) return;
		matrix->_videoGIFRefreshScheduled = NO;
		[matrix refreshVisibleVideoGIFsRegenerating:NO];
	});
}

- (void)cancelVideoGIFRequest {
	++_videoGIFRequestGeneration;
	[_videoGIFRequest cancel];
	_videoGIFRequest = nil;
	_videoGIFRequestFilename = nil;
}

- (void)removeVideoGIFForFilename:(NSString *)filename {
	DYVisibleVideoGIF *entry = _visibleVideoGIFs[filename];
	entry.view.animates = NO;
	[entry.view removeFromSuperview];
	if ([_videoGIFRequestFilename isEqualToString:filename]) [self cancelVideoGIFRequest];
	[_visibleVideoGIFs removeObjectForKey:filename];
}

- (void)clearVideoThumbnailGIFs {
	[self cancelVideoGIFRequest];
	for (NSString *filename in _visibleVideoGIFs.allKeys) [self removeVideoGIFForFilename:filename];
	_visibleVideoGIFs = nil;
}

- (void)updateVideoGIFVisibilityForFilename:(NSString *)filename {
	DYThumbnailImageView *view = _visibleVideoGIFs[filename].view;
	if (!view) return;
	BOOL showsLivePreview = _videoPreviewView && [_videoPreviewFilename isEqualToString:filename];
	view.hidden = showsLivePreview;
	if (view.animates == showsLivePreview) view.animates = !showsLivePreview;
}

- (void)requestVideoGIFForFilename:(NSString *)filename entry:(DYVisibleVideoGIF *)entry {
	BOOL regenerate = !NSEqualSizes(entry.regenerationSize, NSZeroSize);
	NSSize size = regenerate ? entry.regenerationSize : entry.rect.size;
	NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
	NSInteger duration = [defaults integerForKey:@"videoThumbnailGIFDuration"];
	NSInteger rate = [defaults integerForKey:@"videoThumbnailGIFFrameRate"];
	NSUInteger generation = ++_videoGIFRequestGeneration;
	_videoGIFRequestFilename = filename;
	__weak typeof(self) weakSelf = self;
	_videoGIFRequest = DYRequestVideoThumbnailGIF(entry.path, size, duration ?: 10, rate ?: 1, regenerate, ^(NSURL *url) {
		DYWrappingMatrix *matrix = weakSelf;
		if (!matrix || generation != matrix->_videoGIFRequestGeneration) return;
		matrix->_videoGIFRequest = nil;
		matrix->_videoGIFRequestFilename = nil;
		entry.regenerationSize = NSZeroSize;
		if ([matrix canShowVideoGIFs] && NSIntersectsRect(entry.rect, matrix.visibleRect)) {
			NSImage *image = url ? [[NSImage alloc] initWithContentsOfURL:url] : nil;
			entry.failed = image == nil;
			if (image) {
				if (!entry.view) {
					entry.view = [[DYThumbnailImageView alloc] initWithFrame:entry.rect];
					entry.view.imageScaling = NSImageScaleProportionallyUpOrDown;
					[matrix addSubview:entry.view positioned:NSWindowBelow relativeTo:nil];
				}
				entry.view.image = image;
				[matrix updateVideoGIFVisibilityForFilename:filename];
			}
		}
		[matrix scheduleVideoGIFRefresh];
	});
}

- (void)refreshVisibleVideoGIFsRegenerating:(BOOL)regenerate {
	NSRect visible = self.visibleRect;
	if (![self canShowVideoGIFs] || numCells == 0 || area_h <= 0 || NSIsEmptyRect(visible)) {
		[self clearVideoThumbnailGIFs];
		return;
	}
	if (regenerate) [self cancelVideoGIFRequest];
	if (!_visibleVideoGIFs) _visibleVideoGIFs = [NSMutableDictionary dictionary];
	NSMutableSet<NSString *> *visibleFilenames = [NSMutableSet set];
	// Consult only the rows intersecting the scroll view.
	NSUInteger first = (NSUInteger)(MAX(0, NSMinY(visible)) / area_h) * numCols;
	NSUInteger end = MIN(numCells, (NSUInteger)ceil(MAX(0, NSMaxY(visible)) / area_h) * numCols);
	NSString *nextFilename;
	for (NSUInteger index = first; index < end; ++index) {
		if (images[index] == loadingImage) continue;
		NSRect rect = [self imageRectForIndex:index];
		if (!NSIntersectsRect(rect, visible)) continue;
		NSString *filename = filenames[index];
		[visibleFilenames addObject:filename];
		DYVisibleVideoGIF *entry = _visibleVideoGIFs[filename];
		if (!entry) {
			entry = [[DYVisibleVideoGIF alloc] init];
			entry.path = [self videoPathForIndex:index];
			_visibleVideoGIFs[filename] = entry;
		}
		if (!entry.path) continue;
		entry.rect = rect;
		entry.view.frame = rect;
		if (regenerate) {
			entry.regenerationSize = rect.size;
			entry.failed = NO;
		}
		if (!nextFilename && !entry.failed && (!entry.view || !NSEqualSizes(entry.regenerationSize, NSZeroSize)))
			nextFilename = filename;
	}
	for (NSString *filename in _visibleVideoGIFs.allKeys)
		if (![visibleFilenames containsObject:filename]) [self removeVideoGIFForFilename:filename];
	if (!_videoGIFRequest && nextFilename)
		[self requestVideoGIFForFilename:nextFilename entry:_visibleVideoGIFs[nextFilename]];
}

- (void)regenerateVideoThumbnailGIFs {
	[self refreshVisibleVideoGIFsRegenerating:YES];
}

#pragma mark interactive video previews

- (BOOL)isPreviewingVideoAtIndex:(NSUInteger)index resolvedPath:(NSString *)path {
	return _videoPreviewIndex == index && [_videoPreviewFilename isEqualToString:filenames[index]] &&
		[_videoPreviewPath isEqualToString:path];
}

- (double)videoFractionAtPoint:(NSPoint)point index:(NSUInteger)index {
	NSRect rect = [self imageRectForIndex:index];
	return MAX(0, MIN(1, (point.x - NSMinX(rect)) / NSWidth(rect)));
}

- (void)stopMonitoringVideoScrubModifier {
	if (!_videoScrubModifierMonitor) return;
	[NSEvent removeMonitor:_videoScrubModifierMonitor];
	_videoScrubModifierMonitor = nil;
}

- (void)monitorVideoScrubModifier:(NSEventModifierFlags)modifier {
	if (_videoScrubModifierMonitor) return;
	__weak typeof(self) weakSelf = self;
	_videoScrubModifierMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskFlagsChanged
																		handler:^NSEvent *(NSEvent *event) {
		DYWrappingMatrix *matrix = weakSelf;
		if (matrix && !matrix->_videoMouseDownEvent && !(event.modifierFlags & modifier))
			[matrix finishVideoScrubbing];
		return event;
	}];
}

- (void)finishVideoScrubbing {
	[self stopMonitoringVideoScrubModifier];
	[self refreshVideoPreviewGeometry];
	if (_videoPreviewScrubbing)
		[self showVideoPreviewAtIndex:_videoPreviewIndex resolvedPath:_videoPreviewPath
						  fromFraction:_videoPreviewFraction scrubbing:NO];
}

- (void)updateThumbnailPreviewAtPoint:(NSPoint)point modifierFlags:(NSEventModifierFlags)flags {
	if (_videoMouseDownEvent) return;
	if (!self.window.keyWindow || self.hiddenOrHasHiddenAncestor || numCells == 0) {
		[self stopThumbnailPreviews];
		return;
	}
	NSUInteger index = [self point2cellnum:point];
	if (![self point:point isInsideThumbnailAtIndex:index]) {
		[self stopThumbnailPreviews];
		return;
	}
	NSString *videoPath = [self videoPathForIndex:index];
	if (!videoPath) {
		[self stopVideoPreview];
		[self showGIFPreviewAtIndex:index];
		return;
	}
	[self stopGIFPreview];
	NSEventModifierFlags modifier = VideoScrubModifier();
	if (flags & modifier) {
		[self showVideoPreviewAtIndex:index resolvedPath:videoPath
						  fromFraction:[self videoFractionAtPoint:point index:index] scrubbing:YES];
		[self monitorVideoScrubModifier:modifier];
		return;
	}
	if (_videoScrubModifierMonitor) [self finishVideoScrubbing];
	if ([self isPreviewingVideoAtIndex:index resolvedPath:videoPath]) return;
	[self showVideoPreviewAtIndex:index resolvedPath:videoPath fromFraction:DYVideoThumbnailStartFraction() scrubbing:NO];
}

- (void)mouseEntered:(NSEvent *)event {
	[self updateThumbnailPreviewAtPoint:[self convertPoint:event.locationInWindow fromView:nil] modifierFlags:event.modifierFlags];
}

- (void)mouseMoved:(NSEvent *)event {
	[self updateThumbnailPreviewAtPoint:[self convertPoint:event.locationInWindow fromView:nil] modifierFlags:event.modifierFlags];
}

- (void)mouseExited:(NSEvent *)event {
	[self stopThumbnailPreviews];
}

- (void)cancelPendingVideoSeek {
	++_videoPreviewSeekGeneration;
	_videoScrubFramePending = NO;
	[_videoPreviewFrameStream cancel];
	[_videoPreviewPlayer.currentItem cancelPendingSeeks];
}

- (void)showVideoPreviewAtIndex:(NSUInteger)index resolvedPath:(NSString *)path
					fromFraction:(double)fraction scrubbing:(BOOL)scrubbing {
	BOOL sameVideo = [self isPreviewingVideoAtIndex:index resolvedPath:path];
	if (!sameVideo) {
		[self stopVideoPreview];
		_videoPreviewIndex = index;
		_videoPreviewFilename = filenames[index];
		_videoPreviewPath = path;
	} else if (scrubbing != _videoPreviewScrubbing) {
		[self cancelPendingVideoSeek];
	} else if (scrubbing && fraction == _videoPreviewFraction) {
		return;
	}
	_videoPreviewScrubbing = scrubbing;
	_videoPreviewFraction = fraction;
	if (_videoPreviewFrameStream || DYVideoUsesFrameStreamByDefault(path)) {
		[self startVideoFrameStreamForPath:path];
		return;
	}
	if (sameVideo) {
		[self seekVideoPreview];
		return;
	}
	NSURL *url = [NSURL fileURLWithPath:path isDirectory:NO];
	AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @YES}];
	AVPlayerItem *item = [AVPlayerItem playerItemWithAsset:asset];
	_videoPreviewPlayer = [AVPlayer playerWithPlayerItem:item];
	_videoPreviewPlayer.muted = YES;
	[_videoPreviewPlayer addObserver:self forKeyPath:@"status" options:NSKeyValueObservingOptionInitial context:VideoPreviewStatusContext];
	[item addObserver:self forKeyPath:@"status" options:NSKeyValueObservingOptionInitial context:VideoPreviewStatusContext];
}

- (void)startVideoFrameStreamForPath:(NSString *)path {
	if (_videoScrubFramePending) return;
	NSUInteger generation = ++_videoPreviewSeekGeneration;
	[_videoPreviewFrameStream cancel];
	NSRect thumbnailRect = [self imageRectForIndex:_videoPreviewIndex];
	NSSize pixelSize = [self convertRectToBacking:thumbnailRect].size;
	double fraction = _videoPreviewFraction;
	__weak typeof(self) weakSelf = self;
	if (_videoPreviewScrubbing) {
		_videoScrubFramePending = YES;
		_videoPreviewFrameStream = DYRequestVideoFrame(path, fraction, pixelSize, ^(CGImageRef frame) {
			DYWrappingMatrix *matrix = weakSelf;
			if (frame) [matrix displayVideoFrame:frame generation:generation];
			[matrix finishVideoScrubFrameAtFraction:fraction generation:generation];
		});
	} else {
		_videoPreviewFrameStream = DYStartVideoFrameStream(path, fraction, pixelSize, ^(CGImageRef frame) {
			[weakSelf displayVideoFrame:frame generation:generation];
		});
	}
}

- (void)finishVideoScrubFrameAtFraction:(double)fraction generation:(NSUInteger)generation {
	if (!_videoPreviewScrubbing || generation != _videoPreviewSeekGeneration) return;
	_videoScrubFramePending = NO;
	// Pointer events received during a seek replace its pending target with the latest position.
	if (fraction == _videoPreviewFraction) return;
	if (_videoPreviewPlayer) [self seekVideoPreview];
	else [self startVideoFrameStreamForPath:_videoPreviewPath];
}

- (void)displayVideoFrame:(CGImageRef)frame generation:(NSUInteger)generation {
	if (generation != _videoPreviewSeekGeneration) return;
	DYThumbnailImageView *view = (DYThumbnailImageView *)_videoPreviewView;
	if (!view) {
		[self refreshVideoPreviewGeometry];
		if (generation != _videoPreviewSeekGeneration) return;
		view = [[DYThumbnailImageView alloc] initWithFrame:[self imageRectForIndex:_videoPreviewIndex]];
		view.imageScaling = NSImageScaleProportionallyUpOrDown;
		_videoPreviewView = view;
		[self addSubview:view];
		[self updateVideoGIFVisibilityForFilename:_videoPreviewFilename];
	}
	NSSize pixelSize = NSMakeSize(CGImageGetWidth(frame), CGImageGetHeight(frame));
	view.image = [[NSImage alloc] initWithCGImage:frame size:[self convertSizeFromBacking:pixelSize]];
}

- (void)seekVideoPreview {
	AVPlayer *player = _videoPreviewPlayer;
	AVPlayerItem *item = player.currentItem;
	if (item.status != AVPlayerItemStatusReadyToPlay || _videoScrubFramePending) return;
	double fraction = _videoPreviewFraction;
	CMTime position = DYVideoTimeAtFraction(item.duration, fraction);
	if (!CMTIME_IS_NUMERIC(position)) {
		[self fallBackToVideoFrameStream];
		return;
	}
	NSUInteger generation = ++_videoPreviewSeekGeneration;
	_videoScrubFramePending = _videoPreviewScrubbing;
	[player pause];
	__weak typeof(self) weakSelf = self;
	[player seekToTime:position toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero completionHandler:^(BOOL finished) {
		dispatch_async(dispatch_get_main_queue(), ^{
			DYWrappingMatrix *matrix = weakSelf;
			if (!matrix || generation != matrix->_videoPreviewSeekGeneration) return;
			if (finished) {
				[matrix showNativeVideoPreview];
				[matrix finishVideoScrubFrameAtFraction:fraction generation:generation];
			} else {
				[matrix fallBackToVideoFrameStream];
			}
		});
	}];
}

- (void)showNativeVideoPreview {
	[self refreshVideoPreviewGeometry];
	if (!_videoPreviewPlayer) return;
	DYThumbnailVideoView *view = (DYThumbnailVideoView *)_videoPreviewView;
	if (!_videoPreviewView) {
		view = [[DYThumbnailVideoView alloc] initWithFrame:[self imageRectForIndex:_videoPreviewIndex]];
		view.wantsLayer = YES;
		view.playerLayer.player = _videoPreviewPlayer;
		_videoPreviewView = view;
		[self addSubview:view];
		[self updateVideoGIFVisibilityForFilename:_videoPreviewFilename];
		// A playable item can still have no video frames the native layer can display.
		__weak typeof(self) weakSelf = self;
		__weak AVPlayerLayer *weakLayer = view.playerLayer;
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
			DYWrappingMatrix *matrix = weakSelf;
			AVPlayerLayer *layer = weakLayer;
			if (matrix && layer && matrix->_videoPreviewView.layer == layer && !layer.readyForDisplay)
				[matrix fallBackToVideoFrameStream];
		});
	}
	if (!_videoPreviewScrubbing) [_videoPreviewPlayer play];
}

- (void)fallBackToVideoFrameStream {
	[self refreshVideoPreviewGeometry];
	if (!_videoPreviewPlayer) return;
	[self cancelPendingVideoSeek];
	[self stopNativeVideoPreview];
	[self updateVideoGIFVisibilityForFilename:_videoPreviewFilename];
	[self startVideoFrameStreamForPath:_videoPreviewPath];
}

- (void)stopNativeVideoPreview {
	if (!_videoPreviewPlayer) return;
	AVPlayerItem *item = _videoPreviewPlayer.currentItem;
	[_videoPreviewPlayer removeObserver:self forKeyPath:@"status" context:VideoPreviewStatusContext];
	[item removeObserver:self forKeyPath:@"status" context:VideoPreviewStatusContext];
	[item cancelPendingSeeks];
	[_videoPreviewPlayer pause];
	((DYThumbnailVideoView *)_videoPreviewView).playerLayer.player = nil;
	_videoPreviewPlayer = nil;
	[_videoPreviewView removeFromSuperview];
	_videoPreviewView = nil;
}

- (void)stopVideoPreview {
	if (!_videoPreviewFilename) return;
	NSString *filename = _videoPreviewFilename;
	[self stopMonitoringVideoScrubModifier];
	[self cancelPendingVideoSeek];
	_videoPreviewScrubbing = NO;
	_videoPreviewFrameStream = nil;
	[self stopNativeVideoPreview];
	_videoPreviewFilename = nil;
	_videoPreviewPath = nil;
	[_videoPreviewView removeFromSuperview];
	_videoPreviewView = nil;
	[self updateVideoGIFVisibilityForFilename:filename];
}

- (void)refreshVideoPreviewGeometry {
	if (!_videoPreviewFilename) return;
	NSPoint mouseLocation = [self convertPoint:self.window.mouseLocationOutsideOfEventStream fromView:nil];
	if (_videoPreviewIndex >= numCells || ![_videoPreviewFilename isEqualToString:filenames[_videoPreviewIndex]] ||
		![self point:mouseLocation isInsideThumbnailAtIndex:_videoPreviewIndex]) {
		[self stopVideoPreview];
	} else {
		_videoPreviewView.frame = [self imageRectForIndex:_videoPreviewIndex];
	}
}

- (void)resetVideoPreview {
	if (!_videoPreviewFilename) return;
	[self stopVideoPreview];
	[self updateThumbnailPreviewAtPoint:[self convertPoint:self.window.mouseLocationOutsideOfEventStream fromView:nil] modifierFlags:0];
}

#pragma mark display/drag stuff
- (float)maxCellWidth {
	return _maxCellWidth;
}
- (float)minCellWidth { return MIN_CELL_WIDTH; }
- (float)cellWidth { return cellWidth; }
- (void)setCellWidth:(float)w {
	if (w < MIN_CELL_WIDTH) w = MIN_CELL_WIDTH;
	else if (w > _maxCellWidth) w = _maxCellWidth;
	if (cellWidth == w) return;
	cellWidth = w;
	[self resize:nil];
	[self setNeedsDisplay:YES];
}


- (void)calculateCellSizes {
	// all values dependent on bounds width, cellWidth(, numCells for resize:)
	float availableWidth = MAX(1, NSWidth(self.bounds));
	// Keep the slider's requested width so it still applies when the window grows.
	layoutCellWidth = MIN(cellWidth, availableWidth);
	cellHeight = layoutCellWidth * 3 / 4;
	numCols = MAX(1, (int)availableWidth / MAX(1, (int)layoutCellWidth + _hPadding / 2));
	columnSpacing = (availableWidth - numCols * layoutCellWidth) / numCols;
	area_w = layoutCellWidth + columnSpacing;
	area_h = cellHeight + _vPadding + textHeight;
}
- (NSInteger)point2cellnum:(NSPoint)p {
	NSInteger col = MIN(numCols-1, (NSInteger)p.x/area_w); if (col < 0) col = 0;
	NSInteger row = (NSInteger)p.y/area_h;
	NSInteger n = col + numCols*row; if (n<0) n=0;
	return n; // n might be > numCells-1
}
- (NSRect)cellnum2rect:(NSUInteger)n {
	NSUInteger row, col;
	row = n/numCols;
	col = n%numCols;
	return NSMakeRect(area_w*col,area_h*row,area_w, area_h);
}
- (NSRect)imageRectForIndex:(NSUInteger)n {
	NSUInteger row, col;
	row = n/numCols;
	col = n%numCols;
	return ScaledCenteredRect([self imageSizeForIndex:n],
							  NSMakeRect(layoutCellWidth*col + columnSpacing*(col + 0.5),
										 (cellHeight+textHeight)*row + _vPadding*(row+0.5),
										 layoutCellWidth, cellHeight)); // rect for cell only
}

- (void)selectionNeedsDisplay:(NSUInteger)n {
	NSUInteger row, col;
	row = n/numCols;
	col = n%numCols;
	float x, y, x2, y2;
	NSRect r = [self imageRectForIndex:n]; // use this because it's integral
	// top left of area
	x = area_w*col;                      y = area_h*row;
	// bottom right of cell
	x2 = r.origin.x + r.size.width;     y2 = r.origin.y + r.size.height;
	[self setNeedsDisplayInRect:NSMakeRect(x,y, area_w, r.origin.y-y)]; // top
	[self setNeedsDisplayInRect:NSMakeRect(x,y2, area_w, y+area_h-y2)]; // bottom
	[self setNeedsDisplayInRect:NSMakeRect(x,r.origin.y,
										   r.origin.x-x, r.size.height)]; // left
	[self setNeedsDisplayInRect:NSMakeRect(x2, r.origin.y,
										   x+area_w-x2,r.size.height)]; // right
}

- (void)setImageBackgroundColor:(NSColor *)aColor {
	if (_imageBackgroundColor != aColor) {
		_imageBackgroundColor = aColor;
		self.needsDisplay = YES;
	}
}

#pragma mark NSDraggingSource stuff
- (NSDragOperation)draggingSession:(NSDraggingSession *)session sourceOperationMaskForDraggingContext:(NSDraggingContext)context {
	if (context == NSDraggingContextWithinApplication) return NSDragOperationNone;
	unsigned int o = NSDragOperationGeneric | NSDragOperationDelete | NSDragOperationCopy;
	if ([NSUserDefaults.standardUserDefaults boolForKey:@"DYWrappingMatrixAllowMove"])
		o |= NSDragOperationLink | NSDragOperationMove;
	// NSDragOperationLink creates aliases in the finder
	return o;
}

- (void)draggingSession:(NSDraggingSession *)session movedToPoint:(NSPoint)screenPoint {
	session.draggingFormation = NSDraggingFormationPile;
}

- (void)draggingSession:(NSDraggingSession *)session endedAtPoint:(NSPoint)aPoint operation:(NSDragOperation)operation {
	if (operation == NSDragOperationDelete) {
		if ([_appDelegate respondsToSelector:@selector(moveToTrash:)])
			[_appDelegate moveToTrash:nil];
	} else if (operation == NSDragOperationMove) {
		if ([_appDelegate respondsToSelector:@selector(moveElsewhere)])
			[_appDelegate moveElsewhere];
	}
	// moveElsewhere should have retained copies of these, so OK to reset them now
	[_movedUrls removeAllObjects];
	[_originPaths removeAllObjects];
}

- (NSArray<NSURL *> *)movedUrls {
	return [_movedUrls copy];
}

- (NSArray<NSString *> *)originPaths {
	return [_originPaths copy];
}

#pragma mark filename stuff

- (BOOL)showFilenames {
	return textHeight > 0;
}
- (void)setShowFilenames:(BOOL)b {
	// preserve the scrollpoint relative to the top left visible thumbnail
	NSPoint mouseLoc = [self convertPoint:NSMakePoint(1, 1) fromView:self.enclosingScrollView]; // for some reason NSZeroPoint isn't quite right...
	NSInteger row = (NSInteger)mouseLoc.y/area_h;
	float dy = mouseLoc.y - area_h*row;

	// show/hide filenames
	if (b) {
		textHeight = DEFAULT_TEXTHEIGHT;
	} else {
		textHeight = 0;
	}
	[self resize:nil];
	self.needsDisplay = YES; // you need this because it doesn't redraw if there's not enough items in the window to make it look like the scrollview changed
	
	// restore scrollpoint
	[self scrollPoint:NSMakePoint(0, row*area_h + dy)];
}

#pragma mark menu stuff

- (BOOL)validateMenuItem:(NSMenuItem *)menuItem {
	if (menuItem.action == @selector(copy:)) return selectedIndexes.count > 0;
	// selectAll:/selectNone:
	return filenames.count > 0;
}

- (IBAction)copy:(id)sender {
	NSMutableArray *items = [NSMutableArray arrayWithCapacity:selectedIndexes.count];
	[selectedIndexes enumerateIndexesUsingBlock:^(NSUInteger idx, BOOL *stop) {
		NSString *path = filenames[idx];
		NSPasteboardItem *pbi = [[NSPasteboardItem alloc] init];
		[pbi setString:path forType:NSPasteboardTypeString];
		[pbi setString:[NSURL fileURLWithPath:path isDirectory:NO].absoluteString  forType:NSPasteboardTypeFileURL];
		[items addObject:pbi];
	}];
	NSPasteboard *pb = NSPasteboard.generalPasteboard;
	[pb clearContents];
	[pb writeObjects:items];
}

#pragma mark event stuff
- (void)updateMouseSelectionFromIndex:(NSUInteger)anchor toIndex:(NSUInteger)index
					originalSelection:(NSIndexSet *)original toggling:(BOOL)toggling {
	NSMutableIndexSet *changed = [selectedIndexes mutableCopy];
	[selectedIndexes removeAllIndexes];
	[selectedIndexes addIndexes:original];
	NSUInteger first = MIN(anchor, index), last = MIN(MAX(anchor, index), numCells - 1);
	if (first <= last) {
		if (toggling) {
			for (NSUInteger i = first; i <= last; ++i) {
				if ([selectedIndexes containsIndex:i]) [selectedIndexes removeIndex:i];
				else [selectedIndexes addIndex:i];
			}
		} else {
			[selectedIndexes addIndexesInRange:NSMakeRange(first, last - first + 1)];
		}
	}
	[changed symmetricDifference:selectedIndexes];
	if (!changed.count) return;
	[self notifySelectionDidChange];
	[changed enumerateIndexesUsingBlock:^(NSUInteger i, BOOL *stop) {
		[self selectionNeedsDisplay:i];
	}];
}

- (BOOL)handleVideoMouseDown:(NSEvent *)event atPoint:(NSPoint)point index:(NSUInteger)index {
	if (![self point:point isInsideThumbnailAtIndex:index] || ![self videoPathForIndex:index]) return NO;
	[self stopGIFPreview];
	// Use responder events so asynchronous preview frames can display during the drag.
	_videoMouseDownEvent = event;
	_videoMouseDownIndex = index;
	_videoMouseDownFilename = filenames[index];
	_videoMouseDidDrag = NO;
	BOOL doubleClick = event.clickCount == 2 && [delegate respondsToSelector:@selector(wrappingMatrixOpenVideoFile:)];
	if (!doubleClick && !(event.modifierFlags & VideoScrubModifier())) {
		BOOL shifting = (event.modifierFlags & NSEventModifierFlagShift) != 0;
		BOOL command = (event.modifierFlags & NSEventModifierFlagCommand) != 0;
		BOOL alreadySelected = [selectedIndexes containsIndex:index];
		NSUInteger anchor = index;
		if (shifting && (command || !alreadySelected))
			anchor = index < selectedIndexes.lastIndex ? selectedIndexes.firstIndex : selectedIndexes.lastIndex;
		NSIndexSet *original = shifting || command || alreadySelected ? [selectedIndexes copy] : [NSIndexSet indexSet];
		[self updateMouseSelectionFromIndex:anchor toIndex:index originalSelection:original toggling:command && !shifting];
	}
	return YES;
}

- (NSString *)videoMousePathAtPoint:(NSPoint)point {
	NSUInteger index = _videoMouseDownIndex;
	if (!self.window.keyWindow || self.hiddenOrHasHiddenAncestor ||
		![self point:point isInsideThumbnailAtIndex:index] || ![_videoMouseDownFilename isEqualToString:filenames[index]])
		return nil;
	return [self videoPathForIndex:index];
}

- (void)mouseDragged:(NSEvent *)event {
	if (!_videoMouseDownEvent) {
		[super mouseDragged:event];
		return;
	}
	_videoMouseDidDrag = YES;
	[self stopMonitoringVideoScrubModifier];
	NSPoint point = [self convertPoint:event.locationInWindow fromView:nil];
	NSString *path = [self videoMousePathAtPoint:point];
	if (path) {
		NSUInteger index = _videoMouseDownIndex;
		[self showVideoPreviewAtIndex:index resolvedPath:path
						  fromFraction:[self videoFractionAtPoint:point index:index] scrubbing:YES];
	} else {
		[self stopVideoPreview];
	}
}

- (void)mouseUp:(NSEvent *)event {
	NSEvent *mouseDown = _videoMouseDownEvent;
	if (!mouseDown) {
		[super mouseUp:event];
		return;
	}
	NSPoint point = [self convertPoint:event.locationInWindow fromView:nil];
	NSString *path = [self videoMousePathAtPoint:point];
	NSUInteger index = _videoMouseDownIndex;
	NSString *filename = _videoMouseDownFilename;
	_videoMouseDownEvent = nil;
	_videoMouseDownFilename = nil;
	NSEventModifierFlags modifier = VideoScrubModifier();
	if (!path) {
		[self stopVideoPreview];
	} else if (_videoMouseDidDrag) {
		BOOL scrubbing = (event.modifierFlags & modifier) != 0;
		[self showVideoPreviewAtIndex:index resolvedPath:path
						  fromFraction:[self videoFractionAtPoint:point index:index] scrubbing:scrubbing];
		if (scrubbing) [self monitorVideoScrubModifier:modifier];
	} else if (mouseDown.clickCount == 2 && [delegate respondsToSelector:@selector(wrappingMatrixOpenVideoFile:)]) {
		[self stopVideoPreview];
		[delegate wrappingMatrixOpenVideoFile:filename];
	} else if (mouseDown.modifierFlags & modifier) {
		[self stopMonitoringVideoScrubModifier];
		NSPoint downPoint = [self convertPoint:mouseDown.locationInWindow fromView:nil];
		[self showVideoPreviewAtIndex:index resolvedPath:path
						  fromFraction:[self videoFractionAtPoint:downPoint index:index] scrubbing:NO];
	} else if (_videoPreviewScrubbing && !(event.modifierFlags & modifier)) {
		[self finishVideoScrubbing];
	}
}

- (void)mouseDown:(NSEvent *)theEvent {
	[self.window makeFirstResponder:self];
	_videoMouseDownEvent = nil;
	_videoMouseDownFilename = nil;
	if (numCells == 0) return;
	NSPoint mouseLoc = [self convertPoint:theEvent.locationInWindow fromView:nil];
	NSUInteger mouseDownCellNum = [self point2cellnum:mouseLoc];
	if ([self handleVideoMouseDown:theEvent atPoint:mouseLoc index:mouseDownCellNum]) return;

	BOOL keepOn = YES;
	char doDrag = 0;
	NSMutableIndexSet *oldSelection = [selectedIndexes mutableCopy];
	BOOL shiftKeyDown = (theEvent.modifierFlags & NSEventModifierFlagShift) != 0;
	BOOL cmdKeyDown = (theEvent.modifierFlags & NSEventModifierFlagCommand) != 0;

	if (![selectedIndexes containsIndex:mouseDownCellNum] && !shiftKeyDown && !cmdKeyDown) {
		[oldSelection removeAllIndexes];
	}
	if (!cmdKeyDown && mouseDownCellNum < numCells &&
		([selectedIndexes containsIndex:mouseDownCellNum] ||
		 (NSPointInRect(mouseLoc, [self imageRectForIndex:mouseDownCellNum]) && !shiftKeyDown))) {
		// we should drag if started in selection
		// or dragging the actual image
		doDrag = 1;
	} else if (shiftKeyDown) {
		// if shift key is down, it's as if we had dragged from the end of the old selection
		mouseDownCellNum = mouseDownCellNum < selectedIndexes.lastIndex
			? selectedIndexes.firstIndex
			: selectedIndexes.lastIndex;
	}
	[NSEvent startPeriodicEventsAfterDelay:0 withPeriod:0.3];
    while (1) {
		mouseLoc = theEvent.locationInWindow;
        switch (theEvent.type) {
			case NSEventTypePeriodic:
				mouseLoc = self.window.mouseLocationOutsideOfEventStream;
			case NSEventTypeLeftMouseDown: // for the first iteration only
			case NSEventTypeLeftMouseDragged:
				mouseLoc = [self convertPoint:mouseLoc fromView:nil];
				[self refreshThumbnailPreviewGeometry];
				if (doDrag && theEvent.type == NSEventTypeLeftMouseDragged) {
					doDrag = 2;
					keepOn = NO;
					break;
				}
				[self updateMouseSelectionFromIndex:mouseDownCellNum toIndex:[self point2cellnum:mouseLoc]
								   originalSelection:oldSelection toggling:cmdKeyDown && !shiftKeyDown];
				if (![self mouse:mouseLoc inRect:self.visibleRect])
					[self autoscroll:theEvent]; // always check visibleRect for autoscroll
				break;
			case NSEventTypeLeftMouseUp:
				if (theEvent.clickCount == 2
					&& mouseDownCellNum < numCells
					&& !shiftKeyDown && !cmdKeyDown)
					[self sendAction:self.action to:self.target];
				keepOn = NO;
				break;
            default:
				break;
        }
		if (!keepOn) break;
        theEvent = [self.window nextEventMatchingMask:
					NSEventMaskLeftMouseUp | NSEventMaskLeftMouseDragged | NSEventMaskPeriodic];
    }
	[NSEvent stopPeriodicEvents];
	if (doDrag == 2) {
		[self stopThumbnailPreviews];
		NSMutableArray *draggingItems = [NSMutableArray arrayWithCapacity:selectedIndexes.count];
		[selectedIndexes enumerateIndexesUsingBlock:^(NSUInteger idx, BOOL * _Nonnull stop) {
			NSString *path = filenames[idx];
			NSURL *url = [NSURL fileURLWithPath:path isDirectory:NO];
			[_originPaths addObject:path];
			[_movedUrls addObject:url.fileReferenceURL];
			NSPasteboardItem *pbi = [[NSPasteboardItem alloc] init];
			[pbi setString:url.absoluteString forType:NSPasteboardTypeFileURL];
			NSDraggingItem *item = [[NSDraggingItem alloc] initWithPasteboardWriter:pbi];
			// set an image to be dragged
			// for performance reasons we use a block as an imagecomponentprovider rather than actual nsimages
			// contrary to the documentation, the imageComponentsProvider is a block that returns an array, not an array of blocks
			NSRect imageRect = [self imageRectForIndex:idx];
			NSImage *image = images[idx]; // the block should capture a ref to the image, not to our images array
			unsigned short eo = [self exifOrientationForIndex:idx];
			item.draggingFrame = imageRect;
			imageRect.origin = NSZeroPoint; // origin must be zero for the block to work correctly
			item.imageComponentsProvider = ^NSArray<NSDraggingImageComponent *> * _Nonnull {
				NSDraggingImageComponent *c = [NSDraggingImageComponent draggingImageComponentWithKey:NSDraggingImageComponentIconKey];
				c.frame = imageRect;
				NSImage *contents;
				if (eo > 1) {
					CGFloat r = 0; BOOL imgFlipped = NO;
					switch (eo) {
						case 5: imgFlipped = YES; case 8: r = 90; break;
						case 7: imgFlipped = YES; case 6: r = -90; break;
						case 3: r = 180; break;
						case 4: r = 180; case 2: imgFlipped = YES; break;
					}
					NSSize oldSize = image.size;
					NSSize newSize = eo >= 5 ? (NSSize){oldSize.height, oldSize.width} : oldSize;
					// think of this transform in the new image's coordinates
					NSAffineTransform *transform = [NSAffineTransform transform];
					[transform translateXBy:newSize.width/2 yBy:newSize.height/2]; // move origin to center of new rect
					[transform rotateByDegrees:r]; // rotate our coordinate system
					if (imgFlipped) [transform scaleXBy:-1 yBy:1];
					[transform translateXBy:-oldSize.width/2 yBy:-oldSize.height/2]; // set origin to where the image will be drawn
					contents = [[NSImage alloc] initWithSize:newSize];
					[contents lockFocus];
					[transform concat];
					[image drawAtPoint:NSZeroPoint fromRect:NSZeroRect operation:NSCompositingOperationCopy fraction:1.0];
					[contents unlockFocus];
				} else {
					contents = image;
				}
				c.contents = contents;
				return @[c];
			};
			[draggingItems addObject:item];
		}];
		[self beginDraggingSessionWithItems:draggingItems event:theEvent source:self];
	}
}

- (void)resize:(id)anObject {
	NSRect myFrame = self.frame;
	if (anObject) {
		// called from NSViewFrameDidChangeNotification.
		// for some reason screen resolution/size changes trigger the notification,
		// but fail to update our width
		myFrame.size.width = self.superview.bounds.size.width;
		self.frame = myFrame;
	}
	[self calculateCellSizes];
	[self refreshThumbnailPreviewGeometry];
	[self scheduleVideoGIFRefresh];
	NSSize mySize = myFrame.size;
	NSUInteger numRows = numCells == 0 ? 0 : (numCells-1)/numCols + 1;
	float h = MAX(floorf(numRows*area_h), [[self superview] frame].size.height);
	if (mySize.height != h) {
		mySize.height = h;
		_contentSize = mySize;
		[self invalidateIntrinsicContentSize];
	}
}

- (NSSize)intrinsicContentSize
{
	return _contentSize;
}

- (void)drawRect:(NSRect)rect {
	NSGraphicsContext *cg = NSGraphicsContext.currentContext;
	NSImageInterpolation oldInterp = cg.imageInterpolation;
	cg.imageInterpolation = NSImageInterpolationNone;
	
	[bgColor set];
	[NSBezierPath fillRect:rect];
	NSUInteger i, row, col;
	NSRect areaRect = NSMakeRect(0, 0, area_w, area_h);
	NSRect textCellRect = NSMakeRect(0, 0, area_w, textHeight + _vPadding/2);
	NSRect cellRect;
	NSWindow *myWindow = self.window;
	myTextCell.font = [NSFont systemFontOfSize:cellWidth >= 160 ? 12 : 4+cellWidth/20]; // ranges from 6 to 12: 6 + 6*(cellWidth-40)/(160-40)
	myTextCell.textColor = bgColor.bestTextColor;
	for (i=0; i<numCells; ++i) {
		row = i/numCols;
		col = i%numCols;
		areaRect.origin = NSMakePoint(area_w*col, area_h*row);
		if (![self needsToDrawRect:areaRect]) continue;
		// color the selection
		if ([selectedIndexes containsIndex:i]) {
			[(myWindow.firstResponder == self && myWindow.keyWindow
			  ? NSColor.selectedTextBackgroundColor
			  : NSColor.lightGrayColor) set];
			[NSBezierPath fillRect:areaRect];
		}
		// retrieve the image, or ask the delegate to load it and send it back if it hasn't been set yet
		NSImage *img = images[i];
		NSString *filename = filenames[i];
		if (img == loadingImage) {
			if (_respondsToLoadImageForFile && ![requestedFilenames containsObject:filename]) {
				NSImage *newImage = [delegate wrappingMatrixWantsImageForFile:filename atIndex:i];
				if (newImage) {
					images[i] = newImage;
					img = newImage;
					if (_gifPreviewFilename && _gifPreviewIndex == i) {
						__weak typeof(self) weakSelf = self;
						dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf resumeGIFPreviewAfterLoadingIndex:i]; });
					}
					[self scheduleVideoGIFRefresh];
				} else {
					[requestedFilenames addObject:filename];
				}
			}
		}
		// Draw the background without the poster so transparent animation frames show through correctly.
		myCell.image = _gifPreviewIndex == i && _gifPreviewView.image ? nil : img;
		// calculate drawing area for thumb and filename area
		if (textHeight) {
			textCellRect.origin.x = areaRect.origin.x;
			textCellRect.origin.y = areaRect.origin.y + area_h - textHeight - _vPadding/2;
		}
		cellRect = [self imageRectForIndex:i];
		if (![self needsToDrawRect:cellRect] &&
			(textHeight == 0
			 || ![self needsToDrawRect:textCellRect])) {
			//NSLog(@"skipped cell %i", i);
			continue;
		}
		// PDFs and SVGs assume a white page behind their transparency, so always back them
		// with white rather than the user-chosen transparent-image background color
		[(IsNotCGImage(filename.pathExtension.lowercaseString) ? NSColor.whiteColor : _imageBackgroundColor) set];
		[NSBezierPath fillRect:[self backingAlignedRect:cellRect options:NSAlignAllEdgesInward]];
		if (autoRotate) {
			unsigned short orientation = [self exifOrientationForIndex:i];
			int r = 0; BOOL imgFlipped = NO;
			switch (orientation) {
				case 4: r = 180; case 2: imgFlipped = YES; break;
				case 5: imgFlipped = YES; case 8: r = -90; break;
				case 7: imgFlipped = YES; case 6: r = 90; break;
				case 3: r = 180; break;
			}
			NSAffineTransform *transform = [NSAffineTransform transform];
			CGFloat tx = cellRect.origin.x+cellRect.size.width/2, ty = cellRect.origin.y+cellRect.size.height/2;
			[transform translateXBy:tx yBy:ty];
			[transform rotateByDegrees:r];
			if (imgFlipped) [transform scaleXBy:-1 yBy:1];
			[transform translateXBy:-tx yBy:-ty];
			[transform concat];
			NSRect cellRect2 = cellRect;
			if (orientation >= 5) {
				// swap
				cellRect2.size.width = cellRect.size.height;
				cellRect2.size.height = cellRect.size.width;
				
				// adjust for rotation offset
				float offset = (cellRect.size.width - cellRect.size.height)/2;
				cellRect2.origin.x += offset;
				cellRect2.origin.y -= offset;
			}
			[myCell drawInteriorWithFrame:cellRect2 inView:self];
			[transform invert];
			[transform concat];
		} else {
			[myCell drawInteriorWithFrame:cellRect inView:self];
		}
		
		if (textHeight) {
			myTextCell.stringValue = filename.lastPathComponent;
			[myTextCell drawInteriorWithFrame:textCellRect inView:self];
		}
	}
	if (dragEntered) {
		[[NSColor.lightGrayColor colorWithAlphaComponent:0.5] set];
		[NSBezierPath fillRect:rect];
	}
	cg.imageInterpolation = oldInterp;
}
- (void)scrollSelectionToVisible:(NSUInteger)n {
	[self notifySelectionDidChange];
	NSRect r = [self cellnum2rect:n];
	[self selectionNeedsDisplay:n];
	// round down for better auto-scrolling
	r.size.height = (int)r.size.height;
	if (![self mouse:r.origin inRect:self.visibleRect])
		[self scrollRectToVisible:r];
}
- (void)scrollToFirstSelected:(NSIndexSet *)x {
	[selectedIndexes addIndexes:x];
	[selectedIndexes enumerateIndexesUsingBlock:^(NSUInteger i, BOOL * _Nonnull stop) {
		[self selectionNeedsDisplay:i];
	}];
	NSRect r = [self cellnum2rect:x.firstIndex];
	if (selectedIndexes.count > 1) {
		// scroll such that the first selected thumb is a little bit below the top of the view
		CGFloat scrollHeight = self.visibleRect.size.height - 30;
		r.size.height = r.size.height > scrollHeight ? r.size.height : scrollHeight;
	}
	r.size.height = (int)r.size.height;
	[self scrollRectToVisible:r];
	[self notifySelectionDidChange];
}

- (void)keyDown:(NSEvent *)e {
	if (e.characters.length == 0) return;
	unichar c = [e.characters characterAtIndex:0];
	NSRect r;
	switch (c) {
		case NSHomeFunctionKey:
			r = [self cellnum2rect:0];
			r.size.height = (int)r.size.height;
			[self scrollRectToVisible:r];
			return;
		case NSEndFunctionKey:
			r = [self cellnum2rect:filenames.count-1];
			r.size.height = (int)r.size.height;
			[self scrollRectToVisible:r];
			return;
		case NSRightArrowFunctionKey:
		case NSLeftArrowFunctionKey:
		case NSDownArrowFunctionKey:
		case NSUpArrowFunctionKey:
			break;
		default:
			[super keyDown:e];
			return;
	}
	NSUInteger n;
	if (selectedIndexes.count == 1) {
		n = selectedIndexes.firstIndex;
		[self selectionNeedsDisplay:n];
		switch (c) {
			case NSRightArrowFunctionKey: if (n<numCells-1) n++; break;
			case NSLeftArrowFunctionKey:  if (n>0) n--; break;
			case NSDownArrowFunctionKey:
				if ((numCells - 1 - n) < numCols) n = numCells-1;
				else n += numCols;
				break;
			case NSUpArrowFunctionKey:
				if (numCols > n) n = 0;
				else n -= numCols;
				break;
			default: break;
		}
		[selectedIndexes removeAllIndexes];
	} else if (selectedIndexes.count == 0 && numCells > 0) {
		switch (c) {
			case NSRightArrowFunctionKey:
			case NSDownArrowFunctionKey:
				n = 0;
				break;
			case NSLeftArrowFunctionKey:
			case NSUpArrowFunctionKey:
			default: // keep the compiler happy about n
				n = numCells-1;
				break;
		}
	} else
		return;
	[selectedIndexes addIndex:n];
	[self scrollSelectionToVisible:n];
}

- (void)selectIndex:(NSUInteger)i {
	// redraw the old selection (assume this only gets called if single selection)
	if (selectedIndexes.count)
		[self selectionNeedsDisplay:selectedIndexes.firstIndex];
	
	[selectedIndexes removeAllIndexes];
	[selectedIndexes addIndex:i];
	[self scrollSelectionToVisible:i];
}

- (void)magnifyWithEvent:(NSEvent *)event
{
	self.cellWidth = cellWidth * (1.0 + event.magnification);
}

#pragma mark auto-rotate stuff
- (BOOL)autoRotate {
	return autoRotate;
}
- (void)setAutoRotate:(BOOL)b {
	NSUInteger i;
	// once for the old areas
	for (i=0; i<numCells; ++i) {
		if ([self exifOrientationForIndex:i] <= 1) continue;
		[self setNeedsDisplayInRect:[self imageRectForIndex:i]];
	}
	autoRotate = b;
	// once for the new
	for (i=0; i<numCells; ++i) {
		if ([self exifOrientationForIndex:i] <= 1) continue;
		[self setNeedsDisplayInRect:[self imageRectForIndex:i]];
	}
}
- (NSSize)imageSizeForIndex:(NSUInteger)n {
	NSSize s = [images[n] size];
	if (autoRotate && [self exifOrientationForIndex:n] >= 5) {
		float tmp;
		tmp = s.width;
		s.width = s.height;
		s.height = tmp;
	}
	return s;
}
- (unsigned short)exifOrientationForIndex:(NSUInteger)n {
	return [_appDelegate exifOrientationForFile:filenames[n]];
}



#pragma mark selection stuff
- (NSMutableIndexSet *)selectedIndexes {
	return selectedIndexes;
}

- (NSArray *)filenames {
	return filenames;
}

- (NSArray *)selectedFilenames {
	return [filenames objectsAtIndexes:selectedIndexes];
}

- (NSString *)firstSelectedFilename {
	return filenames[selectedIndexes.firstIndex];
}

- (IBAction)selectAll:(id)sender {
	[selectedIndexes addIndexesInRange:NSMakeRange(0,numCells)];
	NSUInteger i;
	for (i=0; i<numCells; ++i) {
		[self selectionNeedsDisplay:i];
	}
	[self notifySelectionDidChange];
}

- (IBAction)selectNone:(id)sender {
	[selectedIndexes enumerateIndexesUsingBlock:^(NSUInteger i, BOOL *stop) {
		[self selectionNeedsDisplay:i];
	}];
	[selectedIndexes removeAllIndexes];
	[self notifySelectionDidChange];
}

- (void)selectFilenames:(NSArray *)arr comparator:(NSComparator)cmp {
	NSMutableIndexSet *newIdxs = [[NSMutableIndexSet alloc] init];
	NSRange r = {0,filenames.count};
	for (NSString *s in arr) {
		NSUInteger idx = [filenames indexOfObject:s inSortedRange:r options:0 usingComparator:cmp];
		if (idx != NSNotFound)
			[newIdxs addIndex:idx];
	}
	if (newIdxs.count) {
		[selectedIndexes enumerateIndexesUsingBlock:^(NSUInteger i, BOOL *stop) {
			[self selectionNeedsDisplay:i];
		}];
		[selectedIndexes removeAllIndexes];
		[self scrollToFirstSelected:newIdxs];
	}
}

- (NSUInteger)numCells {
	return numCells;
}

// call this when an image changes (filename is already set)
- (void)updateImage:(NSImage *)theImage atIndex:(NSUInteger)i {
	if (i >= numCells) return;
	if (![self setImage:theImage atIndex:i forFilename:filenames[i]] && theImage)
		[self setNeedsDisplayInRect:[self cellnum2rect:i]];
}

#pragma mark lazy loading stuff
// called in main thread. returns YES if theImage has been retained
- (BOOL)setImage:(NSImage *)theImage atIndex:(NSUInteger)i forFilename:(NSString *)s {
	[requestedFilenames removeObject:s];
	if (i >= numCells || ![filenames[i] isEqualToString:s]) {
		i = [filenames indexOfObject:s];
		if (i == NSNotFound) return NO;
	}
	BOOL reload = theImage == nil;
	if (reload) {
		theImage = loadingImage;
		if ([_videoCandidateFilename isEqualToString:s]) _videoCandidateFilename = nil;
		[self removeVideoGIFForFilename:s];
	}
	BOOL changed = images[i] != theImage;
	if (changed) {
		if (_gifPreviewView && _gifPreviewIndex == i) {
			[self stopGIFPreview];
			_gifPreviewFilename = s;
		}
		images[i] = theImage;
		if (_videoPreviewIndex == i && theImage != loadingImage) [self refreshVideoPreviewGeometry];
		[self resumeGIFPreviewAfterLoadingIndex:i];
	}
	if (changed || reload) {
		[self setNeedsDisplayInRect:[self cellnum2rect:i]];
		[self scheduleVideoGIFRefresh];
	}
	return changed;
}

- (void)loadCurrentState:(DYMatrixState *)o {
	o->numCells = numCells;
	o->numCols = numCols;
	o->area_w = area_w;
	o->area_h = area_h;
	o->visibleRect = self.visibleRect;
	o.filenames = filenames;
}

- (void)notifySelectionDidChange {
	if (_respondsToSelectionDidChange)
		[delegate wrappingMatrixSelectionDidChange:selectedIndexes];
}

#pragma mark add/delete images stuff
- (void)addImage:(NSImage *)theImage withFilename:(NSString *)s{
	[self addImage:theImage withFilename:s atIndex:filenames.count];
}

- (void)addImage:(NSImage *)theImage withFilename:(NSString *)s atIndex:(NSUInteger)i {
	if (!theImage)
		theImage = loadingImage;
	[images insertObject:theImage atIndex:i];
	[filenames insertObject:s atIndex:i];
	numCells++;
	[self resize:nil];
	do {
		[self setNeedsDisplayInRect:[self cellnum2rect:i]];
	} while (++i<numCells);
}

- (void)removeAllImages {
	[self stopThumbnailPreviews];
	[self clearVideoThumbnailGIFs];
	_videoCandidateFilename = nil;
	_videoCandidatePath = nil;
	numCells = 0;
	[images removeAllObjects];
	[filenames removeAllObjects];
	[requestedFilenames removeAllObjects];
	[selectedIndexes removeAllIndexes];
	[self resize:nil];
	[self setNeedsDisplay:YES];
	// manually set to 0 to avoid animation (which you get if you call [self scrollPoint:]
	[self.enclosingScrollView.contentView scrollToPoint:NSZeroPoint];
	self.enclosingScrollView.verticalScroller.doubleValue = 0;
}
- (void)replaceFilenames:(NSArray<NSString *> *)paths {
	[self removeAllImages];
	[filenames addObjectsFromArray:paths];
	for (NSUInteger i = 0; i < paths.count; i++) [images addObject:loadingImage];
	numCells = paths.count;
	[self resize:nil];
	[self setNeedsDisplay:YES];
	[self notifySelectionDidChange];
}
- (void)removeImageAtIndex:(NSUInteger)i {
	// check if i is in range
	if (i >= images.count) return;
	numCells--;
	[images removeObjectAtIndex:i];
	[requestedFilenames removeObject:filenames[i]];
	[filenames removeObjectAtIndex:i];
	[selectedIndexes shiftIndexesStartingAtIndex:i+1 by:-1];
	[self resize:nil];
	do {
		[self setNeedsDisplayInRect:[self cellnum2rect:i]];
	} while (++i<=numCells);
	// use <=, not <, because we need to redraw the last cell, which has shifted
	[self notifySelectionDidChange];
}
- (void)moveImageAtIndex:(NSUInteger)fromIdx toIndex:(NSUInteger)toIdx {
	if (fromIdx == toIdx) return;
	[images moveObjectAtIndex:fromIdx toIndex:toIdx];
	[filenames moveObjectAtIndex:fromIdx toIndex:toIdx];
	[self refreshThumbnailPreviewGeometry];
	[self scheduleVideoGIFRefresh];
	BOOL selected = [selectedIndexes containsIndex:fromIdx];
	[selectedIndexes shiftIndexesStartingAtIndex:fromIdx+1 by:-1];
	[selectedIndexes shiftIndexesStartingAtIndex:toIdx by:1];
	if (selected) [selectedIndexes addIndex:toIdx];
	if (fromIdx > toIdx) {
		NSUInteger tmp = fromIdx;
		fromIdx = toIdx;
		toIdx = tmp;
	}
	do {
		[self setNeedsDisplayInRect:[self cellnum2rect:fromIdx]];
	} while (++fromIdx <= toIdx);
}
- (void)changeBase:(NSString *)basePath toPath:(NSString *)newBase {
	[self stopThumbnailPreviews];
	[self clearVideoThumbnailGIFs];
	_videoCandidateFilename = nil;
	_videoCandidatePath = nil;
	[filenames changeBase:basePath toPath:newBase];
	[self scheduleVideoGIFRefresh];
}


#pragma mark more dragging stuff
- (NSDragOperation)draggingEntered:(id <NSDraggingInfo>)sender {
	[self stopThumbnailPreviews];
    NSPasteboard *pboard;
    NSDragOperation sourceDragMask;
	
    sourceDragMask = sender.draggingSourceOperationMask;
	pboard = sender.draggingPasteboard;
	
    if ( [pboard.types containsObject:NSPasteboardTypeFileURL] ) {
        if (sourceDragMask & NSDragOperationGeneric) {
			dragEntered = YES;
			[self setNeedsDisplay:YES];
            return NSDragOperationGeneric;
        }
    }
    return NSDragOperationNone;
}

- (void)draggingExited:(id <NSDraggingInfo>)sender {
	dragEntered = NO;
	[self setNeedsDisplay:YES];
}

- (BOOL)prepareForDragOperation:(id <NSDraggingInfo>)sender {
	dragEntered = NO;
	[self setNeedsDisplay:YES];
	return YES;
}

- (BOOL)performDragOperation:(id <NSDraggingInfo>)sender {
    NSPasteboard *pboard;
    NSDragOperation sourceDragMask;
    sourceDragMask = sender.draggingSourceOperationMask;
    pboard = sender.draggingPasteboard;
	NSArray *urlc = @[[NSURL class]];
	if ([pboard canReadObjectForClasses:urlc options:NULL]) {
		NSArray *files = [pboard readObjectsForClasses:urlc options:NULL].asFilePaths;
		

        if (sourceDragMask & NSDragOperationGeneric) {
			
            [(CreeveyMainWindowController *)self.window.delegate openFiles:files withSlideshow:NO]; // **
			
        }
		
    }
    return YES;
}

#pragma mark contextual menu stuff

- (void)openWith:(NSMenuItem *)sender
{
	NSInteger index = [sender.menu indexOfItem:sender];
	if (index < 0 || index >= self.openWithAppURLs.count) return;
	NSArray *paths = self.selectedFilenames;
	[NSWorkspace.sharedWorkspace openURLs:paths.asFileURLs withApplicationAtURL:self.openWithAppURLs[index] configuration:[NSWorkspaceOpenConfiguration configuration] completionHandler:NULL];
	self.openWithAppURLs = nil;
}

- (void)openDownloadSourceLink:(NSMenuItem *)sender {
	[NSWorkspace.sharedWorkspace openURL:sender.representedObject];
}

- (void)addDownloadSourceLink:(NSURL *)url title:(NSString *)title toMenu:(NSMenu *)menu {
	if (!url) return;
	NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title action:@selector(openDownloadSourceLink:) keyEquivalent:@""];
	item.target = self;
	item.representedObject = url;
	[menu addItem:item];
}

static NSMenu *menuWithUnavailableSubmenu(NSMenu *menu) {
	NSMenu *openWithMenu = [[NSMenu alloc] init];
	NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"None Available", @"") action:NULL keyEquivalent:@""];
	[openWithMenu addItem:item];
	[menu itemAtIndex:0].submenu = openWithMenu;
	return menu;
}

- (NSMenu *)menuForEvent:(NSEvent *)event
{
	[self stopThumbnailPreviews];
    id appDelegate = NSApp.delegate;
    if (![appDelegate respondsToSelector:@selector(thumbnailContextMenu)]) return nil;
    if ([appDelegate thumbnailContextMenu] == nil) {
        if (![NSBundle.mainBundle loadNibNamed:@"ThumbnailContextMenu" owner:appDelegate topLevelObjects:NULL]) return nil;
    }
	NSPoint mouseLoc = [self convertPoint:event.locationInWindow fromView:nil];
	NSUInteger cellNum = [self point2cellnum:mouseLoc];
	BOOL hasSelection = selectedIndexes.count != 0;
	if (cellNum < numCells) {
		if (![selectedIndexes containsIndex:cellNum]) {
			// if user clicked on a non-selected item, select that item
			if (hasSelection)
				[self selectNone:nil];
			[self selectIndex:cellNum];
		}
	} else {
		// do nothing if there is no selection and user clicked outside of the thumbs
		if (!hasSelection)
			return nil;
	}

	NSMenu *menu = [[appDelegate thumbnailContextMenu] copy];
	if (cellNum < numCells && NSPointInRect(mouseLoc, self.bounds)) {
		NSString *filename = filenames[cellNum];
		NSDictionary<NSString *, NSURL *> *redditLinks = [delegate respondsToSelector:@selector(wrappingMatrixRedditLinksForFile:)]
			? [delegate wrappingMatrixRedditLinksForFile:filename] : nil;
		NSDictionary<NSString *, NSURL *> *magpieLinks = [delegate respondsToSelector:@selector(wrappingMatrixMagpieLinksForFile:)]
			? [delegate wrappingMatrixMagpieLinksForFile:filename] : nil;
		if (redditLinks.count || magpieLinks.count) {
			if (!menu.itemArray.lastObject.separatorItem) [menu addItem:[NSMenuItem separatorItem]];
			[self addDownloadSourceLink:redditLinks[@"post"] title:NSLocalizedString(@"Open Reddit Post", @"Thumbnail context menu") toMenu:menu];
			[self addDownloadSourceLink:redditLinks[@"subreddit"] title:NSLocalizedString(@"Open Subreddit", @"Thumbnail context menu") toMenu:menu];
			[self addDownloadSourceLink:magpieLinks[@"page"] title:NSLocalizedString(@"Open Magpie Source Page", @"Thumbnail context menu") toMenu:menu];
			[self addDownloadSourceLink:magpieLinks[@"website"] title:NSLocalizedString(@"Open Magpie Source Website", @"Thumbnail context menu") toMenu:menu];
		}
	}

	NSURL *firstFile = [NSURL fileURLWithPath:filenames[selectedIndexes.firstIndex] isDirectory:NO];
	NSArray *allApplications = (NSArray *)CFBridgingRelease(LSCopyApplicationURLsForURL((__bridge CFURLRef)firstFile, kLSRolesViewer|kLSRolesEditor));
	if (allApplications == nil) {
		// fail gracefully if the file is not openable
		return menuWithUnavailableSubmenu(menu);
	}
	NSMutableArray *filteredApplications = [NSMutableArray array];
	NSString *selfIdentifier = NSBundle.mainBundle.bundleIdentifier;
	NSWorkspace *ws = NSWorkspace.sharedWorkspace;
	NSCountedSet *displayNames = [NSCountedSet setWithCapacity:allApplications.count]; // disambiguate identical display names if necessary
	NSFileManager *fm = NSFileManager.defaultManager;
	for (NSURL *app in allApplications) {
		if ([[NSBundle bundleWithURL:app].bundleIdentifier isEqualToString:selfIdentifier])
			continue;
		[displayNames addObject:[fm displayNameAtPath:app.path]];
		[filteredApplications addObject:app];
	}
	if (filteredApplications.count == 0) {
		return menuWithUnavailableSubmenu(menu);
	}
	// In macOS 10.15 and later, the first element should be the "best available" app, but the rest of the list still needs to be sorted.
	NSURL *defaultApp = nil;
	if (![allApplications.firstObject isEqual:NSBundle.mainBundle.bundleURL]) {
		defaultApp = filteredApplications.firstObject;
		[filteredApplications removeObjectAtIndex:0];
	}
	NSMutableArray *sortedApplications = [[filteredApplications sortedArrayUsingComparator:^NSComparisonResult(NSURL *obj1, NSURL *obj2) {
		NSString *path1 = obj1.path;
		NSString *path2 = obj2.path;
		NSString *a = [fm displayNameAtPath:path1];
		NSString *b = [fm displayNameAtPath:path2];
		NSComparisonResult result = [a localizedStandardCompare:b];
		if (result == NSOrderedSame) {
			// if display names are the same, fall back to path, which should sort things in order of /Applications, /Users, /Volumes
			result = [path1 compare:path2];
		}
		return result;
	}] mutableCopy];
	if (defaultApp) {
		[sortedApplications insertObject:defaultApp atIndex:0];
	}
	NSMenu *openWithMenu = [[NSMenu alloc] init];
	for (NSURL *app in sortedApplications) {
		NSString *path = app.path;
		NSString *displayName = [fm displayNameAtPath:path];
		if ([displayNames countForObject:displayName] > 1) {
			displayName = [displayName stringByAppendingString:[NSString stringWithFormat:@" (%@)", path.stringByDeletingLastPathComponent]];
		}
		NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:displayName action:@selector(openWith:) keyEquivalent:@""];
		item.image = [ws iconForFile:path];
		item.image.size = NSMakeSize(16, 16);
		[openWithMenu addItem:item];
	}
	if (defaultApp && sortedApplications.count > 1) {
		[sortedApplications insertObject:defaultApp atIndex:1];
		[openWithMenu insertItem:[NSMenuItem separatorItem] atIndex:1];
	}
	self.openWithAppURLs = [sortedApplications copy];
	[menu itemAtIndex:0].submenu = openWithMenu;
	return menu;
}

@end
