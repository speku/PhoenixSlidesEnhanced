@import Foundation;

NS_ASSUME_NONNULL_BEGIN

// Magpie stores the page URL in the downloaded filename. The result contains
// "page" and, when distinct, the URL of its origin under "website".
NSDictionary<NSString *, NSURL *> * _Nullable DYMagpieLinksForFile(NSString *path);

NS_ASSUME_NONNULL_END
