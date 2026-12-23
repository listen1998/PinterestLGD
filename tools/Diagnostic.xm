#import <UIKit/UIKit.h>
#import <objc/runtime.h>

static const void *PGBProbeDidDumpKey = &PGBProbeDidDumpKey;

static void PGBDumpBottomViews(UIView *view, UIWindow *window, NSUInteger depth, NSUInteger *count) {
    if (!view || *count >= 260) return;

    CGRect frame = [view convertRect:view.bounds toView:window];
    CGFloat windowHeight = CGRectGetHeight(window.bounds);
    CGFloat bottomStart = windowHeight * 0.62;
    BOOL intersectsBottom = CGRectGetMaxY(frame) >= bottomStart && CGRectGetMinY(frame) <= windowHeight;

    if (intersectsBottom) {
        NSString *indent = [@"  " stringByPaddingToLength:MIN(depth * 2, 40) withString:@" " startingAtIndex:0];
        NSLog(@"[PGB probe] %@%@ frame={{%.1f, %.1f}, {%.1f, %.1f}} hidden=%d alpha=%.2f userInteraction=%d",
              indent, NSStringFromClass(view.class), frame.origin.x, frame.origin.y,
              frame.size.width, frame.size.height, view.hidden, view.alpha, view.userInteractionEnabled);
        (*count)++;
    }

    for (UIView *child in view.subviews) {
        PGBDumpBottomViews(child, window, depth + 1, count);
    }
}

%hook UIWindow

- (void)layoutSubviews {
    %orig;

    if (objc_getAssociatedObject(self, PGBProbeDidDumpKey)) return;
    objc_setAssociatedObject(self, PGBProbeDidDumpKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    __weak UIWindow *weakWindow = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIWindow *window = weakWindow;
        if (!window) return;

        NSLog(@"[PGB probe] ===== Pinterest window snapshot start =====");
        NSLog(@"[PGB probe] window=%@ bounds={{%.1f, %.1f}, {%.1f, %.1f}} safeAreaBottom=%.1f root=%@",
              NSStringFromClass(window.class), window.bounds.origin.x, window.bounds.origin.y,
              window.bounds.size.width, window.bounds.size.height, window.safeAreaInsets.bottom,
              NSStringFromClass(window.rootViewController.class));

        NSUInteger count = 0;
        PGBDumpBottomViews(window, window, 0, &count);
        NSLog(@"[PGB probe] ===== snapshot end (%lu views) =====", (unsigned long)count);
    });
}

%end
