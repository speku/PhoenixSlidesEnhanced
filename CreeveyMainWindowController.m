//Copyright 2005-2023 Dominic Yu. Some rights reserved.
//This work is licensed under the Creative Commons
//Attribution-NonCommercial-ShareAlike License. To view a copy of this
//license, visit http://creativecommons.org/licenses/by-nc-sa/2.0/ or send
//a letter to Creative Commons, 559 Nathan Abbott Way, Stanford,
//California 94305, USA.

#import "CreeveyMainWindowController.h"
#import "DYCarbonGoodies.h"
#import "NSMutableArray+DYMovable.h"
#import "DirBrowserDelegate.h"
#import "DYFileWatcher.h"

#import "CreeveyController.h"
#import "DYCreeveyBrowser.h"
#import "DYImageCache.h"
#import "DYImageSearch.h"
#import "DYRedditCatalogue.h"
#import "DYVideoReceipts.h"
#import "DYWrappingMatrix.h"
#import <sys/stat.h>
#include <sys/attr.h>
#import "DYExiftags.h"

static NSString * const VideoThumbnailStartPreferencePath = @"values.videoThumbnailStartPercent";

@implementation NSString (DateModifiedCompare)

/* Using file attributes to sort file paths and then rely on the sort order staying the same
 * is somewhat dangerous because the file might have been modified (changing the modification date)
 * or moved (making the path invalid). We try to mitigate this by watching for changes to the filesystem. */

- (NSComparisonResult)lastPathComponentCompare:(NSString *)other {
	NSString *aName = self.lastPathComponent, *bName = other.lastPathComponent;
	NSComparisonResult result = [aName localizedStandardCompare:bName];
	if (result != NSOrderedSame)
		return result;
	return [self localizedStandardCompare:other];
}

- (NSComparisonResult)dateModifiedCompare:(NSString *)other
{
	struct stat aBuf, bBuf;
	if (stat(self.fileSystemRepresentation, &aBuf) == 0 &&
		stat(other.fileSystemRepresentation, &bBuf) == 0) {
		time_t aTime = aBuf.st_mtimespec.tv_sec;
		time_t bTime = bBuf.st_mtimespec.tv_sec;
		if (aTime != bTime)
			return aTime < bTime ? NSOrderedAscending : NSOrderedDescending;
	}
	// use file name comparison as fallback; filenames are guaranteed to be unique, but mod times are not
	return [self localizedStandardCompare:other];
}

- (NSComparisonResult)fileSizeCompare:(NSString *)other {
	struct stat aBuf, bBuf;
	if (stat(self.fileSystemRepresentation, &aBuf) == 0 &&
		stat(other.fileSystemRepresentation, &bBuf) == 0) {
		off_t aSize = aBuf.st_size;
		off_t bSize = bBuf.st_size;
		if (aSize != bSize)
			return aSize < bSize ? NSOrderedAscending : NSOrderedDescending;
	}
	return [self localizedStandardCompare:other];
}

- (NSComparisonResult)fileTypeCompare:(NSString *)other {
	NSString *aPath = ResolveAliasToPath(self);
	NSString *bPath = ResolveAliasToPath(other);
	NSString *aType = aPath.pathExtension.lowercaseString ?: NSHFSTypeOfFile(aPath);
	NSString *bType = bPath.pathExtension.lowercaseString ?: NSHFSTypeOfFile(bPath);
	if (aType != bType) {
		if (!aType) return NSOrderedAscending;
		if (!bType) return NSOrderedDescending;
		NSComparisonResult result = [aType compare:bType];
		if (result != NSOrderedSame)
			return result;
	}
	return [self localizedStandardCompare:other];
}

//#define LOGSORT

static time_t ExifDateFromFile(NSString *s) {
	s = ResolveAliasToPath(s);
	NSString *x = s.pathExtension.lowercaseString;
	const char *c = s.fileSystemRepresentation;
	time_t t;
#ifdef LOGSORT
	static NSMutableSet *seen;
	static dispatch_once_t onceToken;
	dispatch_once(&onceToken, ^{
		seen = [NSMutableSet set];
	});
	BOOL w = [seen containsObject:s];
	[seen addObject:s];
#endif
	if (IsRaw(x) &&
		(t = ExifDateFromRawFile(c)) != -1) {
#ifdef LOGSORT
		if (!w) NSLog(@"raw %@:%@", [NSDate dateWithTimeIntervalSince1970:t], s.lastPathComponent);
#endif
		return t;
	}
	if ((IsJPEG(x) || [NSHFSTypeOfFile(s) isEqualToString:@"JPEG"]) &&
		(t = ExifDatetimeForFile(c, JPEG)) != -1) {
#ifdef LOGSORT
		if (!w) NSLog(@"jpg %@:%@", [NSDate dateWithTimeIntervalSince1970:t], s.lastPathComponent);
#endif
		return t;
	}
	if (IsHeif(x) &&
		(t = ExifDatetimeForFile(c, HEIF)) != -1) {
#ifdef LOGSORT
		if (!w) NSLog(@"heic %@:%@", [NSDate dateWithTimeIntervalSince1970:t], s.lastPathComponent);
#endif
		return t;
	}
	struct stat buf;
	t = stat(c, &buf) ? -1 : buf.st_birthtimespec.tv_sec;
#ifdef LOGSORT
		if (!w) NSLog(@"stat %@:%@", [NSDate dateWithTimeIntervalSince1970:t], s.lastPathComponent);
#endif
	return t;
}

- (NSComparisonResult)exifDateCompare:(NSString *)other {
	time_t aTime, bTime;
	if ((aTime = ExifDateFromFile(self)) != -1 &&
		(bTime = ExifDateFromFile(other)) != -1 &&
		aTime != bTime) {
		return aTime < bTime ? NSOrderedAscending : NSOrderedDescending;
	}
	return [self localizedStandardCompare:other];
}

typedef struct {
	u_int32_t length;
	struct timespec c, a;
} __attribute__((aligned(4), packed)) times_buf_t;

- (NSComparisonResult)dateAddedCompare:(NSString *)other {
	struct attrlist attrlist;
	memset(&attrlist, 0, sizeof(attrlist));
	attrlist.bitmapcount = ATTR_BIT_MAP_COUNT;
	attrlist.commonattr = ATTR_CMN_CRTIME|ATTR_CMN_ADDEDTIME;
	times_buf_t aBuf, bBuf;
	if (getattrlist(self.fileSystemRepresentation, &attrlist, &aBuf, sizeof(aBuf), 0) == 0 &&
		getattrlist(other.fileSystemRepresentation, &attrlist, &bBuf, sizeof(bBuf), 0) == 0) {
		time_t aTime = aBuf.a.tv_sec;
		time_t bTime = bBuf.a.tv_sec;
		if (aTime != bTime)
			return aTime < bTime ? NSOrderedAscending : NSOrderedDescending;
		// fall back to creation time
		aTime = aBuf.c.tv_sec;
		bTime = bBuf.c.tv_sec;
		if (aTime != bTime)
			return aTime < bTime ? NSOrderedAscending : NSOrderedDescending;
	}
	return [self localizedStandardCompare:other];
}

@end


@interface CreeveyMainWindowController () <DYFileWatcherDelegate>
@property (nonatomic, readonly) NSSplitView *splitView;
@property BOOL wantsSubfolders;
@property (nonatomic, strong) NSString *recurseRoot;
@end

