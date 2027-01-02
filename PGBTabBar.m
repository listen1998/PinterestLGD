// PGBTabBar — Pinterest liquid-glass bottom bar replacement. Version 1.1.0-beta.1.
//
// Route: replace Pinterest's custom bottom bar with a native UITabBar so the
// system provides the Liquid Glass surface, lens and drag selection. This
// step only does the skeleton, narrowly:
//   * locate the original bar as the common superview of the three
//     accessibility-identified tab buttons and hide that one container;
//   * install the native bar with drawn icons (Pinterest P logo, search,
//     profile; black unselected, Pinterest red selected) plus text labels
//     首页 / 搜索 / 我的, and no manual appearance override — the system
//     glass must not be masked;
//   * forward taps to the host controller's setSelectedIndex: and log the
//     host state before/after so the index mapping is verified on device;
//   * follow the host's isPINTabBarHidden and presented controllers;
//   * three-finger long-press toggles the tweak off and fully restores the
//     original bar (persisted), so a broken build can never strand the user;
//   * home reselection scrolls to top, or refreshes when already there;
//   * long-pressing Profile opens settings to switch between the standard
//     geometry and the legacy floating geometry (persisted);
//   * two-finger long-press opens a diagnostic report (in-memory log plus
//     bottom hierarchy) with a copy button — the log file itself sits in
//     the app sandbox and is not reachable from outside.
//
//   * scroll minimisation: swiping up cross-fades the full Liquid Glass bar
//     into two compact icon-only pills at the bottom-left (Home) and
//     bottom-right (Search) corners; swiping down or returning to top
//     restores the full bar without relayout jitter.
//
// Not yet (later steps): badge fidelity, original long-press forwarding.

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

static const void *PGBBarKey = &PGBBarKey;
static const void *PGBLeftBarKey = &PGBLeftBarKey;
static const void *PGBRightBarKey = &PGBRightBarKey;
static const void *PGBDelegateKey = &PGBDelegateKey;
static const void *PGBToggleTargetKey = &PGBToggleTargetKey;
static const void *PGBSyncScheduledKey = &PGBSyncScheduledKey;
static const void *PGBProfileLongPressKey = &PGBProfileLongPressKey;
static const void *PGBMinimizedKey = &PGBMinimizedKey;
static const void *PGBScrollLastYKey = &PGBScrollLastYKey;
static const void *PGBScrollAccumYKey = &PGBScrollAccumYKey;
static BOOL PGBMinimizeAnimating = NO;
static NSUInteger PGBMinimizeGeneration = 0;
static const NSInteger PGBBarTag = 0x504742; // "PGB"
static NSString *const PGBVersion = @"1.1.0-beta.1";
static NSString *const PGBEnabledDefaultsKey = @"PGBEnabled";
static NSString *const PGBBarStyleDefaultsKey = @"PGBBarStyle"; // 0 standard, 1 floating (legacy)
static NSString *const PGBScrollMinimizeDefaultsKey = @"PGBScrollMinimize";

static NSArray<NSString *> *PGBTabIdentifiers(void) {
    return @[@"tab-bar-button-home", @"tab-bar-button-search", @"tab-bar-button-profile"];
}

#pragma mark - Logging / settings

static NSMutableArray<NSString *> *PGBLogLines = nil;

static void PGBWriteLog(NSString *message) {
    NSLog(@"[PGBTabBar] %@", message);
    // Keep an in-memory copy: the log file lives in Pinterest's sandbox
    // Documents, which the user cannot reach from outside the app. The
    // diagnostic sheet (two-finger long-press) copies from this buffer.
    @synchronized ([NSObject class]) {
        if (!PGBLogLines) PGBLogLines = [NSMutableArray array];
        [PGBLogLines addObject:message];
        while (PGBLogLines.count > 300) [PGBLogLines removeObjectAtIndex:0];
    }
    NSURL *docs = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory
                                                       inDomains:NSUserDomainMask].firstObject;
    if (!docs) return;
    NSURL *url = [docs URLByAppendingPathComponent:@"PGBTabBar.log"];
    NSData *data = [[message stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:url.path];
    if (handle) {
        [handle seekToEndOfFile];
        [handle writeData:data];
        [handle closeFile];
    } else {
        [data writeToURL:url atomically:YES];
    }
}

static BOOL PGBIsEnabled(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if (![defaults objectForKey:PGBEnabledDefaultsKey]) return YES;
    return [defaults boolForKey:PGBEnabledDefaultsKey];
}

static void PGBSetEnabled(BOOL enabled) {
    [NSUserDefaults.standardUserDefaults setBool:enabled forKey:PGBEnabledDefaultsKey];
}

static NSInteger PGBBarStyle(void) {
    return [NSUserDefaults.standardUserDefaults integerForKey:PGBBarStyleDefaultsKey];
}

static void PGBSetBarStyle(NSInteger style) {
    [NSUserDefaults.standardUserDefaults setInteger:style forKey:PGBBarStyleDefaultsKey];
}

static BOOL PGBIsScrollMinimizeEnabled(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if (![defaults objectForKey:PGBScrollMinimizeDefaultsKey]) return YES;
    return [defaults boolForKey:PGBScrollMinimizeDefaultsKey];
}

static void PGBSetScrollMinimizeEnabled(BOOL enabled) {
    [NSUserDefaults.standardUserDefaults setBool:enabled forKey:PGBScrollMinimizeDefaultsKey];
}

#pragma mark - Host controller access (all dynamic, no private headers)

static id PGBCallObject(id target, NSString *selectorName) {
    if (!target) return nil;
    SEL selector = sel_registerName(selectorName.UTF8String);
    if (![target respondsToSelector:selector]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(target, selector);
}

// selectedTab is an enum (NSInteger), not an object: on the home tab it
// reads back as 0/nil, after switching it is 1/2 — formatting that as %@
// dereferences a wild pointer and crashes. Always read it as an integer.
static NSInteger PGBHostSelectedTab(id controller, BOOL *outFound) {
    SEL selector = sel_registerName("selectedTab");
    BOOL found = controller && [controller respondsToSelector:selector];
    if (outFound) *outFound = found;
    if (!found) return -1;
    return ((NSInteger (*)(id, SEL))objc_msgSend)(controller, selector);
}

static BOOL PGBCallBool(id target, NSString *selectorName, BOOL *outFound) {
    SEL selector = sel_registerName(selectorName.UTF8String);
    BOOL found = target && [target respondsToSelector:selector];
    if (outFound) *outFound = found;
    if (!found) return NO;
    return ((BOOL (*)(id, SEL))objc_msgSend)(target, selector);
}

static NSUInteger PGBHostSelectedIndex(id controller, BOOL *outFound) {
    SEL selector = sel_registerName("selectedIndex");
    BOOL found = controller && [controller respondsToSelector:selector];
    if (outFound) *outFound = found;
    if (!found) return NSNotFound;
    return ((NSUInteger (*)(id, SEL))objc_msgSend)(controller, selector);
}

static id PGBFindTabController(UIViewController *controller, NSMutableSet *visited) {
    if (!controller || [visited containsObject:controller]) return nil;
    [visited addObject:controller];

    id viaAccessor = PGBCallObject(controller, @"mainViewTabBarController");
    if (viaAccessor) return viaAccessor;

    NSString *className = NSStringFromClass(controller.class);
    if ([className isEqualToString:@"PINMainViewController"] ||
        [className isEqualToString:@"PINTabBarController"]) {
        return controller;
    }
    for (UIViewController *child in controller.childViewControllers) {
        id found = PGBFindTabController(child, visited);
        if (found) return found;
    }
    return nil;
}

#pragma mark - Original bar discovery

static void PGBCollectTabButtons(UIView *view, NSMutableDictionary<NSString *, UIView *> *found) {
    if (!view || view.tag == PGBBarTag) return;
    NSString *identifier = view.accessibilityIdentifier;
    if (identifier && [PGBTabIdentifiers() containsObject:identifier] && !found[identifier]) {
        found[identifier] = view;
    }
    for (UIView *child in view.subviews) {
        PGBCollectTabButtons(child, found);
    }
}

// The original container is the buttons' common superview. The previous
// depth-first search never rechecked an ancestor after collecting all three
// buttons, so it always returned nil and the original bar stayed visible
// underneath the native one (confirmed in scan.txt: container hidden=0).
static UIView *PGBCommonContainer(NSArray<UIView *> *buttons, UIWindow *window) {
    if (buttons.count == 0) return nil;
    UIView *candidate = buttons.firstObject.superview;
    while (candidate && candidate != window) {
        BOOL containsAll = YES;
        for (UIView *button in buttons) {
            if (![button isDescendantOfView:candidate]) { containsAll = NO; break; }
        }
        if (containsAll) {
            CGRect frame = [candidate convertRect:candidate.bounds toView:window];
            BOOL wideEnough = CGRectGetWidth(frame) > CGRectGetWidth(window.bounds) * 0.7;
            BOOL nearBottom = CGRectGetMinY(frame) > CGRectGetHeight(window.bounds) * 0.7;
            if (wideEnough && nearBottom) return candidate;
            return nil; // Common ancestor is not the bottom bar; hide nothing.
        }
        candidate = candidate.superview;
    }
    return nil;
}

#pragma mark - Drawn icons (Pinterest P, search, profile)

// Capturing the original buttons kept producing white squares (the buttons
// are opaque and the background removal did not take), and re-applying
// captured images made the platter relayout/shrink. Icons are now drawn
// once at a fixed size: Pinterest's P logo for home, a magnifier for
// search, a person for profile. Unselected is a template image tinted
// black (label colour, so it stays visible in dark mode); selected is
// Pinterest red.

static UIColor *PGBRedColor(void) {
    return [UIColor colorWithRed:0.902 green:0.0 blue:0.137 alpha:1.0]; // #E60023
}

// Minimal SVG path parser (M/L/C/S/Z, absolute and relative) — enough for
// the Pinterest logo path below, scaled from its 24x24 viewBox.
static UIBezierPath *PGBPathFromSVG(NSString *svg, CGFloat scale) {
    UIBezierPath *path = [UIBezierPath bezierPath];
    NSScanner *scanner = [NSScanner scannerWithString:svg];
    scanner.charactersToBeSkipped = [NSCharacterSet characterSetWithCharactersInString:@" ,"];
    CGPoint current = CGPointZero;
    CGPoint lastControl = CGPointZero;
    BOOL hasLastControl = NO;
    unichar command = 0;
    while (!scanner.isAtEnd) {
        NSString *letters = nil;
        if ([scanner scanCharactersFromSet:NSCharacterSet.letterCharacterSet intoString:&letters]) {
            command = [letters characterAtIndex:letters.length - 1];
            if (command == 'Z' || command == 'z') {
                [path closePath];
                hasLastControl = NO;
                continue;
            }
        }
        BOOL relative = (command >= 'a' && command <= 'z');
        unichar upper = relative ? (unichar)(command - 'a' + 'A') : command;
        double values[6] = {0};
        NSInteger needed = (upper == 'C') ? 6 : (upper == 'S' ? 4 : 2);
        BOOL ok = YES;
        for (NSInteger i = 0; i < needed; i++) {
            if (![scanner scanDouble:&values[i]]) { ok = NO; break; }
        }
        if (!ok) break;
        CGPoint (^point)(double, double) = ^CGPoint(double x, double y) {
            CGPoint pt = CGPointMake(x, y);
            if (relative) { pt.x += current.x; pt.y += current.y; }
            return pt;
        };
        CGPoint (^scaled)(CGPoint) = ^CGPoint(CGPoint pt) {
            return CGPointMake(pt.x * scale, pt.y * scale);
        };
        if (upper == 'M') {
            current = point(values[0], values[1]);
            [path moveToPoint:scaled(current)];
            command = relative ? 'l' : 'L';
            hasLastControl = NO;
        } else if (upper == 'L') {
            current = point(values[0], values[1]);
            [path addLineToPoint:scaled(current)];
            hasLastControl = NO;
        } else if (upper == 'C') {
            CGPoint c1 = point(values[0], values[1]);
            CGPoint c2 = point(values[2], values[3]);
            CGPoint end = point(values[4], values[5]);
            [path addCurveToPoint:scaled(end) controlPoint1:scaled(c1) controlPoint2:scaled(c2)];
            lastControl = c2;
            current = end;
            hasLastControl = YES;
        } else if (upper == 'S') {
            CGPoint c1 = hasLastControl
                ? CGPointMake(2 * current.x - lastControl.x, 2 * current.y - lastControl.y)
                : current;
            CGPoint c2 = point(values[0], values[1]);
            CGPoint end = point(values[2], values[3]);
            [path addCurveToPoint:scaled(end) controlPoint1:scaled(c1) controlPoint2:scaled(c2)];
            lastControl = c2;
            current = end;
            hasLastControl = YES;
        } else {
            break;
        }
    }
    return path;
}

static UIImage *PGBDrawIcon(NSUInteger index, UIColor *color) {
    CGFloat size = 28;
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.opaque = NO;
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(size, size) format:format];
    return [renderer imageWithActions:^(__unused UIGraphicsImageRendererContext *context) {
        [color setFill];
        [color setStroke];
        if (index == 0) {
            // Pinterest "P" logo.
            NSString *svg = @"M12.017 0C5.396 0 .029 5.367.029 11.987c0 5.079 3.158 9.417 7.618 11.162-.105-.949-.199-2.403.041-3.439.219-.937 1.406-5.957 1.406-5.957s-.359-.72-.359-1.781c0-1.663.967-2.911 2.168-2.911 1.024 0 1.518.769 1.518 1.688 0 1.029-.653 2.567-.992 3.992-.285 1.193.6 2.165 1.775 2.165 2.128 0 3.768-2.245 3.768-5.487 0-2.861-2.063-4.869-5.008-4.869-3.41 0-5.409 2.562-5.409 5.199 0 1.033.394 2.143.889 2.741.099.12.112.225.085.345-.09.375-.293 1.199-.334 1.363-.053.225-.172.271-.401.165-1.495-.69-2.433-2.878-2.433-4.646 0-3.776 2.748-7.252 7.92-7.252 4.158 0 7.392 2.967 7.392 6.923 0 4.135-2.607 7.462-6.233 7.462-1.214 0-2.354-.629-2.758-1.379l-.749 2.848c-.269 1.045-1.004 2.352-1.498 3.146 1.123.345 2.306.535 3.55.535 6.607 0 11.985-5.365 11.985-11.987C23.97 5.39 18.592.026 11.985.026L12.017 0z";
            [PGBPathFromSVG(svg, size / 24.0) fill];
        } else if (index == 1) {
            UIBezierPath *lens = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(4.5, 4.5, 15, 15)];
            lens.lineWidth = 2.6;
            [lens stroke];
            UIBezierPath *handle = [UIBezierPath bezierPath];
            [handle moveToPoint:CGPointMake(17.8, 17.8)];
            [handle addLineToPoint:CGPointMake(23.5, 23.5)];
            handle.lineWidth = 2.6;
            handle.lineCapStyle = kCGLineCapRound;
            [handle stroke];
        } else {
            UIBezierPath *head = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(9.5, 4, 9, 9)];
            head.lineWidth = 2.6;
            [head stroke];
            UIBezierPath *shoulders = [UIBezierPath bezierPath];
            [shoulders moveToPoint:CGPointMake(4.5, 24.5)];
            [shoulders addCurveToPoint:CGPointMake(23.5, 24.5)
                         controlPoint1:CGPointMake(6, 17.5)
                         controlPoint2:CGPointMake(22, 17.5)];
            shoulders.lineWidth = 2.6;
            shoulders.lineCapStyle = kCGLineCapRound;
            [shoulders stroke];
        }
    }];
}

