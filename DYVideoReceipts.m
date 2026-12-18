#import "DYVideoReceipts.h"
#import "DYMagpieLinks.h"

#include <sqlite3.h>
#include <sys/stat.h>

static NSDictionary *ReceiptLibrary(void) {
	static NSDictionary *library;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		NSURL *url = [NSBundle.mainBundle URLForResource:@"video-receipts" withExtension:@"json"];
		NSData *data = url ? [NSData dataWithContentsOfURL:url] : nil;
		if (data) library = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
	});
	return library;
}

static NSString *ReceiptText(sqlite3_stmt *statement, int column) {
	if (sqlite3_column_type(statement, column) != SQLITE_TEXT) return nil;
	const unsigned char *text = sqlite3_column_text(statement, column);
	int length = sqlite3_column_bytes(statement, column);
	if (!text || length <= 0 || length > 32768 || memchr(text, 0, length)) return nil;
	return [[NSString alloc] initWithBytes:text length:length encoding:NSUTF8StringEncoding];
}

static NSString *HistoryPath(void) {
	NSDictionary *library = ReceiptLibrary();
	if (!library) return nil;
	NSURL *support = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
	NSURL *state = [support URLByAppendingPathComponent:library[@"stateDirectory"] isDirectory:YES];
	return [state URLByAppendingPathComponent:library[@"database"] isDirectory:NO].path;
}

// A forced re-download replaces its receipt and adds a collision suffix such as " (2)".
// Only hashed names may follow a file when moved, and only with the same extension and size.
static NSString *PortableName(NSString *name, BOOL folder) {
	if (![name containsString:@"--"]) return nil;
	static NSRegularExpression *folderPattern, *filePattern;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		NSDictionary *library = ReceiptLibrary();
		NSString *prefix = [NSString stringWithFormat:@"[A-Za-z0-9._-]+--[a-f0-9]{%@}", library[@"pageHashLength"]];
		NSString *file = [NSString stringWithFormat:@"^(%@--[A-Za-z0-9._-]+--[a-f0-9]{%@})(?: \\([0-9]+\\))?\\.[A-Za-z0-9]+$",
			prefix, library[@"mediaHashLength"]];
		folderPattern = [NSRegularExpression regularExpressionWithPattern:[NSString stringWithFormat:@"^(%@)$", prefix] options:0 error:NULL];
		filePattern = [NSRegularExpression regularExpressionWithPattern:file options:0 error:NULL];
	});
	NSTextCheckingResult *match = [(folder ? folderPattern : filePattern) firstMatchInString:name options:0 range:NSMakeRange(0, name.length)];
	return match ? [name substringWithRange:[match rangeAtIndex:1]] : nil;
}

@implementation DYVideoReceipt {
	NSMutableSet<NSURL *> *_pages, *_videos;
	NSMutableSet<NSString *> *_titles;
	BOOL _exact;
}

// Both menus and search prefer exact paths. Conflicting results cannot identify a single source.
- (void)addPage:(NSURL *)page video:(NSURL *)video title:(NSString *)title exact:(BOOL)exact {
	if (_exact && !exact) return;
	if (!_pages || (!_exact && exact)) {
		_exact = exact;
		_pages = [NSMutableSet set];
		_videos = [NSMutableSet set];
		_titles = [NSMutableSet set];
	}
	[_pages addObject:page];
	if (video) [_videos addObject:video];
	if (title.length) [_titles addObject:title];
}

- (NSURL *)pageURL { return _pages.count == 1 ? _pages.anyObject : nil; }
- (NSURL *)videoURL { return _videos.count == 1 ? _videos.anyObject : nil; }
- (NSString *)title { return _titles.count == 1 ? _titles.anyObject : nil; }

@end

static void AddReceipt(sqlite3_stmt *statement, BOOL folder,
					   NSDictionary<NSString *, NSArray<NSString *> *> *pathsByName,
					   NSMutableDictionary<NSString *, DYVideoReceipt *> *matches) {
	NSString *saved = ReceiptText(statement, 0);
	if (!saved.isAbsolutePath) return;
	if (folder) saved = saved.stringByDeletingLastPathComponent;
	NSString *name = saved.lastPathComponent;
	NSString *portable = PortableName(name, folder);
	NSArray<NSString *> *candidates = pathsByName[portable ?: name];
	if (!candidates.count) return;
	NSURL *page = DYSourceLinksForURLString(ReceiptText(statement, 1))[@"page"];
	if (!page) return;
	NSURL *video = DYSourceLinksForURLString(ReceiptText(statement, 3))[@"page"];
	NSString *title = ReceiptText(statement, 4);
	for (NSString *path in candidates) {
		BOOL exact = [saved isEqualToString:path];
		if (!exact && (!portable || ![path.pathExtension isEqualToString:saved.pathExtension])) continue;
		if (!folder) {
			struct stat file;
			if (stat(path.fileSystemRepresentation, &file) || !S_ISREG(file.st_mode)) continue;
			BOOL hasSize = sqlite3_column_type(statement, 2) == SQLITE_INTEGER;
			if (hasSize ? file.st_size != sqlite3_column_int64(statement, 2) : !exact) continue;
		}
		if (!matches[path]) matches[path] = [[DYVideoReceipt alloc] init];
		[matches[path] addPage:page video:video title:title exact:exact];
	}
}

