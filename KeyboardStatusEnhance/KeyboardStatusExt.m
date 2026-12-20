// =============================================================================
// KeyboardStatusExt.m — third-party keyboard extension toolbar + diagnostics
//
// Target: WeChat keyboard (wxkb_plugin / com.tencent.wetype.keyboard) and
// Sogou keyboard extension processes. Runs inside the keyboard extension
// process (UIInputViewController), not the host app.
//
// arm64e build red lines:
//   - no compile-time ObjC classes (system classes only)
//   - no blocks / dispatch_once / block properties
//   - runtime swizzle only via ObjC runtime
//   - CFString / fixups still go through patch_arm64e.py + assert_pac.py
// =============================================================================

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <CoreFoundation/CoreFoundation.h>

#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/stat.h>

static NSString *const kPrefDomain = @"com.wacljcr.keyboardstatus";
static NSString *const kLogTag = @"[KeyboardStatusExt]";
static const NSInteger kBarTag = 0x4B534558;   // KSEX
static const NSInteger kStackTag = 0x4B534559; // KSEY

static NSString *gLogPath = nil;
static BOOL gLogPathTried = NO;

// -----------------------------------------------------------------------------
// Diagnostics log
// -----------------------------------------------------------------------------

static void ksRotateLog(NSString *path) {
    static time_t lastCheck = 0;
    time_t now = time(NULL);
    if (now - lastCheck < 30) return;
    lastCheck = now;
    const char *cp = [path fileSystemRepresentation];
    if (!cp) return;
    struct stat st;
    if (stat(cp, &st) != 0 || st.st_size < 256 * 1024) return;
    NSString *old = [path stringByAppendingString:@".1"];
    rename(cp, [old fileSystemRepresentation]);
}

static NSString *ksLogPath(void) {
    if (gLogPathTried) return gLogPath;
    gLogPathTried = YES;

    NSString *caches = nil;
    NSArray *dirs = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
    if (dirs.count > 0) caches = [dirs objectAtIndex:0];
    if (caches.length == 0) caches = NSTemporaryDirectory();

    // Shared rootfs path first (easy to find in Filza if the extension sandbox
    // allows it). Built at runtime so no full /var/mobile literal is embedded.
    NSString *p2 = [NSString stringWithFormat:@"/%@/%@/%@/%@",
                    @"var", @"mobile", @"Library", @"KeyboardStatusExt.log"];
    NSString *p1 = [caches stringByAppendingPathComponent:@"KeyboardStatusExt.log"];
    NSString *p3 = [NSTemporaryDirectory() stringByAppendingPathComponent:@"KeyboardStatusExt.log"];

    NSArray *candidates = [NSArray arrayWithObjects:p2, p1, p3, nil];
    for (NSString *p in candidates) {
        const char *cp = [p fileSystemRepresentation];
        if (!cp) continue;
        FILE *f = fopen(cp, "a");
        if (f) {
            fclose(f);
            gLogPath = [p copy];
            break;
        }
    }
    return gLogPath;
}

static void ksLog(NSString *fmt, ...) {
    if (!fmt) return;
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);

    NSString *line = [NSString stringWithFormat:@"%@ %@", kLogTag, msg];
    NSLog(@"%@", line);

    NSString *path = ksLogPath();
    if (path.length == 0) return;
    ksRotateLog(path);
    const char *cp = [path fileSystemRepresentation];
    if (!cp) return;
    FILE *f = fopen(cp, "a");
    if (!f) return;

    time_t now = time(NULL);
    struct tm tmv;
    localtime_r(&now, &tmv);
    char tb[64];
    strftime(tb, sizeof(tb), "%Y-%m-%d %H:%M:%S", &tmv);
    fprintf(f, "[%s] %s\n", tb, [msg UTF8String]);
    fclose(f);
}

// -----------------------------------------------------------------------------
// Preferences (same domain/schema as the original KeyboardStatus tweak)
// -----------------------------------------------------------------------------

static id ksPrefObj(NSString *key) {
    CFPreferencesAppSynchronize((__bridge CFStringRef)kPrefDomain);
    CFPropertyListRef v = CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                                    (__bridge CFStringRef)kPrefDomain);
    if (v != NULL) return (__bridge_transfer id)v;
    return nil;
}

