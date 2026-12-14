@import Foundation;

NS_ASSUME_NONNULL_BEGIN

typedef NS_OPTIONS(NSUInteger, DYImageSearchFields) {
	DYImageSearchFieldRedditUser = 1 << 0,
	DYImageSearchFieldSubreddit = 1 << 1,
	DYImageSearchFieldRedditTitle = 1 << 2,
	DYImageSearchFieldRedditOther = 1 << 3,
	DYImageSearchFieldFolder = 1 << 4,
	DYImageSearchFieldImageName = 1 << 5,
	DYImageSearchFieldMetadata = 1 << 6,
	DYImageSearchFieldReddit = DYImageSearchFieldRedditUser | DYImageSearchFieldSubreddit |
		DYImageSearchFieldRedditTitle | DYImageSearchFieldRedditOther,
	DYImageSearchFieldAll = DYImageSearchFieldReddit | DYImageSearchFieldFolder |
		DYImageSearchFieldImageName | DYImageSearchFieldMetadata,
};

NSArray<NSString *> *DYImageSearchTerms(NSString *query);

// Match every term against names, catalogue data, or the primary image's embedded metadata.
// Call on a worker. Pass rootPath only when including subfolders.
BOOL DYImageSearchMatches(NSArray<NSString *> *terms, NSString *path, NSString *resolvedPath,
						  NSString * _Nullable rootPath, DYImageSearchFields enabledFields,
						  NSDictionary<NSString *, NSString *> * _Nullable catalogueFields);

NS_ASSUME_NONNULL_END
