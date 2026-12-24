// PGBTabBar — Pinterest liquid-glass bottom bar replacement. Version 1.0.0.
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
// Not yet (later steps): badge fidelity, original long-press forwarding,
// scroll minimisation.

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

static const void *PGBBarKey = &PGBBarKey;
static const void *PGBDelegateKey = &PGBDelegateKey;
static const void *PGBToggleTargetKey = &PGBToggleTargetKey;
static const void *PGBSyncScheduledKey = &PGBSyncScheduledKey;
static const void *PGBProfileLongPressKey = &PGBProfileLongPressKey;
static const void *PGBExtraSelectedKey = &PGBExtraSelectedKey;
static const NSInteger PGBBarTag = 0x504742; // "PGB"
static NSString *const PGBVersion = @"1.0.0";
static NSString *const PGBEnabledDefaultsKey = @"PGBEnabled";
static NSString *const PGBBarStyleDefaultsKey = @"PGBBarStyle"; // 0 standard, 1 floating (legacy)
static NSString *const PGBExtraButtonsDefaultsKey = @"PGBExtraButtons";

// Forward declarations (cross-section helpers).
static NSArray<NSString *> *PGBLocalizedTitles(void);
static NSDictionary<NSString *, NSString *> *PGBExtraTitles(void);
static NSString *PGBLocalizedUIString(NSString *key);
static void PGBSyncWindow(UIWindow *window, BOOL force);
static void PGBPresentSettings(UIWindow *window);
static NSArray<UITabBarItem *> *PGBBuildItems(void);
static NSMutableDictionary<NSString *, UIImage *> *PGBCapturedIcons(void);
static UIImage *PGBCaptureButtonIcon(UIView *button);
static UIView *PGBFindViewByIdentifier(UIView *view, NSString *identifier);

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

static NSString *const PGBTabOrderDefaultsKey = @"PGBTabOrder";
static NSString *const PGBTabVisibleDefaultsKey = @"PGBTabVisible";
static NSString *const PGBHideTopRightDefaultsKey = @"PGBHideTopRight";

// All five tab identifiers in default order. The first three Pinterest
// tabs can be reordered but never hidden; the two extra action items
// (home top-right buttons) can be reordered and hidden, hidden by default.
static NSArray<NSString *> *PGBAllTabIdentifiers(void) {
    return @[@"tab-bar-button-home", @"tab-bar-button-search",
             @"extra-create", @"extra-message", @"tab-bar-button-profile"];
}

static NSArray<NSString *> *PGBTabOrder(void) {
    NSArray<NSString *> *saved =
        [NSUserDefaults.standardUserDefaults arrayForKey:PGBTabOrderDefaultsKey];
    NSMutableArray<NSString *> *order = [NSMutableArray array];
    for (NSString *identifier in saved) {
        if ([PGBAllTabIdentifiers() containsObject:identifier] &&
            ![order containsObject:identifier]) {
            [order addObject:identifier];
        }
    }
    for (NSString *identifier in PGBAllTabIdentifiers()) {
        if (![order containsObject:identifier]) [order addObject:identifier];
    }
    return order;
}

static void PGBSetTabOrder(NSArray<NSString *> *order) {
    [NSUserDefaults.standardUserDefaults setObject:order forKey:PGBTabOrderDefaultsKey];
}

static NSSet<NSString *> *PGBVisibleTabs(void) {
    NSArray<NSString *> *saved =
        [NSUserDefaults.standardUserDefaults arrayForKey:PGBTabVisibleDefaultsKey];
    if (!saved) return [NSSet setWithArray:PGBTabIdentifiers()];
    NSMutableSet<NSString *> *visible = [NSMutableSet setWithArray:saved];
    [visible addObjectsFromArray:PGBTabIdentifiers()]; // core tabs always visible
    return visible;
}

static void PGBSetTabVisible(NSString *identifier, BOOL visible) {
    NSMutableSet<NSString *> *set = [PGBVisibleTabs() mutableCopy];
    if (visible) [set addObject:identifier]; else [set removeObject:identifier];
    [NSUserDefaults.standardUserDefaults setObject:set.allObjects
                                            forKey:PGBTabVisibleDefaultsKey];
}

static BOOL PGBHideTopRightEnabled(void) {
    return [NSUserDefaults.standardUserDefaults boolForKey:PGBHideTopRightDefaultsKey];
}

static void PGBSetHideTopRightEnabled(BOOL enabled) {
    [NSUserDefaults.standardUserDefaults setBool:enabled forKey:PGBHideTopRightDefaultsKey];
}