static BOOL ksPrefBool(NSString *key, BOOL def) {
    id v = ksPrefObj(key);
    if ([v isKindOfClass:[NSNumber class]]) return [v boolValue];
    if ([v isKindOfClass:[NSString class]]) {
        NSString *s = [(NSString *)v lowercaseString];
        if ([s isEqualToString:@"1"] || [s isEqualToString:@"true"] || [s isEqualToString:@"yes"]) return YES;
        if ([s isEqualToString:@"0"] || [s isEqualToString:@"false"] || [s isEqualToString:@"no"]) return NO;
    }
    return def;
}

static CGFloat ksPrefDouble(NSString *key, CGFloat def) {
    id v = ksPrefObj(key);
    if ([v respondsToSelector:@selector(doubleValue)]) return (CGFloat)[v doubleValue];
    return def;
}

// -----------------------------------------------------------------------------
// Shared state / helpers
// -----------------------------------------------------------------------------

static NSArray *ksDefaultOrder(void) {
    static NSArray *arr = nil;
    if (!arr) {
        arr = [[NSArray alloc] initWithObjects:
               @"showSelectAll", @"showCut", @"showCopy", @"showPaste",
               @"showClipboard", @"showPhrases", @"showCursor", @"showCursorStart",
               @"showCursorEnd", @"showShortDelete", @"showDismiss", @"showDeleteAll",
               @"showUndo", @"showQuickAction", @"showWenyan", @"showGlobe", nil];
    }
    return arr;
}

static BOOL ksShowKey(NSString *key) {
    BOOL def = YES;
    if ([key isEqualToString:@"showQuickAction"] ||
        [key isEqualToString:@"showWenyan"] ||
        [key isEqualToString:@"showCursorStart"] ||
        [key isEqualToString:@"showCursorEnd"]) {
        def = NO;
    }
    return ksPrefBool(key, def);
}

typedef struct {
    BOOL enabled;
    BOOL toolbarEnabled;
    BOOL textMode;
    CGFloat iconSize;
    CGFloat spacing;
    CGFloat xOffset;
} KSExtCfg;

static KSExtCfg ksReadCfg(void) {
    KSExtCfg c;
    c.enabled = ksPrefBool(@"enabled", YES);
    c.toolbarEnabled = ksPrefBool(@"toolbarEnabled", YES);
    c.textMode = ksPrefBool(@"toolbarStyle", NO);
    c.iconSize = ksPrefDouble(@"iconSize", 15.0);
    if (c.iconSize < 11.0) c.iconSize = 11.0;
    if (c.iconSize > 40.0) c.iconSize = 40.0;
    c.spacing = ksPrefDouble(@"toolbarSpacing", 4.0);
    if (c.spacing < 0.0) c.spacing = 0.0;
    if (c.spacing > 24.0) c.spacing = 24.0;
    c.xOffset = ksPrefDouble(@"toolbarX", 0.0);
    return c;
}

static NSArray *ksReadOrder(void) {
    id v = ksPrefObj(@"toolbarOrder");
    if ([v isKindOfClass:[NSArray class]]) return (NSArray *)v;
    return ksDefaultOrder();
}

// -----------------------------------------------------------------------------
// Toolbar actions (added to UIInputViewController via class_addMethod)
// -----------------------------------------------------------------------------

static id<UITextDocumentProxy> ksProxyFor(id self) {
    if (![self isKindOfClass:[UIInputViewController class]]) return nil;
    return [(UIInputViewController *)self textDocumentProxy];
}

static void ksActPaste(id self, SEL _cmd, id sender) {
    id<UITextDocumentProxy> proxy = ksProxyFor(self);
    NSString *s = [[UIPasteboard generalPasteboard] string];
    if (!proxy || s.length == 0) {
        ksLog(@"ACT paste skip proxy=%d len=%lu", proxy != nil, (unsigned long)s.length);
        return;
    }
    [proxy insertText:s];
    ksLog(@"ACT paste len=%lu", (unsigned long)s.length);
}