static NSDictionary<NSString *, DYVideoReceipt *> *ReadReceipts(NSArray<NSString *> *paths, BOOL folder,
		NSString *database, BOOL (^cancelled)(void)) {
	NSDictionary *library = ReceiptLibrary();
	if (!paths.count || !database.length || !library) return @{};
	NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *pathsByName = [NSMutableDictionary dictionary];
	NSString *token = @"";
	for (NSString *path in paths) {
		if (cancelled && cancelled()) return @{};
		NSString *name = path.lastPathComponent;
		NSString *portable = PortableName(name, folder);
		if (folder && !portable) continue;
		NSString *key = portable ?: name;
		if (!pathsByName[key]) pathsByName[key] = [NSMutableArray array];
		[pathsByName[key] addObject:path];
		// The context menu can prefilter by one filename. Search scans each table just once.
		if (paths.count == 1 && [key canBeConvertedToEncoding:NSASCIIStringEncoding]) token = key;
	}
	if (!pathsByName.count) return @{};

	sqlite3 *db = NULL;
	int flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX;
#ifdef SQLITE_OPEN_NOFOLLOW
	flags |= SQLITE_OPEN_NOFOLLOW;
#endif
	if (sqlite3_open_v2(database.fileSystemRepresentation, &db, flags, NULL) != SQLITE_OK) {
		sqlite3_close(db);
		return @{};
	}
	sqlite3_limit(db, SQLITE_LIMIT_LENGTH, 1024 * 1024);
	NSMutableDictionary<NSString *, DYVideoReceipt *> *matches = [NSMutableDictionary dictionary];
	for (NSString *source in library[@"sources"]) {
		NSString *sql = [NSString stringWithFormat:@"WITH candidates AS (%@) %@", source, library[@"projection"]];
		sqlite3_stmt *statement = NULL;
		// Old installations have only the legacy table. Never create or migrate a table here.
		if (sqlite3_prepare_v2(db, sql.UTF8String, -1, &statement, NULL) != SQLITE_OK) continue;
		sqlite3_bind_text(statement, 1, token.UTF8String, -1, SQLITE_TRANSIENT);
		int status;
		while ((status = sqlite3_step(statement)) == SQLITE_ROW) {
			if (cancelled && cancelled()) break;
			@autoreleasepool {
				AddReceipt(statement, folder, pathsByName, matches);
			}
		}
		sqlite3_finalize(statement);
		if (status != SQLITE_DONE) {
			sqlite3_close(db);
			return @{};
		}
	}
	sqlite3_close(db);
	for (NSString *path in matches.allKeys) {
		if (!matches[path].pageURL) [matches removeObjectForKey:path];
	}
	return [matches copy];
}

NSDictionary<NSString *, DYVideoReceipt *> *DYVideoReceiptSearchIndex(NSArray<NSString *> *paths, NSString *database, BOOL (^cancelled)(void)) {
	return ReadReceipts(paths, NO, database ?: HistoryPath(), cancelled);
}

NSDictionary<NSString *, NSURL *> *DYVideoSourceLinksInDatabase(NSString *path, BOOL folder, NSString *database) {
	DYVideoReceipt *receipt = ReadReceipts(@[path], folder, database, nil)[path];
	if (!receipt) return nil;
	NSMutableDictionary *links = [DYSourceLinksForURLString(receipt.pageURL.absoluteString) mutableCopy];
	if (receipt.videoURL && ![links.allValues containsObject:receipt.videoURL]) links[@"video"] = receipt.videoURL;
	return links;
}

NSDictionary<NSString *, NSURL *> *DYVideoSourceLinks(NSString *path, BOOL isFolder) {
	NSString *database = HistoryPath();
	return database ? DYVideoSourceLinksInDatabase(path, isFolder, database) : nil;
}
