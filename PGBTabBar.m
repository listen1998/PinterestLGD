// PGBTabBar — Pinterest liquid-glass bottom bar replacement (step 1).
//
// Route: replace Pinterest's custom bottom bar with a native UITabBar so the
// system provides the Liquid Glass surface, lens and drag selection. This
// step only does the skeleton, narrowly:
//   * locate the original bar as the common superview of the three
//     accessibility-identified tab buttons and hide that one container;
//   * install the native bar with Pinterest's own button artwork, captured
//     from the original buttons in each state and cached, plus text labels
//     (no hand-drawn icons, no manual appearance override — the system
//     glass must not be masked);
//   * forward taps to the host controller's setSelectedIndex: and log the
//     host state before/after so the index mapping is verified on device;
//   * follow the host's isPINTabBarHidden and presented controllers;
//   * three-finger long-press toggles the tweak off and fully restores the
//     original bar (persisted), so a broken build can never strand the user;
//   * two-finger long-press opens a diagnostic report (in-memory log plus
//     bottom hierarchy) with a copy button — the log file itself sits in
//     the app sandbox and is not reachable from outside.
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

#pragma mark - Pinterest's own icons (captured, not redrawn)

// The original buttons carry Pinterest's artwork (including the selected
// pill and any profile avatar). Capture each button as-is in whichever
// state it is currently in, cache it on disk, and use the pair as the
// item's image/selectedImage. A state not seen yet falls back to the other
// state until the user visits that tab once; after that both are cached.
static NSMutableDictionary<NSString *, UIImage *> *PGBIconImages = nil;
static NSMutableSet<NSString *> *PGBCapturedIconKeys = nil;

static NSString *PGBIconKey(NSString *identifier, BOOL selected) {
    return [NSString stringWithFormat:@"%@-%@", identifier, selected ? @"selected" : @"unselected"];
}

static NSURL *PGBIconCacheURL(NSString *key) {
    NSURL *docs = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory
                                                       inDomains:NSUserDomainMask].firstObject;
    if (!docs) return nil;
    // v2: v1 cached white-background squares; do not reuse them.
    NSURL *dir = [docs URLByAppendingPathComponent:@"PGBIcons2" isDirectory:YES];
    [NSFileManager.defaultManager createDirectoryAtURL:dir
                           withIntermediateDirectories:YES attributes:nil error:nil];
    return [dir URLByAppendingPathComponent:[key stringByAppendingPathExtension:@"png"]];
}

static UIImage *PGBCropToContent(UIImage *image) {
    CGImageRef cgImage = image.CGImage;
    if (!cgImage) return nil;
    size_t width = CGImageGetWidth(cgImage);
    size_t height = CGImageGetHeight(cgImage);
    if (width == 0 || height == 0) return nil;
    uint8_t *pixels = calloc(width * height * 4, 1);
    if (!pixels) return nil;
    CGContextRef context = CGBitmapContextCreate(pixels, width, height, 8, width * 4,
                                                 CGColorSpaceCreateDeviceRGB(),
                                                 kCGImageAlphaPremultipliedLast);
    if (!context) { free(pixels); return nil; }
    CGContextDrawImage(context, CGRectMake(0, 0, width, height), cgImage);

    // The original buttons are opaque (white in light mode), so alpha
    // cropping alone keeps a white square with a tiny glyph inside.
    // Flood-fill from the edges and clear background-coloured pixels that
    // are connected to the border; enclosed artwork (the white glyph
    // inside the black selected pill, an avatar) is preserved.
    size_t corners[4] = {0, width - 1, (height - 1) * width, height * width - 1};
    int bgR = 0, bgG = 0, bgB = 0;
    for (int i = 0; i < 4; i++) {
        bgR += pixels[corners[i] * 4];
        bgG += pixels[corners[i] * 4 + 1];
        bgB += pixels[corners[i] * 4 + 2];
    }
    bgR /= 4; bgG /= 4; bgB /= 4;
    uint8_t *visited = calloc(width * height, 1);
    size_t *stack = malloc((width * height * 4 + width * 2 + height * 2) * sizeof(size_t));
    if (visited && stack) {
        size_t stackCount = 0;
        for (size_t x = 0; x < width; x++) {
            stack[stackCount++] = x;
            stack[stackCount++] = (height - 1) * width + x;
        }
        for (size_t y = 0; y < height; y++) {
            stack[stackCount++] = y * width;
            stack[stackCount++] = y * width + width - 1;
        }
        while (stackCount > 0) {
            size_t index = stack[--stackCount];
            if (visited[index]) continue;
            visited[index] = 1;
            uint8_t *pixel = &pixels[index * 4];
            int dr = (int)pixel[0] - bgR, dg = (int)pixel[1] - bgG, db = (int)pixel[2] - bgB;
            if (pixel[3] > 8 && dr * dr + dg * dg + db * db > 36 * 36) continue;
            pixel[0] = pixel[1] = pixel[2] = pixel[3] = 0;
            size_t x = index % width, y = index / width;
            if (x > 0) stack[stackCount++] = index - 1;
            if (x + 1 < width) stack[stackCount++] = index + 1;
            if (y > 0) stack[stackCount++] = index - width;
            if (y + 1 < height) stack[stackCount++] = index + width;
        }
    }
    free(visited);
    free(stack);

    CGImageRef cleared = CGBitmapContextCreateImage(context);
    CGContextRelease(context);
    if (!cleared) { free(pixels); return nil; }

    NSInteger minX = (NSInteger)width, minY = (NSInteger)height, maxX = -1, maxY = -1;
    for (size_t y = 0; y < height; y++) {
        for (size_t x = 0; x < width; x++) {
            if (pixels[(y * width + x) * 4 + 3] > 8) {
                if ((NSInteger)x < minX) minX = (NSInteger)x;
                if ((NSInteger)x > maxX) maxX = (NSInteger)x;
                if ((NSInteger)y < minY) minY = (NSInteger)y;
                if ((NSInteger)y > maxY) maxY = (NSInteger)y;
            }
        }
    }
    free(pixels);
    if (maxX < 0) { // Blank snapshot (hidden/transition); retry later.
        CGImageRelease(cleared);
        return nil;
    }

    CGFloat pad = 4;
    CGRect rect = CGRectMake(MAX(minX - pad, 0), MAX(minY - pad, 0),
                             MIN(maxX - minX + 1 + pad * 2, (NSInteger)width),
                             MIN(maxY - minY + 1 + pad * 2, (NSInteger)height));
    CGImageRef cropped = CGImageCreateWithImageInRect(cleared, rect);
    CGImageRelease(cleared);
    if (!cropped) return nil;
    UIImage *result = [UIImage imageWithCGImage:cropped scale:image.scale
                                    orientation:image.imageOrientation];
    CGImageRelease(cropped);
    return result;
}