#pragma mark - Native bar

static BOOL PGBIsBarMinimized(UIWindow *window) {
    if (!window) return NO;
    return [objc_getAssociatedObject(window, PGBMinimizedKey) boolValue];
}

static CGRect PGBBarFrame(UIWindow *window) {
    // Standard system geometry: a UITabBarController's bar is full-width,
    // 49pt + bottom safe area tall (83pt with a 34pt home-indicator area),
    // anchored to the very bottom; the system insets its floating glass
    // platter inside that frame. Insetting the frame ourselves (the old
    // 12pt sides / 10pt bottom) double-inset the platter and left it
    // sitting ~10pt too high: scan showed platter bottom 31pt above the
    // screen bottom instead of the standard ~21pt.
    if (PGBBarStyle() == 1) {
        // Legacy floating geometry (pre-standard): inset frame, platter
        // sits higher and narrower. Kept as a user-selectable style.
        CGFloat height = 78.0;
        return CGRectMake(12.0, CGRectGetHeight(window.bounds) - height - 10.0,
                          CGRectGetWidth(window.bounds) - 24.0, height);
    }
    CGFloat height = 49.0 + window.safeAreaInsets.bottom;
    return CGRectMake(0.0, CGRectGetHeight(window.bounds) - height,
                      CGRectGetWidth(window.bounds), height);
}

static CGRect PGBCornerBarFrame(UIWindow *window, BOOL isRight) {
    CGFloat winWidth = CGRectGetWidth(window.bounds);
    CGFloat winHeight = CGRectGetHeight(window.bounds);
    CGFloat size = 52.0;
    CGFloat sideMargin = 16.0;
    CGFloat bottomMargin = (PGBBarStyle() == 1)
        ? 16.0
        : MAX(window.safeAreaInsets.bottom - 13.0, 14.0);
    CGFloat x = isRight ? (winWidth - sideMargin - size) : sideMargin;
    CGFloat y = winHeight - bottomMargin - size;
    return CGRectMake(x, y, size, size);
}

static void PGBSetBarMinimized(UIWindow *window, BOOL minimized, BOOL animated);


#pragma mark - Home reselection (scroll to top, then refresh)

static void PGBCollectScrollViews(UIView *view, UIWindow *window,
                                  NSMutableArray<UIScrollView *> *out) {
    for (UIView *subview in view.subviews) {
        if (subview.hidden || subview.alpha < 0.01) continue;
        if (subview.tag == PGBBarTag) continue;
        if ([subview isKindOfClass:UIScrollView.class]) {
            UIScrollView *scrollView = (UIScrollView *)subview;
            CGRect frame = [scrollView convertRect:scrollView.bounds toView:window];
            BOOL tallEnough = frame.size.width > 200 && frame.size.height > 200;
            BOOL scrollable = scrollView.contentSize.height > scrollView.bounds.size.height + 10;
            if (tallEnough && scrollable && CGRectIntersectsRect(frame, window.bounds)) {
                [out addObject:scrollView];
            }
        }
        PGBCollectScrollViews(subview, window, out);
    }
}

static UIScrollView *PGBMainScrollView(UIWindow *window) {
    NSMutableArray<UIScrollView *> *candidates = [NSMutableArray array];
    PGBCollectScrollViews(window, window, candidates);
    UIScrollView *best = nil;
    CGFloat bestArea = 0;
    for (UIScrollView *scrollView in candidates) {
        CGRect frame = [scrollView convertRect:scrollView.bounds toView:window];
        CGRect visible = CGRectIntersection(frame, window.bounds);
        CGFloat area = visible.size.width * visible.size.height;
        if (area > bestArea) { bestArea = area; best = scrollView; }
    }
    return best;
}


// Activate Pinterest's own tab button so the host runs its original
// reselection behaviour (scroll to top, then refresh) instead of our
// approximation. The original container is hidden by us, so unhide the
// chain for the duration of the call (alpha 0, restored in the same
// runloop turn — nothing renders in between).
static BOOL PGBActivateOriginalTabButton(UIWindow *window, NSString *identifier) {
    NSMutableDictionary<NSString *, UIView *> *found = [NSMutableDictionary dictionary];
    PGBCollectTabButtons(window, found);
    UIView *button = found[identifier];
    if (!button) {
        PGBWriteLog([NSString stringWithFormat:@"original button %@ not found", identifier]);
        return NO;
    }
    NSMutableArray<UIView *> *hiddenChain = [NSMutableArray array];
    for (UIView *view = button; view && view != window; view = view.superview) {
        if (view.hidden) [hiddenChain addObject:view];
    }
    UIView *container = hiddenChain.lastObject;
    CGFloat savedAlpha = container ? container.alpha : 1;
    if (container) container.alpha = 0;
    for (UIView *view in hiddenChain) view.hidden = NO;

    BOOL activated = NO;
    // Direct mapping: the button is an AsyncDisplayKit node view; its tap
    // handling lives on the node (ASControlNode target-action), not the
    // view. Fire the node's TouchUpInside (1<<4) actions — that is
    // exactly what a real tap on Pinterest's button does.
    id node = nil;
    @try { node = [button valueForKey:@"asyncdisplaykit_node"]; } @catch (__unused id e) {}
    if (!node) { @try { node = [button valueForKey:@"node"]; } @catch (__unused id e) {} }
    SEL sendActions = sel_registerName("sendActionsForControlEvents:withEvent:");
    if (node && [node respondsToSelector:sendActions]) {
        NSMutableArray<NSString *> *targetDescriptions = [NSMutableArray array];
        SEL allTargets = sel_registerName("allTargets");
        if ([node respondsToSelector:allTargets]) {
            NSSet *targets = ((id (*)(id, SEL))objc_msgSend)(node, allTargets);
            for (id target in targets) {
                [targetDescriptions addObject:NSStringFromClass([target class])];
            }
        }
        PGBWriteLog([NSString stringWithFormat:
            @"activating original %@ node %@ targets=%@",
            identifier, NSStringFromClass([node class]),
            [targetDescriptions componentsJoinedByString:@", "]]);
        ((void (*)(id, SEL, NSUInteger, id))objc_msgSend)(node, sendActions, (NSUInteger)(1 << 4), nil);
        activated = YES;
    } else if ([button isKindOfClass:UIControl.class]) {
        [(UIControl *)button sendActionsForControlEvents:UIControlEventTouchUpInside];
        activated = YES;
        PGBWriteLog([NSString stringWithFormat:
            @"activated original %@ via UIControl (%@)", identifier,
            NSStringFromClass(button.class)]);
    } else {
        activated = [button accessibilityActivate];
        PGBWriteLog([NSString stringWithFormat:
            @"activated original %@ via accessibilityActivate=%d (%@, recognizers=%@)",
            identifier, activated, NSStringFromClass(button.class),
            [button.gestureRecognizers valueForKey:@"class"] ?: @[]]);
    }

    for (UIView *view in hiddenChain) view.hidden = YES;
    if (container) container.alpha = savedAlpha;
    return activated;
}

