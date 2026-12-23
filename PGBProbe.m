#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <string.h>

static BOOL PGBProbeHasDumped = NO;
static UIButton *PGBProbeButton = nil;

static void PGBAppendRuntimeInfo(UIView *view, NSMutableString *output) {
    UIView *cursor = view;
    NSUInteger level = 0;
    while (cursor && level < 6) {
        [output appendFormat:@"    runtime[%lu] %@\n", (unsigned long)level, NSStringFromClass(cursor.class)];
        Class cls = cursor.class;
        NSUInteger shown = 0;
        while (cls && cls != UIView.class && shown < 24) {
            unsigned int count = 0;
            Method *methods = class_copyMethodList(cls, &count);
            for (unsigned int i = 0; i < count && shown < 24; i++) {
                SEL sel = method_getName(methods[i]);
                NSString *name = NSStringFromSelector(sel);
                NSString *lower = name.lowercaseString;
                if ([lower containsString:@"tab"] || [lower containsString:@"select"] ||
                    [lower containsString:@"route"] || [lower containsString:@"navigat"] ||
                    [lower containsString:@"activate"] || [lower containsString:@"click"] ||
                    [lower containsString:@"touch"] || [lower containsString:@"action"]) {
                    [output appendFormat:@"      %@ %@\n", NSStringFromClass(cls), name];
                    shown++;
                }
            }
            free(methods);
            cls = class_getSuperclass(cls);
        }
        for (UIGestureRecognizer *gesture in cursor.gestureRecognizers) {
            @try {
                NSArray *targets = [gesture valueForKey:@"_targets"];
                for (id wrapper in targets) {
                    id target = [wrapper valueForKey:@"target"];
                    id action = [wrapper valueForKey:@"action"];
                    [output appendFormat:@"      gestureTarget %@ %@ action=%@\n",
                     NSStringFromClass([target class]), target, action];
                }
            } @catch (__unused NSException *exception) {}
        }
        cursor = cursor.superview;
        level++;
    }
}

static void PGBAppendControllerInfo(UIViewController *controller, NSMutableString *output, NSUInteger depth) {
    if (!controller || depth > 5) return;
    NSString *indent = [@"" stringByPaddingToLength:depth * 2 withString:@" " startingAtIndex:0];
    [output appendFormat:@"%@controller %@\n", indent, NSStringFromClass(controller.class)];
    Class cls = controller.class;
    NSUInteger shown = 0;
    while (cls && cls != UIViewController.class && shown < 48) {
        unsigned int count = 0;
        Method *methods = class_copyMethodList(cls, &count);
        for (unsigned int i = 0; i < count && shown < 48; i++) {
            NSString *name = NSStringFromSelector(method_getName(methods[i]));
            NSString *lower = name.lowercaseString;
            if ([lower containsString:@"tab"] || [lower containsString:@"select"] ||
                [lower containsString:@"route"] || [lower containsString:@"navigat"] ||
                [lower containsString:@"screen"] || [lower containsString:@"page"] ||
                [lower containsString:@"switch"] || [lower containsString:@"show"] ||
                [lower containsString:@"open"]) {
                [output appendFormat:@"%@  %@ %@\n", indent, NSStringFromClass(cls), name];
                shown++;
            }
        }
        free(methods);
        cls = class_getSuperclass(cls);
    }
    for (UIViewController *child in controller.childViewControllers) PGBAppendControllerInfo(child, output, depth + 1);
}

static void PGBAppendView(UIView *view, UIWindow *window, NSUInteger depth, NSMutableString *output, NSUInteger *visited) {
    if (!view || *visited >= 500) return;

    CGRect frame = [view convertRect:view.bounds toView:window];
    CGFloat h = CGRectGetHeight(window.bounds);
    BOOL nearBottom = CGRectGetMaxY(frame) >= h * 0.58 && CGRectGetMinY(frame) <= h;
    if (nearBottom) {
        NSUInteger indentCount = MIN(depth * 2, 48);
        NSString *indent = [@"" stringByPaddingToLength:indentCount withString:@" " startingAtIndex:0];
        [output appendFormat:@"%@%@ frame=(%.1f, %.1f, %.1f, %.1f) hidden=%d alpha=%.2f interaction=%d\n",
         indent, NSStringFromClass(view.class), frame.origin.x, frame.origin.y, frame.size.width, frame.size.height,
         view.hidden, view.alpha, view.userInteractionEnabled];
        if (view.accessibilityLabel.length || view.accessibilityIdentifier.length || view.accessibilityValue.length) {
            [output appendFormat:@"%@  accessibility label=%@ identifier=%@ value=%@ traits=0x%llx\n", indent,
             view.accessibilityLabel ?: @"", view.accessibilityIdentifier ?: @"", view.accessibilityValue ?: @"",
             (unsigned long long)view.accessibilityTraits];
        }
        if ([view.accessibilityIdentifier hasPrefix:@"tab-bar-button-"]) PGBAppendRuntimeInfo(view, output);
        if ([view isKindOfClass:UIControl.class]) {
            UIControl *control = (UIControl *)view;
            [output appendFormat:@"%@  control %@ enabled=%d selected=%d actions={\n", indent,
             NSStringFromClass(control.class), control.enabled, control.selected];
            for (id target in control.allTargets) {
                for (NSString *action in [control actionsForTarget:target forControlEvent:UIControlEventAllEvents]) {
                    [output appendFormat:@"%@    target=%@ action=%@\n", indent, NSStringFromClass([target class]), action];
                }
            }
            [output appendFormat:@"%@  }\n", indent];
        }
        for (UIGestureRecognizer *gesture in view.gestureRecognizers) {
            NSMutableArray<NSString *> *actions = [NSMutableArray array];
            unsigned int methodCount = 0;
            Method *methods = class_copyMethodList(gesture.class, &methodCount);
            for (unsigned int i = 0; i < methodCount; i++) {
                SEL selector = method_getName(methods[i]);
                if (sel_getName(selector) && strstr(sel_getName(selector), "handle") != NULL) {
                    [actions addObject:NSStringFromSelector(selector)];
                }
            }
            free(methods);
            [output appendFormat:@"%@  gesture=%@ state=%ld actions=%@\n", indent,
             NSStringFromClass(gesture.class), (long)gesture.state, actions];
        }
        (*visited)++;
    }

    for (UIView *child in view.subviews) PGBAppendView(child, window, depth + 1, output, visited);
}

