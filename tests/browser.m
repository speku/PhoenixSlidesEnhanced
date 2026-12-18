#import "DYImageSearch.h"
#import "DYMagpieLinks.h"
#import "DYRedditCatalogue.h"
#import "DYVideoReceipts.h"
#include <assert.h>

static BOOL MatchesReceipt(NSString *term, NSString *path, NSString *root, DYImageSearchFields fields, DYVideoReceipt *receipt) {
	DYImageSearchQuery *query = [[DYImageSearchQuery alloc] initWithString:term error:NULL];
	return [query matchesPath:path resolvedPath:path rootPath:root enabledFields:fields
		catalogueFields:@{@"redditTitle": @"My WinterSunset Album"} videoReceipt:receipt cancelled:nil];
}

static BOOL Matches(NSString *term, NSString *path, NSString *root, DYImageSearchFields fields) {
	return MatchesReceipt(term, path, root, fields, nil);
}

int main(int argc, char **argv) {
	@autoreleasepool {
		NSString *root = @(argv[1]);
		NSString *image = [root stringByAppendingPathComponent:@"SummerHoliday/Photos/BeforeCaféAfter.png"];
		assert(Matches(@"  cAfE  ", image, nil, DYImageSearchFieldImageName));
		assert(Matches(@"HoLi", image, root, DYImageSearchFieldFolder));
		assert(Matches(@"hOt", image, nil, DYImageSearchFieldFolder));
		assert(!Matches(@"holiday", image, nil, DYImageSearchFieldFolder));
		assert(!Matches(@"holiday", image, root, DYImageSearchFieldImageName));
		assert(Matches(@"XELWID", image, root, DYImageSearchFieldMetadata));
		assert(Matches(@"TeRsUn", image, nil, DYImageSearchFieldRedditTitle));
		assert(Matches(@"bef  fE aft", image, nil, DYImageSearchFieldImageName));
		assert(!Matches(@"aft bef", image, nil, DYImageSearchFieldImageName));
		assert(Matches(@"^before.*\\.png$", image, nil, DYImageSearchFieldImageName));
		NSError *error = nil;
		assert(![[DYImageSearchQuery alloc] initWithString:@"[" error:&error] && error);

		NSString *site = @"https://example.org/";
		NSString *page = @"https://example.org/results?q=abc#video";
		NSString *watch = @"https://example.org/watch?id=123";
		NSString *base = @"example.org-results--0123456789ab";
		NSString *folder = [root stringByAppendingPathComponent:base];
		NSString *file = [folder stringByAppendingPathComponent:[base stringByAppendingString:@"--clip--abcdef0123.mkv"]];
		NSString *store = [root stringByAppendingPathComponent:@"receipts.sqlite3"];
		NSDictionary<NSString *, NSURL *> *links = DYVideoSourceLinksInDatabase(file, NO, store);
		assert([links[@"page"].absoluteString isEqualToString:page]);
		assert([links[@"website"].absoluteString isEqualToString:site]);
		assert([links[@"video"].absoluteString isEqualToString:watch]);
		assert([DYVideoSourceLinksInDatabase(folder, YES, store) isEqual:links]);
		NSString *copy = [root stringByAppendingPathComponent:[file.stringByDeletingPathExtension.lastPathComponent stringByAppendingString:@" (2).mkv"]];
		assert([DYVideoSourceLinksInDatabase(copy, NO, store) isEqual:links]);
		assert(!DYVideoSourceLinksInDatabase([root stringByAppendingPathComponent:@"unrelated.mkv"], NO, store));
		assert(!DYVideoSourceLinksInDatabase([root stringByAppendingPathComponent:@"changed.mkv"], NO, store));
		assert(!DYVideoSourceLinksInDatabase([root stringByAppendingPathComponent:@"unsafe.mkv"], NO, store));
		assert(!DYVideoSourceLinksInDatabase([root stringByAppendingPathComponent:@"ambiguous.mkv"], NO, store));
		NSString *legacy = [root stringByAppendingPathComponent:@"legacy.mp4"];
		NSArray *paths = @[file, copy, legacy, [root stringByAppendingPathComponent:@"unrelated.mkv"],
			[root stringByAppendingPathComponent:@"unsafe.mkv"], [root stringByAppendingPathComponent:@"changed.mkv"],
			[root stringByAppendingPathComponent:@"ambiguous.mkv"]];
		NSDictionary<NSString *, DYVideoReceipt *> *index = DYVideoReceiptSearchIndex(paths, store, nil);
		assert(index.count == 3);
		assert(!DYVideoReceiptSearchIndex(paths, store, ^BOOL{ return YES; }).count);
		assert(!DYVideoReceiptSearchIndex(paths, [root stringByAppendingPathComponent:@"absent.sqlite3"], nil).count);
		assert([index[file].title isEqualToString:@"Midnight Café (Live) [HD]"]);
		assert(MatchesReceipt(@"night cafe", copy, root, DYImageSearchFieldVideoTitle, index[copy]));
		assert(MatchesReceipt(@"Midnight Café (Live) [HD]", file, root, DYImageSearchFieldAll, index[file]));
		assert(MatchesReceipt(@"^mid.*live", file, root, DYImageSearchFieldVideoTitle, index[file]));
		assert(!MatchesReceipt(@"midnight", file, root, DYImageSearchFieldVideoURL, index[file]));
		assert(!MatchesReceipt(@"watch", file, root, DYImageSearchFieldVideoTitle, index[file]));
		assert(MatchesReceipt(page, file, root, DYImageSearchFieldVideoURL, index[file]));
		assert(MatchesReceipt(watch, file, root, DYImageSearchFieldVideoURL, index[file]));
		assert(MatchesReceipt(@"WaTch?id=123", file, root, DYImageSearchFieldAll, index[file]));
		assert(!MatchesReceipt(watch, file, root, DYImageSearchFieldMagpieURL, index[file]));
		assert(MatchesReceipt(@"night results", file, root, DYImageSearchFieldVideo, index[file]));
		assert(MatchesReceipt(@"old album", legacy, root, DYImageSearchFieldVideoURL, index[legacy]));
		assert(!MatchesReceipt(@"private-stream", legacy, root, DYImageSearchFieldVideoURL, index[legacy]));
		assert(!index[legacy].title);

		NSString *magpie = @"s~example.org_2Fresults_3Fq_3Dabc_23video~one.jpg";
		assert(Matches(page, magpie, nil, DYImageSearchFieldMagpieURL));
		assert(!Matches(page, magpie, nil, DYImageSearchFieldImageName));
		assert(!Matches(page, magpie, nil, DYImageSearchFieldVideoURL));
		assert(Matches(@"results?q=abc", magpie, nil, DYImageSearchFieldAll));
		assert(!Matches(@"example.org", @"sz~bad~one.jpg", nil, DYImageSearchFieldMagpieURL));
		NSString *packed = [NSString stringWithContentsOfFile:[root stringByAppendingPathComponent:@"compressed.txt"]
			encoding:NSUTF8StringEncoding error:NULL];
		assert(Matches(@"https://photos.example.net/travel%20diary?tag=a+b#last", packed, nil, DYImageSearchFieldMagpieURL));
		assert(Matches(@"TRAVEL diary", packed, nil, DYImageSearchFieldMagpieURL));
		assert(!DYSourceLinksForURLString(@"https://user:pass@example.org/"));
		assert(!DYSourceLinksForURLString(@"javascript:alert(1)"));
		assert([DYWebsiteForFolder(@"/photos/example.org").absoluteString isEqualToString:site]);
		assert(!DYWebsiteForFolder(@"/photos/ordinary"));
		assert(!DYWebsiteForFolder(@"/photos/user_40example.org"));
		assert([DYMagpieLinksForFile(@"s~example.org_2Fresults_3Fq_3Dabc_23video~one.jpg")[@"page"].absoluteString isEqualToString:page]);
		for (NSString *name in @[@"r_TestSub", @"r-TestSub", @"r/TestSub", @"reddit.com-r-TestSub", @"catalogue"]) {
			NSURL *url = DYSubredditForFolder([root stringByAppendingPathComponent:name]);
			assert([url.absoluteString isEqualToString:@"https://www.reddit.com/r/TestSub/"]);
		}
		assert(!DYSubredditForFolder([root stringByAppendingPathComponent:@"Ordinary"]));
		assert(!DYSubredditForPage([NSURL URLWithString:@"https://notreddit.com/r/abc/"]));
		assert(DYSubredditForPage([NSURL URLWithString:@"https://old.reddit.com/r/abc/comments/xyz/"]));
		puts("Verified browser search, download receipts, folder links and URL validation");
	}
	return 0;
}