@implementation CreeveyMainWindowController
{
	NSMutableArray *filenames, *displayedFilenames;
	dispatch_queue_t imageLoadQueue;
	_Atomic NSUInteger imageLoadGeneration;
	NSString *searchInput;
	DYImageSearchQuery *searchQuery;
	DYImageSearchFields searchFields;
	BOOL invalidSearchExpression;
	BOOL needsDirectoryListing;
	CreeveyController * __weak appDelegate;
	DirBrowserDelegate * __weak dirBrowserDelegate;
	
	NSConditionLock *imageCacheQueueLock;
	NSMutableArray<DYMatrixFileInfo *> *imageCacheQueue, *secondaryImageCacheQueue;
	_Atomic BOOL imageCacheQueueRunning;
	_Atomic NSInteger _maxCellWidth;
	BOOL exifWindowNeedsUpdate;
	
	BOOL currentFilesDeletable;
	BOOL filenamesDone, startSlideshowWhenReady;
	NSMutableSet *filesBeingOpened; // to be selected
	short int sortOrder;
	time_t matrixModTime;
	
	short int currCat;
	
	_Atomic BOOL _background;
	BOOL _wantsSubfolders;
	NSImage *_brokenDoc, *_loadingImage;
	NSMutableSet *_accessedFiles;
	NSLock *_accessedLock, *_internalLock;
	_Atomic(NSTimeInterval) _statusTime;
	DYFileWatcher *_fileWatcher;
}
@synthesize dirBrowser, slidesBtn, imgMatrix, statusFld, bottomStatusFld;