static void PGBHandleHomeReselection(UIWindow *window, id controller) {
    static NSTimeInterval lastHandled = 0;
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (now - lastHandled < 0.7) return; // drag selection re-fires
    lastHandled = now;

    // First choice: fire Pinterest's original home button node directly.
    if (window && PGBActivateOriginalTabButton(window, @"tab-bar-button-home")) {
        return;
    }
    UIScrollView *mainScrollView = window ? PGBMainScrollView(window) : nil;
    // pu_handleSecondTabTap is UIKit/PhotosUICore's reselection handler
    // (paired with pu_scrollToInitialPositionAnimated:). It needs the view
    // controller that owns the scroll view, not the tab host.
    UIViewController *feedController = nil;
    for (UIResponder *responder = mainScrollView; responder; responder = responder.nextResponder) {
        if ([responder isKindOfClass:UIViewController.class]) {
            feedController = (UIViewController *)responder;
            break;
        }
    }
    SEL secondTap = sel_registerName("pu_handleSecondTabTap");
    for (id target in @[feedController ?: [NSNull null], controller ?: [NSNull null]]) {
        if (target == [NSNull null] || ![target respondsToSelector:secondTap]) continue;
        BOOL handled = ((BOOL (*)(id, SEL))objc_msgSend)(target, secondTap);
        PGBWriteLog([NSString stringWithFormat:
            @"home reselected: pu_handleSecondTabTap on %@ -> %d",
            NSStringFromClass([target class]), handled]);
        if (handled) return;
    }
    UIScrollView *scrollView = window ? PGBMainScrollView(window) : nil;
    if (scrollView) {
        CGFloat top = -MAX(scrollView.adjustedContentInset.top,
                           scrollView.contentInset.top + scrollView.safeAreaInsets.top);
        if (scrollView.contentOffset.y > top + 2) {
            PGBWriteLog([NSString stringWithFormat:
                @"home reselected: scroll to top (offset %.0f -> %.0f, %@)",
                scrollView.contentOffset.y, top, NSStringFromClass(scrollView.class)]);
            [scrollView setContentOffset:CGPointMake(scrollView.contentOffset.x, top)
                                animated:YES];
            // The header inset expands as it reaches the top (110 -> 166
            // in logs); settle at the expanded top in the same gesture.
            __weak UIScrollView *weakScrollView = scrollView;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                UIScrollView *strong = weakScrollView;
                if (!strong) return;
                CGFloat expandedTop = -MAX(strong.adjustedContentInset.top,
                    strong.contentInset.top + strong.safeAreaInsets.top);
                if (strong.contentOffset.y > expandedTop + 2) {
                    [strong setContentOffset:CGPointMake(strong.contentOffset.x, expandedTop)
                                    animated:YES];
                }
            });
            return;
        }
        // Custom pull-to-refresh (AsyncDisplayKit apps rarely use
        // UIRefreshControl): find a Refresh-named subview and trigger it.
        {
            NSMutableArray<UIView *> *stack = [scrollView.subviews mutableCopy];
            while (stack.count) {
                UIView *view = stack.lastObject;
                [stack removeLastObject];
                if ([NSStringFromClass(view.class) containsString:@"Refresh"]) {
                    PGBWriteLog([NSString stringWithFormat:
                        @"home reselected at top: found refresh view %@", NSStringFromClass(view.class)]);
                    if ([view isKindOfClass:UIControl.class]) {
                        [(UIControl *)view sendActionsForControlEvents:UIControlEventValueChanged];
                        return;
                    }
                    SEL begin = sel_registerName("beginRefreshing");
                    if ([view respondsToSelector:begin]) {
                        ((void (*)(id, SEL))objc_msgSend)(view, begin);
                        return;
                    }
                }
                [stack addObjectsFromArray:view.subviews];
            }
        }
        if (scrollView.refreshControl) {
            PGBWriteLog(@"home reselected at top: refresh via UIRefreshControl");
            [scrollView.refreshControl beginRefreshing];
            [scrollView.refreshControl sendActionsForControlEvents:UIControlEventValueChanged];
            [scrollView setContentOffset:CGPointMake(scrollView.contentOffset.x, top - 60)
                                animated:YES];
            return;
        }
    }
    // Already at top (or no scroll view found): hand the reselection to
    // Pinterest itself, which is what its original home button does.
    PGBWriteLog(@"home reselected at top: forwarding setSelectedIndex:0 to host for refresh");
    SEL selector = sel_registerName("setSelectedIndex:");
    if (controller && [controller respondsToSelector:selector]) {
        ((void (*)(id, SEL, NSUInteger))objc_msgSend)(controller, selector, 0);
    }
}

static NSArray<NSString *> *PGBLocalizedTitles(void);

// Returns 0 (home), 1 (search), 2 (profile), or -1 (unknown).
static NSInteger PGBTabButtonRole(UIView *button) {
    if (!button) return -1;
    NSString *ident = button.accessibilityIdentifier;
    if (ident.length) {
        NSUInteger idx = [PGBTabIdentifiers() indexOfObject:ident];
        if (idx != NSNotFound) return (NSInteger)idx;
    }
    NSArray<NSString *> *titles = PGBLocalizedTitles();
    NSString *label = button.accessibilityLabel;
    if (label.length) {
        NSUInteger idx = [titles indexOfObject:label];
        if (idx != NSNotFound) return (NSInteger)idx;
    }
    NSMutableArray<UIView *> *stack = [button.subviews mutableCopy];
    while (stack.count) {
        UIView *sub = stack.lastObject;
        [stack removeLastObject];
        if ([sub isKindOfClass:UILabel.class]) {
            NSString *text = ((UILabel *)sub).text;
            if (text.length) {
                NSUInteger idx = [titles indexOfObject:text];
                if (idx != NSNotFound) return (NSInteger)idx;
            }
        }
        [stack addObjectsFromArray:sub.subviews];
    }
    return -1;
}

static NSArray<UIView *> *PGBCollectNativeTabButtons(UITabBar *bar) {
    NSMutableArray<UIView *> *tabButtons = [NSMutableArray array];
    if (!bar) return tabButtons;
    NSMutableArray<UIView *> *stack = [bar.subviews mutableCopy];
    while (stack.count) {
        UIView *view = stack.lastObject;
        [stack removeLastObject];
        if ([NSStringFromClass(view.class) containsString:@"TabButton"]) {
            [tabButtons addObject:view];
        }
        [stack addObjectsFromArray:view.subviews];
    }
    return tabButtons;
}

@interface PGBTabDelegate : NSObject <UITabBarDelegate, UIGestureRecognizerDelegate>
@property (nonatomic, weak) UIWindow *window;
@property (nonatomic, weak) id hostController;
@end

static void PGBSyncWindow(UIWindow *window, BOOL force);
static void PGBPresentSettings(UIWindow *window);

@implementation PGBTabDelegate

- (CGRect)profileItemFrameInWindow {
    UITabBar *bar = objc_getAssociatedObject(self.window, PGBBarKey);
    if (!bar || bar.hidden || bar.alpha < 0.5 || !bar.userInteractionEnabled ||
        !self.window || PGBIsBarMinimized(self.window) || PGBMinimizeAnimating) {
        return CGRectNull;
    }
    NSArray<UIView *> *allButtons = PGBCollectNativeTabButtons(bar);
    NSMutableArray<UIView *> *laidOut = [NSMutableArray array];
    CGRect profileRect = CGRectNull;
    CGRect searchRect = CGRectNull;
    for (UIView *view in allButtons) {
        CGRect f = [view convertRect:view.bounds toView:self.window];
        if (CGRectGetWidth(f) <= 10.0 || CGRectGetHeight(f) <= 10.0) continue;
        [laidOut addObject:view];
        NSInteger role = PGBTabButtonRole(view);
        if (role == 2) {
            profileRect = CGRectIsNull(profileRect) ? f : CGRectUnion(profileRect, f);
        } else if (role == 1) {
            searchRect = CGRectIsNull(searchRect) ? f : CGRectUnion(searchRect, f);
        }
    }

    if (CGRectIsNull(profileRect) && laidOut.count >= 3) {
        [laidOut sortUsingComparator:^NSComparisonResult(UIView *a, UIView *b) {
            CGFloat ax = CGRectGetMidX([a convertRect:a.bounds toView:self.window]);
            CGFloat bx = CGRectGetMidX([b convertRect:b.bounds toView:self.window]);
            return ax < bx ? NSOrderedAscending : (ax > bx ? NSOrderedDescending : NSOrderedSame);
        }];
        NSMutableArray<UIView *> *buckets = [NSMutableArray array];
        for (UIView *button in laidOut) {
            CGFloat midX = CGRectGetMidX([button convertRect:button.bounds toView:self.window]);
            BOOL duplicate = NO;
            for (UIView *kept in buckets) {
                CGFloat keptMidX = CGRectGetMidX([kept convertRect:kept.bounds toView:self.window]);
                if (fabs(keptMidX - midX) < 16.0) { duplicate = YES; break; }
            }
            if (!duplicate) [buckets addObject:button];
        }
        if (buckets.count >= 3) {
            CGRect firstRect = [buckets.firstObject convertRect:buckets.firstObject.bounds toView:self.window];
            CGRect candProfile = [buckets.lastObject convertRect:buckets.lastObject.bounds toView:self.window];
            if (CGRectGetMidX(candProfile) - CGRectGetMidX(firstRect) > 40.0) {
                profileRect = candProfile;
                searchRect = [buckets[buckets.count - 2] convertRect:buckets[buckets.count - 2].bounds toView:self.window];
            }
        }
    }
    if (CGRectIsNull(profileRect)) return CGRectNull;

    CGFloat minX = CGRectGetMinX(profileRect);
    if (!CGRectIsNull(searchRect)) {
        CGFloat splitX = (CGRectGetMidX(searchRect) + CGRectGetMidX(profileRect)) / 2.0;
        minX = MAX(minX, splitX);
    }
    CGFloat maxX = CGRectGetMaxX(profileRect) + 6.0;
    CGFloat width = maxX - minX;
    if (width <= 0) return CGRectNull;
    return CGRectMake(minX, CGRectGetMinY(profileRect) - 6.0,
                      width, CGRectGetHeight(profileRect) + 12.0);
}

// Check both attached button role and touch coordinates so Home and
// Search can never trigger settings.
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
       shouldReceiveTouch:(UITouch *)touch {
    if (!self.window || PGBIsBarMinimized(self.window) || PGBMinimizeAnimating) return NO;
    UITabBar *bar = objc_getAssociatedObject(self.window, PGBBarKey);
    if (!bar || bar.hidden || bar.alpha < 0.5 || !bar.userInteractionEnabled) return NO;

    CGPoint point = [touch locationInView:self.window];
    CGRect profileFrame = [self profileItemFrameInWindow];
    UIView *view = gestureRecognizer.view;
    if (view != self.window) {
        NSInteger role = PGBTabButtonRole(view);
        if (role == 0 || role == 1) return NO;
        if (role == 2) {
            if (!CGRectIsNull(profileFrame)) {
                return CGRectContainsPoint(profileFrame, point);
            }
            return YES;
        }
    }
    if (CGRectIsNull(profileFrame)) return NO;
    return CGRectContainsPoint(profileFrame, point);
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    return YES;
}

- (void)handleProfileLongPress:(UILongPressGestureRecognizer *)recognizer {
    if (recognizer.state != UIGestureRecognizerStateBegan) return;
    if (!self.window || PGBIsBarMinimized(self.window) || PGBMinimizeAnimating) return;

    UIView *view = recognizer.view;
    if (view != self.window) {
        NSInteger role = PGBTabButtonRole(view);
        if (role == 0 || role == 1) return;
        if (role != 2) {
            CGRect profileFrame = [self profileItemFrameInWindow];
            if (CGRectIsNull(profileFrame) ||
                !CGRectContainsPoint(profileFrame, [recognizer locationInView:self.window])) {
                return;
            }
        }
    } else {
        CGRect profileFrame = [self profileItemFrameInWindow];
        if (CGRectIsNull(profileFrame) ||
            !CGRectContainsPoint(profileFrame, [recognizer locationInView:self.window])) {
            return;
        }
    }

    static NSTimeInterval lastTriggered = 0;
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    if (now - lastTriggered < 0.5) return;
    lastTriggered = now;

    PGBWriteLog([NSString stringWithFormat:@"profile long-press: opening settings (view=%@)",
                 NSStringFromClass(view.class)]);
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
    PGBPresentSettings(self.window);
}

