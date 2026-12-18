@import Cocoa;

NS_ASSUME_NONNULL_BEGIN

@interface DYDownloadMenu : NSObject
+ (void)addItemsToMenu:(NSMenu *)menu forFolder:(NSString *)folder;
+ (void)addItemsToMenu:(NSMenu *)menu forFile:(NSString *)filename videoPath:(nullable NSString *)resolvedVideoPath;
@end

NS_ASSUME_NONNULL_END