static void PGBRestoreDefaultSettings(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    PGBSetBarStyle(0);
    [defaults removeObjectForKey:PGBTabOrderDefaultsKey];
    [defaults removeObjectForKey:PGBTabVisibleDefaultsKey];
    [defaults removeObjectForKey:PGBHideTopRightDefaultsKey];
    PGBSetEnabled(YES);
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


#pragma mark - Home top-right buttons (extra tab items)

static void PGBCollectTopRightButtons(UIView *view, UIWindow *window,
                                      NSMutableArray<UIView *> *out) {
    for (UIView *subview in view.subviews) {
        if (subview.hidden || subview.alpha < 0.01 || subview.tag == PGBBarTag) continue;
        CGRect frame = [subview convertRect:subview.bounds toView:window];
        // Must be on screen: the home topic tabs live in a horizontal
        // scroll view with x far beyond the window and ids ending -tab.
        BOOL inTopRight = frame.origin.y > 30 && frame.origin.y < 140 &&
            frame.origin.x > window.bounds.size.width * 0.5 &&
            CGRectGetMaxX(frame) <= window.bounds.size.width + 4 &&
            ![subview.accessibilityIdentifier hasSuffix:@"-tab"];
        BOOL buttonSized = frame.size.width >= 28 && frame.size.width <= 80 &&
            frame.size.height >= 28 && frame.size.height <= 80;
        BOOL identified = subview.accessibilityIdentifier.length ||
            subview.accessibilityLabel.length;
        if (inTopRight && buttonSized && identified) {
            BOOL duplicate = NO;
            for (UIView *kept in out) {
                CGRect keptFrame = [kept convertRect:kept.bounds toView:window];
                if (fabs(keptFrame.origin.x - frame.origin.x) < 4 &&
                    fabs(keptFrame.origin.y - frame.origin.y) < 4) { duplicate = YES; break; }
            }
            if (!duplicate) [out addObject:subview];
        }
        PGBCollectTopRightButtons(subview, window, out);
    }
}

static NSArray<UIView *> *PGBTopRightButtons(UIWindow *window) {
    NSMutableArray<UIView *> *candidates = [NSMutableArray array];
    PGBCollectTopRightButtons(window, window, candidates);
    [candidates sortUsingComparator:^NSComparisonResult(UIView *a, UIView *b) {
        CGFloat ax = [a convertRect:a.bounds toView:window].origin.x;
        CGFloat bx = [b convertRect:b.bounds toView:window].origin.x;
        return ax < bx ? NSOrderedAscending : NSOrderedDescending;
    }];
    if (candidates.count > 2) {
        return [candidates subarrayWithRange:NSMakeRange(candidates.count - 2, 2)];
    }
    return candidates;
}

static UIView *PGBFindViewByIdentifier(UIView *view, NSString *identifier) {
    if ([view.accessibilityIdentifier isEqualToString:identifier]) return view;
    for (UIView *subview in view.subviews) {
        UIView *found = PGBFindViewByIdentifier(subview, identifier);
        if (found) return found;
    }
    return nil;
}

static BOOL PGBActivateTopRightButtonBySlot(UIWindow *window, NSUInteger slot);

static BOOL PGBActivateTopRightButton(UIWindow *window, NSString *extraIdentifier) {
    NSString *originalIdentifier =
        [extraIdentifier isEqualToString:@"extra-message"]
            ? @"greeting-header-news-hub-button"
            : @"greeting-header-create-button";
    UIView *original = PGBFindViewByIdentifier(window, originalIdentifier);
    if (original) {
        BOOL wasHidden = original.hidden;
        original.hidden = NO;
        id node = nil;
        @try { node = [original valueForKey:@"asyncdisplaykit_node"]; } @catch (__unused id e) {}
        if (!node) { @try { node = [original valueForKey:@"node"]; } @catch (__unused id e) {} }
        SEL sendActions = sel_registerName("sendActionsForControlEvents:withEvent:");
        BOOL activated = NO;
        if (node && [node respondsToSelector:sendActions]) {
            PGBWriteLog([NSString stringWithFormat:
                @"activating %@ via %@ node %@",
                extraIdentifier, originalIdentifier, NSStringFromClass([node class])]);
            ((void (*)(id, SEL, NSUInteger, id))objc_msgSend)(node, sendActions, (NSUInteger)(1 << 4), nil);
            activated = YES;
        } else if ([original isKindOfClass:UIControl.class]) {
            [(UIControl *)original sendActionsForControlEvents:UIControlEventTouchUpInside];
            activated = YES;
        } else {
            activated = [original accessibilityActivate];
        }
        original.hidden = wasHidden;
        return activated;
    }
    // Not on home: switch to home tab first, then activate the original
    // home top-right button once it exists. Never activate current page's.
    id controller = PGBFindTabController(window.rootViewController, [NSMutableSet set]);
    SEL setIndex = sel_registerName("setSelectedIndex:");
    if (controller && [controller respondsToSelector:setIndex]) {
        ((void (*)(id, SEL, NSUInteger))objc_msgSend)(controller, setIndex, 0);
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        PGBActivateTopRightButton(window, extraIdentifier);
    });
    return YES;
}