- (void)handleCornerButtonTap:(UIButton *)sender {
    NSUInteger index = (NSUInteger)sender.tag;
    NSString *identifier = index < PGBTabIdentifiers().count ? PGBTabIdentifiers()[index] : @"corner";
    [self selectTabIndex:index identifier:identifier];
}

- (void)tabBar:(UITabBar *)tabBar didSelectItem:(UITabBarItem *)item {
    NSUInteger index = item.accessibilityIdentifier
        ? [PGBTabIdentifiers() indexOfObject:item.accessibilityIdentifier]
        : NSNotFound;
    if (index == NSNotFound) index = [tabBar.items indexOfObject:item];
    if (index == NSNotFound) return;
    [self selectTabIndex:index identifier:item.accessibilityIdentifier];
}

- (void)selectTabIndex:(NSUInteger)index identifier:(NSString *)identifier {
    id controller = self.hostController;
    if (!controller && self.window.rootViewController) {
        controller = PGBFindTabController(self.window.rootViewController, [NSMutableSet set]);
        self.hostController = controller;
    }

    BOOL foundIndex = NO;
    NSUInteger before = PGBHostSelectedIndex(controller, &foundIndex);
    BOOL foundTab = NO;
    NSInteger tabBefore = PGBHostSelectedTab(controller, &foundTab);
    PGBWriteLog([NSString stringWithFormat:
        @"tap %@ index=%lu reselected=%d host=%@ selectedIndexBefore=%@ selectedTabBefore=%@",
        identifier, (unsigned long)index,
        (foundIndex && before == index),
        controller ? NSStringFromClass([controller class]) : @"nil",
        foundIndex ? @(before) : @"unknown",
        foundTab ? @(tabBefore) : @"unknown"]);

    if (foundIndex && before == index) {
        if (index == 0) {
            // Home reselection: scroll to top, or refresh when already
            // there. (This was missing — reselection used to be skipped.)
            PGBHandleHomeReselection(self.window, controller);
        } else {
            if (self.window && PGBIsBarMinimized(self.window)) {
                PGBSetBarMinimized(self.window, NO, YES);
            }
            PGBWriteLog(@"tap skipped: host already on this index");
        }
        return;
    }

    if (self.window && PGBIsBarMinimized(self.window)) {
        PGBSetBarMinimized(self.window, NO, YES);
    }

    SEL selector = sel_registerName("setSelectedIndex:");
    if (controller && [controller respondsToSelector:selector]) {
        ((void (*)(id, SEL, NSUInteger))objc_msgSend)(controller, selector, index);
    } else {
        PGBWriteLog(@"forward failed: host controller missing or has no setSelectedIndex:");
        return;
    }

    __weak id weakController = controller;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        BOOL foundAfter = NO;
        NSUInteger after = PGBHostSelectedIndex(weakController, &foundAfter);
        BOOL foundTabAfter = NO;
        NSInteger tabAfter = PGBHostSelectedTab(weakController, &foundTabAfter);
        PGBWriteLog([NSString stringWithFormat:@"after tap index=%lu selectedIndex=%@ selectedTab=%@",
                     (unsigned long)index,
                     foundAfter ? @(after) : @"unknown",
                     foundTabAfter ? @(tabAfter) : @"unknown"]);
        if (self.window) PGBSyncWindow(self.window, YES);
    });
}

@end

#pragma mark - Localisation (follows system language)

static NSString *PGBPreferredLanguage(void) {
    return NSLocale.preferredLanguages.firstObject ?: @"en";
}

static NSArray<NSString *> *PGBLocalizedTitles(void) {
    NSString *language = PGBPreferredLanguage();
    NSDictionary *components = [NSLocale componentsFromLocaleIdentifier:language];
    NSString *code = components[NSLocaleLanguageCode] ?: @"en";
    if ([code isEqualToString:@"zh"]) {
        NSString *script = components[NSLocaleScriptCode];
        NSString *region = components[NSLocaleCountryCode];
        BOOL traditional = [script isEqualToString:@"Hant"] ||
            [@[@"TW", @"HK", @"MO"] containsObject:region];
        return traditional ? @[@"首頁", @"搜尋", @"我的"] : @[@"首页", @"搜索", @"我的"];
    }
    NSDictionary<NSString *, NSArray<NSString *> *> *titles = @{
        @"en": @[@"Home", @"Search", @"Profile"],
        @"ja": @[@"ホーム", @"検索", @"プロフィール"],
        @"ko": @[@"홈", @"검색", @"프로필"],
        @"es": @[@"Inicio", @"Buscar", @"Perfil"],
        @"fr": @[@"Accueil", @"Rechercher", @"Profil"],
        @"de": @[@"Start", @"Suche", @"Profil"],
        @"pt": @[@"Início", @"Pesquisar", @"Perfil"],
        @"it": @[@"Home", @"Cerca", @"Profilo"],
        @"ru": @[@"Главная", @"Поиск", @"Профиль"],
        @"ar": @[@"الرئيسية", @"بحث", @"الملف الشخصي"],
        @"hi": @[@"होम", @"खोजें", @"प्रोफ़ाइल"],
        @"id": @[@"Beranda", @"Cari", @"Profil"],
        @"th": @[@"หน้าแรก", @"ค้นหา", @"โปรไฟล์"],
        @"vi": @[@"Trang chủ", @"Tìm kiếm", @"Hồ sơ"],
        @"tr": @[@"Ana sayfa", @"Ara", @"Profil"],
        @"nl": @[@"Home", @"Zoeken", @"Profiel"],
        @"pl": @[@"Strona główna", @"Szukaj", @"Profil"],
        @"uk": @[@"Головна", @"Пошук", @"Профіль"],
    };
    return titles[code] ?: titles[@"en"];
}

static NSString *PGBLocalizedUIString(NSString *key) {
    NSString *language = PGBPreferredLanguage();
    NSString *code = [NSLocale componentsFromLocaleIdentifier:language][NSLocaleLanguageCode] ?: @"en";
    NSDictionary<NSString *, NSDictionary<NSString *, NSString *> *> *strings = @{
        @"on": @{@"zh": @"液态玻璃底栏：开", @"ja": @"Liquid Glassバー：オン",
                 @"ko": @"리퀴드 글래스 바: 켜짐", @"en": @"Liquid Glass bar: On"},
        @"off": @{@"zh": @"液态玻璃底栏：关（已恢复原底栏）", @"ja": @"Liquid Glassバー：オフ（元のバーに戻しました）",
                  @"ko": @"리퀴드 글래스 바: 꺼짐 (원래 바로 복원)", @"en": @"Liquid Glass bar: Off (original restored)"},
        @"copy": @{@"zh": @"复制报告", @"ja": @"レポートをコピー", @"ko": @"보고서 복사", @"en": @"Copy report"},
        @"copied": @{@"zh": @"已复制", @"ja": @"コピー済み", @"ko": @"복사됨", @"en": @"Copied"},
        @"close": @{@"zh": @"关闭", @"ja": @"閉じる", @"ko": @"닫기", @"en": @"Close"},
        @"settings": @{@"zh": @"底栏设置", @"ja": @"タブバー設定", @"ko": @"탭 바 설정", @"en": @"Tab Bar Settings"},
        @"style": @{@"zh": @"底栏效果", @"ja": @"タブバーのスタイル", @"ko": @"탭 바 스타일", @"en": @"Tab bar style"},
        @"standard": @{@"zh": @"标准", @"ja": @"標準", @"ko": @"표준", @"en": @"Standard"},
        @"floating": @{@"zh": @"悬浮（旧版）", @"ja": @"フローティング（旧）", @"ko": @"플로팅 (이전)", @"en": @"Floating (legacy)"},
        @"styleNote": @{@"zh": @"标准：与系统底栏齐平。悬浮：旧版位置，更高、更窄。长按「我的」可随时回来切换。",
                        @"ja": @"標準：システムのタブバーと揃います。フローティング：旧位置で高く狭くなります。「プロフィール」を長押しでいつでも切替できます。",
                        @"ko": @"표준: 시스템 탭 바와 같은 위치. 플로팅: 이전 위치로 더 높고 좁습니다. '프로필'을 길게 눌러 언제든 바꿀 수 있습니다.",
                        @"en": @"Standard aligns with the system tab bar. Floating is the legacy position, higher and narrower. Long-press Profile to switch anytime."},
        @"scrollMinimize": @{@"zh": @"上滑收起底栏",
                             @"ja": @"スクロールでタブバーを縮小",
                             @"ko": @"스크롤 시 탭 바 축소",
                             @"en": @"Minimize bar on scroll"},
        @"scrollMinimizeNote": @{@"zh": @"开启后，页面上滑时底栏收起为左下「首页」和右下「搜索」两个圆钮（无文字）；下滑或回到顶部时恢复。",
                                 @"ja": @"オンにすると、上スクロール時に左下「ホーム」と右下「検索」の円形ボタン（文字なし）に縮小し、下スクロールまたは最上部で戻ります。",
                                 @"ko": @"켜면 위로 스크롤할 때 왼쪽 아래 '홈'과 오른쪽 아래 '검색' 원형 버튼(텍스트 없음)으로 축소되고, 아래로 스크롤하거나 맨 위로 이동하면 복원됩니다.",
                                 @"en": @"When enabled, scrolling up collapses the bar into circular Home and Search buttons at the bottom corners without labels; scrolling down or to the top restores it."},
    };
    if ([code isEqualToString:@"zh"]) {
        NSDictionary *components = [NSLocale componentsFromLocaleIdentifier:language];
        BOOL traditional = [components[NSLocaleScriptCode] isEqualToString:@"Hant"] ||
            [@[@"TW", @"HK", @"MO"] containsObject:components[NSLocaleCountryCode]];
        if (traditional) {
            NSDictionary<NSString *, NSString *> *hant = @{
                @"on": @"液態玻璃底欄：開",
                @"off": @"液態玻璃底欄：關（已恢復原底欄）",
                @"copy": @"複製報告", @"copied": @"已複製", @"close": @"關閉",
                @"settings": @"底欄設定", @"style": @"底欄效果",
                @"standard": @"標準", @"floating": @"懸浮（舊版）",
                @"styleNote": @"標準：與系統底欄齊平。懸浮：舊版位置，更高、更窄。長按「我的」可隨時回來切換。",
                @"scrollMinimize": @"上滑收起底欄",
                @"scrollMinimizeNote": @"開啟後，頁面上滑時底欄收起為左下「首頁」和右下「搜尋」兩個圓鈕（無文字）；下滑或回到頂部時恢復。",
            };
            if (hant[key]) return hant[key];
        }
    }
    NSDictionary *byLanguage = strings[key];
    return byLanguage[code] ?: byLanguage[@"en"] ?: key;
}


#pragma mark - Settings (long-press Profile)

@interface PGBSettingsViewController : UIViewController
@property (nonatomic, weak) UIWindow *hostWindow;
@end

