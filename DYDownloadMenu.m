#import "DYDownloadMenu.h"
#import "DYMagpieLinks.h"
#import "DYRedditCatalogue.h"
#import "DYVideoReceipts.h"

@implementation DYDownloadMenu

+ (void)openDownloadSourceLink:(NSMenuItem *)sender {
	[NSWorkspace.sharedWorkspace openURL:sender.representedObject];
}

+ (void)addURL:(NSURL *)url title:(NSString *)title toMenu:(NSMenu *)menu {
	if (!url) return;
	for (NSMenuItem *item in menu.itemArray) {
		if (item.action == @selector(openDownloadSourceLink:) && [url isEqual:item.representedObject]) return;
	}
	NSMenuItem *last = menu.itemArray.lastObject;
	if (last && !last.separatorItem && last.action != @selector(openDownloadSourceLink:))
		[menu addItem:NSMenuItem.separatorItem];
	NSMenuItem *item = [menu addItemWithTitle:title action:@selector(openDownloadSourceLink:) keyEquivalent:@""];
	item.target = self;
	item.representedObject = url;
}

+ (void)addVideoLinks:(NSDictionary<NSString *, NSURL *> *)links toMenu:(NSMenu *)menu {
	[self addURL:links[@"video"] title:NSLocalizedString(@"Open Video Page", @"Video Downloader context menu") toMenu:menu];
	[self addURL:links[@"page"] title:NSLocalizedString(@"Open Video Source Page", @"Video Downloader context menu") toMenu:menu];
	[self addURL:links[@"website"] title:NSLocalizedString(@"Open Video Source Website", @"Video Downloader context menu") toMenu:menu];
}

+ (void)addItemsToMenu:(NSMenu *)menu forFolder:(NSString *)folder {
	NSURL *subreddit = DYSubredditForFolder(folder);
	if (subreddit) {
		[self addURL:subreddit title:NSLocalizedString(@"Open Subreddit", @"Thumbnail context menu") toMenu:menu];
		return;
	}
	NSDictionary *video = DYVideoSourceLinks(folder, YES);
	if (video.count) {
		[self addVideoLinks:video toMenu:menu];
		[self addURL:DYSubredditForPage(video[@"page"]) title:NSLocalizedString(@"Open Subreddit", @"Thumbnail context menu") toMenu:menu];
	} else {
		[self addURL:DYWebsiteForFolder(folder) title:NSLocalizedString(@"Open Source Website", @"Website folder context menu") toMenu:menu];
	}
}

+ (void)addItemsToMenu:(NSMenu *)menu forFile:(NSString *)filename videoPath:(NSString *)resolvedVideoPath {
	if (resolvedVideoPath) {
		NSURL *file = [NSURL fileURLWithPath:resolvedVideoPath isDirectory:NO];
		[self addURL:file title:NSLocalizedString(@"Open in Default Video Player", @"Thumbnail context menu") toMenu:menu];
	}
	NSDictionary *video = resolvedVideoPath ? DYVideoSourceLinks(resolvedVideoPath, NO) : nil;
	NSDictionary *reddit = DYRedditCatalogueLinksForFile(filename);
	[self addURL:reddit[@"post"] title:NSLocalizedString(@"Open Reddit Post", @"Thumbnail context menu") toMenu:menu];
	[self addURL:reddit[@"subreddit"] ?: DYSubredditForPage(video[@"page"]) title:NSLocalizedString(@"Open Subreddit", @"Thumbnail context menu") toMenu:menu];
	NSDictionary *magpie = DYMagpieLinksForFile(filename);
	[self addURL:magpie[@"page"] title:NSLocalizedString(@"Open Magpie Source Page", @"Thumbnail context menu") toMenu:menu];
	[self addURL:magpie[@"website"] title:NSLocalizedString(@"Open Magpie Source Website", @"Thumbnail context menu") toMenu:menu];
	if (video) [self addVideoLinks:video toMenu:menu];
}

@end
