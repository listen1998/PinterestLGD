#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

static const void *PGBInstalledBarKey = &PGBInstalledBarKey;
static const void *PGBHiddenContainerKey = &PGBHiddenContainerKey;

static void PGBWriteLog(NSString *message) {
    NSLog(@"[PGBTabBar] %@", message);
    NSURL *docs = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject;
    NSURL *url = [docs URLByAppendingPathComponent:@"PGBTabBar.log"];
    NSString *line = [message stringByAppendingString:@"\n"];
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:url.path];
    if (handle) { [handle seekToEndOfFile]; [handle writeData:data]; [handle closeFile]; }
    else [data writeToURL:url atomically:YES];
}

static CGRect PGBBarFrame(UIWindow *window) {
    CGFloat height = 78.0;
    CGFloat bottomInset = 10.0;
    return CGRectMake(12.0, CGRectGetHeight(window.bounds) - height - bottomInset,
                      CGRectGetWidth(window.bounds) - 24.0, height);
}

@interface PGBFixedTabBar : UITabBar
@end
@implementation PGBFixedTabBar
- (CGSize)sizeThatFits:(CGSize)size {
    CGSize fitted = [super sizeThatFits:size];
    fitted.height = 78.0;
    return fitted;
}
@end

@interface PGBLocalTabDelegate : NSObject <UITabBarDelegate>
@property(nonatomic, weak) id pinterestTabController;
@end

@implementation PGBLocalTabDelegate
- (void)tabBar:(UITabBar *)tabBar didSelectItem:(UITabBarItem *)item {
    NSUInteger index = [tabBar.items indexOfObject:item];
    id controller = self.pinterestTabController;
    SEL selector = sel_registerName("setSelectedIndex:");
    if (index != NSNotFound && [controller respondsToSelector:selector]) {
        ((void (*)(id, SEL, NSUInteger))objc_msgSend)(controller, selector, index);
        PGBWriteLog([NSString stringWithFormat:@"forwarded %@ to %@ index %lu", item.accessibilityIdentifier, NSStringFromClass([controller class]), (unsigned long)index]);
    } else {
        PGBWriteLog([NSString stringWithFormat:@"forward failed %@ controller=%@ responds=%d", item.accessibilityIdentifier, controller, [controller respondsToSelector:selector]]);
    }
}
@end

static id PGBFindPinterestTabController(UIViewController *controller) {
    if (!controller) return nil;
    if ([NSStringFromClass(controller.class) isEqualToString:@"PINTabBarController"]) return controller;

    SEL accessor = sel_registerName("mainViewTabBarController");
    if ([controller respondsToSelector:accessor]) {
        id result = ((id (*)(id, SEL))objc_msgSend)(controller, accessor);
        if (result && [NSStringFromClass([result class]) isEqualToString:@"PINTabBarController"]) return result;
    }
    for (UIViewController *child in controller.childViewControllers) {
        id result = PGBFindPinterestTabController(child);
        if (result) return result;
    }
    return nil;
}

static UIView *PGBFindViewWithAccessibilityID(UIView *view, NSString *identifier) {
    if ([view.accessibilityIdentifier isEqualToString:identifier]) return view;
    for (UIView *child in view.subviews) {
        UIView *found = PGBFindViewWithAccessibilityID(child, identifier);
        if (found) return found;
    }
    return nil;
}

static UIImage *PGBImageFromView(UIView *view) {
    if (!view || CGRectIsEmpty(view.bounds)) return nil;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:view.bounds.size];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        CGContextSaveGState(context.CGContext);
        CGContextTranslateCTM(context.CGContext, 0, view.bounds.size.height);
        CGContextScaleCTM(context.CGContext, 1, -1);
        [view.layer renderInContext:context.CGContext];
        CGContextRestoreGState(context.CGContext);
    }];
}
static UIView *PGBFindTabContainer(UIView *view, NSMutableSet<NSString *> *found) {
    if ([view.accessibilityIdentifier isEqualToString:@"tab-bar-button-home"] ||
        [view.accessibilityIdentifier isEqualToString:@"tab-bar-button-search"] ||
        [view.accessibilityIdentifier isEqualToString:@"tab-bar-button-profile"]) {
        [found addObject:view.accessibilityIdentifier];
    }
    if (found.count == 3 && CGRectGetWidth(view.bounds) > 300 && view.superview &&
        CGRectGetMinY([view convertRect:view.bounds toView:view.window]) > CGRectGetHeight(view.window.bounds) * 0.75) return view;
    for (UIView *child in view.subviews) {
        UIView *candidate = PGBFindTabContainer(child, found);
        if (candidate) return candidate;
    }
    return nil;
}