static BOOL PGBActivateTopRightButtonBySlot(UIWindow *window, NSUInteger slot) {
    NSArray<UIView *> *buttons = PGBTopRightButtons(window);
    NSMutableArray<NSString *> *descriptions = [NSMutableArray array];
    for (UIView *button in buttons) {
        [descriptions addObject:[NSString stringWithFormat:@"%@ id=%@ label=%@ frame=%@",
            NSStringFromClass(button.class),
            button.accessibilityIdentifier ?: @"", button.accessibilityLabel ?: @"",
            NSStringFromCGRect([button convertRect:button.bounds toView:window])]];
    }
    PGBWriteLog([NSString stringWithFormat:@"top-right candidates: %@",
                 [descriptions componentsJoinedByString:@" | "]]);
    if (slot >= buttons.count) return NO;
    UIView *button = buttons[slot];
    id node = nil;
    @try { node = [button valueForKey:@"asyncdisplaykit_node"]; } @catch (__unused id e) {}
    if (!node) { @try { node = [button valueForKey:@"node"]; } @catch (__unused id e) {} }
    SEL sendActions = sel_registerName("sendActionsForControlEvents:withEvent:");
    if (node && [node respondsToSelector:sendActions]) {
        PGBWriteLog([NSString stringWithFormat:
            @"activating top-right slot %lu node %@ label=%@",
            (unsigned long)slot, NSStringFromClass([node class]),
            button.accessibilityLabel ?: @""]);
        ((void (*)(id, SEL, NSUInteger, id))objc_msgSend)(node, sendActions, (NSUInteger)(1 << 4), nil);
        return YES;
    }
    if ([button isKindOfClass:UIControl.class]) {
        [(UIControl *)button sendActionsForControlEvents:UIControlEventTouchUpInside];
        return YES;
    }
    return [button accessibilityActivate];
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

@interface PGBTabDelegate : NSObject <UITabBarDelegate, UIGestureRecognizerDelegate>
@property (nonatomic, weak) UIWindow *window;
@property (nonatomic, weak) id hostController;
@end

static void PGBSyncWindow(UIWindow *window, BOOL force);
static void PGBPresentSettings(UIWindow *window);

@implementation PGBTabDelegate

- (CGRect)profileItemFrameInWindow {
    UITabBar *bar = objc_getAssociatedObject(self.window, PGBBarKey);
    if (!bar || bar.hidden || !self.window || bar.items.count == 0) return CGRectNull;
    NSUInteger profileIndex = NSNotFound;
    for (NSUInteger i = 0; i < bar.items.count; i++) {
        if ([bar.items[i].accessibilityIdentifier isEqualToString:@"tab-bar-button-profile"]) {
            profileIndex = i; break;
        }
    }
    if (profileIndex == NSNotFound) return CGRectNull;
    CGRect frame = [bar convertRect:bar.bounds toView:self.window];
    CGFloat itemWidth = frame.size.width / (CGFloat)bar.items.count;
    return CGRectMake(frame.origin.x + itemWidth * profileIndex, frame.origin.y,
                      itemWidth, frame.size.height);
}

// The recognizer lives on the window: attached to the bar itself it never
// fired (the system's own tab-bar gestures win). shouldReceiveTouch keeps
// it scoped to the Profile item so it cannot interfere elsewhere.
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
       shouldReceiveTouch:(UITouch *)touch {
    if (gestureRecognizer.view != self.window) return YES; // button-attached
    CGRect profileFrame = [self profileItemFrameInWindow];
    if (CGRectIsNull(profileFrame)) return NO;
    return CGRectContainsPoint(profileFrame, [touch locationInView:self.window]);
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    return YES;
}

- (void)handleProfileLongPress:(UILongPressGestureRecognizer *)recognizer {
    if (recognizer.state != UIGestureRecognizerStateBegan) return;
    PGBWriteLog(@"profile long-press: opening settings");
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
    if (self.window) PGBPresentSettings(self.window);
}

- (void)tabBar:(UITabBar *)tabBar didSelectItem:(UITabBarItem *)item {
    NSString *identifier = item.accessibilityIdentifier;
    if ([identifier hasPrefix:@"extra-"]) {
        PGBWriteLog([NSString stringWithFormat:@"tap %@", identifier]);
        if (self.window) PGBActivateTopRightButton(self.window, identifier);
        // Keep slider on the extra item until another tab is tapped.
        objc_setAssociatedObject(self.window, PGBExtraSelectedKey, identifier,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    NSUInteger index = [PGBTabIdentifiers() indexOfObject:identifier];
    if (index == NSNotFound) return;
    objc_setAssociatedObject(self.window, PGBExtraSelectedKey, nil,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);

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
        item.accessibilityIdentifier, (unsigned long)index,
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
            PGBWriteLog(@"tap skipped: host already on this index");
        }
        return;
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

static NSDictionary<NSString *, NSString *> *PGBExtraTitles(void) {
    NSString *language = PGBPreferredLanguage();
    NSDictionary *components = [NSLocale componentsFromLocaleIdentifier:language];
    NSString *code = components[NSLocaleLanguageCode] ?: @"en";
    if ([code isEqualToString:@"zh"]) {
        NSString *script = components[NSLocaleScriptCode];
        NSString *region = components[NSLocaleCountryCode];
        BOOL traditional = [script isEqualToString:@"Hant"] ||
            [@[@"TW", @"HK", @"MO"] containsObject:region];
        return traditional ? @{@"extra-message": @"訊息", @"extra-create": @"建立"}
                           : @{@"extra-message": @"消息", @"extra-create": @"建立"};
    }
    return @{@"extra-message": @"Messages", @"extra-create": @"Create"};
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
        @"hideTopRight": @{@"zh": @"隐藏首页右上角图标", @"ja": @"右上アイコンを隠す", @"ko": @"오른쪽 위 아이콘 숨기기", @"en": @"Hide home top-right icons"},
        @"tabOrder": @{@"zh": @"底栏标签（拖动排序，勾选显示）", @"ja": @"タブ（ドラッグで並べ替え）", @"ko": @"탭 (드래그 정렬)", @"en": @"Tabs (drag to reorder)"},
        @"alwaysShown": @{@"zh": @"始终显示", @"ja": @"常に表示", @"ko": @"항상 표시", @"en": @"Always shown"},
        @"restoreDefaults": @{@"zh": @"恢复默认设置", @"ja": @"デフォルトに戻す", @"ko": @"기본값 복원", @"en": @"Restore defaults"},
        @"style": @{@"zh": @"底栏效果", @"ja": @"タブバーのスタイル", @"ko": @"탭 바 스타일", @"en": @"Tab bar style"},
        @"standard": @{@"zh": @"标准", @"ja": @"標準", @"ko": @"표준", @"en": @"Standard"},
        @"floating": @{@"zh": @"悬浮（旧版）", @"ja": @"フローティング（旧）", @"ko": @"플로팅 (이전)", @"en": @"Floating (legacy)"},
        @"styleNote": @{@"zh": @"标准：与系统底栏齐平。悬浮：旧版位置，更高、更窄。长按「我的」可随时回来切换。",
                        @"ja": @"標準：システムのタブバーと揃います。フローティング：旧位置で高く狭くなります。「プロフィール」を長押しでいつでも切替できます。",
                        @"ko": @"표준: 시스템 탭 바와 같은 위치. 플로팅: 이전 위치로 더 높고 좁습니다. '프로필'을 길게 눌러 언제든 바꿀 수 있습니다.",
                        @"en": @"Standard aligns with the system tab bar. Floating is the legacy position, higher and narrower. Long-press Profile to switch anytime."},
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
                @"hideTopRight": @"隱藏首頁右上角圖示", @"restoreDefaults": @"恢復預設設定",
                @"tabOrder": @"底欄標籤（拖動排序，勾選顯示）", @"alwaysShown": @"始終顯示",
                @"standard": @"標準", @"floating": @"懸浮（舊版）",
                @"styleNote": @"標準：與系統底欄齊平。懸浮：舊版位置，更高、更窄。長按「我的」可隨時回來切換。",
            };
            if (hant[key]) return hant[key];
        }
    }
    NSDictionary *byLanguage = strings[key];
    return byLanguage[code] ?: byLanguage[@"en"] ?: key;
}


