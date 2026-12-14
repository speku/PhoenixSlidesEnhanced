#import "DYImageSearch.h"
#include <sys/stat.h>

@import ImageIO;

static NSString *FoldSearchText(NSString *text) {
	return [text stringByFoldingWithOptions:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch | NSWidthInsensitiveSearch locale:nil];
}

NSArray<NSString *> *DYImageSearchTerms(NSString *query) {
	NSMutableOrderedSet<NSString *> *terms = [NSMutableOrderedSet orderedSet];
	for (NSString *term in [query componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]) {
		NSString *folded = FoldSearchText(term);
		if (folded.length) [terms addObject:folded];
	}
	return terms.array;
}

static void AppendMetadataValues(id value, NSMutableString *text) {
	if ([value isKindOfClass:NSString.class] || [value isKindOfClass:NSNumber.class] || [value isKindOfClass:NSDate.class]) {
		[text appendFormat:@"%@\n", value];
	} else if ([value isKindOfClass:NSDictionary.class]) {
		for (id member in [value objectEnumerator]) AppendMetadataValues(member, text);
	} else if ([value isKindOfClass:NSArray.class]) {
		for (id member in value) AppendMetadataValues(member, text);
	}
}

static NSString *MetadataSearchText(NSString *path) {
	struct stat attributes;
	if (stat(path.fileSystemRepresentation, &attributes) || !S_ISREG(attributes.st_mode)) return @"";
	NSString *key = [NSString stringWithFormat:@"%d:%llu:%lld:%lld:%ld:%lld:%ld", attributes.st_dev,
		(unsigned long long)attributes.st_ino, (long long)attributes.st_size,
		(long long)attributes.st_mtimespec.tv_sec, attributes.st_mtimespec.tv_nsec,
		(long long)attributes.st_ctimespec.tv_sec, attributes.st_ctimespec.tv_nsec];
	static NSCache<NSString *, NSString *> *cache;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		cache = [[NSCache alloc] init];
		cache.countLimit = 4096;
		cache.totalCostLimit = 16 * 1024 * 1024;
	});
	NSString *cached = [cache objectForKey:key];
	if (cached) return cached;

	NSMutableString *text = [NSMutableString string];
	NSURL *url = [NSURL fileURLWithPath:path isDirectory:NO];
	CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
	if (source) {
		size_t index = CGImageSourceGetPrimaryImageIndex(source);
		AppendMetadataValues(CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, index, NULL)), text);
		CGImageMetadataRef metadata = CGImageSourceCopyMetadataAtIndex(source, index, NULL);
		if (metadata) {
			NSDictionary *options = @{(__bridge NSString *)kCGImageMetadataEnumerateRecursively: @YES};
			CGImageMetadataEnumerateTagsUsingBlock(metadata, NULL, (__bridge CFDictionaryRef)options, ^bool(__unused CFStringRef tagPath, CGImageMetadataTagRef tag) {
				AppendMetadataValues(CFBridgingRelease(CGImageMetadataTagCopyValue(tag)), text);
				return true;
			});
			CFRelease(metadata);
		}
		CFRelease(source);
	}
	NSString *result = FoldSearchText(text);
	[cache setObject:result forKey:key cost:result.length * sizeof(unichar)];
	return result;
}

BOOL DYImageSearchMatches(NSArray<NSString *> *terms, NSString *path, NSString *resolvedPath,
						  NSString *rootPath, DYImageSearchFields enabledFields,
						  NSDictionary<NSString *, NSString *> *catalogueFields) {
	if (terms.count == 0) return YES;
	NSMutableArray<NSString *> *fields = [NSMutableArray array];
	if (enabledFields & DYImageSearchFieldImageName) {
		[fields addObject:path.lastPathComponent];
		if (![path isEqualToString:resolvedPath]) [fields addObject:resolvedPath.lastPathComponent];
	}
	if ((enabledFields & DYImageSearchFieldFolder) && rootPath.length) {
		NSString *root = rootPath.stringByStandardizingPath;
		NSString *prefix = [root hasSuffix:@"/"] ? root : [root stringByAppendingString:@"/"];
		NSString *folder = path.stringByStandardizingPath.stringByDeletingLastPathComponent;
		if ([folder hasPrefix:prefix]) [fields addObject:[folder substringFromIndex:prefix.length]];
	}
	if (catalogueFields.count) {
		const struct { DYImageSearchFields flag; NSString *key; } redditFields[] = {
			{DYImageSearchFieldRedditUser, @"redditUser"}, {DYImageSearchFieldSubreddit, @"subreddit"},
			{DYImageSearchFieldRedditTitle, @"redditTitle"}, {DYImageSearchFieldRedditOther, @"redditOther"},
		};
		for (NSUInteger i = 0; i < sizeof(redditFields) / sizeof(*redditFields); i++) {
			if (!(enabledFields & redditFields[i].flag)) continue;
			NSString *text = catalogueFields[redditFields[i].key];
			if (text.length) [fields addObject:text];
		}
	}
	NSString *namesAndCatalogue = FoldSearchText([fields componentsJoinedByString:@"\n"]);
	NSString *metadata = nil;
	for (NSString *term in terms) {
		if ([namesAndCatalogue containsString:term]) continue;
		if (!(enabledFields & DYImageSearchFieldMetadata)) return NO;
		if (!metadata) metadata = MetadataSearchText(resolvedPath);
		if (![metadata containsString:term]) return NO;
	}
	return YES;
}
