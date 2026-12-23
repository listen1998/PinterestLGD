// PGBTabBar — Pinterest liquid-glass bottom bar replacement (step 1).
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
    CGFloat height = 49.0 + window.safeAreaInsets.bottom;
    return CGRectMake(0.0, CGRectGetHeight(window.bounds) - height,
                      CGRectGetWidth(window.bounds), height);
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
            };
            if (hant[key]) return hant[key];
        }
    }
    NSDictionary *byLanguage = strings[key];
    return byLanguage[code] ?: byLanguage[@"en"] ?: key;
}

static UITabBar *PGBInstallBar(UIWindow *window, NSArray<UIView *> *buttons) {
    UITabBar *bar = [[UITabBar alloc] initWithFrame:PGBBarFrame(window)];
    bar.tag = PGBBarTag;
    bar.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleTopMargin;
    bar.itemPositioning = UITabBarItemPositioningFill;
    // No appearance/background/corner overrides: on iOS 26+ the system
    // Liquid Glass platter and lens come from the default appearance.
    // Selected: Pinterest red. Unselected: black (label colour, so it
    // flips to white in dark mode instead of disappearing).
    bar.tintColor = PGBRedColor();
    if (@available(iOS 13.0, *)) {
        bar.unselectedItemTintColor = UIColor.labelColor;
    }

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

    // Keep titles in the current system language even if it changed
    // while the app was running.
    NSArray<NSString *> *titles = PGBLocalizedTitles();
    for (NSUInteger i = 0; i < bar.items.count && i < titles.count; i++) {
        if (![bar.items[i].title isEqualToString:titles[i]]) {
            bar.items[i].title = titles[i];
            bar.items[i].accessibilityLabel = titles[i];
        }
    }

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
