@import Foundation;

NS_ASSUME_NONNULL_BEGIN

@interface DYVideoReceipt : NSObject
@property (nonatomic, readonly, nullable) NSString *title;
@property (nonatomic, readonly, nullable) NSURL *pageURL;
@property (nonatomic, readonly, nullable) NSURL *videoURL;
@end

// Read the available tables once per search, keeping only receipts for these resolved video paths.
// A nil database uses Video Downloader's local history.
NSDictionary<NSString *, DYVideoReceipt *> *DYVideoReceiptSearchIndex(NSArray<NSString *> *paths,
	NSString * _Nullable database, BOOL (^ _Nullable cancelled)(void));

// Reads only local download history. A folder may contain several different videos.
NSDictionary<NSString *, NSURL *> * _Nullable DYVideoSourceLinks(NSString *path, BOOL isFolder);

// Explicit store path for isolated clients and migration compatibility tests.
NSDictionary<NSString *, NSURL *> * _Nullable DYVideoSourceLinksInDatabase(NSString *path, BOOL isFolder, NSString *database);

NS_ASSUME_NONNULL_END