@implementation PGBSettingsViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = PGBLocalizedUIString(@"settings");
    self.view.backgroundColor = UIColor.systemBackgroundColor;

    UILabel *label = [UILabel new];
    label.text = PGBLocalizedUIString(@"style");
    label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:label];

    UISegmentedControl *segmented = [[UISegmentedControl alloc]
        initWithItems:@[PGBLocalizedUIString(@"standard"),
                        PGBLocalizedUIString(@"floating")]];
    segmented.selectedSegmentIndex = PGBBarStyle();
    segmented.translatesAutoresizingMaskIntoConstraints = NO;
    [segmented addTarget:self action:@selector(styleChanged:)
        forControlEvents:UIControlEventValueChanged];
    [self.view addSubview:segmented];

    UILabel *note = [UILabel new];
    note.text = PGBLocalizedUIString(@"styleNote");
    note.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    note.textColor = UIColor.secondaryLabelColor;
    note.numberOfLines = 0;
    note.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:note];

    UILabel *scrollLabel = [UILabel new];
    scrollLabel.text = PGBLocalizedUIString(@"scrollMinimize");
    scrollLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    scrollLabel.numberOfLines = 0;
    scrollLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [scrollLabel setContentCompressionResistancePriority:UILayoutPriorityDefaultLow
                                                 forAxis:UILayoutConstraintAxisHorizontal];
    [self.view addSubview:scrollLabel];

    UISwitch *scrollSwitch = [UISwitch new];
    scrollSwitch.on = PGBIsScrollMinimizeEnabled();
    scrollSwitch.onTintColor = PGBRedColor();
    scrollSwitch.translatesAutoresizingMaskIntoConstraints = NO;
    [scrollSwitch addTarget:self action:@selector(scrollMinimizeChanged:)
           forControlEvents:UIControlEventValueChanged];
    [self.view addSubview:scrollSwitch];

    UILabel *scrollNote = [UILabel new];
    scrollNote.text = PGBLocalizedUIString(@"scrollMinimizeNote");
    scrollNote.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    scrollNote.textColor = UIColor.secondaryLabelColor;
    scrollNote.numberOfLines = 0;
    scrollNote.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:scrollNote];

    UILayoutGuide *guide = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [label.topAnchor constraintEqualToAnchor:guide.topAnchor constant:24],
        [label.leadingAnchor constraintEqualToAnchor:guide.leadingAnchor constant:20],
        [label.trailingAnchor constraintEqualToAnchor:guide.trailingAnchor constant:-20],
        [segmented.topAnchor constraintEqualToAnchor:label.bottomAnchor constant:12],
        [segmented.leadingAnchor constraintEqualToAnchor:guide.leadingAnchor constant:20],
        [segmented.trailingAnchor constraintEqualToAnchor:guide.trailingAnchor constant:-20],
        [note.topAnchor constraintEqualToAnchor:segmented.bottomAnchor constant:12],
        [note.leadingAnchor constraintEqualToAnchor:guide.leadingAnchor constant:20],
        [note.trailingAnchor constraintEqualToAnchor:guide.trailingAnchor constant:-20],
        [scrollSwitch.topAnchor constraintEqualToAnchor:note.bottomAnchor constant:28],
        [scrollSwitch.trailingAnchor constraintEqualToAnchor:guide.trailingAnchor constant:-20],
        [scrollLabel.centerYAnchor constraintEqualToAnchor:scrollSwitch.centerYAnchor],
        [scrollLabel.leadingAnchor constraintEqualToAnchor:guide.leadingAnchor constant:20],
        [scrollLabel.trailingAnchor constraintLessThanOrEqualToAnchor:scrollSwitch.leadingAnchor constant:-12],
        [scrollNote.topAnchor constraintEqualToAnchor:scrollSwitch.bottomAnchor constant:10],
        [scrollNote.leadingAnchor constraintEqualToAnchor:guide.leadingAnchor constant:20],
        [scrollNote.trailingAnchor constraintEqualToAnchor:guide.trailingAnchor constant:-20],
    ]];
}

- (void)pgbClose { [self dismissViewControllerAnimated:YES completion:nil]; }

- (void)styleChanged:(UISegmentedControl *)segmented {
    PGBSetBarStyle(segmented.selectedSegmentIndex);
    PGBWriteLog([NSString stringWithFormat:@"bar style changed to %ld",
                 (long)segmented.selectedSegmentIndex]);
    if (self.hostWindow) PGBSyncWindow(self.hostWindow, YES);
}

- (void)scrollMinimizeChanged:(UISwitch *)sender {
    BOOL enabled = sender.isOn;
    PGBSetScrollMinimizeEnabled(enabled);
    PGBWriteLog([NSString stringWithFormat:@"scroll minimize changed to %d", enabled]);
    if (!enabled && self.hostWindow && PGBIsBarMinimized(self.hostWindow)) {
        PGBSetBarMinimized(self.hostWindow, NO, YES);
    }
    if (self.hostWindow) PGBSyncWindow(self.hostWindow, YES);
}

@end

static void PGBPresentSettings(UIWindow *window) {
    UIViewController *top = window.rootViewController;
    while (top.presentedViewController) top = top.presentedViewController;
    if (!top || [top isKindOfClass:PGBSettingsViewController.class]) return;
    if ([top isKindOfClass:UINavigationController.class] &&
        [((UINavigationController *)top).topViewController isKindOfClass:PGBSettingsViewController.class]) {
        return;
    }
    PGBSettingsViewController *settings = [PGBSettingsViewController new];
    settings.hostWindow = window;
    UINavigationController *nav =
        [[UINavigationController alloc] initWithRootViewController:settings];
    settings.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:PGBLocalizedUIString(@"close")
                                         style:UIBarButtonItemStyleDone
                                        target:settings
                                        action:@selector(pgbClose)];
    if (@available(iOS 15.0, *)) {
        nav.sheetPresentationController.detents =
            @[UISheetPresentationControllerDetent.mediumDetent,
              UISheetPresentationControllerDetent.largeDetent];
        nav.sheetPresentationController.prefersGrabberVisible = YES;
    }
    [top presentViewController:nav animated:YES completion:nil];
}

static void PGBConfigureTabBar(UITabBar *bar) {
    bar.tag = PGBBarTag;
    bar.itemPositioning = UITabBarItemPositioningFill;
    // No appearance/background/corner overrides: on iOS 26+ the system
    // Liquid Glass platter and lens come from the default appearance.
    // Selected: Pinterest red. Unselected: black (label colour, so it
    // flips to white in dark mode instead of disappearing).
    bar.tintColor = PGBRedColor();
    if (@available(iOS 13.0, *)) {
        bar.unselectedItemTintColor = UIColor.labelColor;
    }
}

