#import "DYRedditCatalogue.h"

@import JavaScriptCore;
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

NSString * const DYRedditCatalogueFilename = @"reddit-catalogue.json";
static const NSUInteger MaxCatalogueBytes = 64 * 1024 * 1024;

static int OpenCatalogue(NSString *directory, struct stat *info) {
	NSString *path = [directory stringByAppendingPathComponent:DYRedditCatalogueFilename];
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
			int descriptor = OpenCatalogue(directory, &info);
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
			[rows enumerateObjectsUsingBlock:^(id value, NSUInteger position, BOOL *stop) {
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

NSDictionary<NSString *, NSURL *> *DYRedditCatalogueLinksForFile(NSString *path) {
	struct stat info;
	int descriptor = OpenCatalogue(path.stringByDeletingLastPathComponent, &info);
	if (descriptor == -1) return nil;
	// An export can replace the catalogue atomically or rewrite it in place.
	NSString *identity = [NSString stringWithFormat:@"%d:%llu:%lld:%lld:%ld:%lld:%ld", info.st_dev,
		(unsigned long long)info.st_ino, (long long)info.st_size, (long long)info.st_mtimespec.tv_sec,
		info.st_mtimespec.tv_nsec, (long long)info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec];
	static NSCache<NSString *, NSDictionary<NSString *, NSArray *> *> *cache;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		cache = [[NSCache alloc] init];
		cache.countLimit = 32;
		cache.totalCostLimit = MaxCatalogueBytes;
	});
	NSDictionary<NSString *, NSArray *> *posts = [cache objectForKey:identity];
	if (posts) {
		close(descriptor);
	} else {
		NSString *catalogue = ReadCatalogue(descriptor, (NSUInteger)info.st_size);
		if (!catalogue) return nil;
		JSValue *rows = [LoadCatalogueCodec() invokeMethod:@"mediaPostIndex" withArguments:@[catalogue]];
		if (!rows.isArray) return nil;
		NSMutableDictionary<NSString *, NSArray *> *index = [NSMutableDictionary dictionary];
		for (NSArray *row in rows.toArray) index[row[0]] = row;
		posts = [index copy];
		[cache setObject:posts forKey:identity cost:(NSUInteger)info.st_size];
	}
	NSArray *post = posts[path.lastPathComponent.precomposedStringWithCanonicalMapping];
	if (!post) return nil;
	NSURL *postURL = [NSURL URLWithString:[NSString stringWithFormat:@"https://www.reddit.com/comments/%@/", post[1]]];
	if (![post[2] isKindOfClass:NSString.class]) return @{@"post": postURL};
	NSURL *subredditURL = [NSURL URLWithString:[NSString stringWithFormat:@"https://www.reddit.com/r/%@/", post[2]]];
	return @{@"post": postURL, @"subreddit": subredditURL};
}
