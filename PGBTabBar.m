// PGBTabBar — Pinterest liquid-glass bottom bar replacement (step 1).
//
// Route: replace Pinterest's custom bottom bar with a native UITabBar so the
// system provides the Liquid Glass surface, lens and drag selection. This
// step only does the skeleton, narrowly:
//   * locate the original bar as the common superview of the three
//     accessibility-identified tab buttons and hide that one container;
//   * install the native bar with SF Symbol icons (no frozen screenshots,
//     no manual appearance override — the system glass must not be masked);
//   * forward taps to the host controller's setSelectedIndex: and log the
//     host state before/after so the index mapping is verified on device;
//   * follow the host's isPINTabBarHidden and presented controllers;
//   * three-finger long-press toggles the tweak off and fully restores the
//     original bar (persisted), so a broken build can never strand the user.
//
// Not yet (later steps): reselection semantics, selected-state/icon/avatar/
// badge fidelity, original long-press forwarding, scroll minimisation.

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

static const void *PGBBarKey = &PGBBarKey;
static const void *PGBDelegateKey = &PGBDelegateKey;
static const void *PGBToggleTargetKey = &PGBToggleTargetKey;
static const void *PGBSyncScheduledKey = &PGBSyncScheduledKey;
static const NSInteger PGBBarTag = 0x504742; // "PGB"
static NSString *const PGBEnabledDefaultsKey = @"PGBEnabled";

static NSArray<NSString *> *PGBTabIdentifiers(void) {
    return @[@"tab-bar-button-home", @"tab-bar-button-search", @"tab-bar-button-profile"];
}

#pragma mark - Logging / settings

