// Objective-C host for the Zig application and its optional simulator checks.
// The application and all UIKit delegate classes live in Zig.
#import <UIKit/UIKit.h>
#import <QuartzCore/CAMetalLayer.h>
#import <stdbool.h>
#import <string.h>

extern int zgpui_start(bool verify);
static bool verifying;

void zgpui_status(const char *message) {
    if (!verifying) return;
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/zgpui.txt"];
    NSError *error = nil;
    NSString *text = [NSString stringWithUTF8String:message];
    if (![text writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:&error]) {
        NSLog(@"Cannot record simulator check %@", error);
        abort();
    }
}

// UIEvent and UITouch have no public constructors for synthetic contacts.
// Exercise the real UIView selectors with a test double implementing the
// public sample properties consumed by the GPUI touch adapter.
@interface ZGPUISample : NSObject
@property(nonatomic) CGPoint point;
@property(nonatomic) UITouchPhase phase;
@property(nonatomic) NSTimeInterval timestamp;
@end
@implementation ZGPUISample
- (CGPoint)locationInView:(UIView *)view { return self.point; }
- (CGFloat)force { return 0.5; }
- (CGFloat)maximumPossibleForce { return 1; }
@end

bool zgpui_probe(void *native, double x, double y, double scale) {
    if (!verifying || !NSThread.isMainThread) return false;
    UIView *view = (__bridge UIView *)native;
    UIWindow *window = view.window;
    UIViewController *root = window.rootViewController;
    CGPoint point = CGPointMake(x, y);
    if (!window.isKeyWindow || !window.windowScene || root.view != view ||
        root.preferredStatusBarStyle != UIStatusBarStyleLightContent ||
        !CGRectContainsPoint(view.bounds, point) || [view hitTest:point withEvent:nil] != view ||
        !view.isMultipleTouchEnabled || fabs(scale - window.screen.scale) > 0.001 ||
        ![view.layer isKindOfClass:CAMetalLayer.class]) return false;
    CAMetalLayer *layer = (CAMetalLayer *)view.layer;
    if (!layer.device || layer.drawableSize.width <= 0 || layer.drawableSize.height <= 0)
        return false;
    bool edge = false, scroll = false;
    for (UIGestureRecognizer *gesture in view.gestureRecognizers) {
        if ([gesture isKindOfClass:UIScreenEdgePanGestureRecognizer.class]) edge = true;
        else if ([gesture isKindOfClass:UIPanGestureRecognizer.class]) scroll = true;
    }
    if (!edge || !scroll) return false;
    id<UITextInput> input = nil;
    for (UIView *child in view.subviews) {
        if ([child conformsToProtocol:@protocol(UITextInput)]) input = (id<UITextInput>)child;
    }
    if (!input || input.hasText || input.selectedTextRange || input.markedTextRange ||
        !input.beginningOfDocument || !input.endOfDocument || !input.tokenizer) return false;
    zgpui_status("uikit");
    // Return from the CADisplayLink callback before delivering the sample.
    dispatch_async(dispatch_get_main_queue(), ^{
        ZGPUISample *sample = [ZGPUISample new];
        sample.timestamp = NSProcessInfo.processInfo.systemUptime;
        sample.point = point;
        sample.phase = UITouchPhaseBegan;
        NSSet *contacts = [NSSet setWithObject:sample];
        [view touchesBegan:contacts withEvent:nil];
        sample.phase = UITouchPhaseEnded;
        sample.timestamp = NSProcessInfo.processInfo.systemUptime;
        [view touchesEnded:contacts withEvent:nil];
    });
    return true;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        for (int i = 1; i < argc; i++)
            if (strcmp(argv[i], "--verify") == 0) verifying = true;
        zgpui_status("starting");
        return zgpui_start(verifying);
    }
}