static UIImage *PGBResizeToHeight(UIImage *image, CGFloat height) {
    if (!image || image.size.height <= 0) return image;
    CGFloat width = image.size.width * height / image.size.height;
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.opaque = NO;
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(width, height) format:format];
    return [renderer imageWithActions:^(__unused UIGraphicsImageRendererContext *context) {
        [image drawInRect:CGRectMake(0, 0, width, height)];
    }];
}

static UIImage *PGBSnapshotButton(UIView *button) {
    if (!button || CGRectIsEmpty(button.bounds)) return nil;
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.opaque = NO;
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:button.bounds.size format:format];
    UIImage *snapshot = [renderer imageWithActions:^(__unused UIGraphicsImageRendererContext *context) {
        [button drawViewHierarchyInRect:button.bounds afterScreenUpdates:NO];
    }];
    UIImage *cropped = PGBCropToContent(snapshot);
    return cropped ? PGBResizeToHeight(cropped, 30) : nil;
}

static void PGBLoadCachedIcons(void) {
    if (!PGBIconImages) PGBIconImages = [NSMutableDictionary dictionary];
    if (!PGBCapturedIconKeys) PGBCapturedIconKeys = [NSMutableSet set];
    for (NSString *identifier in PGBTabIdentifiers()) {
        for (NSNumber *selected in @[@NO, @YES]) {
            NSString *key = PGBIconKey(identifier, selected.boolValue);
            if (PGBIconImages[key]) continue;
            NSURL *url = PGBIconCacheURL(key);
            UIImage *image = url ? [UIImage imageWithContentsOfFile:url.path] : nil;
            if (image) PGBIconImages[key] = image;
        }
    }
}

// Returns YES when a new state was captured and items should be refreshed.
static BOOL PGBCaptureIcons(UIView *container, NSArray<UIView *> *buttons,
                            NSUInteger hostIndex, BOOL hostIndexFound) {
    PGBLoadCachedIcons();
    BOOL changed = NO;
    BOOL wasHidden = container.hidden;
    if (wasHidden) container.hidden = NO; // Same runloop turn; no frame is presented.
    for (NSUInteger i = 0; i < buttons.count; i++) {
        UIView *button = buttons[i];
        NSString *identifier = button.accessibilityIdentifier;
        if (![PGBTabIdentifiers() containsObject:identifier]) continue;
        BOOL traitSelected = (button.accessibilityTraits & UIAccessibilityTraitSelected) != 0;
        BOOL indexSelected = hostIndexFound && hostIndex == i;
        if (hostIndexFound && traitSelected != indexSelected) continue; // Mid-transition.
        BOOL selected = hostIndexFound ? indexSelected : traitSelected;
        NSString *key = PGBIconKey(identifier, selected);
        if ([PGBCapturedIconKeys containsObject:key]) continue;
        UIImage *image = PGBSnapshotButton(button);
        if (!image) continue;
        PGBIconImages[key] = image;
        [PGBCapturedIconKeys addObject:key];
        NSURL *url = PGBIconCacheURL(key);
        if (url) [UIImagePNGRepresentation(image) writeToURL:url atomically:YES];
        PGBWriteLog([NSString stringWithFormat:@"captured icon %@ size=%@",
                     key, NSStringFromCGSize(image.size)]);
        changed = YES;
    }
    container.hidden = wasHidden;
    return changed;
}

