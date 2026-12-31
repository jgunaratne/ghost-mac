#import "TouchSynthesizer.h"

@protocol GMEventPath
- (id)initForTouchAtPoint:(CGPoint)point offset:(double)offset;
- (id)initForTextInput;
- (void)moveToPoint:(CGPoint)point atOffset:(double)offset;
- (void)liftUpAtOffset:(double)offset;
- (void)typeText:(NSString *)text atOffset:(double)offset typingSpeed:(NSUInteger)speed shouldRedact:(BOOL)redact;
@end

@protocol GMEventRecord
- (id)initWithName:(NSString *)name interfaceOrientation:(UIInterfaceOrientation)orientation;
- (void)addPointerEventPath:(id)path;
- (BOOL)synthesizeWithError:(NSError **)error;
@end

@implementation TouchSynthesizer

+ (BOOL)send:(NSArray *)paths orientation:(UIInterfaceOrientation)orientation error:(NSError **)error {
    Class recordClass = NSClassFromString(@"XCSynthesizedEventRecord");
    if (!recordClass || paths.count == 0) {
        return [self fail:@"This version of iOS does not offer the touch events GhostMac needs." error:error];
    }
    @try {
        id<GMEventRecord> record = [(id<GMEventRecord>)[recordClass alloc] initWithName:@"GhostMac" interfaceOrientation:orientation];
        for (id path in paths) {
            [record addPointerEventPath:path];
        }
        return [record synthesizeWithError:error];
    } @catch (NSException *exception) {
        return [self fail:exception.reason ?: exception.name error:error];
    }
}

+ (BOOL)fail:(NSString *)message error:(NSError **)error {
    if (error) {
        *error = [NSError errorWithDomain:@"GhostMacPhoneAgent" code:1 userInfo:@{NSLocalizedDescriptionKey: message}];
    }
    return NO;
}

+ (BOOL)touchFrom:(CGPoint)start to:(CGPoint)end hold:(NSTimeInterval)hold move:(NSTimeInterval)move taps:(NSInteger)taps orientation:(UIInterfaceOrientation)orientation error:(NSError **)error {
    Class pathClass = NSClassFromString(@"XCPointerEventPath");
    NSMutableArray *paths = [NSMutableArray array];
    double offset = 0;
    for (NSInteger tap = 0; pathClass && tap < MAX(1, taps); tap++) {
        id<GMEventPath> path = [(id<GMEventPath>)[pathClass alloc] initForTouchAtPoint:start offset:offset];
        offset += hold;
        if (move > 0) {
            offset += move;
            [path moveToPoint:end atOffset:offset];
            offset += 0.05;
        }
        [path liftUpAtOffset:offset];
        offset += 0.1;
        [paths addObject:path];
    }
    return [self send:paths orientation:orientation error:error];
}

+ (BOOL)typeText:(NSString *)text error:(NSError **)error {
    Class pathClass = NSClassFromString(@"XCPointerEventPath");
    if (!pathClass) {
        return [self send:@[] orientation:UIInterfaceOrientationPortrait error:error];
    }
    id<GMEventPath> path = [(id<GMEventPath>)[pathClass alloc] initForTextInput];
    [path typeText:text atOffset:0 typingSpeed:40 shouldRedact:YES];
    return [self send:@[path] orientation:UIInterfaceOrientationPortrait error:error];
}

@end