static void ksActCopy(id self, SEL _cmd, id sender) {
    id<UITextDocumentProxy> proxy = ksProxyFor(self);
    NSString *sel = proxy.selectedText;
    if (!proxy || sel.length == 0) {
        ksLog(@"ACT copy skip proxy=%d len=%lu", proxy != nil, (unsigned long)sel.length);
        return;
    }
    [UIPasteboard generalPasteboard].string = sel;
    ksLog(@"ACT copy len=%lu", (unsigned long)sel.length);
}

static void ksActCut(id self, SEL _cmd, id sender) {
    id<UITextDocumentProxy> proxy = ksProxyFor(self);
    NSString *sel = proxy.selectedText;
    if (!proxy || sel.length == 0) {
        ksLog(@"ACT cut skip proxy=%d len=%lu", proxy != nil, (unsigned long)sel.length);
        return;
    }
    [UIPasteboard generalPasteboard].string = sel;
    [proxy deleteBackward];
    ksLog(@"ACT cut len=%lu", (unsigned long)sel.length);
}

static void ksActCursorLeft(id self, SEL _cmd, id sender) {
    id<UITextDocumentProxy> proxy = ksProxyFor(self);
    if (!proxy) return;
    [proxy adjustTextPositionByCharacterOffset:-1];
    ksLog(@"ACT cursor -1");
}

static void ksActCursorRight(id self, SEL _cmd, id sender) {
    id<UITextDocumentProxy> proxy = ksProxyFor(self);
    if (!proxy) return;
    [proxy adjustTextPositionByCharacterOffset:1];
    ksLog(@"ACT cursor +1");
}

static void ksActShortDelete(id self, SEL _cmd, id sender) {
    id<UITextDocumentProxy> proxy = ksProxyFor(self);
    if (!proxy) return;
    [proxy deleteBackward];
    ksLog(@"ACT shortDelete");
}

static void ksActDeleteAll(id self, SEL _cmd, id sender) {
    id<UITextDocumentProxy> proxy = ksProxyFor(self);
    if (!proxy) return;
    NSString *sel = proxy.selectedText;
    if (sel.length > 0) {
        [proxy deleteBackward];
        ksLog(@"ACT deleteAll selection=%lu", (unsigned long)sel.length);
        return;
    }
    NSString *before = proxy.documentContextBeforeInput;
    NSUInteger n = before.length;
    if (n == 0) {
        ksLog(@"ACT deleteAll noContext");
        return;
    }
    NSUInteger cap = n > 300 ? 300 : n;
    for (NSUInteger i = 0; i < cap; i++) [proxy deleteBackward];
    ksLog(@"ACT deleteAll count=%lu requested=%lu", (unsigned long)cap, (unsigned long)n);
}

static void ksActDismiss(id self, SEL _cmd, id sender) {
    if (![self isKindOfClass:[UIInputViewController class]]) return;
    [(UIInputViewController *)self dismissKeyboard];
    ksLog(@"ACT dismiss");
}

static void ksActGlobe(id self, SEL _cmd, id sender) {
    if (![self isKindOfClass:[UIInputViewController class]]) return;
    [(UIInputViewController *)self advanceToNextInputMode];
    ksLog(@"ACT globe");
}

static void ksInstallActionMethods(void) {
    Class cls = objc_getClass("UIInputViewController");
    if (!cls) return;

    struct {
        const char *name;
        IMP imp;
    } tbl[] = {
        { "ksExtActPaste:", (IMP)ksActPaste },
        { "ksExtActCopy:", (IMP)ksActCopy },
        { "ksExtActCut:", (IMP)ksActCut },
        { "ksExtActCursorLeft:", (IMP)ksActCursorLeft },
        { "ksExtActCursorRight:", (IMP)ksActCursorRight },
        { "ksExtActShortDelete:", (IMP)ksActShortDelete },
        { "ksExtActDeleteAll:", (IMP)ksActDeleteAll },
        { "ksExtActDismiss:", (IMP)ksActDismiss },
        { "ksExtActGlobe:", (IMP)ksActGlobe },
    };
    for (size_t i = 0; i < sizeof(tbl) / sizeof(tbl[0]); i++) {
        SEL s = sel_registerName(tbl[i].name);
        class_addMethod(cls, s, tbl[i].imp, "v@:@");
    }
}

// -----------------------------------------------------------------------------
// Toolbar UI
// -----------------------------------------------------------------------------