static void PGBInstallNativeBar(UIWindow *window) {
    if (!window || !window.rootViewController) return;
    UITabBar *existing = objc_getAssociatedObject(window, PGBInstalledBarKey);
    if (existing && existing.superview == window) {
        existing.frame = PGBBarFrame(window);
        return;
    }

    NSMutableSet<NSString *> *found = [NSMutableSet set];
    UIView *originalContainer = PGBFindTabContainer(window, found);
    NSArray<NSString *> *ids = @[@"tab-bar-button-home", @"tab-bar-button-search", @"tab-bar-button-profile"];
    NSMutableArray<UIImage *> *pinterestIcons = [NSMutableArray array];
    for (NSString *identifier in ids) {
        UIView *source = PGBFindViewWithAccessibilityID(window, identifier);
        UIImage *image = PGBImageFromView(source);
        PGBWriteLog([NSString stringWithFormat:@"icon %@ source=%@ bounds=%@ image=%@", identifier,
                     source ? NSStringFromClass(source.class) : @"nil", NSStringFromCGRect(source.bounds),
                     image ? NSStringFromCGSize(image.size) : @"nil"]);
        [pinterestIcons addObject:image ?: [UIImage new]];
    }
    if (originalContainer) {
        originalContainer.hidden = YES;
        objc_setAssociatedObject(window, PGBHiddenContainerKey, originalContainer, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    UITabBar *bar = [[PGBFixedTabBar alloc] initWithFrame:PGBBarFrame(window)];
    bar.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleTopMargin;
    bar.itemPositioning = UITabBarItemPositioningFill;
    bar.tag = 0x504742;
    bar.translucent = YES;
    bar.backgroundColor = UIColor.clearColor;
    bar.barTintColor = UIColor.clearColor;
    bar.opaque = NO;
    bar.layer.cornerRadius = 24;
    bar.layer.cornerCurve = kCACornerCurveContinuous;
    bar.layer.masksToBounds = YES;
    if (@available(iOS 13.0, *)) {
        bar.backgroundImage = [UIImage new];
        bar.shadowImage = [UIImage new];
        bar.standardAppearance = [[UITabBarAppearance alloc] init];
        bar.standardAppearance.backgroundEffect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThinMaterial];
        bar.standardAppearance.backgroundColor = [UIColor colorWithWhite:1 alpha:0.10];
        bar.scrollEdgeAppearance = bar.standardAppearance;
    }

    NSArray<NSString *> *titles = @[@"首页", @"搜索", @"已储存"];
    NSMutableArray<UITabBarItem *> *items = [NSMutableArray array];
    for (NSUInteger i = 0; i < titles.count; i++) {
        UIImage *icon = pinterestIcons[i];
        UITabBarItem *item = [[UITabBarItem alloc] initWithTitle:titles[i]
                                                          image:[icon imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal]
                                                  selectedImage:[icon imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal]];
        item.accessibilityIdentifier = ids[i];
        [items addObject:item];
    }
    bar.items = items;
    bar.selectedItem = items.firstObject;
    PGBLocalTabDelegate *delegate = [PGBLocalTabDelegate new];
    delegate.pinterestTabController = PGBFindPinterestTabController(window.rootViewController);
    PGBWriteLog([NSString stringWithFormat:@"installed native bar controller=%@ hiddenContainer=%@", delegate.pinterestTabController,
                 originalContainer ? NSStringFromClass(originalContainer.class) : @"not found"]);
    objc_setAssociatedObject(bar, @selector(tabBar:didSelectItem:), delegate, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    bar.delegate = delegate;
    id tabController = delegate.pinterestTabController;
    SEL selectedIndexSelector = sel_registerName("selectedIndex");
    if ([tabController respondsToSelector:selectedIndexSelector]) {
        NSUInteger selectedIndex = ((NSUInteger (*)(id, SEL))objc_msgSend)(tabController, selectedIndexSelector);
        if (selectedIndex < items.count) bar.selectedItem = items[selectedIndex];
    }
    [window addSubview:bar];
    [window bringSubviewToFront:bar];
    objc_setAssociatedObject(window, PGBInstalledBarKey, bar, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

@interface PGBWindowHook : NSObject
@end

@implementation PGBWindowHook

+ (void)load {
    Method original = class_getInstanceMethod(UIWindow.class, @selector(layoutSubviews));
    IMP originalIMP = method_getImplementation(original);
    IMP replacement = imp_implementationWithBlock(^(UIWindow *window) {
        ((void (*)(id, SEL))originalIMP)(window, @selector(layoutSubviews));
        if (window.isKeyWindow) {
            dispatch_async(dispatch_get_main_queue(), ^{ PGBInstallNativeBar(window); });
        }
    });
    method_setImplementation(original, replacement);
}

@end
