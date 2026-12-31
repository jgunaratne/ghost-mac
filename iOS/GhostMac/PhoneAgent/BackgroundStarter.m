#import <UIKit/UIKit.h>

/// XCTest won't start until the helper is in the background, and presses Home once to get there.
/// When GhostMac has just opened the helper, that press lands during the app-switching animation
/// and is lost, so keep stepping aside until it works.
@interface BackgroundStarter : NSObject
@end

@implementation BackgroundStarter

static BOOL enteredBackground;

+ (void)load {
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(didEnterBackground) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [self stepAsideAfter:1.0 attempts:15];
}

+ (void)didEnterBackground {
    enteredBackground = YES;
}

+ (void)stepAsideAfter:(NSTimeInterval)delay attempts:(NSInteger)attempts {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIApplication *app = UIApplication.sharedApplication;
        NSLog(@"GhostMac helper: starting, background=%d state=%ld", enteredBackground, (long)app.applicationState);
        SEL suspend = NSSelectorFromString(@"suspend");
        if (enteredBackground || attempts == 0) {
            return;
        }
        if ([app respondsToSelector:suspend]) {
            ((void (*)(id, SEL))[app methodForSelector:suspend])(app, suspend);
        }
        [self stepAsideAfter:1.0 attempts:attempts - 1];
    });
}

@end
