#import "DYRedditCatalogue.h"

@import JavaScriptCore;
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

NSString * const DYRedditCatalogueFilename = @"reddit-catalogue.json";
static const NSUInteger MaxCatalogueBytes = 64 * 1024 * 1024;

static int OpenCatalogueFile(NSString *path, struct stat *info) {
	int descriptor = open(path.fileSystemRepresentation, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW);
	if (descriptor != -1 && (fstat(descriptor, info) == -1 || !S_ISREG(info->st_mode) ||
		info->st_size <= 0 || info->st_size > (off_t)MaxCatalogueBytes)) {
		close(descriptor);
		return -1;
	}
	return descriptor;
}

static NSString *ReadCatalogue(int descriptor, NSUInteger size) {
	NSFileHandle *handle = [[NSFileHandle alloc] initWithFileDescriptor:descriptor closeOnDealloc:YES];
	NSData *data = [handle readDataUpToLength:size + 1 error:NULL];
	[handle closeAndReturnError:NULL];
	return data.length == size ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
}

static JSValue *LoadCatalogueCodec(void) {
	NSURL *url = [NSBundle.mainBundle URLForResource:@"reddit-catalogue" withExtension:@"js"];
	NSString *script = url ? [NSString stringWithContentsOfURL:url encoding:NSUTF8StringEncoding error:NULL] : nil;
	if (!script) return nil;
	JSContext *context = [[JSContext alloc] init];
	[context evaluateScript:script withSourceURL:url];
	JSValue *codec = context[@"RedditCatalogueCodec"];
	return codec.isObject ? codec : nil;
}

NSDictionary<NSString *, NSDictionary<NSString *, NSString *> *> *DYRedditCatalogueFieldSearchIndex(NSArray<NSString *> *paths, BOOL (^shouldCancel)(void)) {
	NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *pathsByDirectory = [NSMutableDictionary dictionary];
	for (NSString *path in paths) {
		if (shouldCancel && shouldCancel()) return @{};
		NSString *directory = path.stringByDeletingLastPathComponent;
		NSMutableArray<NSString *> *directoryPaths = pathsByDirectory[directory];
		if (!directoryPaths) pathsByDirectory[directory] = directoryPaths = [NSMutableArray array];
		[directoryPaths addObject:path];
	}

	JSValue *codec = nil;
	NSMutableDictionary<NSString *, NSDictionary<NSString *, NSString *> *> *index = [NSMutableDictionary dictionary];
	for (NSString *directory in pathsByDirectory) {
		@autoreleasepool {
			if (shouldCancel && shouldCancel()) return @{};
			struct stat info;
			int descriptor = OpenCatalogueFile([directory stringByAppendingPathComponent:DYRedditCatalogueFilename], &info);
			if (descriptor == -1) continue;
			NSString *catalogue = ReadCatalogue(descriptor, (NSUInteger)info.st_size);
			if (!catalogue) continue;
			if (shouldCancel && shouldCancel()) return @{};
			if (!codec) codec = LoadCatalogueCodec();
			if (!codec) return @{};

			NSArray<NSString *> *directoryPaths = pathsByDirectory[directory];
			NSArray<NSString *> *names = [directoryPaths valueForKey:@"lastPathComponent"];
			JSValue *matches = [codec invokeMethod:@"fieldSearchIndex" withArguments:@[catalogue, names]];
			if (shouldCancel && shouldCancel()) return @{};
			NSArray *rows = matches.isArray ? matches.toArray : nil;
			if (rows.count != directoryPaths.count) continue;
			[rows enumerateObjectsUsingBlock:^(id value, NSUInteger position, __unused BOOL *stop) {
				if (![value isKindOfClass:NSDictionary.class]) return;
				NSDictionary<NSString *, NSString *> *fields = value;
				for (NSString *text in fields.allValues) {
					if (text.length == 0) continue;
					index[directoryPaths[position]] = fields;
					break;
				}
			}];
		}
	}
	return [index copy];
}

