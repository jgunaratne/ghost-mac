#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Sends touches and typing to whatever is on screen. XCTest's public calls need a known app and
/// wait for it to go idle; these are the underlying events, addressed by screen position.
@interface TouchSynthesizer : NSObject
+ (BOOL)touchFrom:(CGPoint)start
               to:(CGPoint)end
             hold:(NSTimeInterval)hold
             move:(NSTimeInterval)move
             taps:(NSInteger)taps
      orientation:(UIInterfaceOrientation)orientation
            error:(NSError **)error;
+ (BOOL)typeText:(NSString *)text error:(NSError **)error;
@end

NS_ASSUME_NONNULL_END