#pragma mark - Settings (long-press Profile)

@interface PGBSettingsViewController : UITableViewController
@property (nonatomic, weak) UIWindow *hostWindow;
@property (nonatomic, strong) NSMutableArray<NSString *> *order;
@end

@implementation PGBSettingsViewController

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = PGBLocalizedUIString(@"settings");
    self.order = [PGBTabOrder() mutableCopy];
    self.tableView.editing = YES; // drag handles for reordering
    self.tableView.allowsSelectionDuringEditing = YES;
}

- (void)pgbClose { [self dismissViewControllerAnimated:YES completion:nil]; }

- (void)applyChange {
    if (self.hostWindow) PGBSyncWindow(self.hostWindow, YES);
}

- (void)styleChanged:(UISegmentedControl *)segmented {
    PGBSetBarStyle(segmented.selectedSegmentIndex);
    PGBWriteLog([NSString stringWithFormat:@"bar style changed to %ld",
                 (long)segmented.selectedSegmentIndex]);
    [self applyChange];
}

- (void)hideTopRightChanged:(UISwitch *)toggle {
    PGBSetHideTopRightEnabled(toggle.on);
    PGBWriteLog([NSString stringWithFormat:@"hide top-right %@", toggle.on ? @"on" : @"off"]);
    [self applyChange];
}

- (void)restoreDefaults {
    PGBRestoreDefaultSettings();
    self.order = [PGBTabOrder() mutableCopy];
    [self.tableView reloadData];
    PGBWriteLog(@"settings restored to defaults");
    [self applyChange];
}

