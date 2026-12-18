@import Foundation;

NS_ASSUME_NONNULL_BEGIN

// Reads only local download history. A folder may contain several different videos.
NSDictionary<NSString *, NSURL *> * _Nullable DYVideoSourceLinks(NSString *path, BOOL isFolder);

// Explicit store path for isolated clients and migration compatibility tests.
NSDictionary<NSString *, NSURL *> * _Nullable DYVideoSourceLinksInDatabase(NSString *path, BOOL isFolder, NSString *database);

NS_ASSUME_NONNULL_END