- (instancetype)initWithWindowNibName:(NSString *)windowNibName {
	if (self = [super initWithWindowNibName:windowNibName]) {
		filenames = [[NSMutableArray alloc] init];
		displayedFilenames = [[NSMutableArray alloc] init];
		imageLoadQueue = dispatch_queue_create("net.blyt.phoenixslides.browser-files",
			dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
		needsDirectoryListing = YES;
		searchFields = DYImageSearchFieldAll;
		filesBeingOpened = [[NSMutableSet alloc] init];
		sortOrder = 1; // by name
		imageCacheQueueLock = [[NSConditionLock alloc] initWithCondition:0];
		imageCacheQueue = [[NSMutableArray alloc] init];
		secondaryImageCacheQueue = [[NSMutableArray alloc] init];
		imageCacheQueueRunning = YES;
		appDelegate = (CreeveyController *)NSApp.delegate;
		_accessedFiles = [[NSMutableSet alloc] init];
		_accessedLock = [[NSLock alloc] init];
		_internalLock = [[NSLock alloc] init];
		_fileWatcher = [[DYFileWatcher alloc] initWithDelegate:self];
	}
    return self;
}

- (void)windowDidLoad {
	// The native bezel reserves space for the search menu and cancel buttons while editing.
	self.searchField.bezeled = YES;
	self.searchField.bezelStyle = NSTextFieldRoundedBezel;
	[self.window setFrameUsingName:@"MainWindowLoc"];
	self.searchField.sendsSearchStringImmediately = YES;
	[self configureBrowserSearchMenu];
	// otherwise it uses the frame in the nib
	
	NSUserDefaults *u = NSUserDefaults.standardUserDefaults;
	NSSplitView *splitView = self.splitView;
	float height = [u floatForKey:@"MainWindowSplitViewTopHeight"];
	if (height > 0.0) [splitView setPosition:height ofDividerAtIndex:0];
	else dispatch_async(dispatch_get_main_queue(), ^{
		// apparently the splitview can't be collapsed until after windowDidLoad returns
		[splitView setPosition:0 ofDividerAtIndex:0];
	});
	splitView.delegate = self; // must set delegate after restoring position so the didResize notification doesn't save the height from the nib

	[imgMatrix setFrameSize:imgMatrix.superview.frame.size];
	imgMatrix.maxCellWidth = _maxCellWidth = [u integerForKey:@"DYWrappingMatrixMaxCellWidth"];
	imgMatrix.cellWidth = [u floatForKey:@"thumbCellWidth"];
	self.window.restorationClass = [CreeveyController class];
	
	dirBrowserDelegate = dirBrowser.delegate;
	dirBrowserDelegate.revealedDirectories = appDelegate.revealedDirectories;

	_brokenDoc = [NSImage imageNamed:@"brokendoc.tif"];
	_loadingImage = [NSImage imageNamed:@"loading.png"];
	imgMatrix.loadingImage = _loadingImage;
	[NSThread detachNewThreadSelector:@selector(thumbLoader:) toTarget:self withObject:nil];
	[NSUserDefaultsController.sharedUserDefaultsController addObserver:self forKeyPath:@"values.DYWrappingMatrixMaxCellWidth" options:0 context:NULL];
	[NSUserDefaultsController.sharedUserDefaultsController addObserver:self forKeyPath:VideoThumbnailStartPreferencePath options:0 context:NULL];
}

- (void)dealloc {
	[NSUserDefaultsController.sharedUserDefaultsController removeObserver:self forKeyPath:@"values.DYWrappingMatrixMaxCellWidth"];
	[NSUserDefaultsController.sharedUserDefaultsController removeObserver:self forKeyPath:VideoThumbnailStartPreferencePath];
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)c context:(void *)context
{
	if ([keyPath isEqualToString:@"values.DYWrappingMatrixMaxCellWidth"]) {
		_maxCellWidth = [NSUserDefaults.standardUserDefaults integerForKey:@"DYWrappingMatrixMaxCellWidth"];
	} else if ([keyPath isEqualToString:VideoThumbnailStartPreferencePath]) {
		dispatch_async(dispatch_get_main_queue(), ^{
			[self refreshVideoThumbnails];
		});
	}
}

- (void)window:(NSWindow *)window willEncodeRestorableState:(NSCoder *)state
{
	BOOL collapsed = statusFld.superview.hidden;
	NSDictionary *data = @{@"path":dirBrowserDelegate.unresolvedPath, @"split1":@(collapsed ? 0.0 : statusFld.superview.frame.size.height)};
	[state encodeObject:data forKey:@"creeveyWindowState"];
}

- (void)window:(NSWindow *)window didDecodeRestorableState:(NSCoder *)state
{
	// as of macOS 12, apps must support secure restorable state (apparently malicious attacks could happen if there was bad data masquerading as your saved state)
	// the fix is apparently to give a list of secure classes when you ask to decode the data. See the AppKit release notes for macOS 12.
	NSDictionary *data = [state decodeObjectOfClasses:[NSSet setWithArray:@[[NSDictionary class],[NSString class],[NSNumber class]]] forKey:@"creeveyWindowState"];
	if (![data isKindOfClass:[NSDictionary class]]) data = @{};
	NSString *path = data[@"path"];
	if (![path isKindOfClass:[NSString class]]) path = nil;
	if (path == nil || ![self setPath:path])
		if (![self setPath:[NSUserDefaults.standardUserDefaults stringForKey:@"picturesFolderPath"]])
			[self setPath:NSHomeDirectory()];
	NSNumber *heightObj = data[@"split1"];
	if ([heightObj isKindOfClass:[NSNumber class]]) {
		float height = heightObj.floatValue;
		[self.splitView setPosition:height ofDividerAtIndex:0];
	}
}

- (NSSplitView *)splitView
{
	return self.window.contentView.subviews[0];
}

- (void)windowWillClose:(NSNotification *)notification {
	++imageLoadGeneration;
	[NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(applyBrowserSearch) object:nil];
	[_fileWatcher stop];
	[self removeAllPathsFromAccessedFilesArray];
	imageCacheQueueRunning = NO;
	[imageCacheQueueLock lock];
	[imageCacheQueueLock unlockWithCondition:1];
}


#pragma mark sorting stuff
- (DYWrappingMatrix *)imageMatrix { return imgMatrix; }
- (short int)sortOrder { return sortOrder; }
- (void)setSortOrder:(short int)n {
	sortOrder = n;
}
- (void)changeSortOrder:(short int)n {
	sortOrder = n;
	[self reloadImagesEnumerating:NO];
}

- (NSString *)path { return [dirBrowserDelegate path]; }
- (NSURL *)URL { return [NSURL fileURLWithPath:[dirBrowserDelegate path] isDirectory:YES]; }

// returns NO if doesn't exist, useful for applicationDidFinishLaunching
- (BOOL)setPath:(NSString *)s {
	NSFileManager *fm = NSFileManager.defaultManager;
	BOOL isDir;
	NSString *resolvedPath = ResolveAliasToPath(s);
	if (![fm fileExistsAtPath:resolvedPath isDirectory:&isDir])
		return NO;
	if (!isDir)
		s = s.stringByDeletingLastPathComponent;
	[dirBrowserDelegate setPath:s];
	[dirBrowser sendAction];
	[self.window invalidateRestorableState];
	return YES;
}

- (void)setDefaultPath {
	NSUserDefaults *u = NSUserDefaults.standardUserDefaults;
	NSString *s = [u integerForKey:@"startupOption"] == 0
		? [u stringForKey:@"lastFolderPath"]
		: [u stringForKey:@"picturesFolderPath"];
	if (![self setPath:s])
		if (![self setPath:CREEVEY_DEFAULT_PATH])
				[self setPath:NSHomeDirectory()];
	[self.window makeFirstResponder:dirBrowser]; //another stupid workaround, for hiliting
	
}

- (BOOL)pathIsCurrentDirectory:(NSString *)filename {
	NSString *browserPath = [dirBrowserDelegate path];
	if (self.wantsSubfolders) return [filename hasPrefix:[browserPath stringByAppendingString:@"/"]];
	return [filename.stringByDeletingLastPathComponent isEqualToString:browserPath];
}

- (BOOL)pathIsVisibleThreaded:(NSString *)filename {
	NSString *browserPath = dirBrowserDelegate.currentResolvedPath;
	if (self.wantsSubfolders) return [filename hasPrefix:[browserPath stringByAppendingString:@"/"]];
	return [filename.stringByDeletingLastPathComponent isEqualToString:browserPath];
}

- (void)updateDefaults {
	NSUserDefaults *u = NSUserDefaults.standardUserDefaults;
	if ([u integerForKey:@"startupOption"] == 0)
		[u setObject:dirBrowserDelegate.unresolvedPath forKey:@"lastFolderPath"];
	[u setFloat:imgMatrix.cellWidth forKey:@"thumbCellWidth"];
	float height = statusFld.superview.hidden ? 0 : statusFld.superview.frame.size.height;
	[u setFloat:height forKey:@"MainWindowSplitViewTopHeight"];
	[self.window saveFrameUsingName:@"MainWindowLoc"];
}


- (BOOL)currentFilesDeletable { return currentFilesDeletable; }
- (BOOL)filenamesDone { return filenamesDone; }
- (BOOL)searchActive { return searchQuery != nil; }
- (NSArray *)displayedFilenames { return displayedFilenames; }
- (NSUInteger)indexOfFilename:(NSString *)s {
	return [displayedFilenames indexOfObject:s inSortedRange:NSMakeRange(0, displayedFilenames.count) options:0 usingComparator:self.comparator];
}
typedef NSComparisonResult (*compIMP)(id, SEL, id);
NSComparator ComparatorForSortOrder(short sortOrder) {
	BOOL descending = sortOrder < 0;
	if (descending) sortOrder = -sortOrder;
	SEL sel; switch (sortOrder) {
		case 1: sel = @selector(lastPathComponentCompare:); break;
		case 2: sel = @selector(dateModifiedCompare:); break;
		case 3: sel = @selector(exifDateCompare:); break;
		case 4: sel = @selector(dateAddedCompare:); break;
		case 5: sel = @selector(fileTypeCompare:); break;
		case 6: sel = @selector(fileSizeCompare:); break;
		case 7: sel = @selector(localizedStandardCompare:); break;
		default: sel = @selector(compare:);
	}
	compIMP f = (compIMP)[NSString instanceMethodForSelector:sel];
	if (descending)
		return ^NSComparisonResult(id a, id b) { return f(b, sel, a); };
	return ^NSComparisonResult(id a, id b) { return f(a, sel, b); };
}
- (NSComparator)comparator {
	return ComparatorForSortOrder(sortOrder);
}

- (NSArray *)currentSelection {
	return imgMatrix.selectedFilenames;
}
- (NSIndexSet *)selectedIndexes {
	return imgMatrix.selectedIndexes;
}
- (void)selectIndex:(NSUInteger)i {
	[imgMatrix selectIndex:i];
}

- (void)openFiles:(NSArray *)a withSlideshow:(BOOL)doSlides{
	if (a.count == 0) return;
	BOOL wasSearching = self.searchActive;
	if (wasSearching || invalidSearchExpression) {
		self.searchField.stringValue = @"";
		searchInput = nil;
		searchQuery = nil;
		if (invalidSearchExpression) {
			invalidSearchExpression = NO;
			[self updateStatusFld];
		}
	}
	BOOL isDir;
	NSString *aPath = a[0];
	if ([NSFileManager.defaultManager fileExistsAtPath:aPath isDirectory:&isDir] && !isDir)
		aPath = aPath.stringByDeletingLastPathComponent;
	BOOL sameDirectory = [aPath isEqualToString:self.path];
	if (sameDirectory && filenamesDone && !wasSearching) {
		// special case where the path is the same. Don't reload, just change the selection
		[imgMatrix selectFilenames:a comparator:self.comparator];
		if (doSlides && imgMatrix.selectedFilenames.count)
			dispatch_async(dispatch_get_main_queue(), ^{
				// need to dispatch this otherwise the slideshow comes up behind this window
				[appDelegate slideshowFromAppOpen:imgMatrix.selectedFilenames];
			});
		return;
	}
	startSlideshowWhenReady = doSlides;
	[filesBeingOpened addObjectsFromArray:a];
	if (sameDirectory) [self reloadImagesEnumerating:NO];
	else if (![self setPath:aPath]) {
		startSlideshowWhenReady = NO;
		[filesBeingOpened removeAllObjects];
		if (wasSearching) [self reloadImagesEnumerating:NO];
	}
}

#pragma mark FSEvents stuff

- (BOOL)wantsSubfolders {
	[_internalLock lock];
	BOOL result = _wantsSubfolders;
	[_internalLock unlock];
	return result;
}
- (void)setWantsSubfolders:(BOOL)b {
	[_internalLock lock];
	_wantsSubfolders = b;
	_fileWatcher.wantsSubfolders = b;
	[_internalLock unlock];
}

// we handle reasonable real-world scenarios here:
// if the name changes, it will be deleted and added
// if we are sorted by mod time/size and that attribute changes, we need to update the list
// we do *not* handle the case where the EXIF date has changed (why would you ever do this?),
// or where "date added" changes without the user actually moving the file away and back into the folder,
// nor do we handle the user changing a file modification date to *before* the previous value
- (void)watcherFiles:(NSArray *)files deleted:(NSArray *)deleted {
	if (self.searchActive || !filenamesDone) {
		[self reloadImagesEnumerating:YES];
		return;
	}
	short int sortType = abs(self.sortOrder);
	BOOL sortByModTime = sortType == 2, sortBySize = sortType == 6;
	for (NSString *s in files) {
		NSUInteger count = filenames.count;
		struct stat buf;
		if (sortBySize || (sortByModTime && !stat(s.fileSystemRepresentation, &buf) && buf.st_mtimespec.tv_sec > matrixModTime)) {
			// when sorting by mod time, file list needs to be adjusted if the file's mod time has changed!
			NSUInteger oldIdx, idx = [filenames updateIndexOfObject:s usingComparator:self.comparator oldIndex:&oldIdx];
			if (idx != NSNotFound) {
				if (displayedFilenames.count != filenames.count)
					idx = [displayedFilenames updateIndexOfObject:s usingComparator:self.comparator oldIndex:&oldIdx];
				else
					[displayedFilenames moveObjectAtIndex:oldIdx toIndex:idx];
				if (idx != NSNotFound)
					[imgMatrix moveImageAtIndex:oldIdx toIndex:idx];
				[self fileWasChanged:s];
				continue;
			}
		}
		NSUInteger idx = [filenames indexOfObject:s inSortedRange:NSMakeRange(0, count) options:NSBinarySearchingInsertionIndex usingComparator:self.comparator];
		if (idx < count && [filenames[idx] isEqualToString:s]) {
			[self fileWasChanged:s];
		} else {
			[self addFile:s atIndex:idx];
		}
	}
	for (NSString *s in deleted) {
		NSUInteger idx = (sortOrder == 1 || sortOrder == -1) ? [filenames indexOfObject:s inSortedRange:NSMakeRange(0, filenames.count) options:0 usingComparator:self.comparator] : [filenames indexOfObject:s];
		if (idx != NSNotFound)
			[self fileWasDeleted:s atIndex:idx];
	}
	if (sortByModTime) time(&matrixModTime);
}

- (void)watcherRootChanged:(NSURL *)fileRef {
	if (self.searchActive || !filenamesDone) {
		if (fileRef.path) [self setPath:fileRef.path];
		return;
	}
	[self removeAllPathsFromAccessedFilesArray];
	[self clearImageCacheQueue];
	NSString *s = _fileWatcher.path, *newPath = fileRef.path;
	if (newPath == nil) return;
	[self.window setTitleWithRepresentedFilename:newPath];
	[filenames changeBase:s toPath:newPath];
	[displayedFilenames changeBase:s toPath:newPath];
	[imgMatrix changeBase:s toPath:newPath];
}

- (void)watcherCataloguesChanged {
	if (self.searchActive && (searchFields & DYImageSearchFieldReddit)) [self reloadImagesEnumerating:NO];
}

- (void)addFile:(NSString *)s atIndex:(NSUInteger)idx {
	if (displayedFilenames.count == filenames.count) {
		[displayedFilenames insertObject:s atIndex:idx];
		[imgMatrix addImage:nil withFilename:s atIndex:idx];
	}
	[filenames insertObject:s atIndex:idx];
	[self updateStatusFld];
}

- (void)fileWasChanged:(NSString *)s {
	if (![self pathIsCurrentDirectory:s]) return;
	if (self.searchActive || !filenamesDone) {
		[self reloadImagesEnumerating:YES];
		return;
	}
	// update thumb
	DYImageCache *thumbsCache = appDelegate.thumbsCache;
	NSString *theFile = ResolveAliasToPath(s);

	[_accessedLock lock];
	if ([_accessedFiles containsObject:s]) {
		[_accessedFiles removeObject:s];
		[thumbsCache endAccess:theFile];
	}
	[_accessedLock unlock];

	if (FileIsPreviewableVideo(theFile)) {
		// Leave video decoding to the thumbnail loader.
		[imgMatrix setImage:nil atIndex:[imgMatrix.filenames indexOfObject:s] forFilename:s];
		return;
	}

	BOOL addedToCache = NO;
	NSImage *thumb = [thumbsCache imageForKeyInvalidatingCacheIfNecessary:theFile];
	if (thumb) {
		[thumbsCache beginAccess:theFile];
		addedToCache = YES;
	} else {
		addedToCache = [thumbsCache cacheFile:theFile fullSize:NO];
		thumb = [thumbsCache imageForKey:theFile];
		if (thumb && !addedToCache) {
			[thumbsCache beginAccess:theFile];
			addedToCache = YES;
		}
	}
	if (!thumb) thumb = _brokenDoc;
	// since we already checked if the file is in the current directory, we can assume the matrix's files have the same sort order
	NSUInteger mtrxIdx = [imgMatrix.filenames indexOfObject:s inSortedRange:NSMakeRange(0, imgMatrix.filenames.count) options:0 usingComparator:self.comparator];
	if (mtrxIdx != NSNotFound) {
		[imgMatrix updateImage:thumb atIndex:mtrxIdx];
		if (addedToCache) {
			[_accessedLock lock];
			[_accessedFiles addObject:s];
			[_accessedLock unlock];
		}
	} else if (addedToCache) {
		[thumbsCache endAccess:theFile];
	}
}
	
- (void)fileWasDeleted:(NSString *)s {
	[self fileWasDeleted:s atIndex:NSNotFound];
}
- (void)fileWasDeleted:(NSString *)s atIndex:(NSUInteger)i {
	if (![self pathIsCurrentDirectory:s]) return;
	if (self.searchActive || !filenamesDone) {
		[self reloadImagesEnumerating:YES];
		return;
	}
	BOOL linearSearch = abs(self.sortOrder) != 1;
	NSUInteger mtrxIdx;
	if (i == NSNotFound) {
		i = linearSearch ? [filenames indexOfObject:s] : [filenames indexOfObject:s inSortedRange:NSMakeRange(0, filenames.count) options:0 usingComparator:self.comparator];
	}
	if (i != NSNotFound) {
		if ((mtrxIdx = linearSearch ? [imgMatrix.filenames indexOfObject:s] : [imgMatrix.filenames indexOfObject:s inSortedRange:NSMakeRange(0, imgMatrix.filenames.count) options:0 usingComparator:self.comparator]) != NSNotFound) {
			[imgMatrix removeImageAtIndex:mtrxIdx];
			[displayedFilenames removeObjectAtIndex:mtrxIdx];
		}
		[filenames removeObjectAtIndex:i];

		[_accessedLock lock];
		if ([_accessedFiles containsObject:s]) {
			[_accessedFiles removeObject:s];
			[appDelegate.thumbsCache endAccess:ResolveAliasToPath(s)];
		}
		[_accessedLock unlock];

		[self updateStatusFld];
		if (imgMatrix.numCells == 0)
			slidesBtn.enabled = NO; // **
	}
}

- (void)filesWereUndeleted:(NSArray *)a {
	dispatch_async(dispatch_get_main_queue(), ^{
		for (NSString *s in a) {
			if ([self pathIsCurrentDirectory:s]) {
				if (self.searchActive || !filenamesDone) {
					[self reloadImagesEnumerating:YES];
					return;
				}
				NSUInteger count = filenames.count;
				NSUInteger idx = [filenames indexOfObject:s inSortedRange:NSMakeRange(0, count) options:NSBinarySearchingInsertionIndex usingComparator:self.comparator];
				if (idx == count || ![filenames[idx] isEqualToString:s])
					[self addFile:s atIndex:idx];
			}
		}
	});
}

- (void)updateStatusFld {
	if (!filenamesDone) return;
	id s = NSLocalizedString(@"%u images", @"");
	NSString *status = currCat
		? [NSString stringWithFormat:@"%@: %@",
			[NSString stringWithFormat:NSLocalizedString(@"Group %i", @""), currCat],
			[NSString stringWithFormat:s, displayedFilenames.count]]
		: [NSString stringWithFormat:s, displayedFilenames.count];
	[self updateStatusString:status];
}

- (void)updateStatusString:(NSString *)s {
	_statusTime = NSDate.timeIntervalSinceReferenceDate;
	statusFld.stringValue = invalidSearchExpression
		? NSLocalizedString(@"Invalid regular expression", @"Status for invalid browser search syntax") : s;
}

- (void)updateStatusOnMainThread:(NSString * (^)(void))f {
	NSTimeInterval timeStamp = _statusTime = NSDate.timeIntervalSinceReferenceDate;
	dispatch_async(dispatch_get_main_queue(), ^{
		if (_statusTime > timeStamp || invalidSearchExpression) return;
		NSString *s = f();
		if (s) statusFld.stringValue = s;
	});
}

- (void)clearImageCacheQueue {
	[imageCacheQueueLock lock];
	[imageCacheQueue removeAllObjects];
	[secondaryImageCacheQueue removeAllObjects];
	[imageCacheQueueLock unlockWithCondition:0];
}

- (IBAction)regenerateVideoThumbnailGIFs:(id)sender {
	[imgMatrix regenerateVideoThumbnailGIFs];
}

- (void)refreshVideoThumbnails {
	if (!imageCacheQueueRunning) return;
	[imgMatrix resetVideoPreview];
	NSArray<NSString *> *paths = [imgMatrix.filenames copy];
	double startFraction = DYVideoThumbnailStartFraction();
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
		// Resolving aliases can require disk access. Keep it off the main thread.
		NSMutableDictionary<NSString *, NSString *> *videos = [NSMutableDictionary dictionary];
		for (NSString *path in paths) {
			NSString *resolvedPath = ResolveAliasToPath(path);
			if (FileIsPreviewableVideo(resolvedPath)) videos[path] = resolvedPath;
		}
		dispatch_async(dispatch_get_main_queue(), ^{
			if (!imageCacheQueueRunning || DYVideoThumbnailStartFraction() != startFraction) return;
			DYImageCache *thumbsCache = appDelegate.thumbsCache;
			[imgMatrix.filenames enumerateObjectsUsingBlock:^(NSString *path, NSUInteger idx, BOOL *stop) {
				NSString *resolvedPath = videos[path];
				if (!resolvedPath) return;
				[_accessedLock lock];
				if ([_accessedFiles containsObject:path]) {
					[thumbsCache endAccess:resolvedPath];
					[_accessedFiles removeObject:path];
				}
				[_accessedLock unlock];
				[imgMatrix updateImage:nil atIndex:idx];
			}];
		});
	});
}