- (NSString *)titleForIdentifier:(NSString *)identifier {
    NSUInteger tabIndex = [PGBTabIdentifiers() indexOfObject:identifier];
    if (tabIndex != NSNotFound) return PGBLocalizedTitles()[tabIndex];
    return PGBExtraTitles()[identifier] ?: identifier;
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 4; }

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case 0: return PGBLocalizedUIString(@"style");
        case 2: return PGBLocalizedUIString(@"tabOrder");
        default: return nil;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return section == 0 ? PGBLocalizedUIString(@"styleNote") : nil;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return section == 2 ? (NSInteger)self.order.count : 1;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    if (indexPath.section == 0) {
        UISegmentedControl *segmented = [[UISegmentedControl alloc]
            initWithItems:@[PGBLocalizedUIString(@"standard"),
                            PGBLocalizedUIString(@"floating")]];
        segmented.selectedSegmentIndex = PGBBarStyle();
        [segmented addTarget:self action:@selector(styleChanged:)
            forControlEvents:UIControlEventValueChanged];
        segmented.translatesAutoresizingMaskIntoConstraints = NO;
        [cell.contentView addSubview:segmented];
        [NSLayoutConstraint activateConstraints:@[
            [segmented.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16],
            [segmented.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-16],
            [segmented.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:10],
            [segmented.bottomAnchor constraintEqualToAnchor:cell.contentView.bottomAnchor constant:-10],
        ]];
    } else if (indexPath.section == 1) {
        cell.textLabel.text = PGBLocalizedUIString(@"hideTopRight");
        UISwitch *toggle = [UISwitch new];
        toggle.on = PGBHideTopRightEnabled();
        [toggle addTarget:self action:@selector(hideTopRightChanged:)
            forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
    } else if (indexPath.section == 2) {
        NSString *identifier = self.order[indexPath.row];
        cell.textLabel.text = [self titleForIdentifier:identifier];
        BOOL isCore = [PGBTabIdentifiers() containsObject:identifier];
        if (isCore) {
            cell.detailTextLabel.text = PGBLocalizedUIString(@"alwaysShown");
            cell.accessoryType = UITableViewCellAccessoryNone;
        } else {
            BOOL visible = [PGBVisibleTabs() containsObject:identifier];
            cell.textLabel.text = [NSString stringWithFormat:@"%@  %@",
                visible ? @"✓" : @"○", [self titleForIdentifier:identifier]];
            cell.accessoryType = UITableViewCellAccessoryNone;
        }
    } else {
        cell.textLabel.text = PGBLocalizedUIString(@"restoreDefaults");
        cell.textLabel.textColor = UIColor.systemRedColor;
        cell.textLabel.textAlignment = NSTextAlignmentCenter;
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 2) {
        NSString *identifier = self.order[indexPath.row];
        if ([PGBTabIdentifiers() containsObject:identifier]) return; // core: cannot hide
        BOOL visible = [PGBVisibleTabs() containsObject:identifier];
        PGBSetTabVisible(identifier, !visible);
        PGBWriteLog([NSString stringWithFormat:@"tab %@ %@",
                     identifier, !visible ? @"shown" : @"hidden"]);
        [tableView reloadRowsAtIndexPaths:@[indexPath]
                         withRowAnimation:UITableViewRowAnimationNone];
        [self applyChange];
    } else if (indexPath.section == 3) {
        [self restoreDefaults];
    }
}

- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    return indexPath.section == 2;
}

- (UITableViewCellEditingStyle)tableView:(UITableView *)tableView
           editingStyleForRowAtIndexPath:(NSIndexPath *)indexPath {
    return UITableViewCellEditingStyleNone;
}

- (BOOL)tableView:(UITableView *)tableView
    shouldIndentWhileEditingRowAtIndexPath:(NSIndexPath *)indexPath {
    return NO;
}

- (BOOL)tableView:(UITableView *)tableView canMoveRowAtIndexPath:(NSIndexPath *)indexPath {
    return indexPath.section == 2;
}

- (NSIndexPath *)tableView:(UITableView *)tableView
    targetIndexPathForMoveFromRowAtIndexPath:(NSIndexPath *)source
                         toProposedIndexPath:(NSIndexPath *)proposed {
    if (proposed.section != 2) {
        return [NSIndexPath indexPathForRow:(proposed.section < 2 ? 0 : (NSInteger)self.order.count - 1)
                                  inSection:2];
    }
    return proposed;
}

- (void)tableView:(UITableView *)tableView
    moveRowAtIndexPath:(NSIndexPath *)source toIndexPath:(NSIndexPath *)destination {
    NSString *identifier = self.order[source.row];
    [self.order removeObjectAtIndex:source.row];
    [self.order insertObject:identifier atIndex:destination.row];
    PGBSetTabOrder(self.order);
    PGBWriteLog([NSString stringWithFormat:@"tab order: %@",
                 [self.order componentsJoinedByString:@","]]);
    [self applyChange];
}

@end

static void PGBPresentSettings(UIWindow *window) {
    UIViewController *top = window.rootViewController;
    while (top.presentedViewController) top = top.presentedViewController;
    if (!top || [top isKindOfClass:PGBSettingsViewController.class]) return;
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
            @[UISheetPresentationControllerDetent.mediumDetent];
        nav.sheetPresentationController.prefersGrabberVisible = YES;
    }
    [top presentViewController:nav animated:YES completion:nil];
}



static NSMutableDictionary<NSString *, UIImage *> *PGBCapturedIcons(void) {
    static NSMutableDictionary<NSString *, UIImage *> *icons;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ icons = [NSMutableDictionary dictionary]; });
    return icons;
}

