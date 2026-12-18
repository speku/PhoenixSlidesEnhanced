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

// Only portable, hashed names may follow a file when it is moved. A forced
// re-download replaces its receipt and adds a collision suffix such as " (2)".
static NSString *PortableName(NSString *name, BOOL folder, NSDictionary *library) {
	NSString *pattern = folder
		? [NSString stringWithFormat:@"^([A-Za-z0-9._-]+--[a-f0-9]{%@})$", library[@"pageHashLength"]]
		: [NSString stringWithFormat:@"^([A-Za-z0-9._-]+--[a-f0-9]{%@}--[A-Za-z0-9._-]+--[a-f0-9]{%@})(?: \\([0-9]+\\))?\\.[A-Za-z0-9]+$",
			library[@"pageHashLength"], library[@"mediaHashLength"]];
	NSRegularExpression *regex = [NSRegularExpression regularExpressionWithPattern:pattern options:0 error:NULL];
	NSTextCheckingResult *match = [regex firstMatchInString:name options:0 range:NSMakeRange(0, name.length)];
	return match ? [name substringWithRange:[match rangeAtIndex:1]] : nil;
}

NSDictionary<NSString *, NSURL *> *DYVideoSourceLinksInDatabase(NSString *path, BOOL folder, NSString *database) {
	NSDictionary *library = ReceiptLibrary();
	if (!library) return nil;
	NSString *name = path.lastPathComponent;
	NSString *portable = PortableName(name, folder, library);
	// Subreddit folders have many unrelated pages. Their menu comes from the catalogue.
	if (folder && !portable) return nil;
	struct stat file;
	if (!folder && (stat(path.fileSystemRepresentation, &file) || !S_ISREG(file.st_mode))) return nil;

	sqlite3 *db = NULL;
	int flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX;
#ifdef SQLITE_OPEN_NOFOLLOW
	flags |= SQLITE_OPEN_NOFOLLOW;
#endif
	if (sqlite3_open_v2(database.fileSystemRepresentation, &db, flags, NULL) != SQLITE_OK) {
		sqlite3_close(db);
		return nil;
	}
	sqlite3_limit(db, SQLITE_LIMIT_LENGTH, 1024 * 1024);
	NSMutableSet<NSURL *> *pages = [NSMutableSet set], *videos = [NSMutableSet set];
	BOOL exact = NO;
	for (NSString *source in library[@"sources"]) {
		NSString *sql = [NSString stringWithFormat:@"WITH candidates AS (%@) %@", source, library[@"projection"]];
		sqlite3_stmt *statement = NULL;
		// Old installations have only the legacy table. Never create or migrate a table here.
		if (sqlite3_prepare_v2(db, sql.UTF8String, -1, &statement, NULL) != SQLITE_OK) continue;
		sqlite3_bind_text(statement, 1, (portable ?: name).UTF8String, -1, SQLITE_TRANSIENT);
		int status;
		while ((status = sqlite3_step(statement)) == SQLITE_ROW) {
			@autoreleasepool {
				NSString *saved = ReceiptText(statement, 0);
				if (!saved.isAbsolutePath) continue;
				if (folder) saved = saved.stringByDeletingLastPathComponent;
				BOOL samePath = [saved isEqualToString:path];
				if (!samePath && (exact || !portable ||
					![portable isEqualToString:PortableName(saved.lastPathComponent, folder, library)])) continue;
				if (!folder) {
					BOOL hasSize = sqlite3_column_type(statement, 2) == SQLITE_INTEGER;
					if (hasSize ? file.st_size != sqlite3_column_int64(statement, 2) : !samePath) continue;
					if (!samePath && ![saved.pathExtension isEqualToString:path.pathExtension]) continue;
				}
				NSURL *page = DYSourceLinksForURLString(ReceiptText(statement, 1))[@"page"];
				if (!page) continue;
				if (!exact && samePath) {
					exact = YES;
					[pages removeAllObjects];
					[videos removeAllObjects];
				}
				[pages addObject:page];
				NSURL *video = DYSourceLinksForURLString(ReceiptText(statement, 3))[@"page"];
				if (video) [videos addObject:video];
			}
		}
		sqlite3_finalize(statement);
		if (status != SQLITE_DONE) {
			sqlite3_close(db);
			return nil;
		}
	}
	sqlite3_close(db);
	if (pages.count != 1) return nil;
	NSMutableDictionary *links = [DYSourceLinksForURLString(pages.anyObject.absoluteString) mutableCopy];
	if (videos.count == 1 && ![links.allValues containsObject:videos.anyObject]) links[@"video"] = videos.anyObject;
	return links;
}

NSDictionary<NSString *, NSURL *> *DYVideoSourceLinks(NSString *path, BOOL isFolder) {
	NSDictionary *library = ReceiptLibrary();
	if (!library) return nil;
	NSURL *support = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
	NSURL *state = [support URLByAppendingPathComponent:library[@"stateDirectory"] isDirectory:YES];
	NSString *database = [state URLByAppendingPathComponent:library[@"database"] isDirectory:NO].path;
	if (!database.length) return nil;
	return DYVideoSourceLinksInDatabase(path, isFolder, database);
}