- (void)removeAllPathsFromAccessedFilesArray {
	DYImageCache *thumbsCache = appDelegate.thumbsCache;
	[_accessedLock lock];
	for (NSString *s in _accessedFiles) {
		[thumbsCache endAccess:ResolveAliasToPath(s)];
	}
	[_accessedFiles removeAllObjects];
	[_accessedLock unlock];
}

#pragma mark browser loading and search

- (void)reloadImagesEnumerating:(BOOL)enumerate {
	NSString *directory = self.path;
	if (!directory.length || !imageCacheQueueRunning) return;
	[NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(applyBrowserSearch) object:nil];
	if (enumerate) needsDirectoryListing = YES;
	if (![_fileWatcher.path isEqualToString:directory]) [_fileWatcher watchDirectory:directory];
	NSArray *existingPaths = needsDirectoryListing ? nil : [filenames copy];
	DYImageSearchQuery *query = searchQuery;
	DYImageSearchFields enabledFields = searchFields;
	BOOL recurse = self.wantsSubfolders;
	NSComparator comparator = self.comparator;
	if (currCat == 1) currCat = 0;
	NSSet *category = currCat ? [appDelegate.cats[currCat - 2] copy] : nil;
	NSUInteger generation = ++imageLoadGeneration;
	filenamesDone = NO;
	currentFilesDeletable = NO;
	slidesBtn.enabled = NO;
	if (query) [self updateStatusString:NSLocalizedString(@"Searching…", @"Browser search in progress")];
	else if (!existingPaths) [self updateStatusString:NSLocalizedString(@"Getting filenames...", @"")];

	dispatch_async(imageLoadQueue, ^{
		BOOL (^cancelled)(void) = ^BOOL{ return self->imageLoadGeneration != generation; };
		if (cancelled()) return;
		NSMutableArray<NSString *> *paths = existingPaths ? [existingPaths mutableCopy] : [NSMutableArray array];
		if (!existingPaths) {
			NSDirectoryEnumerator *enumerator = CreeveyEnumerator(directory, recurse);
			for (NSURL *url in enumerator) {
				@autoreleasepool {
					if (cancelled()) return;
					if (![self->appDelegate handledDirectory:url subfolders:recurse e:enumerator] &&
						[self->appDelegate shouldShowFile:url]) [paths addObject:url.path];
				}
			}
		}
		[paths sortUsingComparator:comparator];
		NSArray<NSString *> *candidates = paths;
		if (category) {
			NSMutableArray *members = [NSMutableArray array];
			for (NSString *path in paths) if ([category containsObject:path]) [members addObject:path];
			candidates = members;
		}
		NSArray<NSString *> *matches = query && !enabledFields ? @[] : candidates;
		if (query && matches.count) {
			NSDictionary<NSString *, NSDictionary<NSString *, NSString *> *> *catalogues = nil;
			if (enabledFields & DYImageSearchFieldReddit)
				catalogues = DYRedditCatalogueFieldSearchIndex(candidates, cancelled);
			NSMutableDictionary<NSString *, NSString *> *aliases = [NSMutableDictionary dictionary];
			NSMutableArray<NSString *> *videos = [NSMutableArray array];
			if (enabledFields & (DYImageSearchFieldImageName | DYImageSearchFieldMetadata | DYImageSearchFieldVideo | DYImageSearchFieldMagpieURL)) {
				for (NSString *path in candidates) {
					@autoreleasepool {
						if (cancelled()) return;
						NSString *resolved = ResolveAliasToPath(path);
						if (![resolved isEqualToString:path]) aliases[path] = resolved;
						if ((enabledFields & DYImageSearchFieldVideo) && FileIsPreviewableVideo(resolved)) [videos addObject:resolved];
					}
				}
			}
			NSDictionary<NSString *, DYVideoReceipt *> *receipts = videos.count ? DYVideoReceiptSearchIndex(videos, nil, cancelled) : nil;
			NSMutableArray *found = [NSMutableArray array];
			for (NSString *path in candidates) {
				@autoreleasepool {
					if (cancelled()) return;
					NSString *resolvedPath = aliases[path] ?: path;
					if ([query matchesPath:path resolvedPath:resolvedPath rootPath:recurse ? directory : nil
							 enabledFields:enabledFields catalogueFields:catalogues[path]
							 videoReceipt:receipts[resolvedPath] cancelled:cancelled])
						[found addObject:path];
				}
			}
			matches = found;
		}
		BOOL deletable = matches.count && [NSFileManager.defaultManager isDeletableFileAtPath:matches.firstObject];
		dispatch_async(dispatch_get_main_queue(), ^{
			if (cancelled()) return;
			[self applyBrowserPaths:paths matches:matches deletable:deletable comparator:comparator];
		});
	});
}