// Capture Pinterest's own icon artwork from an original button: render,
// flood-fill the background colour in from the edges, crop to the glyph.
static UIImage *PGBCaptureButtonIcon(UIView *button) {
    CGSize size = button.bounds.size;
    if (size.width < 10 || size.height < 10) return nil;
    UIGraphicsBeginImageContextWithOptions(size, NO, 0);
    [button drawViewHierarchyInRect:button.bounds afterScreenUpdates:NO];
    UIImage *snapshot = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    CGImageRef cgImage = snapshot.CGImage;
    if (!cgImage) return nil;
    size_t width = CGImageGetWidth(cgImage), height = CGImageGetHeight(cgImage);
    NSMutableData *pixels = [NSMutableData dataWithLength:width * height * 4];
    CGContextRef context = CGBitmapContextCreate(
        pixels.mutableBytes, width, height, 8, width * 4,
        CGColorSpaceCreateDeviceRGB(),
        (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    if (!context) return nil;
    CGContextDrawImage(context, CGRectMake(0, 0, width, height), cgImage);
    unsigned char *bytes = pixels.mutableBytes;
    // Background = corner colour; clear matching pixels reachable from edges.
    unsigned char bg[4] = {bytes[0], bytes[1], bytes[2], bytes[3]};
    NSMutableData *visited = [NSMutableData dataWithLength:width * height];
    unsigned char *seen = visited.mutableBytes;
    NSMutableArray<NSNumber *> *stack = [NSMutableArray array];
    for (size_t x = 0; x < width; x++) {
        [stack addObject:@(x)];
        [stack addObject:@((height - 1) * width + x)];
    }
    for (size_t y = 0; y < height; y++) {
        [stack addObject:@(y * width)];
        [stack addObject:@(y * width + width - 1)];
    }
    while (stack.count) {
        NSUInteger index = stack.lastObject.unsignedIntegerValue;
        [stack removeLastObject];
        if (seen[index]) continue;
        seen[index] = 1;
        unsigned char *pixel = bytes + index * 4;
        int diff = abs(pixel[0] - bg[0]) + abs(pixel[1] - bg[1]) +
                   abs(pixel[2] - bg[2]) + abs(pixel[3] - bg[3]);
        if (diff > 60) continue;
        pixel[0] = pixel[1] = pixel[2] = pixel[3] = 0;
        size_t x = index % width, y = index / width;
        if (x > 0) [stack addObject:@(index - 1)];
        if (x + 1 < width) [stack addObject:@(index + 1)];
        if (y > 0) [stack addObject:@(index - width)];
        if (y + 1 < height) [stack addObject:@(index + width)];
    }
    size_t minX = width, minY = height, maxX = 0, maxY = 0;
    for (size_t y = 0; y < height; y++) {
        for (size_t x = 0; x < width; x++) {
            if (bytes[(y * width + x) * 4 + 3] > 16) {
                if (x < minX) minX = x;
                if (y < minY) minY = y;
                if (x > maxX) maxX = x;
                if (y > maxY) maxY = y;
            }
        }
    }
    if (maxX <= minX || maxY <= minY) { CGContextRelease(context); return nil; }
    NSUInteger opaque = 0;
    for (size_t i = 0; i < width * height; i++) {
        if (bytes[i * 4 + 3] > 16) opaque++;
    }
    double ratio = (double)opaque / (double)(width * height);
    if (ratio < 0.02 || ratio > 0.60) { CGContextRelease(context); return nil; }
    CGImageRef cropped = CGBitmapContextCreateImage(context);
    CGContextRelease(context);
    CGImageRef glyph = CGImageCreateWithImageInRect(
        cropped, CGRectMake(minX, minY, maxX - minX + 1, maxY - minY + 1));
    CGImageRelease(cropped);
    if (!glyph) return nil;
    UIImage *icon = [UIImage imageWithCGImage:glyph scale:snapshot.scale
                                  orientation:UIImageOrientationUp];
    CGImageRelease(glyph);
    // Normalise to 28pt tall.
    CGFloat scale = 28.0 / icon.size.height;
    CGSize target = CGSizeMake(icon.size.width * scale, 28);
    UIGraphicsBeginImageContextWithOptions(target, NO, 0);
    [icon drawInRect:CGRectMake(0, 0, target.width, target.height)];
    UIImage *resized = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return resized;
}

static NSArray<UITabBarItem *> *PGBBuildItems(void) {
    NSArray<NSString *> *labels = PGBLocalizedTitles();
    NSDictionary<NSString *, NSString *> *extraTitles = PGBExtraTitles();
    NSSet<NSString *> *visible = PGBVisibleTabs();
    NSMutableArray<UITabBarItem *> *items = [NSMutableArray array];
    for (NSString *identifier in PGBTabOrder()) {
        if (![visible containsObject:identifier]) continue;
        UITabBarItem *item;
        NSUInteger tabIndex = [PGBTabIdentifiers() indexOfObject:identifier];
        if (tabIndex != NSNotFound) {
            UIImage *image = [PGBDrawIcon(tabIndex, UIColor.blackColor)
                imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
            UIImage *selectedImage = [PGBDrawIcon(tabIndex, PGBRedColor())
                imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
            item = [[UITabBarItem alloc] initWithTitle:labels[tabIndex]
                                                 image:image
                                         selectedImage:selectedImage];
            item.accessibilityLabel = labels[tabIndex];
        } else {
            // Pinterest's own icon, captured from the original top-right
            // button during sync; SF Symbol only until first capture.
            UIImage *captured = PGBCapturedIcons()[identifier];
            UIImage *image = captured
                ? [captured imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate]
                : [UIImage systemImageNamed:
                      [identifier isEqualToString:@"extra-message"] ? @"bubble.left" : @"plus.square"
                      withConfiguration:[UIImageSymbolConfiguration
                          configurationWithPointSize:22 weight:UIImageSymbolWeightSemibold]];
            item = [[UITabBarItem alloc] initWithTitle:extraTitles[identifier]
                                                 image:image selectedImage:nil];
            item.accessibilityLabel = extraTitles[identifier];
        }
        item.accessibilityIdentifier = identifier;
        [items addObject:item];
    }
    return items;
}

static UITabBar *PGBInstallBar(UIWindow *window, NSArray<UIView *> *buttons) {
    UITabBar *bar = [[UITabBar alloc] initWithFrame:PGBBarFrame(window)];
    bar.tag = PGBBarTag;
    bar.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleTopMargin;
    bar.itemPositioning = UITabBarItemPositioningFill;
    // No appearance/background/corner overrides: on iOS 26+ the system
    // Liquid Glass platter and lens come from the default appearance.
    bar.tintColor = PGBRedColor();
    if (@available(iOS 13.0, *)) {
        bar.unselectedItemTintColor = UIColor.labelColor;
    }
    NSArray<UITabBarItem *> *items = PGBBuildItems();
    bar.items = items;
    bar.selectedItem = items.firstObject;

    PGBTabDelegate *delegate = [PGBTabDelegate new];
    delegate.window = window;
    bar.delegate = delegate;
    if (!objc_getAssociatedObject(window, PGBProfileLongPressKey)) {
        UILongPressGestureRecognizer *profileLongPress =
            [[UILongPressGestureRecognizer alloc] initWithTarget:delegate
                                                        action:@selector(handleProfileLongPress:)];
        profileLongPress.minimumPressDuration = 0.45;
        profileLongPress.cancelsTouchesInView = YES;
        profileLongPress.delegate = delegate;
        [window addGestureRecognizer:profileLongPress];
        objc_setAssociatedObject(window, PGBProfileLongPressKey, profileLongPress,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    objc_setAssociatedObject(window, PGBDelegateKey, delegate, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(window, PGBBarKey, bar, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [window addSubview:bar];
    PGBWriteLog([NSString stringWithFormat:@"installed native bar v%@", PGBVersion]);
    return bar;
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



static BOOL PGBBottomActionBarVisible(UIView *view, UIWindow *window) {
    NSString *identifier = view.accessibilityIdentifier;
    if ([identifier hasPrefix:@"board-tool-"] && !view.hidden && view.alpha > 0.01) {
        CGRect frame = [view convertRect:view.bounds toView:window];
        if (frame.origin.y > window.bounds.size.height - 140) return YES;
    }
    for (UIView *sub in view.subviews) {
        if (sub.tag == PGBBarTag) continue;
        if (PGBBottomActionBarVisible(sub, window)) return YES;
    }
    return NO;
}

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

    // Capture Pinterest's own top-right icons once, and follow the
    // hide-top-right setting.
    BOOL iconsChanged = NO;
    for (NSString *extraIdentifier in @[@"extra-message", @"extra-create"]) {
        NSString *originalIdentifier =
            [extraIdentifier isEqualToString:@"extra-message"]
                ? @"greeting-header-news-hub-button"
                : @"greeting-header-create-button";
        UIView *original = PGBFindViewByIdentifier(window, originalIdentifier);
        if (!original) continue;
        if (!PGBCapturedIcons()[extraIdentifier] && !original.hidden) {
            UIImage *icon = PGBCaptureButtonIcon(original);
            if (icon) {
                PGBCapturedIcons()[extraIdentifier] = icon;
                iconsChanged = YES;
                PGBWriteLog([NSString stringWithFormat:
                    @"captured Pinterest icon for %@ (%@)",
                    extraIdentifier, NSStringFromCGSize(icon.size)]);
            }
        }
        BOOL shouldHide = PGBHideTopRightEnabled();
        if (original.hidden != shouldHide) original.hidden = shouldHide;
    }
    // Rebuild items when order/visibility/icons changed.
    NSMutableArray<NSString *> *expectedIdentifiers = [NSMutableArray array];
    NSSet<NSString *> *visible = PGBVisibleTabs();
    for (NSString *identifier in PGBTabOrder()) {
        if ([visible containsObject:identifier]) [expectedIdentifiers addObject:identifier];
    }
    NSMutableArray<NSString *> *currentIdentifiers = [NSMutableArray array];
    for (UITabBarItem *item in bar.items) {
        [currentIdentifiers addObject:item.accessibilityIdentifier ?: @""];
    }
    if (iconsChanged || ![currentIdentifiers isEqualToArray:expectedIdentifiers]) {
        bar.items = PGBBuildItems();
    }
    // Keep titles in the current system language.
    NSArray<NSString *> *titles = PGBLocalizedTitles();
    NSDictionary<NSString *, NSString *> *extraTitles = PGBExtraTitles();
    for (UITabBarItem *item in bar.items) {
        NSString *title = nil;
        NSUInteger tabIndex = [PGBTabIdentifiers() indexOfObject:item.accessibilityIdentifier];
        if (tabIndex != NSNotFound) title = titles[tabIndex];
        else title = extraTitles[item.accessibilityIdentifier];
        if (title && ![item.title isEqualToString:title]) {
            item.title = title;
            item.accessibilityLabel = title;
        }
    }
    BOOL indexFound = NO;
    NSUInteger hostIndex = PGBHostSelectedIndex(controller, &indexFound);
    NSString *extraSelected = objc_getAssociatedObject(window, PGBExtraSelectedKey);
    if (extraSelected) {
        for (UITabBarItem *item in bar.items) {
            if ([item.accessibilityIdentifier isEqualToString:extraSelected] &&
                bar.selectedItem != item) bar.selectedItem = item;
        }
    } else if (indexFound && hostIndex < PGBTabIdentifiers().count) {
        for (UITabBarItem *item in bar.items) {
            if ([item.accessibilityIdentifier isEqualToString:PGBTabIdentifiers()[hostIndex]] &&
                bar.selectedItem != item) {
                bar.selectedItem = item;
            }
        }
    }

    // Visibility follows the host: Pinterest hides its own bar on detail
    // pages (isPINTabBarHidden) and under presented controllers; mirror
    // that so the glass bar never floats over a Pin closeup.
    BOOL enabled = PGBIsEnabled();
    BOOL hostHiddenFound = NO;
    BOOL hostHidden = PGBCallBool(controller, @"isPINTabBarHidden", &hostHiddenFound);
    BOOL presented = window.rootViewController.presentedViewController != nil;
    // Mirror host visibility: host toggles container.hidden for detail /
    // album pages; we only force alpha/interaction, never hidden, so the
    // host's own logic stays readable.
    container.alpha = enabled ? 0.0 : 1.0;
    container.userInteractionEnabled = !enabled;
    bar.hidden = !enabled || presented || container.hidden || PGBBottomActionBarVisible(window, window);
    bar.frame = PGBBarFrame(window);
    NSString *visibilityState = [NSString stringWithFormat:
        @"enabled=%d hostHidden=%@ presented=%d barHidden=%d",
        enabled, hostHiddenFound ? @(hostHidden) : @"unknown",
        presented, bar.hidden];
    if (![visibilityState isEqualToString:PGBLastVisibilityState]) {
        PGBLastVisibilityState = visibilityState;
        PGBWriteLog([NSString stringWithFormat:@"visibility %@", visibilityState]);
    }

    if (!bar.hidden && window.subviews.lastObject != bar) {
        [window bringSubviewToFront:bar];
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
    [report appendFormat:@"iOS %@ enabled=%d window=%@ bounds=%@ safeBottom=%.1f root=%@\n",
     UIDevice.currentDevice.systemVersion, PGBIsEnabled(),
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
    {
        NSMutableArray<UIView *> *rawTop = [NSMutableArray array];
        // Reuse collector shape but without the on-screen/-tab filters by
        // scanning directly: identified, button-sized, top-right region.
        NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:window];
        while (stack.count) {
            UIView *view = stack.lastObject;
            [stack removeLastObject];
            for (UIView *subview in view.subviews) {
                if (subview.hidden || subview.alpha < 0.01 || subview.tag == PGBBarTag) continue;
                CGRect frame = [subview convertRect:subview.bounds toView:window];
                if (frame.origin.y > 30 && frame.origin.y < 170 &&
                    frame.origin.x > window.bounds.size.width * 0.5 &&
                    CGRectGetMaxX(frame) <= window.bounds.size.width + 4 &&
                    frame.size.width >= 20 && frame.size.width <= 90 &&
                    frame.size.height >= 20 && frame.size.height <= 90 &&
                    (subview.accessibilityIdentifier.length ||
                     subview.accessibilityLabel.length)) {
                    [rawTop addObject:subview];
                }
                [stack addObject:subview];
            }
        }
        for (UIView *button in rawTop) {
            [report appendFormat:@"topCandidate %@ id=%@ label=%@ frame=%@\n",
             NSStringFromClass(button.class),
             button.accessibilityIdentifier ?: @"", button.accessibilityLabel ?: @"",
             NSStringFromCGRect([button convertRect:button.bounds toView:window])];
        }
    }
    for (UIView *button in PGBTopRightButtons(window)) {
        [report appendFormat:@"topRightButton %@ id=%@ label=%@ frame=%@\n",
         NSStringFromClass(button.class),
         button.accessibilityIdentifier ?: @"", button.accessibilityLabel ?: @"",
         NSStringFromCGRect([button convertRect:button.bounds toView:window])];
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

static UIWindow *PGBKeyWindow(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:UIWindowScene.class]) {
            for (UIWindow *window in ((UIWindowScene *)scene).windows) {
                if (window.isKeyWindow) return window;
            }
        }
    }
    return nil;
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

        [NSNotificationCenter.defaultCenter
            addObserverForName:UIApplicationDidBecomeActiveNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(__unused NSNotification *note) {
                        UIWindow *window = PGBKeyWindow();
                        if (window) PGBSyncWindow(window, YES);
                    }];
        // Layout alone does not always fire after returning from a detail
        // page or dismissing a sheet, which left the bar hidden. A slow
        // periodic sync is the safety net; it is cheap because sync uses
        // the cached container subtree and throttles itself.
        [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES
                                          block:^(__unused NSTimer *timer) {
            UIWindow *window = PGBKeyWindow();
            if (window) PGBSyncWindow(window, NO);
        }];
        PGBWriteLog([NSString stringWithFormat:@"loaded v%@", PGBVersion]);
    });
}

@end
