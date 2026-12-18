@import Foundation;

NS_ASSUME_NONNULL_BEGIN

@class DYVideoReceipt;

typedef NS_OPTIONS(NSUInteger, DYImageSearchFields) {
	DYImageSearchFieldRedditUser = 1 << 0,
	DYImageSearchFieldSubreddit = 1 << 1,
	DYImageSearchFieldRedditTitle = 1 << 2,
	DYImageSearchFieldRedditOther = 1 << 3,
	DYImageSearchFieldFolder = 1 << 4,
	DYImageSearchFieldImageName = 1 << 5,
	DYImageSearchFieldMetadata = 1 << 6,
	DYImageSearchFieldVideoTitle = 1 << 7,
	DYImageSearchFieldVideoURL = 1 << 8,
	DYImageSearchFieldMagpieURL = 1 << 9,
	DYImageSearchFieldVideo = DYImageSearchFieldVideoTitle | DYImageSearchFieldVideoURL,
	DYImageSearchFieldReddit = DYImageSearchFieldRedditUser | DYImageSearchFieldSubreddit |
		DYImageSearchFieldRedditTitle | DYImageSearchFieldRedditOther,
	DYImageSearchFieldAll = DYImageSearchFieldReddit | DYImageSearchFieldFolder |
		DYImageSearchFieldImageName | DYImageSearchFieldMetadata | DYImageSearchFieldVideo | DYImageSearchFieldMagpieURL,
};

@interface DYImageSearchQuery : NSObject

// An empty search returns nil without an error. Whitespace between terms matches any characters.
- (nullable instancetype)initWithString:(NSString *)query error:(NSError * _Nullable * _Nullable)error NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

// Call on a worker. Pass rootPath only when including subfolders.
- (BOOL)matchesPath:(NSString *)path resolvedPath:(NSString *)resolvedPath
		   rootPath:(NSString * _Nullable)rootPath enabledFields:(DYImageSearchFields)enabledFields
	   catalogueFields:(NSDictionary<NSString *, NSString *> * _Nullable)catalogueFields
	   videoReceipt:(DYVideoReceipt * _Nullable)videoReceipt
		  cancelled:(BOOL (^ _Nullable)(void))cancelled;

@end

NS_ASSUME_NONNULL_END