- (void)applyBrowserPaths:(NSArray<NSString *> *)paths matches:(NSArray<NSString *> *)matches
				deletable:(BOOL)deletable comparator:(NSComparator)comparator {
	NSArray *selection = filesBeingOpened.count ? filesBeingOpened.allObjects : imgMatrix.selectedFilenames;
	BOOL openSlideshow = startSlideshowWhenReady;
	startSlideshowWhenReady = NO;
	[filesBeingOpened removeAllObjects];
	[self clearImageCacheQueue];
	[self removeAllPathsFromAccessedFilesArray];
	[filenames setArray:paths];
	[displayedFilenames setArray:matches];
	needsDirectoryListing = NO;
	time(&matrixModTime);
	currentFilesDeletable = deletable;
	filenamesDone = YES;
	[imgMatrix replaceFilenames:matches];
	[imgMatrix selectFilenames:selection comparator:comparator];
	slidesBtn.enabled = matches.count > 0;
	[self updateStatusFld];

	NSUInteger preloadCount = MIN(matches.count, (NSUInteger)MAX(0, [NSUserDefaults.standardUserDefaults integerForKey:@"maxThumbsToLoad"]));
	[imageCacheQueueLock lock];
	for (NSUInteger i = 0; i < preloadCount; i++)
		[secondaryImageCacheQueue addObject:[[DYMatrixFileInfo alloc] initWithPath:matches[i] index:i]];
	[imageCacheQueueLock unlockWithCondition:imageCacheQueue.count || secondaryImageCacheQueue.count ? 1 : 0];
	if (openSlideshow && imgMatrix.selectedFilenames.count) [appDelegate slideshowFromAppOpen:imgMatrix.selectedFilenames];
}

