#import "DYImageSearch.h"
#import "DYMagpieLinks.h"
#import "DYVideoReceipts.h"
#include <sys/stat.h>

@import ImageIO;

static NSArray<NSString *> *LiteralSearchTerms(NSString *query) {
	NSMutableArray<NSString *> *terms = [NSMutableArray array];
	for (NSString *term in [query componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]) {
		if (term.length) [terms addObject:term];
	}
	return [terms copy];
}

static NSString *RegexSearchPattern(NSString *query) {
	NSCharacterSet *whitespace = NSCharacterSet.whitespaceAndNewlineCharacterSet;
	NSUInteger length = query.length;
	NSUInteger segmentStart = 0;
	while (segmentStart < length && [whitespace characterIsMember:[query characterAtIndex:segmentStart]]) ++segmentStart;

	NSMutableString *pattern = [NSMutableString string];
	NSUInteger classDepth = 0;
	BOOL quoted = NO, inBraces = NO;
	for (NSUInteger i = segmentStart; i < length; ++i) {
		unichar character = [query characterAtIndex:i];
		if (character == '\\' && i + 1 < length) {
			unichar escaped = [query characterAtIndex:i + 1];
			if (quoted && escaped == 'E') {
				quoted = NO;
				++i;
			} else if (!quoted) {
				quoted = escaped == 'Q';
				++i;
			}
			continue;
		}
		if (quoted) continue;
		if (character == '[' && !inBraces) ++classDepth;
		if (character == ']' && classDepth) --classDepth;
		if (classDepth) continue;
		if (character == '{') inBraces = YES;
		if (character == '}') inBraces = NO;
		if (inBraces || ![whitespace characterIsMember:character]) continue;

		[pattern appendString:[query substringWithRange:NSMakeRange(segmentStart, i - segmentStart)]];
		do { ++i; } while (i < length && [whitespace characterIsMember:[query characterAtIndex:i]]);
		if (i < length) [pattern appendString:@".*?"];
		segmentStart = i--;
	}
	[pattern appendString:[query substringFromIndex:segmentStart]];
	return pattern;
}

static void AppendMetadataValues(id value, NSMutableString *text) {
	if ([value isKindOfClass:NSString.class] || [value isKindOfClass:NSNumber.class] || [value isKindOfClass:NSDate.class]) {
		[text appendFormat:@"%@\n", value];
	} else if ([value isKindOfClass:NSDictionary.class]) {
		NSArray *keys = [[value allKeys] sortedArrayUsingComparator:^NSComparisonResult(id a, id b) {
			return [[a description] compare:[b description]];
		}];
		for (id key in keys) {
			AppendMetadataValues(key, text);
			AppendMetadataValues(value[key], text);
		}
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
	NSArray *tags;
	if ([url getResourceValue:&tags forKey:NSURLTagNamesKey error:NULL]) AppendMetadataValues(tags, text);
	CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
	if (source) {
		size_t index = CGImageSourceGetPrimaryImageIndex(source);
		AppendMetadataValues(CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, index, NULL)), text);
		CGImageMetadataRef metadata = CGImageSourceCopyMetadataAtIndex(source, index, NULL);
		if (metadata) {
			NSDictionary *options = @{(__bridge NSString *)kCGImageMetadataEnumerateRecursively: @YES};
			CGImageMetadataEnumerateTagsUsingBlock(metadata, NULL, (__bridge CFDictionaryRef)options, ^bool(CFStringRef tagPath, CGImageMetadataTagRef tag) {
				AppendMetadataValues((__bridge NSString *)tagPath, text);
				AppendMetadataValues(CFBridgingRelease(CGImageMetadataTagCopyValue(tag)), text);
				return true;
			});
			CFRelease(metadata);
		}
		CFRelease(source);
	}
	if (text.length) [text deleteCharactersInRange:NSMakeRange(text.length - 1, 1)];
	NSString *result = [text copy];
	[cache setObject:result forKey:key cost:result.length * sizeof(unichar)];
	return result;
}

// Match either a pasted URL or the readable words in its escaped path and query.
static void AppendSourceURL(NSMutableArray<NSString *> *fields, NSURL *url) {
	NSString *address = url.absoluteString;
	if (!address.length) return;
	[fields addObject:address];
	NSString *decoded = address.stringByRemovingPercentEncoding;
	if (decoded.length && ![address isEqualToString:decoded]) [fields addObject:decoded];
}

@implementation DYImageSearchQuery {
	NSRegularExpression *_expression;
	NSString *_literalQuery;
	NSArray<NSString *> *_literalTerms;
}