static UIVisualEffectView *PGBBuildCornerPill(CGRect frame, NSUInteger index,
                                                NSString *label, PGBTabDelegate *delegate) {
    UIVisualEffect *effect = nil;
    Class glassClass = NSClassFromString(@"UIGlassEffect");
    SEL effectWithStyle = sel_registerName("effectWithStyle:");
    if (glassClass && [glassClass respondsToSelector:effectWithStyle]) {
        effect = ((id (*)(id, SEL, NSInteger))objc_msgSend)(glassClass, effectWithStyle, 0);
        SEL setInteractive = sel_registerName("setInteractive:");
        if (effect && [effect respondsToSelector:setInteractive]) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(effect, setInteractive, YES);
        }
    }
    if (!effect) {
        effect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterial];
    }

    UIVisualEffectView *pill = [[UIVisualEffectView alloc] initWithEffect:effect];
    pill.frame = frame;
    pill.tag = PGBBarTag;
    pill.layer.cornerRadius = CGRectGetWidth(frame) / 2.0;
    pill.layer.masksToBounds = YES;
    pill.clipsToBounds = YES;

    UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
    button.frame = pill.bounds;
    button.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    button.tag = (NSInteger)index;
    button.tintColor = UIColor.labelColor;
    button.accessibilityIdentifier = PGBTabIdentifiers()[index];
    button.accessibilityLabel = label;

    UIImage *normal = [PGBDrawIcon(index, UIColor.blackColor)
        imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    UIImage *selected = [PGBDrawIcon(index, PGBRedColor())
        imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
    [button setImage:normal forState:UIControlStateNormal];
    [button setImage:selected forState:UIControlStateSelected];
    [button setImage:selected forState:UIControlStateSelected | UIControlStateHighlighted];
    [button addTarget:delegate
               action:@selector(handleCornerButtonTap:)
     forControlEvents:UIControlEventTouchUpInside];
    [pill.contentView addSubview:button];
    return pill;
}

static UIButton *PGBCornerButton(UIVisualEffectView *pill) {
    UIView *first = pill.contentView.subviews.firstObject;
    return [first isKindOfClass:UIButton.class] ? (UIButton *)first : nil;
}

static CGAffineTransform PGBCornerInwardTransform(BOOL isRight) {
    CGAffineTransform scale = CGAffineTransformMakeScale(0.74, 0.74);
    CGAffineTransform shift = CGAffineTransformMakeTranslation(isRight ? -24.0 : 24.0, 0.0);
    return CGAffineTransformConcat(scale, shift);
}

static UITabBar *PGBInstallBar(UIWindow *window, NSArray<UIView *> *buttons) {
    UITabBar *bar = [[UITabBar alloc] initWithFrame:PGBBarFrame(window)];
    bar.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleTopMargin;
    PGBConfigureTabBar(bar);

    NSArray<NSString *> *labels = PGBLocalizedTitles();
    NSMutableArray<UITabBarItem *> *items = [NSMutableArray array];
    for (NSUInteger i = 0; i < PGBTabIdentifiers().count; i++) {
        UIImage *image = [PGBDrawIcon(i, UIColor.blackColor)
            imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
        UIImage *selectedImage = [PGBDrawIcon(i, PGBRedColor())
            imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
        UITabBarItem *item = [[UITabBarItem alloc] initWithTitle:labels[i]
                                                           image:image
                                                   selectedImage:selectedImage];
        item.accessibilityIdentifier = PGBTabIdentifiers()[i];
        item.accessibilityLabel = labels[i];
        [items addObject:item];
    }
    bar.items = items;
    bar.selectedItem = items.firstObject;

    PGBTabDelegate *delegate = [PGBTabDelegate new];
    delegate.window = window;
    bar.delegate = delegate;

    UIVisualEffectView *leftPill = PGBBuildCornerPill(
        PGBCornerBarFrame(window, NO), 0, labels.count > 0 ? labels[0] : @"Home", delegate);
    leftPill.autoresizingMask = UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleTopMargin;
    PGBCornerButton(leftPill).selected = YES;
    leftPill.hidden = YES;
    leftPill.alpha = 0.0;
    leftPill.userInteractionEnabled = NO;

    UIVisualEffectView *rightPill = PGBBuildCornerPill(
        PGBCornerBarFrame(window, YES), 1, labels.count > 1 ? labels[1] : @"Search", delegate);
    rightPill.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleTopMargin;
    PGBCornerButton(rightPill).selected = NO;
    rightPill.hidden = YES;
    rightPill.alpha = 0.0;
    rightPill.userInteractionEnabled = NO;

    UILongPressGestureRecognizer *oldProfileLongPress =
        objc_getAssociatedObject(window, PGBProfileLongPressKey);
    if (oldProfileLongPress) {
        [window removeGestureRecognizer:oldProfileLongPress];
    }
    UILongPressGestureRecognizer *profileLongPress =
        [[UILongPressGestureRecognizer alloc] initWithTarget:delegate
                                                    action:@selector(handleProfileLongPress:)];
    profileLongPress.minimumPressDuration = 0.45;
    profileLongPress.cancelsTouchesInView = NO;
    profileLongPress.delegate = delegate;
    [window addGestureRecognizer:profileLongPress];
    objc_setAssociatedObject(window, PGBProfileLongPressKey, profileLongPress,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(window, PGBDelegateKey, delegate, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(window, PGBBarKey, bar, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(window, PGBLeftBarKey, leftPill, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(window, PGBRightBarKey, rightPill, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(window, PGBMinimizedKey, @NO, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [window addSubview:leftPill];
    [window addSubview:rightPill];
    [window addSubview:bar];
    [bar layoutIfNeeded];
    PGBWriteLog([NSString stringWithFormat:@"installed native bar v%@", PGBVersion]);
    return bar;
}

static void PGBSetBarMinimized(UIWindow *window, BOOL minimized, BOOL animated) {
    if (!window) return;
    if (PGBIsBarMinimized(window) == minimized) return;
    objc_setAssociatedObject(window, PGBMinimizedKey, @(minimized), OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    UITabBar *bar = objc_getAssociatedObject(window, PGBBarKey);
    UIVisualEffectView *leftPill = objc_getAssociatedObject(window, PGBLeftBarKey);
    UIVisualEffectView *rightPill = objc_getAssociatedObject(window, PGBRightBarKey);
    if (!bar || bar.superview != window || !leftPill || !rightPill) return;

    PGBTabDelegate *delegate = objc_getAssociatedObject(window, PGBDelegateKey);
    BOOL indexFound = NO;
    NSUInteger hostIndex = PGBHostSelectedIndex(delegate.hostController, &indexFound);
    if (!indexFound && bar.selectedItem) {
        hostIndex = [bar.items indexOfObject:bar.selectedItem];
        indexFound = (hostIndex != NSNotFound);
    }

    if (minimized) {
        PGBCornerButton(leftPill).selected = (indexFound && hostIndex == 0);
        PGBCornerButton(rightPill).selected = (indexFound && hostIndex == 1);
        if (!PGBMinimizeAnimating) {
            leftPill.transform = PGBCornerInwardTransform(NO);
            leftPill.alpha = 0.0;
            rightPill.transform = PGBCornerInwardTransform(YES);
            rightPill.alpha = 0.0;
        }
        leftPill.hidden = NO;
        rightPill.hidden = NO;
        bar.hidden = NO;
    } else {
        if (indexFound && hostIndex < bar.items.count) {
            bar.selectedItem = bar.items[hostIndex];
        }
        if (!PGBMinimizeAnimating) {
            bar.transform = CGAffineTransformMakeScale(0.88, 0.88);
            bar.alpha = 0.0;
        }
        bar.hidden = NO;
        leftPill.hidden = NO;
        rightPill.hidden = NO;
    }

    bar.userInteractionEnabled = !minimized;
    leftPill.userInteractionEnabled = minimized;
    rightPill.userInteractionEnabled = minimized;

    NSUInteger generation = ++PGBMinimizeGeneration;
    if (animated) {
        PGBMinimizeAnimating = YES;
        [UIView animateWithDuration:0.40
                              delay:0
             usingSpringWithDamping:0.84
              initialSpringVelocity:0.35
                            options:UIViewAnimationOptionBeginFromCurrentState |
                                    UIViewAnimationOptionAllowUserInteraction
                         animations:^{
            bar.alpha = minimized ? 0.0 : 1.0;
            bar.transform = minimized ? CGAffineTransformMakeScale(0.88, 0.88) : CGAffineTransformIdentity;
            leftPill.alpha = minimized ? 1.0 : 0.0;
            leftPill.transform = minimized ? CGAffineTransformIdentity : PGBCornerInwardTransform(NO);
            rightPill.alpha = minimized ? 1.0 : 0.0;
            rightPill.transform = minimized ? CGAffineTransformIdentity : PGBCornerInwardTransform(YES);
        } completion:^(__unused BOOL finished) {
            if (generation != PGBMinimizeGeneration) return;
            PGBMinimizeAnimating = NO;
            bar.hidden = minimized;
            if (minimized) bar.transform = CGAffineTransformIdentity;
            leftPill.hidden = !minimized;
            rightPill.hidden = !minimized;
            if (!minimized) {
                leftPill.transform = CGAffineTransformIdentity;
                rightPill.transform = CGAffineTransformIdentity;
            }
        }];
    } else {
        PGBMinimizeAnimating = NO;
        bar.alpha = minimized ? 0.0 : 1.0;
        bar.transform = CGAffineTransformIdentity;
        leftPill.alpha = minimized ? 1.0 : 0.0;
        leftPill.transform = CGAffineTransformIdentity;
        rightPill.alpha = minimized ? 1.0 : 0.0;
        rightPill.transform = CGAffineTransformIdentity;
        bar.hidden = minimized;
        leftPill.hidden = !minimized;
        rightPill.hidden = !minimized;
    }
    PGBWriteLog([NSString stringWithFormat:@"bar minimized=%d", minimized]);
}

#pragma mark - Toggle (recovery switch)

static void PGBShowReport(UIWindow *window);

@interface PGBToggleTarget : NSObject
@property (nonatomic, weak) UIWindow *window;
- (void)handleToggle:(UILongPressGestureRecognizer *)recognizer;
- (void)handleReport:(UILongPressGestureRecognizer *)recognizer;
@end

@implementation PGBToggleTarget

- (void)handleToggle:(UILongPressGestureRecognizer *)recognizer {
    if (recognizer.state != UIGestureRecognizerStateBegan) return;
    BOOL enabled = !PGBIsEnabled();
    PGBSetEnabled(enabled);
    PGBWriteLog([NSString stringWithFormat:@"toggled %@", enabled ? @"ON" : @"OFF (original bar restored)"]);
    [[[UINotificationFeedbackGenerator alloc] init]
        notificationOccurred:UINotificationFeedbackTypeSuccess];
    if (self.window) {
        PGBSyncWindow(self.window, YES);
        [self showHUDInWindow:self.window
                         text:PGBLocalizedUIString(enabled ? @"on" : @"off")];
    }
}

- (void)handleReport:(UILongPressGestureRecognizer *)recognizer {
    if (recognizer.state != UIGestureRecognizerStateBegan) return;
    if (self.window) PGBShowReport(self.window);
}

- (void)showHUDInWindow:(UIWindow *)window text:(NSString *)text {
    for (UIView *subview in [window.subviews copy]) {
        if (subview.tag == PGBBarTag + 1) [subview removeFromSuperview];
    }
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
    label.tag = PGBBarTag + 1;
    label.text = text;
    label.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    label.textColor = UIColor.whiteColor;
    label.textAlignment = NSTextAlignmentCenter;
    label.backgroundColor = [UIColor colorWithWhite:0 alpha:0.82];
    label.layer.cornerRadius = 14;
    label.layer.masksToBounds = YES;
    [label sizeToFit];
    CGRect frame = label.frame;
    frame.size.width += 28;
    frame.size.height += 16;
    frame.origin.x = (CGRectGetWidth(window.bounds) - frame.size.width) / 2;
    frame.origin.y = CGRectGetHeight(window.bounds) - 78 - 10 - frame.size.height - 16;
    label.frame = frame;
    [window addSubview:label];
    [UIView animateWithDuration:0.35 delay:1.1 options:UIViewAnimationOptionCurveEaseOut
                     animations:^{ label.alpha = 0; }
                     completion:^(__unused BOOL finished) { [label removeFromSuperview]; }];
}

@end

static void PGBInstallToggle(UIWindow *window) {
    if (objc_getAssociatedObject(window, PGBToggleTargetKey)) return;
    PGBToggleTarget *target = [PGBToggleTarget new];
    target.window = window;
    UILongPressGestureRecognizer *recognizer =
        [[UILongPressGestureRecognizer alloc] initWithTarget:target
                                                      action:@selector(handleToggle:)];
    recognizer.numberOfTouchesRequired = 3;
    recognizer.minimumPressDuration = 0.6;
    recognizer.cancelsTouchesInView = NO;
    [window addGestureRecognizer:recognizer];

    // Two-finger long-press opens the diagnostic report (log + bottom
    // hierarchy) with a copy button, like the old probe's scan button.
    UILongPressGestureRecognizer *reportRecognizer =
        [[UILongPressGestureRecognizer alloc] initWithTarget:target
                                                      action:@selector(handleReport:)];
    reportRecognizer.numberOfTouchesRequired = 2;
    reportRecognizer.minimumPressDuration = 0.6;
    reportRecognizer.cancelsTouchesInView = NO;
    [window addGestureRecognizer:reportRecognizer];
    objc_setAssociatedObject(window, PGBToggleTargetKey, target, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

#pragma mark - Sync

static __weak UIView *PGBCachedContainer = nil;
static NSTimeInterval PGBLastSync = 0;
static BOOL PGBLoggedMissingButtons = NO;
static NSString *PGBLastVisibilityState = nil;

static void PGBSyncWindow(UIWindow *window, BOOL force) {
    if (!window || !window.rootViewController) return;
    if (![NSStringFromClass(window.rootViewController.class) isEqualToString:@"CBLRootViewController"] &&
        ![NSStringFromClass(window.class) isEqualToString:@"PIWindow"]) {
        return; // Keyboard / effects windows are not ours.
    }

    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    if (!force && now - PGBLastSync < 0.25) return;
    PGBLastSync = now;

    PGBInstallToggle(window);

    NSMutableDictionary<NSString *, UIView *> *found = [NSMutableDictionary dictionary];
    // Cheap path first: the cached container's subtree is tiny. Only fall
    // back to a full-window search when it no longer holds the buttons
    // (first run, or the host rebuilt its bar).
    if (PGBCachedContainer && PGBCachedContainer.window == window) {
        PGBCollectTabButtons(PGBCachedContainer, found);
    }
    if (found.count != PGBTabIdentifiers().count) {
        [found removeAllObjects];
        PGBCollectTabButtons(window, found);
    }
    NSMutableArray<UIView *> *buttons = [NSMutableArray array];
    for (NSString *identifier in PGBTabIdentifiers()) {
        if (found[identifier]) [buttons addObject:found[identifier]];
    }
    if (buttons.count != PGBTabIdentifiers().count) {
        if (!PGBLoggedMissingButtons) {
            PGBLoggedMissingButtons = YES;
            PGBWriteLog([NSString stringWithFormat:@"tab buttons not all found (%lu/3); hiding nothing",
                         (unsigned long)buttons.count]);
        }
        return; // Safety: never hide or replace what we cannot identify.
    }
    PGBLoggedMissingButtons = NO;

    // Visual order, not discovery order.
    [buttons sortUsingComparator:^NSComparisonResult(UIView *a, UIView *b) {
        CGFloat ax = CGRectGetMinX([a convertRect:a.bounds toView:window]);
        CGFloat bx = CGRectGetMinX([b convertRect:b.bounds toView:window]);
        return ax < bx ? NSOrderedAscending : (ax > bx ? NSOrderedDescending : NSOrderedSame);
    }];

    UIView *container = PGBCommonContainer(buttons, window);
    if (!container) {
        PGBWriteLog(@"original container not identified; hiding nothing");
        return;
    }
    if (container != PGBCachedContainer) {
        PGBCachedContainer = container;
        CGRect frame = [container convertRect:container.bounds toView:window];
        PGBWriteLog([NSString stringWithFormat:@"original container %@ frame=%@",
                     NSStringFromClass(container.class), NSStringFromCGRect(frame)]);
    }

    id controller = PGBFindTabController(window.rootViewController, [NSMutableSet set]);
    UITabBar *bar = objc_getAssociatedObject(window, PGBBarKey);
    if (!bar || bar.superview != window) {
        bar = PGBInstallBar(window, buttons);
    }
    PGBTabDelegate *delegate = objc_getAssociatedObject(window, PGBDelegateKey);
    delegate.hostController = controller;

    UIVisualEffectView *leftPill = objc_getAssociatedObject(window, PGBLeftBarKey);
    UIVisualEffectView *rightPill = objc_getAssociatedObject(window, PGBRightBarKey);

    // Keep titles in the current system language even if it changed
    // while the app was running (corner items stay icon-only).
    NSArray<NSString *> *titles = PGBLocalizedTitles();
    for (NSUInteger i = 0; i < bar.items.count && i < titles.count; i++) {
        if (![bar.items[i].title isEqualToString:titles[i]]) {
            bar.items[i].title = titles[i];
            bar.items[i].accessibilityLabel = titles[i];
        }
    }
    UIButton *leftBtn = PGBCornerButton(leftPill);
    if (leftBtn && titles.count > 0 && ![leftBtn.accessibilityLabel isEqualToString:titles[0]]) {
        leftBtn.accessibilityLabel = titles[0];
    }
    UIButton *rightBtn = PGBCornerButton(rightPill);
    if (rightBtn && titles.count > 1 && ![rightBtn.accessibilityLabel isEqualToString:titles[1]]) {
        rightBtn.accessibilityLabel = titles[1];
    }

    if (!PGBMinimizeAnimating) {
        CGRect frame = PGBBarFrame(window);
        if (!CGRectEqualToRect(bar.frame, frame)) {
            bar.frame = frame;
            [bar layoutIfNeeded];
        }
        if (leftPill) {
            CGRect leftFrame = PGBCornerBarFrame(window, NO);
            if (!CGRectEqualToRect(leftPill.frame, leftFrame)) leftPill.frame = leftFrame;
        }
        if (rightPill) {
            CGRect rightFrame = PGBCornerBarFrame(window, YES);
            if (!CGRectEqualToRect(rightPill.frame, rightFrame)) rightPill.frame = rightFrame;
        }
    }

    BOOL enabled = PGBIsEnabled();
    BOOL hostHiddenFound = NO;
    BOOL hostHidden = PGBCallBool(controller, @"isPINTabBarHidden", &hostHiddenFound);
    BOOL presented = window.rootViewController.presentedViewController != nil;

    // Hide exactly one layer: the original container. When disabled, hand
    // its visibility back to the host instead of forcing it visible.
    container.hidden = enabled ? YES : (hostHiddenFound ? hostHidden : NO);
    BOOL barVisible = enabled && !(hostHiddenFound && hostHidden) && !presented;
    if (!barVisible) {
        if (PGBIsBarMinimized(window)) PGBSetBarMinimized(window, NO, NO);
        bar.hidden = YES;
        leftPill.hidden = YES;
        rightPill.hidden = YES;
    } else if (!PGBMinimizeAnimating) {
        if (!PGBIsScrollMinimizeEnabled() && PGBIsBarMinimized(window)) {
            PGBSetBarMinimized(window, NO, NO);
        }
        BOOL minimized = PGBIsBarMinimized(window);
        bar.hidden = minimized;
        bar.alpha = minimized ? 0.0 : 1.0;
        bar.userInteractionEnabled = !minimized;
        leftPill.hidden = !minimized;
        leftPill.alpha = minimized ? 1.0 : 0.0;
        leftPill.userInteractionEnabled = minimized;
        rightPill.hidden = !minimized;
        rightPill.alpha = minimized ? 1.0 : 0.0;
        rightPill.userInteractionEnabled = minimized;
    }

    // Attach the Profile long-press directly to the Profile tab button
    // views (both duplicate sets), identified by role with a rightmost
    // midX bucket fallback so Home/Search never receive it.
    if (barVisible && !bar.hidden && !PGBMinimizeAnimating && !PGBIsBarMinimized(window)) {
        NSArray<UIView *> *tabButtons = PGBCollectNativeTabButtons(bar);
        NSMutableArray<NSNumber *> *buckets = [NSMutableArray array];
        CGFloat minMidX = CGFLOAT_MAX;
        CGFloat maxMidX = -CGFLOAT_MAX;
        for (UIView *button in tabButtons) {
            CGRect f = [button convertRect:button.bounds toView:window];
            if (CGRectGetWidth(f) <= 10.0 || CGRectGetHeight(f) <= 10.0) continue;
            CGFloat midX = CGRectGetMidX(f);
            minMidX = MIN(minMidX, midX);
            maxMidX = MAX(maxMidX, midX);
            BOOL seen = NO;
            for (NSNumber *existingMidX in buckets) {
                if (fabs(existingMidX.doubleValue - midX) < 16.0) { seen = YES; break; }
            }
            if (!seen) [buckets addObject:@(midX)];
        }
        BOOL layoutReady = (buckets.count >= 3 && (maxMidX - minMidX) > 40.0);
        for (UIView *button in tabButtons) {
            CGRect f = [button convertRect:button.bounds toView:window];
            NSInteger role = PGBTabButtonRole(button);
            BOOL isProfile = NO;
            if (role == 2) {
                isProfile = YES;
            } else if (role == -1 && layoutReady &&
                       CGRectGetWidth(f) > 10.0 && CGRectGetHeight(f) > 10.0 &&
                       fabs(CGRectGetMidX(f) - maxMidX) <= 12.0) {
                isProfile = YES;
            }
            UILongPressGestureRecognizer *existing =
                objc_getAssociatedObject(button, PGBProfileLongPressKey);
            if (!isProfile) {
                if (existing) {
                    [button removeGestureRecognizer:existing];
                    objc_setAssociatedObject(button, PGBProfileLongPressKey, nil,
                                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
                continue;
            }
            if (existing) continue;
            UILongPressGestureRecognizer *recognizer =
                [[UILongPressGestureRecognizer alloc] initWithTarget:delegate
                                                            action:@selector(handleProfileLongPress:)];
            recognizer.minimumPressDuration = 0.45;
            recognizer.cancelsTouchesInView = YES;
            recognizer.delegate = delegate;
            [button addGestureRecognizer:recognizer];
            objc_setAssociatedObject(button, PGBProfileLongPressKey, recognizer,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            PGBWriteLog([NSString stringWithFormat:
                @"profile long-press attached to %@ role=%ld id=%@ label=%@ frame=%@",
                NSStringFromClass(button.class), (long)role,
                button.accessibilityIdentifier ?: @"", button.accessibilityLabel ?: @"",
                NSStringFromCGRect(f)]);
        }
    }

    NSString *visibilityState = [NSString stringWithFormat:
        @"enabled=%d hostHidden=%@ presented=%d barVisible=%d minimized=%d containerHidden=%d",
        enabled, hostHiddenFound ? @(hostHidden) : @"unknown",
        presented, barVisible, PGBIsBarMinimized(window), container.hidden];
    if (![visibilityState isEqualToString:PGBLastVisibilityState]) {
        PGBLastVisibilityState = visibilityState;
        PGBWriteLog([NSString stringWithFormat:@"visibility %@", visibilityState]);
    }

    BOOL indexFound = NO;
    NSUInteger hostIndex = PGBHostSelectedIndex(controller, &indexFound);
    if (indexFound) {
        UITabBarItem *expected = hostIndex < bar.items.count ? bar.items[hostIndex] : nil;
        if (bar.selectedItem != expected) bar.selectedItem = expected;
        if (leftBtn && leftBtn.selected != (hostIndex == 0)) leftBtn.selected = (hostIndex == 0);
        if (rightBtn && rightBtn.selected != (hostIndex == 1)) rightBtn.selected = (hostIndex == 1);
    }

    if (barVisible) {
        if (leftPill && !leftPill.hidden) [window bringSubviewToFront:leftPill];
        if (rightPill && !rightPill.hidden) [window bringSubviewToFront:rightPill];
        if (!bar.hidden && window.subviews.lastObject != bar) [window bringSubviewToFront:bar];
    }
}

static void PGBScheduleSync(UIWindow *window) {
    if (objc_getAssociatedObject(window, PGBSyncScheduledKey)) return;
    objc_setAssociatedObject(window, PGBSyncScheduledKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    __weak UIWindow *weakWindow = window;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *strongWindow = weakWindow;
        if (!strongWindow) return;
        objc_setAssociatedObject(strongWindow, PGBSyncScheduledKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        PGBSyncWindow(strongWindow, NO);
    });
}

#pragma mark - Diagnostic report (two-finger long-press)

static void PGBAppendBottomViews(UIView *view, UIWindow *window, NSUInteger depth,
                                 NSMutableString *output, NSUInteger *visited) {
    if (!view || *visited >= 300) return;
    CGRect frame = [view convertRect:view.bounds toView:window];
    CGFloat height = CGRectGetHeight(window.bounds);
    if (CGRectGetMaxY(frame) >= height * 0.72 && CGRectGetMinY(frame) <= height) {
        NSString *indent = [@"" stringByPaddingToLength:MIN(depth * 2, 40)
                                             withString:@" " startingAtIndex:0];
        [output appendFormat:@"%@%@ frame=(%.1f, %.1f, %.1f, %.1f) hidden=%d alpha=%.2f",
         indent, NSStringFromClass(view.class),
         frame.origin.x, frame.origin.y, frame.size.width, frame.size.height,
         view.hidden, view.alpha];
        if (view.accessibilityIdentifier.length || view.accessibilityLabel.length) {
            [output appendFormat:@" id=%@ label=%@ traits=0x%llx",
             view.accessibilityIdentifier ?: @"", view.accessibilityLabel ?: @"",
             (unsigned long long)view.accessibilityTraits];
        }
        [output appendString:@"\n"];
        (*visited)++;
    }
    for (UIView *child in view.subviews) {
        PGBAppendBottomViews(child, window, depth + 1, output, visited);
    }
}

static NSString *PGBBuildReport(UIWindow *window) {
    PGBSyncWindow(window, YES);
    NSMutableString *report = [NSMutableString stringWithString:[NSString stringWithFormat:@"Pinterest Glass Bar report v%@\n", PGBVersion]];
    [report appendFormat:@"iOS %@ enabled=%d scrollMinimize=%d window=%@ bounds=%@ safeBottom=%.1f root=%@\n",
     UIDevice.currentDevice.systemVersion, PGBIsEnabled(), PGBIsScrollMinimizeEnabled(),
     NSStringFromClass(window.class), NSStringFromCGRect(window.bounds),
     window.safeAreaInsets.bottom,
     NSStringFromClass(window.rootViewController.class)];

    id controller = PGBFindTabController(window.rootViewController, [NSMutableSet set]);
    BOOL indexFound = NO;
    NSUInteger hostIndex = PGBHostSelectedIndex(controller, &indexFound);
    BOOL hostHiddenFound = NO;
    BOOL hostHidden = PGBCallBool(controller, @"isPINTabBarHidden", &hostHiddenFound);
    BOOL tabFound = NO;
    NSInteger hostTab = PGBHostSelectedTab(controller, &tabFound);
    [report appendFormat:@"host=%@ selectedIndex=%@ selectedTab=%@ isPINTabBarHidden=%@ presented=%@\n",
     controller ? NSStringFromClass([controller class]) : @"nil",
     indexFound ? @(hostIndex) : @"unknown",
     tabFound ? @(hostTab) : @"unknown",
     hostHiddenFound ? @(hostHidden) : @"unknown",
     window.rootViewController.presentedViewController
         ? NSStringFromClass(window.rootViewController.presentedViewController.class)
         : @"nil"];

    UIView *container = PGBCachedContainer;
    [report appendFormat:@"originalContainer=%@ frame=%@ hidden=%d\n",
     container ? NSStringFromClass(container.class) : @"nil",
     container ? NSStringFromCGRect([container convertRect:container.bounds toView:window]) : @"-",
     container.hidden];
    UITabBar *bar = objc_getAssociatedObject(window, PGBBarKey);
    [report appendFormat:@"nativeBar frame=%@ hidden=%d selected=%@\n",
     bar ? NSStringFromCGRect(bar.frame) : @"-",
     bar.hidden, bar.selectedItem.accessibilityIdentifier ?: @"nil"];
    for (UIView *btn in PGBCollectNativeTabButtons(bar)) {
        CGRect f = [btn convertRect:btn.bounds toView:window];
        BOOL hasLP = (objc_getAssociatedObject(btn, PGBProfileLongPressKey) != nil);
        [report appendFormat:@"nativeTabButton %@ role=%ld id=%@ label=%@ frame=%@ interact=%d hasLP=%d\n",
         NSStringFromClass(btn.class), (long)PGBTabButtonRole(btn),
         btn.accessibilityIdentifier ?: @"", btn.accessibilityLabel ?: @"",
         NSStringFromCGRect(f), btn.userInteractionEnabled, hasLP];
    }


    // Diagnostics for reselection/long-press forwarding: what the
    // original buttons actually are, and which tab-related methods the
    // host exposes.
    NSMutableDictionary<NSString *, UIView *> *originalButtons = [NSMutableDictionary dictionary];
    PGBCollectTabButtons(window, originalButtons);
    for (NSString *identifier in PGBTabIdentifiers()) {
        UIView *button = originalButtons[identifier];
        NSMutableArray<NSString *> *recognizers = [NSMutableArray array];
        for (UIGestureRecognizer *recognizer in button.gestureRecognizers) {
            [recognizers addObject:NSStringFromClass(recognizer.class)];
        }
        NSString *targets = @"-";
        if ([button isKindOfClass:UIControl.class]) {
            NSMutableArray<NSString *> *actions = [NSMutableArray array];
            for (id target in [(UIControl *)button allTargets]) {
                for (NSString *action in [(UIControl *)button
                        actionsForTarget:target
                        forControlEvent:UIControlEventTouchUpInside]) {
                    [actions addObject:[NSString stringWithFormat:@"%@.%@",
                                        NSStringFromClass([target class]), action]];
                }
            }
            targets = [actions componentsJoinedByString:@", "];
        }
        [report appendFormat:@"originalButton %@ class=%@ recognizers=%@ targets=%@\n",
         identifier,
         button ? NSStringFromClass(button.class) : @"nil",
         [recognizers componentsJoinedByString:@", "], targets];
    }
    if (controller) {
        NSMutableArray<NSString *> *methods = [NSMutableArray array];
        Class cls = [controller class];
        while (cls && cls != NSObject.class) {
            unsigned int count = 0;
            Method *list = class_copyMethodList(cls, &count);
            for (unsigned int i = 0; i < count; i++) {
                NSString *name = NSStringFromSelector(method_getName(list[i]));
                NSString *lower = name.lowercaseString;
                if ([lower containsString:@"tab"] || [lower containsString:@"refresh"] ||
                    [lower containsString:@"scrolltotop"]) {
                    [methods addObject:name];
                }
            }
            free(list);
            cls = class_getSuperclass(cls);
        }
        [report appendFormat:@"hostTabMethods=%@\n",
         [methods componentsJoinedByString:@", "]];
    }
    [report appendString:@"\nBOTTOM HIERARCHY\n"];
    NSUInteger visited = 0;
    PGBAppendBottomViews(window, window, 0, report, &visited);

    [report appendString:@"\nLOG\n"];
    @synchronized ([NSObject class]) {
        [report appendString:[PGBLogLines componentsJoinedByString:@"\n"]];
    }
    [report appendString:@"\n"];
    return report;
}

static void PGBShowReport(UIWindow *window) {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSString *report = PGBBuildReport(window);
        UIViewController *presenter = window.rootViewController;
        while (presenter.presentedViewController) presenter = presenter.presentedViewController;
        if (!presenter) return;

        UIViewController *sheet = [UIViewController new];
        sheet.modalPresentationStyle = UIModalPresentationFormSheet;
        sheet.view.backgroundColor = UIColor.systemBackgroundColor;

        UITextView *textView = [[UITextView alloc] initWithFrame:CGRectZero];
        textView.translatesAutoresizingMaskIntoConstraints = NO;
        textView.editable = NO;
        textView.selectable = YES;
        textView.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
        textView.text = report;
        [sheet.view addSubview:textView];

        UIButton *copyButton = [UIButton buttonWithType:UIButtonTypeSystem];
        copyButton.translatesAutoresizingMaskIntoConstraints = NO;
        [copyButton setTitle:PGBLocalizedUIString(@"copy") forState:UIControlStateNormal];
        [copyButton addAction:[UIAction actionWithHandler:^(__unused UIAction *action) {
            UIPasteboard.generalPasteboard.string = report;
            [copyButton setTitle:PGBLocalizedUIString(@"copied") forState:UIControlStateNormal];
        }] forControlEvents:UIControlEventTouchUpInside];
        [sheet.view addSubview:copyButton];

        UIButton *closeButton = [UIButton buttonWithType:UIButtonTypeSystem];
        closeButton.translatesAutoresizingMaskIntoConstraints = NO;
        [closeButton setTitle:PGBLocalizedUIString(@"close") forState:UIControlStateNormal];
        __weak UIViewController *weakSheet = sheet;
        [closeButton addAction:[UIAction actionWithHandler:^(__unused UIAction *action) {
            [weakSheet dismissViewControllerAnimated:YES completion:nil];
        }] forControlEvents:UIControlEventTouchUpInside];
        [sheet.view addSubview:closeButton];

        [NSLayoutConstraint activateConstraints:@[
            [closeButton.topAnchor constraintEqualToAnchor:sheet.view.safeAreaLayoutGuide.topAnchor constant:8],
            [closeButton.leadingAnchor constraintEqualToAnchor:sheet.view.leadingAnchor constant:16],
            [copyButton.topAnchor constraintEqualToAnchor:sheet.view.safeAreaLayoutGuide.topAnchor constant:8],
            [copyButton.trailingAnchor constraintEqualToAnchor:sheet.view.trailingAnchor constant:-16],
            [textView.topAnchor constraintEqualToAnchor:copyButton.bottomAnchor constant:8],
            [textView.leadingAnchor constraintEqualToAnchor:sheet.view.leadingAnchor constant:12],
            [textView.trailingAnchor constraintEqualToAnchor:sheet.view.trailingAnchor constant:-12],
            [textView.bottomAnchor constraintEqualToAnchor:sheet.view.bottomAnchor constant:-12],
        ]];
        [presenter presentViewController:sheet animated:YES completion:nil];
    });
}

#pragma mark - Scroll minimisation

static NSTimeInterval PGBLastMinimizeToggleTime = 0;

static void PGBHandleScrollViewBoundsChange(UIScrollView *scrollView) {
    UIWindow *window = scrollView.window;
    if (!window || !window.isKeyWindow) return;
    if (!PGBIsEnabled()) return;
    if (!PGBIsScrollMinimizeEnabled()) {
        objc_setAssociatedObject(scrollView, PGBScrollLastYKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(scrollView, PGBScrollAccumYKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (PGBIsBarMinimized(window)) PGBSetBarMinimized(window, NO, YES);
        return;
    }
    UITabBar *bar = objc_getAssociatedObject(window, PGBBarKey);
    UIView *leftBar = objc_getAssociatedObject(window, PGBLeftBarKey);
    UIView *rightBar = objc_getAssociatedObject(window, PGBRightBarKey);
    BOOL anyBarVisible = (bar && !bar.hidden) ||
                         (leftBar && !leftBar.hidden) ||
                         (rightBar && !rightBar.hidden);
    if (!anyBarVisible) return;
    if (scrollView.tag == PGBBarTag ||
        (bar && [scrollView isDescendantOfView:bar]) ||
        (leftBar && [scrollView isDescendantOfView:leftBar]) ||
        (rightBar && [scrollView isDescendantOfView:rightBar])) {
        return;
    }
    if (scrollView.pagingEnabled) return;
    if (CGRectGetWidth(scrollView.bounds) <= 200 || CGRectGetHeight(scrollView.bounds) <= 200) return;
    if (scrollView.contentSize.height <= scrollView.bounds.size.height + 10) return;

    CGFloat newY = scrollView.contentOffset.y;
    NSNumber *lastNum = objc_getAssociatedObject(scrollView, PGBScrollLastYKey);
    objc_setAssociatedObject(scrollView, PGBScrollLastYKey, @(newY), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (!lastNum) return;

    CGFloat dy = newY - lastNum.doubleValue;
    if (fabs(dy) < 0.5) return;

    CGFloat top = -MAX(scrollView.adjustedContentInset.top,
                       scrollView.contentInset.top + scrollView.safeAreaInsets.top);
    if (newY <= top + 4.0) {
        objc_setAssociatedObject(scrollView, PGBScrollAccumYKey, @0, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (PGBIsBarMinimized(window)) {
            PGBLastMinimizeToggleTime = NSDate.date.timeIntervalSince1970;
            PGBSetBarMinimized(window, NO, YES);
        }
        return;
    }

    if (!scrollView.isDragging && !scrollView.isDecelerating) return;

    CGFloat maxY = MAX(top, scrollView.contentSize.height - scrollView.bounds.size.height +
                            scrollView.adjustedContentInset.bottom);
    if (newY >= maxY - 4.0 && dy < 0) return;

    CGFloat accum = [objc_getAssociatedObject(scrollView, PGBScrollAccumYKey) doubleValue];
    if ((dy > 0 && accum < 0) || (dy < 0 && accum > 0)) accum = 0;
    accum += dy;

    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    if (now - PGBLastMinimizeToggleTime >= 0.35) {
        if (accum > 24.0 && newY > top + 20.0 && !PGBIsBarMinimized(window)) {
            accum = 0;
            PGBLastMinimizeToggleTime = now;
            PGBSetBarMinimized(window, YES, YES);
        } else if (accum < -18.0 && PGBIsBarMinimized(window)) {
            accum = 0;
            PGBLastMinimizeToggleTime = now;
            PGBSetBarMinimized(window, NO, YES);
        }
    }
    objc_setAssociatedObject(scrollView, PGBScrollAccumYKey, @(accum), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

#pragma mark - Bootstrap

@interface PGBBootstrap : NSObject
@end

@implementation PGBBootstrap

+ (void)load {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Method original = class_getInstanceMethod(UIWindow.class, @selector(layoutSubviews));
        if (!original) return;
        IMP originalIMP = method_getImplementation(original);
        IMP replacement = imp_implementationWithBlock(^(UIWindow *window) {
            ((void (*)(id, SEL))originalIMP)(window, @selector(layoutSubviews));
            if (window.isKeyWindow) PGBScheduleSync(window);
        });
        method_setImplementation(original, replacement);

        Method scrollSetBounds = class_getInstanceMethod(UIScrollView.class, @selector(setBounds:));
        if (scrollSetBounds) {
            IMP origSetBounds = method_getImplementation(scrollSetBounds);
            IMP newSetBounds = imp_implementationWithBlock(^(UIScrollView *scrollView, CGRect bounds) {
                ((void (*)(id, SEL, CGRect))origSetBounds)(scrollView, @selector(setBounds:), bounds);
                PGBHandleScrollViewBoundsChange(scrollView);
            });
            method_setImplementation(scrollSetBounds, newSetBounds);
        }

        [NSNotificationCenter.defaultCenter
            addObserverForName:UIApplicationDidBecomeActiveNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(__unused NSNotification *note) {
                        UIWindow *window = UIApplication.sharedApplication.keyWindow;
                        if (window) PGBSyncWindow(window, YES);
                    }];
        // Layout alone does not always fire after returning from a detail
        // page or dismissing a sheet, which left the bar hidden. A slow
        // periodic sync is the safety net; it is cheap because sync uses
        // the cached container subtree and throttles itself.
        [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES
                                          block:^(__unused NSTimer *timer) {
            UIWindow *window = UIApplication.sharedApplication.keyWindow;
            if (window) PGBSyncWindow(window, NO);
        }];
        PGBWriteLog([NSString stringWithFormat:@"loaded v%@", PGBVersion]);
    });
}

@end