static UIButton *ksMakeButton(NSString *title, NSString *imageName, CGFloat iconSize,
                              BOOL textMode, id target, SEL action) {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.tintColor = [UIColor labelColor];
    b.titleLabel.adjustsFontSizeToFitWidth = YES;
    b.titleLabel.minimumScaleFactor = 0.55;
    if (textMode) {
        [b setTitle:title forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:(iconSize + 1.0) weight:UIFontWeightMedium];
    } else {
        UIImageSymbolConfiguration *cfg =
            [UIImageSymbolConfiguration configurationWithPointSize:iconSize weight:UIImageSymbolWeightRegular];
        UIImage *img = [UIImage systemImageNamed:imageName withConfiguration:cfg];
        if (img) {
            [b setImage:img forState:UIControlStateNormal];
        } else {
            [b setTitle:title forState:UIControlStateNormal];
            b.titleLabel.font = [UIFont systemFontOfSize:(iconSize + 1.0) weight:UIFontWeightMedium];
        }
    }
    b.accessibilityLabel = title;
    if (target && action) [b addTarget:target action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}

static void ksRebuildBar(UIInputViewController *vc, UIView *bar, NSArray *order, KSExtCfg cfg) {
    UIView *old = [bar viewWithTag:kStackTag];
    if (old) [old removeFromSuperview];

    UIStackView *stack = [[UIStackView alloc] initWithFrame:CGRectZero];
    stack.tag = kStackTag;
    stack.axis = UILayoutConstraintAxisHorizontal;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.distribution = UIStackViewDistributionFillEqually;
    stack.spacing = cfg.spacing;
    stack.translatesAutoresizingMaskIntoConstraints = YES;
    [bar addSubview:stack];

    NSUInteger count = 0;
    for (id item in order) {
        if (![item isKindOfClass:[NSString class]]) continue;
        NSString *key = (NSString *)item;
        if (!ksShowKey(key)) continue;

        if ([key isEqualToString:@"showCut"]) {
            UIButton *b = ksMakeButton(@"剪切", @"scissors", cfg.iconSize, cfg.textMode,
                                       vc, sel_registerName("ksExtActCut:"));
            [stack addArrangedSubview:b]; count++;
        } else if ([key isEqualToString:@"showCopy"]) {
            UIButton *b = ksMakeButton(@"复制", @"doc.on.doc", cfg.iconSize, cfg.textMode,
                                       vc, sel_registerName("ksExtActCopy:"));
            [stack addArrangedSubview:b]; count++;
        } else if ([key isEqualToString:@"showPaste"]) {
            UIButton *b = ksMakeButton(@"粘贴", @"doc.on.clipboard", cfg.iconSize, cfg.textMode,
                                       vc, sel_registerName("ksExtActPaste:"));
            [stack addArrangedSubview:b]; count++;
        } else if ([key isEqualToString:@"showCursor"]) {
            UIButton *l = ksMakeButton(@"左移", @"arrow.left", cfg.iconSize, cfg.textMode,
                                       vc, sel_registerName("ksExtActCursorLeft:"));
            UIButton *r = ksMakeButton(@"右移", @"arrow.right", cfg.iconSize, cfg.textMode,
                                       vc, sel_registerName("ksExtActCursorRight:"));
            [stack addArrangedSubview:l];
            [stack addArrangedSubview:r];
            count += 2;
        } else if ([key isEqualToString:@"showShortDelete"]) {
            UIButton *b = ksMakeButton(@"短删", @"delete.left", cfg.iconSize, cfg.textMode,
                                       vc, sel_registerName("ksExtActShortDelete:"));
            [stack addArrangedSubview:b]; count++;
        } else if ([key isEqualToString:@"showDismiss"]) {
            UIButton *b = ksMakeButton(@"收起", @"keyboard.chevron.compact.down", cfg.iconSize, cfg.textMode,
                                       vc, sel_registerName("ksExtActDismiss:"));
            [stack addArrangedSubview:b]; count++;
        } else if ([key isEqualToString:@"showDeleteAll"]) {
            UIButton *b = ksMakeButton(@"全删", @"trash", cfg.iconSize, cfg.textMode,
                                       vc, sel_registerName("ksExtActDeleteAll:"));
            [stack addArrangedSubview:b]; count++;
        } else if ([key isEqualToString:@"showGlobe"]) {
            UIButton *b = ksMakeButton(@"切换", @"globe", cfg.iconSize, cfg.textMode,
                                       vc, sel_registerName("ksExtActGlobe:"));
            [stack addArrangedSubview:b]; count++;
        }
        // Unsupported in UIInputViewController: selectAll/undo/phrases/wenyan/quickLaunch/clipboard history.
    }

    bar.hidden = (count == 0);
    ksLog(@"BAR rebuild keys=%lu", (unsigned long)count);
}

static NSString *ksBuildSignature(NSArray *order, KSExtCfg cfg) {
    NSString *joined = [order componentsJoinedByString:@","];
    if (!joined) joined = @"";
    return [NSString stringWithFormat:@"%d|%d|%d|%.1f|%.1f|%.1f|%@",
            cfg.enabled ? 1 : 0, cfg.toolbarEnabled ? 1 : 0, cfg.textMode ? 1 : 0,
            (double)cfg.iconSize, (double)cfg.spacing, (double)cfg.xOffset, joined];
}

static char kDiagKey;
static char kSigKey;

static void ksLogControllerOnce(UIInputViewController *vc) {
    if (objc_getAssociatedObject(vc, &kDiagKey)) return;
    objc_setAssociatedObject(vc, &kDiagKey, [NSNumber numberWithBool:YES],
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    NSBundle *mb = [NSBundle mainBundle];
    ksLog(@"REALKB proc=%@ bundle=%@ path=%@", [[NSProcessInfo processInfo] processName],
          mb.bundleIdentifier, mb.bundlePath);

    UIView *view = vc.view;
    CGRect b = view ? view.bounds : CGRectZero;
    UIEdgeInsets sa = UIEdgeInsetsZero;
    if (@available(iOS 11.0, *)) {
        if (view) sa = view.safeAreaInsets;
    }
    id<UITextDocumentProxy> proxy = vc.textDocumentProxy;
    ksLog(@"VC class=%@ view=%@ bounds=%@ safe=%@ proxy=%d subviews=%lu",
          NSStringFromClass([vc class]),
          view ? NSStringFromClass([view class]) : @"(nil)",
          NSStringFromCGRect(b),
          NSStringFromUIEdgeInsets(sa),
          proxy != nil,
          (unsigned long)view.subviews.count);

    NSUInteger i = 0;
    for (UIView *sv in view.subviews) {
        if (i >= 10) break;
        ksLog(@"  SUB[%lu] %@ frame=%@ hidden=%d autoresize=0x%lx",
              (unsigned long)i, NSStringFromClass([sv class]),
              NSStringFromCGRect(sv.frame), sv.hidden ? 1 : 0,
              (unsigned long)sv.autoresizingMask);
        i++;
    }
}

static BOOL ksShouldSkipSystemShell(void) {
    static int skip = -1;
    if (skip < 0) {
        NSString *name = [[NSProcessInfo processInfo] processName];
        skip = ([name isEqualToString:@"SpringBoard"] || [name isEqualToString:@"Setup"]) ? 1 : 0;
    }
    return skip == 1;
}

static BOOL ksIsPlaceholderController(UIInputViewController *vc) {
    NSString *cls = NSStringFromClass([vc class]);
    if ([cls isEqualToString:@"UICompatibilityInputViewController"]) return YES;
    if ([cls isEqualToString:@"MFContaineeInputViewController"]) return YES;
    if ([cls isEqualToString:@"CKKeyboardContentViewController"]) return YES;
    UIView *view = vc.view;
    if (view) {
        NSString *vcls = NSStringFromClass([view class]);
        if ([vcls rangeOfString:@"Placeholder"].location != NSNotFound) return YES;
        if ([vcls rangeOfString:@"Compatibility"].location != NSNotFound) return YES;
        if ([vcls rangeOfString:@"RemoteKeyboard"].location != NSNotFound) return YES;
        if ([vcls isEqualToString:@"_UIKBCompatInputView"]) return YES;
        if ([vcls isEqualToString:@"TUISystemInputAssistantView"]) return YES;
    }
    return NO;
}

static void ksLayoutController(UIInputViewController *vc) {
    if (!vc || ![vc isKindOfClass:[UIInputViewController class]]) return;
    if (ksShouldSkipSystemShell()) return;
    UIView *view = vc.view;
    if (!view) return;

    // Real keyboard extensions own a live textDocumentProxy. Host-app
    // placeholders (_UIRemoteKeyboardPlaceholderView / UICompatibilityInput-
    // ViewController) have proxy == 0; attaching there only draws a dead layer.
    id<UITextDocumentProxy> proxy = nil;
    @try {
        proxy = vc.textDocumentProxy;
    } @catch (__unused NSException *ex) {
        proxy = nil;
    }
    if (!proxy) return;
    if (ksIsPlaceholderController(vc)) return;

    ksLogControllerOnce(vc);

    KSExtCfg cfg = ksReadCfg();
    NSArray *order = ksReadOrder();
    NSString *sig = ksBuildSignature(order, cfg);

    UIView *bar = [view viewWithTag:kBarTag];
    if (!cfg.enabled || !cfg.toolbarEnabled) {
        if (bar) bar.hidden = YES;
        return;
    }

    if (!bar) {
        bar = [[UIView alloc] initWithFrame:CGRectZero];
        bar.tag = kBarTag;
        bar.backgroundColor = [UIColor secondarySystemBackgroundColor];
        bar.clipsToBounds = YES;
        bar.translatesAutoresizingMaskIntoConstraints = YES;
        [view addSubview:bar];
    }

    NSString *oldSig = objc_getAssociatedObject(vc, &kSigKey);
    if (![oldSig isKindOfClass:[NSString class]] || ![oldSig isEqualToString:sig]) {
        ksRebuildBar(vc, bar, order, cfg);
        objc_setAssociatedObject(vc, &kSigKey, sig, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    UIStackView *stack = (UIStackView *)[bar viewWithTag:kStackTag];
    if (!stack || stack.arrangedSubviews.count == 0) {
        bar.hidden = YES;
        return;
    }
    bar.hidden = NO;

    CGRect b = view.bounds;
    if (b.size.width < 1.0 || b.size.height < 1.0) return;

    UIEdgeInsets insets = UIEdgeInsetsZero;
    if (@available(iOS 11.0, *)) insets = view.safeAreaInsets;
    CGFloat safeBottom = insets.bottom;

    CGFloat barH = cfg.iconSize + 15.0;
    if (barH < 34.0) barH = 34.0;
    if (barH > 44.0) barH = 44.0;
    if (safeBottom > 20.0 && barH > safeBottom) barH = safeBottom;

    CGFloat x = 8.0 + cfg.xOffset;
    if (x < 0.0) x = 0.0;
    if (x > b.size.width - 40.0) x = 8.0;
    CGFloat w = b.size.width - x - 8.0;
    if (w < 40.0) { x = 8.0; w = b.size.width - 16.0; if (w < 1.0) w = b.size.width; }
    CGFloat y = b.size.height - barH;

    CGRect barFrame = CGRectMake(x, y, w, barH);
    if (!CGRectEqualToRect(bar.frame, barFrame)) {
        bar.frame = barFrame;
        ksLog(@"BAR frame=%@ viewBounds=%@ safeBottom=%.1f",
              NSStringFromCGRect(barFrame), NSStringFromCGRect(b), (double)safeBottom);
    }
    stack.frame = CGRectInset(bar.bounds, 2.0, 0.0);
    [stack layoutIfNeeded];
    [view bringSubviewToFront:bar];
}

// -----------------------------------------------------------------------------
// Runtime swizzle for -[UIViewController viewDidLayoutSubviews] + all
// UIInputViewController concrete subclasses that implement their own.
// No blocks, no custom classes.
// -----------------------------------------------------------------------------

#define KS_MAX_HOOKS 64
#define KS_MAX_DEPTH 16

typedef struct {
    Class cls;
    IMP orig;
    BOOL used;
} KSHookEntry;

static KSHookEntry gHooks[KS_MAX_HOOKS];
static int gHookCount = 0;
static Class gActive[KS_MAX_DEPTH];
static int gActiveCount = 0;

static BOOL ksIsSubclass(Class cls, Class parent) {
    if (!cls || !parent) return NO;
    Class c = cls;
    while (c != Nil) {
        if (c == parent) return YES;
        c = class_getSuperclass(c);
    }
    return NO;
}

static BOOL ksClassHasOwnMethod(Class cls, SEL sel) {
    unsigned int n = 0;
    Method *ms = class_copyMethodList(cls, &n);
    BOOL found = NO;
    if (ms) {
        for (unsigned int i = 0; i < n; i++) {
            if (method_getName(ms[i]) == sel) { found = YES; break; }
        }
        free(ms);
    }
    return found;
}

static KSHookEntry *ksFindHook(Class cls) {
    for (int i = 0; i < gHookCount; i++) {
        if (gHooks[i].cls == cls) return &gHooks[i];
    }
    return NULL;
}

static BOOL ksIsActive(Class cls) {
    for (int i = 0; i < gActiveCount; i++) {
        if (gActive[i] == cls) return YES;
    }
    return NO;
}

static void ksLayoutHook(id self, SEL _cmd) {
    Class target = Nil;
    KSHookEntry *ent = NULL;
    Class c = object_getClass(self);
    while (c != Nil) {
        KSHookEntry *e = ksFindHook(c);
        if (e && !ksIsActive(c)) {
            target = c;
            ent = e;
            break;
        }
        c = class_getSuperclass(c);
    }
    if (!ent) return;

    if (ent->orig) {
        if (gActiveCount < KS_MAX_DEPTH) {
            gActive[gActiveCount++] = target;
            ((void (*)(id, SEL))ent->orig)(self, _cmd);
            gActiveCount--;
        }
    }

    if ([self isKindOfClass:[UIInputViewController class]]) {
        ksLayoutController((UIInputViewController *)self);
    }
}

static void ksHookClass(Class cls, SEL sel) {
    if (!cls || !ksClassHasOwnMethod(cls, sel)) return;
    if (gHookCount >= KS_MAX_HOOKS) return;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    IMP orig = method_setImplementation(m, (IMP)ksLayoutHook);
    gHooks[gHookCount].cls = cls;
    gHooks[gHookCount].orig = orig;
    gHooks[gHookCount].used = YES;
    gHookCount++;
    ksLog(@"HOOK %@ -viewDidLayoutSubviews orig=%p", NSStringFromClass(cls), orig);
}

static void ksInstallHooks(void) {
    SEL sel = sel_registerName("viewDidLayoutSubviews");
    Class base = objc_getClass("UIViewController");
    Class input = objc_getClass("UIInputViewController");

    if (base) ksHookClass(base, sel);
    if (input && input != base) ksHookClass(input, sel);

    int n = objc_getClassList(NULL, 0);
    if (n > 0) {
        Class *classes = (Class *)malloc(sizeof(Class) * (size_t)n);
        if (classes) {
            n = objc_getClassList(classes, n);
            for (int i = 0; i < n; i++) {
                Class c = classes[i];
                if (c == base || c == input) continue;
                if (!ksIsSubclass(c, input)) continue;
                ksHookClass(c, sel);
            }
            free(classes);
        }
    }
}

// -----------------------------------------------------------------------------
// Entry point
// -----------------------------------------------------------------------------

__attribute__((constructor)) static void ksExtInit(void) {
    @autoreleasepool {
        ksInstallActionMethods();
        ksInstallHooks();

        NSBundle *mb = [NSBundle mainBundle];
        NSString *proc = [[NSProcessInfo processInfo] processName];
        Class dock = objc_getClass("UIKeyboardDockView");
        Class input = objc_getClass("UIInputViewController");
        ksLog(@"INIT pid=%d prog=%@ bundle=%@ path=%@ inputVC=%d dock=%d hooks=%d log=%@",
              (int)getpid(), proc, mb.bundleIdentifier, mb.bundlePath,
              input != nil, dock != nil, gHookCount, ksLogPath());
        ksLog(@"PREFS enabled=%d toolbarEnabled=%d style=%d icon=%.1f spacing=%.1f x=%.1f",
              ksPrefBool(@"enabled", YES), ksPrefBool(@"toolbarEnabled", YES),
              ksPrefBool(@"toolbarStyle", NO), (double)ksPrefDouble(@"iconSize", 15.0),
              (double)ksPrefDouble(@"toolbarSpacing", 4.0), (double)ksPrefDouble(@"toolbarX", 0.0));
    }
}