- (instancetype)initWithString:(NSString *)query error:(NSError **)error {
	if (!(self = [super init])) return nil;
	if (error) *error = nil;
	NSCharacterSet *metacharacters = [NSCharacterSet characterSetWithCharactersInString:@"\\.^$|?*+()[]{}"];
	// A pasted URL often contains regex operators, especially "?", "." and "+".
	NSString *urlPattern = @"(?:^|\\s)(?:https?://|(?:[a-z0-9-]+\\.)+[a-z]{2,}(?:[/?#]|\\s|$)|[^\\s?]*\\?[^\\s=]+=)";
	if ([query rangeOfCharacterFromSet:metacharacters].location == NSNotFound ||
		[query rangeOfString:urlPattern options:NSRegularExpressionSearch | NSCaseInsensitiveSearch].location != NSNotFound) {
		_literalTerms = LiteralSearchTerms(query);
		return _literalTerms.count ? self : nil;
	}
	_literalQuery = [query stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
	NSRegularExpressionOptions options = NSRegularExpressionCaseInsensitive | NSRegularExpressionDotMatchesLineSeparators |
		NSRegularExpressionAnchorsMatchLines;
	_expression = [[NSRegularExpression alloc] initWithPattern:RegexSearchPattern(query) options:options error:error];
	return _expression ? self : nil;
}

- (BOOL)matchesText:(NSString *)text cancelled:(BOOL (^)(void))cancelled {
	if (!text.length || (cancelled && cancelled())) return NO;
	if (_literalTerms) {
		// Finder-style substring matching anywhere in any enabled field.
		if (_literalTerms.count == 1) return [text localizedStandardContainsString:_literalTerms.firstObject];
		NSStringCompareOptions options = NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch | NSWidthInsensitiveSearch;
		// The earliest match leaves the most text for the remaining terms, avoiding wildcard backtracking.
		NSUInteger start = 0;
		for (NSString *term in _literalTerms) {
			NSRange match = [text rangeOfString:term options:options range:NSMakeRange(start, text.length - start) locale:NSLocale.currentLocale];
			if (match.location == NSNotFound) return NO;
			start = NSMaxRange(match);
		}
		return YES;
	}
	NSRange range = NSMakeRange(0, text.length);
	if (!cancelled) return [_expression firstMatchInString:text options:0 range:range] != nil;

	__block BOOL matched = NO;
	[_expression enumerateMatchesInString:text options:NSMatchingReportProgress range:range
								 usingBlock:^(NSTextCheckingResult *result, __unused NSMatchingFlags flags, BOOL *stop) {
		if (cancelled()) *stop = YES;
		else if (result) matched = *stop = YES;
	}];
	return matched;
}

- (BOOL)matchesPath:(NSString *)path resolvedPath:(NSString *)resolvedPath
		   rootPath:(NSString *)rootPath enabledFields:(DYImageSearchFields)enabledFields
	   catalogueFields:(NSDictionary<NSString *, NSString *> *)catalogueFields
	   videoReceipt:(DYVideoReceipt *)videoReceipt cancelled:(BOOL (^)(void))cancelled {
	NSMutableArray<NSString *> *fields = [NSMutableArray array];
	if (enabledFields & DYImageSearchFieldImageName) {
		[fields addObject:path.lastPathComponent];
		if (![path isEqualToString:resolvedPath]) [fields addObject:resolvedPath.lastPathComponent];
	}
	if (enabledFields & DYImageSearchFieldFolder) {
		// Include the current folder and any intermediate subfolders, never ancestors above it.
		NSString *folder = path.stringByStandardizingPath.stringByDeletingLastPathComponent;
		NSString *root = rootPath.length ? rootPath.stringByStandardizingPath : folder;
		NSString *prefix = [root hasSuffix:@"/"] ? root : [root stringByAppendingString:@"/"];
		if (root.length > 1) [fields addObject:root.lastPathComponent];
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
	if ((enabledFields & DYImageSearchFieldVideoTitle) && videoReceipt.title.length) {
		// Pasted titles can include parentheses or brackets that also form a valid regular expression.
		if (_literalQuery && [videoReceipt.title localizedStandardContainsString:_literalQuery]) return !cancelled || !cancelled();
		[fields addObject:videoReceipt.title];
	}
	if (enabledFields & DYImageSearchFieldVideoURL) {
		AppendSourceURL(fields, videoReceipt.pageURL);
		if (![videoReceipt.videoURL isEqual:videoReceipt.pageURL]) AppendSourceURL(fields, videoReceipt.videoURL);
	}
	if (enabledFields & DYImageSearchFieldMagpieURL) {
		NSURL *source = DYMagpieLinksForFile(path)[@"page"];
		if (!source && ![path isEqualToString:resolvedPath]) source = DYMagpieLinksForFile(resolvedPath)[@"page"];
		AppendSourceURL(fields, source);
	}
	NSString *text = [fields componentsJoinedByString:@"\n"];
	if (_literalTerms && [self matchesText:text cancelled:cancelled]) return YES;
	if ((enabledFields & DYImageSearchFieldMetadata) && (!cancelled || !cancelled())) {
		NSString *metadata = MetadataSearchText(resolvedPath);
		if (metadata.length) {
			text = text.length ? [NSString stringWithFormat:@"%@\n%@", text, metadata] : metadata;
			return [self matchesText:text cancelled:cancelled];
		}
	}
	return !_literalTerms && [self matchesText:text cancelled:cancelled];
}

@end