- (IBAction)browserSearchChanged:(id)sender {
	NSString *input = self.searchField.stringValue;
	if ([input isEqualToString:searchInput]) return;
	searchInput = [input copy];
	NSError *error = nil;
	DYImageSearchQuery *query = [[DYImageSearchQuery alloc] initWithString:input error:&error];
	BOOL hadInvalidExpression = invalidSearchExpression;
	invalidSearchExpression = error != nil;
	if (invalidSearchExpression) {
		[self updateStatusString:@""];
		return;
	}
	if (!query && !searchQuery) {
		if (hadInvalidExpression) [self updateStatusFld];
		return;
	}
	searchQuery = query;
	++imageLoadGeneration;
	[NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(applyBrowserSearch) object:nil];
	[self performSelector:@selector(applyBrowserSearch) withObject:nil afterDelay:query ? 0.18 : 0];
}

- (void)applyBrowserSearch {
	[self reloadImagesEnumerating:NO];
}

- (void)configureBrowserSearchMenu {
	const struct { DYImageSearchFields flag; NSString *title; } options[] = {
		{DYImageSearchFieldRedditUser, NSLocalizedString(@"Reddit User Name", @"Field in the browser search options menu")},
		{DYImageSearchFieldSubreddit, NSLocalizedString(@"Subreddit", @"Field in the browser search options menu")},
		{DYImageSearchFieldRedditTitle, NSLocalizedString(@"Reddit Post Title", @"Field in the browser search options menu")},
		{DYImageSearchFieldRedditOther, NSLocalizedString(@"Other Reddit Data", @"Field in the browser search options menu")},
		{DYImageSearchFieldVideoTitle, NSLocalizedString(@"Original Video Title", @"Field in the browser search options menu")},
		{DYImageSearchFieldVideoURL, NSLocalizedString(@"Video Source URL", @"Field in the browser search options menu")},
		{DYImageSearchFieldMagpieURL, NSLocalizedString(@"Magpie Source URL", @"Field in the browser search options menu")},
		{DYImageSearchFieldFolder, NSLocalizedString(@"Folder", @"Field in the browser search options menu")},
		{DYImageSearchFieldImageName, NSLocalizedString(@"Image Name", @"Field in the browser search options menu")},
		{DYImageSearchFieldMetadata, NSLocalizedString(@"Metadata", @"Field in the browser search options menu")},
	};
	NSMenu *menu = [[NSMenu alloc] init];
	for (NSUInteger i = 0; i < sizeof(options) / sizeof(*options); i++) {
		NSMenuItem *item = [menu addItemWithTitle:options[i].title action:@selector(toggleBrowserSearchField:) keyEquivalent:@""];
		item.target = self;
		item.tag = options[i].flag;
		item.state = searchFields & options[i].flag ? NSControlStateValueOn : NSControlStateValueOff;
	}
	self.searchField.searchMenuTemplate = menu;
}

- (void)toggleBrowserSearchField:(NSMenuItem *)sender {
	searchFields ^= (DYImageSearchFields)sender.tag;
	for (NSMenuItem *item in self.searchField.searchMenuTemplate.itemArray)
		item.state = searchFields & (DYImageSearchFields)item.tag ? NSControlStateValueOn : NSControlStateValueOff;
	if (self.searchActive) [self reloadImagesEnumerating:NO];
}

- (IBAction)displayDir:(id)sender {
	NSString *currentPath = self.path;
	_subfoldersButton.enabled = ![currentPath isEqualToString:@"/"];
	if (self.wantsSubfolders && sender && ![currentPath hasPrefix:_recurseRoot]) {
		self.wantsSubfolders = NO;
		_subfoldersButton.state = NSControlStateValueOff;
	}
	if (![_fileWatcher.path isEqualToString:currentPath]) {
		[self clearImageCacheQueue];
		[imgMatrix replaceFilenames:@[]];
		[displayedFilenames removeAllObjects];
	}
	currCat = 0;
	[self.window setTitleWithRepresentedFilename:currentPath];
	[self reloadImagesEnumerating:YES];
}


- (IBAction)setRecurseSubfolders:(id)sender {
	NSButton *button = sender;
	self.wantsSubfolders = (button.state == NSControlStateValueOn);
	// remember where we started recursing subfolders
	if (self.wantsSubfolders) {
		NSString *path = [dirBrowserDelegate path];
		// but don't reset if we're still in a subfolder from the last time this was set
		if (_recurseRoot == nil || ![path hasPrefix:_recurseRoot])
			// add a slash so we continue recursing for any sibling folders, but not the parent folder
			self.recurseRoot = [[dirBrowserDelegate path].stringByDeletingLastPathComponent stringByAppendingString:@"/"];
	} else {
		// if user aborted, assume that's not a good place to recurse
		if (!filenamesDone)
			self.recurseRoot = nil;
	}
	[self displayDir:nil];
}


#pragma mark menu stuff
- (void)selectAll:(id)sender{
	[self.window makeFirstResponder:imgMatrix];
	[imgMatrix selectAll:sender];
}

- (void)selectNone:(id)sender{
	[imgMatrix selectNone:sender];
}


#pragma mark event stuff
- (void)fakeKeyDown:(NSEvent *)e {
	[self.window makeFirstResponder:imgMatrix];
	[imgMatrix keyDown:e];
	[self.window makeFirstResponder:dirBrowser];
}

