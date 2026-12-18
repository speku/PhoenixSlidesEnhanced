@import Foundation;

NS_ASSUME_NONNULL_BEGIN

extern NSString * const DYRedditCatalogueFilename;

// Reads each containing directory once. Call off the main thread.
// Matches map paths to redditUser, subreddit, redditTitle, and redditOther strings.
NSDictionary<NSString *, NSDictionary<NSString *, NSString *> *> *DYRedditCatalogueFieldSearchIndex(NSArray<NSString *> *paths,
	BOOL (^ _Nullable shouldCancel)(void));

// Looks up the saved basename and Raccoon filename metadata. Links use fixed Reddit HTTPS URLs.
NSDictionary<NSString *, NSURL *> * _Nullable DYRedditCatalogueLinksForFile(NSString *path);

NSURL * _Nullable DYSubredditForFolder(NSString *directory);

NSURL * _Nullable DYSubredditForPage(NSURL * _Nullable page);

NS_ASSUME_NONNULL_END
