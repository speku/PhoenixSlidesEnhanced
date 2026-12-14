#import "DYRedditCatalogue.h"

@import JavaScriptCore;
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

NSString * const DYRedditCatalogueFilename = @"reddit-catalogue.json";
static const NSUInteger MaxCatalogueBytes = 64 * 1024 * 1024;

static NSString *ReadCatalogue(NSString *directory) {
	NSString *path = [directory stringByAppendingPathComponent:DYRedditCatalogueFilename];
	int descriptor = open(path.fileSystemRepresentation, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW);
	if (descriptor == -1) return nil;
	struct stat info;
	if (fstat(descriptor, &info) == -1 || !S_ISREG(info.st_mode) || info.st_size <= 0 || info.st_size > (off_t)MaxCatalogueBytes) {
		close(descriptor);
		return nil;
	}
	NSFileHandle *handle = [[NSFileHandle alloc] initWithFileDescriptor:descriptor closeOnDealloc:YES];
	NSData *data = [handle readDataUpToLength:(NSUInteger)info.st_size + 1 error:NULL];
	[handle closeAndReturnError:NULL];
	return data.length == (NSUInteger)info.st_size ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
}

NSDictionary<NSString *, NSString *> *DYRedditCatalogueSearchIndex(NSArray<NSString *> *paths, BOOL (^shouldCancel)(void)) {
	NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *pathsByDirectory = [NSMutableDictionary dictionary];
	for (NSString *path in paths) {
		if (shouldCancel && shouldCancel()) return @{};
		NSString *directory = path.stringByDeletingLastPathComponent;
		NSMutableArray<NSString *> *directoryPaths = pathsByDirectory[directory];
		if (!directoryPaths) pathsByDirectory[directory] = directoryPaths = [NSMutableArray array];
		[directoryPaths addObject:path];
	}

	JSContext *context = nil;
	JSValue *codec = nil;
	NSMutableDictionary<NSString *, NSString *> *index = [NSMutableDictionary dictionary];
	for (NSString *directory in pathsByDirectory) {
		@autoreleasepool {
			if (shouldCancel && shouldCancel()) return @{};
			NSString *catalogue = ReadCatalogue(directory);
			if (!catalogue) continue;
			if (shouldCancel && shouldCancel()) return @{};
			if (!codec) {
				NSURL *url = [NSBundle.mainBundle URLForResource:@"reddit-catalogue" withExtension:@"js"];
				NSString *script = url ? [NSString stringWithContentsOfURL:url encoding:NSUTF8StringEncoding error:NULL] : nil;
				if (!script) return @{};
				context = [[JSContext alloc] init];
				[context evaluateScript:script withSourceURL:url];
				codec = context[@"RedditCatalogueCodec"];
				if (!codec.isObject) return @{};
			}

			NSArray<NSString *> *directoryPaths = pathsByDirectory[directory];
			NSArray<NSString *> *names = [directoryPaths valueForKey:@"lastPathComponent"];
			JSValue *matches = [codec invokeMethod:@"searchIndex" withArguments:@[catalogue, names]];
			if (shouldCancel && shouldCancel()) return @{};
			NSArray *terms = matches.isArray ? matches.toArray : nil;
			if (terms.count != directoryPaths.count) continue;
			[terms enumerateObjectsUsingBlock:^(id value, NSUInteger position, BOOL *stop) {
				if ([value isKindOfClass:NSString.class] && [value length]) index[directoryPaths[position]] = value;
			}];
		}
	}
	return [index copy];
}