static NSString *PGBCreateHierarchyReport(void) {
        NSMutableString *report = [NSMutableString stringWithString:@"Pinterest bottom view hierarchy\n"];
        [report appendFormat:@"iOS %@\n", UIDevice.currentDevice.systemVersion];
        [report appendString:@"\nCONTROLLER METHODS\n"];
        PGBAppendControllerInfo(UIApplication.sharedApplication.keyWindow.rootViewController, report, 0);

        NSArray<UIWindow *> *windows = UIApplication.sharedApplication.windows;
        if (@available(iOS 13.0, *)) {
            NSMutableArray<UIWindow *> *sceneWindows = [NSMutableArray array];
            for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
                if (![scene isKindOfClass:UIWindowScene.class]) continue;
                [sceneWindows addObjectsFromArray:((UIWindowScene *)scene).windows];
            }
            if (sceneWindows.count) windows = sceneWindows;
        }

        for (UIWindow *window in windows) {
            if (window.hidden || window.alpha < 0.01) continue;
            [report appendFormat:@"\nWINDOW %@ bounds=(%.1f, %.1f, %.1f, %.1f) safeBottom=%.1f root=%@\n",
             NSStringFromClass(window.class), window.bounds.origin.x, window.bounds.origin.y,
             window.bounds.size.width, window.bounds.size.height, window.safeAreaInsets.bottom,
             NSStringFromClass(window.rootViewController.class)];
            NSUInteger visited = 0;
            PGBAppendView(window, window, 0, report, &visited);
        }

        NSLog(@"[PGBProbe]\n%@", report);
        NSError *error = nil;
        NSURL *documents = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject;
        NSURL *destination = [documents URLByAppendingPathComponent:@"PGBHierarchy.txt"];
        if (![report writeToURL:destination atomically:YES encoding:NSUTF8StringEncoding error:&error]) {
            NSLog(@"[PGBProbe] Failed to write report: %@", error);
        } else {
            NSLog(@"[PGBProbe] Report saved at %@", destination.path);
        }
        return report;
}

static UIWindow *PGBActiveWindow(void) {
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class] || scene.activationState != UISceneActivationStateForegroundActive) continue;
            for (UIWindow *window in ((UIWindowScene *)scene).windows) {
                if (window.isKeyWindow) return window;
            }
        }
    }
    return UIApplication.sharedApplication.keyWindow;
}

static void PGBShowReport(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *window = PGBActiveWindow();
        if (!window) return;
        NSString *report = PGBCreateHierarchyReport();
        UIViewController *presenter = window.rootViewController;
        while (presenter.presentedViewController) presenter = presenter.presentedViewController;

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

        [NSLayoutConstraint activateConstraints:@[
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

static void PGBInstallButton(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *window = PGBActiveWindow();
        if (!window) return;
        if (PGBProbeButton && PGBProbeButton.window) return;

        PGBProbeButton = [UIButton buttonWithType:UIButtonTypeSystem];
        PGBProbeButton.frame = CGRectMake(14, 70, 118, 42);
        PGBProbeButton.backgroundColor = [UIColor colorWithRed:0.12 green:0.12 blue:0.14 alpha:0.88];
        PGBProbeButton.layer.cornerRadius = 12;
        PGBProbeButton.layer.zPosition = 100000;
        [PGBProbeButton setTitle:@"扫描底栏" forState:UIControlStateNormal];
        [PGBProbeButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        PGBProbeButton.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
        [PGBProbeButton addAction:[UIAction actionWithHandler:^(__unused UIAction *action) {
            PGBShowReport();
        }] forControlEvents:UIControlEventTouchUpInside];
        [window addSubview:PGBProbeButton];
    });
}

@interface PGBProbeBootstrap : NSObject
@end

@implementation PGBProbeBootstrap

+ (void)load {
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification
                                                    object:nil
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(__unused NSNotification *note) {
        PGBProbeHasDumped = NO;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ PGBInstallButton(); });
    }];
}

@end
