@import Foundation;

NS_ASSUME_NONNULL_BEGIN

NSArray<NSString *> *DYImageSearchTerms(NSString *query);

// Match every term against names, catalogue data, or the primary image's embedded metadata.
// Call on a worker. Pass rootPath only when including subfolders.
BOOL DYImageSearchMatches(NSArray<NSString *> *terms, NSString *path, NSString *resolvedPath,
						  NSString * _Nullable rootPath, NSArray<NSString *> * _Nullable catalogueTexts);

NS_ASSUME_NONNULL_END