static void PGBApplyIcons(UITabBar *bar) {
    PGBLoadCachedIcons();
    for (UITabBarItem *item in bar.items) {
        NSString *identifier = item.accessibilityIdentifier;
        UIImage *unselected = PGBIconImages[PGBIconKey(identifier, NO)];
        UIImage *selected = PGBIconImages[PGBIconKey(identifier, YES)];
        UIImage *image = unselected ?: selected;
        UIImage *selectedImage = selected ?: unselected;
        if (image) item.image = [image imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
        if (selectedImage) {
            item.selectedImage = [selectedImage imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
        }
    }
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
        // Already there (drag selection re-fires, or a reselection).
        // Forwarding again risks re-entering the host transition;
        // reselection semantics are step 2.
        PGBWriteLog(@"tap skipped: host already on this index");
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

    NSArray<NSString *> *fallbackLabels = @[@"首頁", @"搜尋", @"已儲存"];
    NSMutableArray<UITabBarItem *> *items = [NSMutableArray array];
    for (NSUInteger i = 0; i < PGBTabIdentifiers().count; i++) {
        NSString *label = (i < buttons.count) ? buttons[i].accessibilityLabel : nil;
        if (!label.length) label = fallbackLabels[i];
        // Pinterest's own artwork (applied below) plus its text label.
        UITabBarItem *item = [[UITabBarItem alloc] initWithTitle:label
                                                           image:nil
                                                   selectedImage:nil];
        item.accessibilityIdentifier = PGBTabIdentifiers()[i];
        item.accessibilityLabel = label;
        [items addObject:item];
    }
    bar.items = items;
    PGBApplyIcons(bar);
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
                         text:enabled ? @"液態玻璃底欄：開" : @"液態玻璃底欄：關（已恢復原底欄）"];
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
    BOOL captureIndexFound = NO;
    NSUInteger captureIndex = PGBHostSelectedIndex(controller, &captureIndexFound);
    BOOL iconsChanged = PGBCaptureIcons(container, buttons, captureIndex, captureIndexFound);

    UITabBar *bar = objc_getAssociatedObject(window, PGBBarKey);
    if (!bar || bar.superview != window) {
        bar = PGBInstallBar(window, buttons);
    } else if (iconsChanged) {
        PGBApplyIcons(bar);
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

    NSString *visibilityState = [NSString stringWithFormat:
        @"enabled=%d hostHidden=%@ presented=%d barHidden=%d containerHidden=%d",
        enabled, hostHiddenFound ? @(hostHidden) : @"unknown",
        presented, bar.hidden, container.hidden];
    if (![visibilityState isEqualToString:PGBLastVisibilityState]) {
        PGBLastVisibilityState = visibilityState;
        PGBWriteLog([NSString stringWithFormat:@"visibility %@", visibilityState]);
    }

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
    NSMutableString *report = [NSMutableString stringWithString:@"Pinterest Glass Bar report\n"];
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
        [copyButton setTitle:@"复制报告" forState:UIControlStateNormal];
        [copyButton addAction:[UIAction actionWithHandler:^(__unused UIAction *action) {
            UIPasteboard.generalPasteboard.string = report;
            [copyButton setTitle:@"已复制" forState:UIControlStateNormal];
        }] forControlEvents:UIControlEventTouchUpInside];
        [sheet.view addSubview:copyButton];

        UIButton *closeButton = [UIButton buttonWithType:UIButtonTypeSystem];
        closeButton.translatesAutoresizingMaskIntoConstraints = NO;
        [closeButton setTitle:@"关闭" forState:UIControlStateNormal];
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
        // Layout alone does not always fire after returning from a detail
        // page or dismissing a sheet, which left the bar hidden. A slow
        // periodic sync is the safety net; it is cheap because sync uses
        // the cached container subtree and throttles itself.
        [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES
                                          block:^(__unused NSTimer *timer) {
            UIWindow *window = UIApplication.sharedApplication.keyWindow;
            if (window) PGBSyncWindow(window, NO);
        }];
        PGBWriteLog(@"loaded (step 1)");
    });
}

@end
