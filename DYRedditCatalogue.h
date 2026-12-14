@import Foundation;

NS_ASSUME_NONNULL_BEGIN

extern NSString * const DYRedditCatalogueFilename;

// Reads each containing directory once. Call off the main thread.
NSDictionary<NSString *, NSString *> *DYRedditCatalogueSearchIndex(NSArray<NSString *> *paths,
	BOOL (^ _Nullable shouldCancel)(void));

NS_ASSUME_NONNULL_END
