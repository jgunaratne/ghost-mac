#import <UIKit/UIKit.h>

/// XCTest won't start until the helper is in the background, and presses Home once to get there.
/// When GhostMac has just opened the helper, that press lands during the app-switching animation
/// and is lost, so keep stepping aside until it works.
/// Only suspend while the app is active so system prompts (like a passcode sheet) can finish.
@interface BackgroundStarter : NSObject
@end

@implementation BackgroundStarter

static BOOL enteredBackground;
static NSUInteger activeGeneration;

+ (void)load {
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserver:self selector:@selector(didBecomeActive) name:UIApplicationDidBecomeActiveNotification object:nil];
    [center addObserver:self selector:@selector(willResignActive) name:UIApplicationWillResignActiveNotification object:nil];
    [center addObserver:self selector:@selector(didEnterBackground) name:UIApplicationDidEnterBackgroundNotification object:nil];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!enteredBackground && UIApplication.sharedApplication.applicationState == UIApplicationStateActive) {
            [self didBecomeActive];
        }
    });
}

+ (void)didBecomeActive {
    if (enteredBackground) {
        return;
    }
    NSUInteger generation = ++activeGeneration;
    [self stepAsideAfter:1.5 attempts:15 generation:generation];
}

+ (void)willResignActive {
    activeGeneration++;
}

+ (void)didEnterBackground {
    enteredBackground = YES;
    activeGeneration++;
}

+ (void)stepAsideAfter:(NSTimeInterval)delay attempts:(NSInteger)attempts generation:(NSUInteger)generation {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIApplication *app = UIApplication.sharedApplication;
        NSLog(@"GhostMac helper: starting, background=%d state=%ld", enteredBackground, (long)app.applicationState);
        if (enteredBackground || attempts == 0 || generation != activeGeneration || app.applicationState != UIApplicationStateActive) {
            return;
        }
        SEL suspend = NSSelectorFromString(@"suspend");
        if ([app respondsToSelector:suspend]) {
            ((void (*)(id, SEL))[app methodForSelector:suspend])(app, suspend);
        }
        [self stepAsideAfter:1.0 attempts:attempts - 1 generation:generation];
    });
}

@end