static NSDictionary *DirectoryDestinations(NSString *directory) {
	struct stat info;
	int descriptor = OpenCatalogueFile([directory stringByAppendingPathComponent:DYRedditCatalogueFilename], &info);
	if (descriptor == -1) return nil;
	// An export can replace the catalogue atomically or rewrite it in place.
	NSString *identity = [NSString stringWithFormat:@"%d:%llu:%lld:%lld:%ld:%lld:%ld", info.st_dev,
		(unsigned long long)info.st_ino, (long long)info.st_size, (long long)info.st_mtimespec.tv_sec,
		info.st_mtimespec.tv_nsec, (long long)info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec];
	static NSCache<NSString *, NSDictionary *> *cache;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		cache = [[NSCache alloc] init];
		cache.countLimit = 32;
		cache.totalCostLimit = MaxCatalogueBytes;
	});
	NSDictionary *destinations = [cache objectForKey:identity];
	if (destinations) {
		close(descriptor);
	} else {
		NSString *catalogue = ReadCatalogue(descriptor, (NSUInteger)info.st_size);
		if (!catalogue) return nil;
		JSValue *decoded = [LoadCatalogueCodec() invokeMethod:@"mediaPostCatalogue" withArguments:@[catalogue]];
		if (!decoded) return nil;
		destinations = @{};
		if (decoded.isObject) {
			NSMutableDictionary<NSString *, NSArray *> *index = [NSMutableDictionary dictionary];
			for (NSArray *row in [decoded[@"media"] toArray]) index[row[0]] = row;
			destinations = @{ @"files": [index copy], @"posts": [decoded[@"postSubreddits"] toDictionary] ?: @{},
				@"subreddit": [decoded[@"subreddit"] toObject] ?: NSNull.null };
		}
		[cache setObject:destinations forKey:identity cost:(NSUInteger)info.st_size];
	}
	return destinations;
}

static NSString *LegacyManifestSubreddit(NSString *directory, NSString *postID, JSValue *codec) {
	NSString *manifest = [NSString stringWithFormat:@"rd1__post-%@__manifest.json", postID];
	struct stat info;
	int descriptor = OpenCatalogueFile([directory stringByAppendingPathComponent:manifest], &info);
	if (descriptor == -1) return nil;
	NSString *text = ReadCatalogue(descriptor, (NSUInteger)info.st_size);
	JSValue *subreddit = text ? [codec invokeMethod:@"legacyManifestSubreddit" withArguments:@[text, postID]] : nil;
	return subreddit.isString ? subreddit.toString : nil;
}

NSDictionary<NSString *, NSURL *> *DYRedditCatalogueLinksForFile(NSString *path) {
	NSString *directory = path.stringByDeletingLastPathComponent;
	NSString *filename = path.lastPathComponent.precomposedStringWithCanonicalMapping;
	NSDictionary *destinations = DirectoryDestinations(directory);
	NSArray *post = destinations[@"files"][filename];
	NSString *postID = post[1];
	id subreddit = post[2];
	NSString *lowercaseName = filename.lowercaseString;
	NSString *exactPrefix = postID ? [NSString stringWithFormat:@"rd1__post-%@__", postID] : nil;
	BOOL exactIsNamedPost = exactPrefix && [lowercaseName hasPrefix:exactPrefix];
	if (exactIsNamedPost) subreddit = destinations[@"posts"][postID];
	if ([lowercaseName hasPrefix:@"rd1__post-"] && (!exactIsNamedPost || ![subreddit isKindOfClass:NSString.class])) {
		JSValue *codec = LoadCatalogueCodec();
		JSValue *idValue = [codec invokeMethod:@"mediaFilenamePostId" withArguments:@[filename]];
		if (idValue.isString) {
			// Raccoon can reuse a saved download when the same media appears in another post.
			postID = idValue.toString;
			subreddit = destinations[@"posts"][postID] ?: LegacyManifestSubreddit(directory, postID, codec);
			// Raccoon writes one catalogue per subreddit folder. A moved or mixed folder is not evidence.
			id declared = destinations[@"subreddit"];
			if (!subreddit && [declared isKindOfClass:NSString.class] &&
				[declared caseInsensitiveCompare:directory.lastPathComponent] == NSOrderedSame) subreddit = declared;
		}
	}
	if (!postID) return nil;
	NSURL *postURL = [NSURL URLWithString:[NSString stringWithFormat:@"https://www.reddit.com/comments/%@/", postID]];
	if (![subreddit isKindOfClass:NSString.class]) return @{@"post": postURL};
	NSURL *subredditURL = [NSURL URLWithString:[NSString stringWithFormat:@"https://www.reddit.com/r/%@/", subreddit]];
	return @{@"post": postURL, @"subreddit": subredditURL};
}