- (void)keyDown:(NSEvent *)e {
	if (e.characters.length == 0) return;
	unichar c = [e.characters characterAtIndex:0];
	if (filenamesDone && c >= NSF1FunctionKey && c <= NSF12FunctionKey) {
		c = c - NSF1FunctionKey + 1;
		if ((e.modifierFlags & NSEventModifierFlagCommand) != 0) {
			NSUInteger i;
			short j;
			NSArray *a = imgMatrix.selectedFilenames;
			if (!a.count) {
				NSBeep();
				return;
			}
			
			NSMutableSet * __strong *cats = appDelegate.cats;
			for (i=a.count-1; i != -1; i--) { // TODO: this code is suspect
				id fname = a[i];
				if (c == 1) {
					for (j=0; j<NUM_FNKEY_CATS; ++j)
						[cats[j] removeObject:fname];
				} else {
					if ([cats[c-2] containsObject:fname])
						[cats[c-2] removeObject:fname];
					else
						[cats[c-2] addObject:fname];
				}
			}
			[appDelegate updateCats];
			if (!currCat || (c && c != currCat)) {
				[self updateStatusString:[NSString stringWithFormat:
					NSLocalizedString(@"%u image(s) updated for Group %i", @""),
					(unsigned int)a.count, c]];
				[self performSelector:@selector(updateStatusFld)
						   withObject:nil
						   afterDelay:2];
				return;
			} // but reload, below, if displaying a cat
		} else {
			if (c==1) c = 0;
			if (currCat == c) return;
			currCat = c ? c : 1; // strictly speaking, should go after the lock
			// but we're reloading anyway, it's OK
		}
		
		[self reloadImagesEnumerating:NO];
		return;
	}
	[super keyDown:e];
}


#pragma mark window delegate methods
- (void)windowDidResignMain:(NSNotification *)aNotification {
	_background = YES;
}

- (void)windowDidBecomeMain:(NSNotification *)aNotification {
	[self updateExifInfo];
	_background = NO;
	if (filenamesDone && currCat) [self reloadImagesEnumerating:NO];
}

// the existence of this method enables the '+' button in the tab bar
- (void)newWindowForTab:(id)sender {
	[appDelegate newTab:self];
}

- (void)updateExifInfo:(id)sender {
	NSTextView *exifTextView = appDelegate.exifTextView;
	if (!exifTextView.window.visible) return;
	NSView *mainView = exifTextView.window.contentView;
	NSImageView *thumbView = [mainView viewWithTag:2];
	NSMutableAttributedString *attStr;
	NSMutableIndexSet *selectedIndexes = imgMatrix.selectedIndexes;
	if (selectedIndexes.count == 1) {
		DYImageCache *cache = appDelegate.thumbsCache;
		NSString *path = imgMatrix.firstSelectedFilename;
		NSButton *moreBtn = [mainView viewWithTag:1];
		attStr = Fileinfo2EXIFString(path, cache, moreBtn.state);
		NSString *resolvedPath = ResolveAliasToPath(path);
		exifWindowNeedsUpdate = [cache infoForKey:resolvedPath] == nil;
		if (!exifWindowNeedsUpdate)
			thumbView.image = [DYExiftags exifThumbForPath:resolvedPath];
	} else {
		id s = selectedIndexes.count
		? [NSString stringWithFormat:NSLocalizedString(@"%d images selected.", @""),
		   (unsigned int)selectedIndexes.count]
		: NSLocalizedString(@"No images selected.", @"");
		attStr = [[NSMutableAttributedString alloc] initWithString:s attributes:@{NSFontAttributeName:[NSFont userFontOfSize:12]}];
		thumbView.image = nil;
		exifWindowNeedsUpdate = NO;
	}
	[attStr addAttribute:NSForegroundColorAttributeName value:NSColor.labelColor range:NSMakeRange(0,attStr.length)];
	[exifTextView.textStorage setAttributedString:attStr];
}

- (void)updateExifInfo {
	[self updateExifInfo:nil];
}

#pragma mark splitview delegate

- (void)splitViewDidResizeSubviews:(NSNotification *)notification
{
	float height = statusFld.superview.hidden ? 0 : statusFld.superview.frame.size.height;
	[NSUserDefaults.standardUserDefaults setFloat:height forKey:@"MainWindowSplitViewTopHeight"];
}

-(BOOL)splitView:(NSSplitView *)splitView canCollapseSubview:(NSView *)subview {
	return subview == dirBrowser.superview;
}

#pragma mark wrapping matrix methods
- (void)wrappingMatrixOpenVideoFile:(NSString *)filename {
	[appDelegate slideshowFromAppOpen:@[filename]];
}

- (void)wrappingMatrixSelectionDidChange:(NSIndexSet *)selectedIndexes {
	NSString *s;
	NSUInteger count = selectedIndexes.count;
	if (count == 0) {
		s = @"";
	} else {
		DYImageInfo *info;
		DYImageCache *thumbsCache = appDelegate.thumbsCache;
		if (count == 1) {
			NSString *path = imgMatrix.firstSelectedFilename;
			NSString *theFile = ResolveAliasToPath(path);
			BOOL isVideo = FileIsPreviewableVideo(theFile);
			info = [thumbsCache infoForKey:theFile];
			NSSize pixelSize;
			off_t fileSize;
			if (info) {
				pixelSize = info->pixelSize;
				fileSize = info->fileSize;
			} else {
				struct stat buf;
				if (!stat(theFile.fileSystemRepresentation, &buf))
					fileSize = buf.st_size;
				else
					fileSize = 0;
				if (isVideo) {
					pixelSize = NSZeroSize;
				} else if (IsNotCGImage(theFile.pathExtension.lowercaseString)) {
					NSImage *img = [[NSImage alloc] initByReferencingFile:theFile];
					pixelSize = img ? img.size : NSZeroSize;
				} else {
					CGImageSourceRef imgSrc = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:theFile isDirectory:NO], NULL);
					if (imgSrc) {
						NSDictionary *opts = @{(__bridge NSString *)kCGImageSourceShouldCache: @NO};
						CGImageRef ref = CGImageSourceCreateImageAtIndex(imgSrc, 0, (__bridge CFDictionaryRef)opts);
						if (ref) {
							pixelSize.width = CGImageGetWidth(ref);
							pixelSize.height = CGImageGetHeight(ref);
							CFRelease(ref);
						} else
							pixelSize = NSZeroSize;
						CFRelease(imgSrc);
					} else
						pixelSize = NSZeroSize;
				}
			}
			NSUInteger idx = [dirBrowserDelegate path].length+1;
			NSString *fileName = idx > path.length ? path : [path substringFromIndex:idx];
			if (isVideo && NSEqualSizes(pixelSize, NSZeroSize)) {
				s = [fileName stringByAppendingFormat:@" (%@)", FileSize2String(fileSize)];
			} else {
				s = [fileName stringByAppendingFormat:@" %dx%d (%@)",
					 (int)pixelSize.width, (int)pixelSize.height, FileSize2String(fileSize)];
			}
		} else {
			unsigned long long totalSize = 0;
			for (NSString *path in imgMatrix.selectedFilenames) {
				NSString *theFile = ResolveAliasToPath(path);
				info = [thumbsCache infoForKey:theFile];
				if (info)
					totalSize += info->fileSize;
				else {
					struct stat buf;
					if (!stat(theFile.fileSystemRepresentation, &buf))
						totalSize += buf.st_size;
				}
			}
			s = [NSString stringWithFormat:@"%@ (%@)",
				 [NSString stringWithFormat:NSLocalizedString(@"%d images selected.", @""), (unsigned int)selectedIndexes.count],
				 FileSize2String(totalSize)];
		}
	}
	bottomStatusFld.stringValue = s;
	[self updateExifInfo];
}

- (NSImage *)wrappingMatrixWantsImageForFile:(NSString *)filename atIndex:(NSUInteger)i {
	DYImageCache *thumbsCache = appDelegate.thumbsCache;
	NSImage *thumb = [thumbsCache imageForKeyInvalidatingCacheIfNecessary:ResolveAliasToPath(filename)];
	if (thumb) return thumb;
	[imageCacheQueueLock lock];
	[imageCacheQueue insertObject:[[DYMatrixFileInfo alloc] initWithPath:filename index:i] atIndex:0];
	[imageCacheQueueLock unlockWithCondition:1];
	return nil;
}