static void PGBWriteLog(NSString *message) {
    NSLog(@"[PGBTabBar] %@", message);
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

#pragma mark - Host controller access (all dynamic, no private headers)

static id PGBCallObject(id target, NSString *selectorName) {
    if (!target) return nil;
    SEL selector = sel_registerName(selectorName.UTF8String);
    if (![target respondsToSelector:selector]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(target, selector);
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

#pragma mark - Native bar

static CGRect PGBBarFrame(UIWindow *window) {
    // Matches the original buttons' centre (scan: buttons y=788 h=52, centre
    // 814 on an 874pt window). The system insets its floating platter inside
    // this frame; do not inset again.
    CGFloat height = 78.0;
    CGFloat bottomInset = 10.0;
    return CGRectMake(12.0, CGRectGetHeight(window.bounds) - height - bottomInset,
                      CGRectGetWidth(window.bounds) - 24.0, height);
}

@interface PGBTabDelegate : NSObject <UITabBarDelegate>
@property (nonatomic, weak) UIWindow *window;
@property (nonatomic, weak) id hostController;
@end

static void PGBSyncWindow(UIWindow *window, BOOL force);

@implementation PGBTabDelegate

- (void)tabBar:(UITabBar *)tabBar didSelectItem:(UITabBarItem *)item {
    NSUInteger index = [tabBar.items indexOfObject:item];
    if (index == NSNotFound) return;

    id controller = self.hostController;
    if (!controller && self.window.rootViewController) {
        controller = PGBFindTabController(self.window.rootViewController, [NSMutableSet set]);
        self.hostController = controller;
    }

    BOOL foundIndex = NO;
    NSUInteger before = PGBHostSelectedIndex(controller, &foundIndex);
    id selectedTab = PGBCallObject(controller, @"selectedTab");
    PGBWriteLog([NSString stringWithFormat:
        @"tap %@ index=%lu reselected=%d host=%@ selectedIndexBefore=%@ selectedTabBefore=%@",
        item.accessibilityIdentifier, (unsigned long)index,
        (foundIndex && before == index),
        controller ? NSStringFromClass([controller class]) : @"nil",
        foundIndex ? @(before) : @"unknown",
        selectedTab ?: @"nil"]);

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
        PGBWriteLog([NSString stringWithFormat:@"after tap index=%lu selectedIndex=%@ selectedTab=%@",
                     (unsigned long)index,
                     foundAfter ? @(after) : @"unknown",
                     PGBCallObject(weakController, @"selectedTab") ?: @"nil"]);
        if (self.window) PGBSyncWindow(self.window, YES);
    });
}

@end

static UITabBar *PGBInstallBar(UIWindow *window, NSArray<UIView *> *buttons) {
    UITabBar *bar = [[UITabBar alloc] initWithFrame:PGBBarFrame(window)];
    bar.tag = PGBBarTag;
    bar.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleTopMargin;
    bar.itemPositioning = UITabBarItemPositioningFill;
    // No appearance/background/corner overrides: on iOS 26+ the system
    // Liquid Glass platter and lens come from the default appearance.
    bar.tintColor = UIColor.labelColor;
    if (@available(iOS 13.0, *)) {
        bar.unselectedItemTintColor = UIColor.secondaryLabelColor;
    }

    NSArray<NSString *> *symbols = @[@"house", @"magnifyingglass", @"bookmark"];
    NSArray<NSString *> *selectedSymbols = @[@"house.fill", @"magnifyingglass", @"bookmark.fill"];
    NSArray<NSString *> *fallbackLabels = @[@"首頁", @"搜尋", @"已儲存"];
    UIImageSymbolConfiguration *config =
        [UIImageSymbolConfiguration configurationWithPointSize:22 weight:UIImageSymbolWeightSemibold];

    NSMutableArray<UITabBarItem *> *items = [NSMutableArray array];
    for (NSUInteger i = 0; i < PGBTabIdentifiers().count; i++) {
        UIImage *image = [UIImage systemImageNamed:symbols[i] withConfiguration:config];
        UIImage *selectedImage = [UIImage systemImageNamed:selectedSymbols[i] withConfiguration:config];
        // Icon-only, like the original bar; the label stays for VoiceOver.
        UITabBarItem *item = [[UITabBarItem alloc] initWithTitle:nil
                                                           image:image
                                                   selectedImage:selectedImage];
        item.accessibilityIdentifier = PGBTabIdentifiers()[i];
        NSString *label = (i < buttons.count) ? buttons[i].accessibilityLabel : nil;
        item.accessibilityLabel = label.length ? label : fallbackLabels[i];
        [items addObject:item];
    }
    bar.items = items;
    bar.selectedItem = items.firstObject;

    PGBTabDelegate *delegate = [PGBTabDelegate new];
    delegate.window = window;
    bar.delegate = delegate;
    objc_setAssociatedObject(window, PGBDelegateKey, delegate, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(window, PGBBarKey, bar, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [window addSubview:bar];
    PGBWriteLog(@"installed native bar (step 1)");
    return bar;
}

#pragma mark - Toggle (recovery switch)

@interface PGBToggleTarget : NSObject
@property (nonatomic, weak) UIWindow *window;
- (void)handleToggle:(UILongPressGestureRecognizer *)recognizer;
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
                         text:enabled ? @"液態玻璃底欄：開" : @"液態玻璃底欄：關（已恢復原底欄）"];
    }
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
    objc_setAssociatedObject(window, PGBToggleTargetKey, target, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

#pragma mark - Sync

static __weak UIView *PGBCachedContainer = nil;
static NSTimeInterval PGBLastSync = 0;
static BOOL PGBLoggedMissingButtons = NO;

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
    PGBCollectTabButtons(window, found);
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

    CGRect frame = PGBBarFrame(window);
    if (!CGRectEqualToRect(bar.frame, frame)) bar.frame = frame;

    BOOL enabled = PGBIsEnabled();
    BOOL hostHiddenFound = NO;
    BOOL hostHidden = PGBCallBool(controller, @"isPINTabBarHidden", &hostHiddenFound);
    BOOL presented = window.rootViewController.presentedViewController != nil;

    // Hide exactly one layer: the original container. When disabled, hand
    // its visibility back to the host instead of forcing it visible.
    container.hidden = enabled ? YES : (hostHiddenFound ? hostHidden : NO);
    bar.hidden = !enabled || (hostHiddenFound && hostHidden) || presented;

    BOOL indexFound = NO;
    NSUInteger hostIndex = PGBHostSelectedIndex(controller, &indexFound);
    if (indexFound && hostIndex < bar.items.count &&
        bar.selectedItem != bar.items[hostIndex]) {
        bar.selectedItem = bar.items[hostIndex];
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
                        UIWindow *window = UIApplication.sharedApplication.keyWindow;
                        if (window) PGBSyncWindow(window, YES);
                    }];
        PGBWriteLog(@"loaded (step 1)");
    });
}

@end
