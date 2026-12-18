@import Foundation;

NS_ASSUME_NONNULL_BEGIN

// Magpie stores the page URL in the downloaded filename. The result contains
// "page" and, when distinct, the URL of its origin under "website".
NSDictionary<NSString *, NSURL *> * _Nullable DYMagpieLinksForFile(NSString *path);

// Shared URL validation for saved download pages. Only HTTP(S) without credentials.
NSDictionary<NSString *, NSURL *> * _Nullable DYSourceLinksForURLString(NSString * _Nullable string);
NSURL * _Nullable DYWebsiteForFolder(NSString *path);

NS_ASSUME_NONNULL_END