// this thread runs forever, waiting for objects to be added to its queue
- (void)thumbLoader:(id)arg { @autoreleasepool {
	NSThread.currentThread.name = @"thumbLoader:";
	NSThread.currentThread.qualityOfService = NSQualityOfServiceDefault;
	DYImageCache *thumbsCache = appDelegate.thumbsCache;
	// only use exif thumbs if we're at the smallest thumbnail  setting
	NSUInteger i, lastCount = 0;
	NSMutableArray<DYMatrixFileInfo *> *visibleQueue = [[NSMutableArray alloc] initWithCapacity:100];
	NSString *loadingMsg = NSLocalizedString(@"Loading %lu of %lu...", @"");
	BOOL workToDo = YES;
	DYMatrixState *currState = [[DYMatrixState alloc] init];
	while (YES) {
		@autoreleasepool {
			// all calls to the thumbnail view must be on the main thread, which we wait for synchronously
			// to avoid a deadlock (where the view's drawRect calls our loadImageForFile, which modifies the cache queue),
			// we save the state of the view before acquiring the lock (we can't use NSRecursiveLock since we need NSConditionLock)
			dispatch_sync(dispatch_get_main_queue(), ^{
				[imgMatrix loadCurrentState:currState];
			});
			[imageCacheQueueLock lockWhenCondition:1];
			if (!imageCacheQueueRunning) {
				// final cleanup before terminating thread
				[imageCacheQueueLock unlockWithCondition:0];
				break;
			}
			// use secondary queue if primary queue is empty
			// note: the secondary queue may be empty if all items are in the visibleQueue
			if (imageCacheQueue.count == 0 && secondaryImageCacheQueue.count) {
				[imageCacheQueue addObject:secondaryImageCacheQueue[0]];
				[secondaryImageCacheQueue removeObjectAtIndex:0];
			}
			DYMatrixFileInfo *d;
			// discard any items in the queue that are no longer in the browser's directory.
			// prioritize important files (the visible ones) by putting them in a higher-priority array.
			if (!visibleQueue.count                   // nothing in the priority queue, so search for more items to add to it...
				&& imageCacheQueue.count != lastCount // but skip this if nothing has been added to the queue
				)
			{
				i = imageCacheQueue.count;
				while (i--) {
					d = imageCacheQueue[i];
					//NSLog(@"considering %@ for priority queue", [d objectForKey:@"index"]);
					if (![self pathIsVisibleThreaded:d->path]) {
						if (imageCacheQueue.count > 1) // leave at least one item so it won't crash later (the next while loop assumes there's at least one item)
							//NSLog(@"skipping %@ because path has changed", [d objectForKey:@"index"]),
							[imageCacheQueue removeObjectAtIndex:i];
						continue;
					}
					if ([currState imageWithFileInfoNeedsDisplay:d]) {
						[visibleQueue addObject:d];
						[imageCacheQueue removeObjectAtIndex:i];
						//NSLog(@"prioritizing %@ because it is visible", [d objectForKey:@"index"]);
					}
				}
			}
			lastCount = imageCacheQueue.count;
			// skip any files that are not visible in the matrix view.
			i = 0;
			while (YES) {
				if (visibleQueue.count) {
					// run through this "pre-approved" array before touching the main queue
					d = visibleQueue[0];
					if ([currState imageWithFileInfoNeedsDisplay:d] || visibleQueue.count == 1) {
						[visibleQueue removeObjectAtIndex:0];
						//if ([imgMatrix imageWithFileInfoNeedsDisplay:d])
						//	NSLog(@"processing %@ because needsDisplay", [d objectForKey:@"index"]);
						//else NSLog(@"processing %@ as last item of priority queue", [d objectForKey:@"index"]);
						break;
					} else {
						// if the cell is no longer visible, invalidate the visibleQueue
						//NSLog(@"dropping %@ and removing %u items from visibleQueue", [d objectForKey:@"index"], [visibleQueue count]);
						[imageCacheQueue addObjectsFromArray:visibleQueue];
						[visibleQueue removeAllObjects];
						continue;
					}
				}
				d = imageCacheQueue[i];
				//NSLog(@"considering %@ in main loop", [d objectForKey:@"index"]);
				if (imageCacheQueue.count-1 == i) { // if we've reached the last item of the array, we have to process it
					[imageCacheQueue removeObjectAtIndex:i];
					//NSLog(@"processing %@ because it is the last item", [d objectForKey:@"index"]);
					break;
				}
				if ([currState imageWithFileInfoNeedsDisplay:d]) {
					[imageCacheQueue removeObjectAtIndex:i];
					//NSLog(@"processing %@ as visible item", [d objectForKey:@"index"]);
					break;
				}
				++i;
			}
			workToDo = (imageCacheQueue.count || visibleQueue.count || secondaryImageCacheQueue.count);
			[imageCacheQueueLock unlockWithCondition:workToDo ? 1 : 0]; // keep the condition as 1 (more work needs to be done) if there's still stuff in the array
			
			NSString *origPath = d->path, *theFile = ResolveAliasToPath(origPath);
			BOOL isVideo = FileIsPreviewableVideo(theFile);
			double startFraction = isVideo ? DYVideoThumbnailStartFraction() : 0;
			NSImage *thumb = [thumbsCache imageForKeyInvalidatingCacheIfNecessary:theFile];
			BOOL addedToCache = NO;
			if (thumb) {
				[thumbsCache beginAccess:theFile];
				addedToCache = YES;
			} else {
				// we're rolling our own cancelPreviousPerformRequestsWithTarget here
				// before updating the status field in the main thread, we check if anyone else has modified it (or dispatched a block to modify it) after the timeStamp
				[self updateStatusOnMainThread:^NSString *{
					if (!filenamesDone || imgMatrix.numCells == 0) return nil;
					[_accessedLock lock];
					NSUInteger k = _accessedFiles.count;
					[_accessedLock unlock];
					return [NSString stringWithFormat:loadingMsg, k+1, imgMatrix.numCells];
				}];
				addedToCache = [thumbsCache cacheFile:theFile fullSize:NO]; // will sleep if pending
				thumb = [thumbsCache imageForKey:theFile];
				if (thumb && !addedToCache) {
					// someone beat us to it
					[thumbsCache beginAccess:theFile];
					addedToCache = YES;
				}
			}
			
			if (!thumb)
				thumb = _brokenDoc;
			dispatch_async(dispatch_get_main_queue(), ^{
				if (isVideo && DYVideoThumbnailStartFraction() != startFraction) {
					[imgMatrix setImage:nil atIndex:d->idx forFilename:origPath];
					if (addedToCache) [thumbsCache endAccess:theFile];
					return;
				}
				if ([imgMatrix setImage:thumb atIndex:d->idx forFilename:origPath]) {
					if (addedToCache) {
						[_accessedLock lock];
						[_accessedFiles addObject:origPath];
						[_accessedLock unlock];
						NSIndexSet *selection = imgMatrix.selectedIndexes;
						if (selection.count && [imgMatrix.firstSelectedFilename isEqualToString:origPath]) {
							if (isVideo && selection.count == 1) {
								[self wrappingMatrixSelectionDidChange:selection];
							} else if (exifWindowNeedsUpdate && self.window.isMainWindow) {
								[self updateExifInfo];
							}
						}
					}
				} else if (addedToCache) {
					[thumbsCache endAccess:theFile];
				}
			});
			if (_background)
				[NSThread sleepForTimeInterval:0.1];
		}
		if (!workToDo)
			[self performSelectorOnMainThread:@selector(updateStatusFld)
								   withObject:nil
								waitUntilDone:NO];
	}
}}

@end
