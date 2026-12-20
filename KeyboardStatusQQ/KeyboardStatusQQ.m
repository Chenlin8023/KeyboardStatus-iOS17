// =============================================================================
// KeyboardStatusQQ.m — standalone QQ per-app injection dylib
//
// Goal: inject directly into QQ (TrollFools/JailFools) so roothide's app
// blacklist does not block the toolbar, and provide an in-QQ settings panel.
//
// Constraints:
//   - no CydiaSubstrate dependency (ObjC runtime swizzle only)
//   - no compile-time own ObjC classes (settings VC is runtime-created)
//   - no blocks / dispatch_once (arm64e clang19 PAC safety)
//   - settings read from global com.wacljcr.keyboardstatus, local overrides
//     written to QQ's own NSUserDefaults (works inside QQ's sandbox).
// =============================================================================

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <CoreFoundation/CoreFoundation.h>

#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/stat.h>

static NSString *const kPrefDomain = @"com.wacljcr.keyboardstatus";
static NSString *const kLocalPrefix = @"ksqq.";
static NSString *const kLogTag = @"[KeyboardStatusQQ]";
static const NSInteger kQQBarTag = 0x515131; // "QQ1"
static const NSInteger kQQSliderValueBase = 7000;

static NSMutableString *gMemLog = nil;
static NSArray *gLogPaths = nil;
static BOOL gLogPathsReady = NO;
static __weak UIView *gLastDock = nil;

// -----------------------------------------------------------------------------
// Log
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

static void ksPrepareLogPaths(void) {
    if (gLogPathsReady) return;
    gLogPathsReady = YES;

    NSMutableArray *cands = [NSMutableArray array];
    NSMutableArray *ok = [NSMutableArray array];
    NSFileManager *fm = [NSFileManager defaultManager];

    NSString *pLib = [NSString stringWithFormat:@"/%@/%@/%@/%@",
                      @"var", @"mobile", @"Library", @"KeyboardStatusQQ.log"];
    NSString *pDocsOut = [NSString stringWithFormat:@"/%@/%@/%@/%@/%@",
                          @"var", @"mobile", @"Documents", @"KeyboardStatusQQ", @"KeyboardStatusQQ.log"];
    [cands addObject:pLib];
    [cands addObject:pDocsOut];

    NSArray *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    if (docs.count > 0) {
        NSString *dir = [docs objectAtIndex:0];
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        [cands addObject:[dir stringByAppendingPathComponent:@"KeyboardStatusQQ.log"]];
    }
    NSArray *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
    if (caches.count > 0) {
        NSString *dir = [caches objectAtIndex:0];
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        [cands addObject:[dir stringByAppendingPathComponent:@"KeyboardStatusQQ.log"]];
    }
    NSString *tmp = NSTemporaryDirectory();
    if (tmp.length > 0) {
        [cands addObject:[tmp stringByAppendingPathComponent:@"KeyboardStatusQQ.log"]];
    }

    for (NSString *p in cands) {
        const char *cp = [p fileSystemRepresentation];
        if (!cp) continue;
        FILE *f = fopen(cp, "a");
        if (f) {
            fclose(f);
            [ok addObject:[p copy]];
        }
    }
    gLogPaths = [ok copy];
}

static NSString *ksLogPathsText(void) {
    ksPrepareLogPaths();
    if (gLogPaths.count == 0) return @"(没有可写日志文件；请用面板“复制日志到剪贴板”)";
    return [gLogPaths componentsJoinedByString:@"\n"];
}

static void ksLog(NSString *fmt, ...) {
    if (!fmt) return;
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);

    time_t now = time(NULL);
    struct tm tmv;
    localtime_r(&now, &tmv);
    char tbuf[32];
    strftime(tbuf, sizeof(tbuf), "%H:%M:%S", &tmv);
    NSString *line = [NSString stringWithFormat:@"[%s] %@", tbuf, msg];
    NSLog(@"%@ %@", kLogTag, line);

    if (!gMemLog) gMemLog = [[NSMutableString alloc] init];
    [gMemLog appendString:line];
    [gMemLog appendString:@"\n"];
    if (gMemLog.length > 32000) {
        [gMemLog deleteCharactersInRange:NSMakeRange(0, 16000)];
    }

    ksPrepareLogPaths();
    for (NSString *path in gLogPaths) {
        ksRotateLog(path);
        const char *cp = [path fileSystemRepresentation];
        if (!cp) continue;
        FILE *f = fopen(cp, "a");
        if (!f) continue;
        fprintf(f, "%s\n", [line UTF8String]);
        fclose(f);
    }
}

// -----------------------------------------------------------------------------
// Preferences (global + QQ-local overrides)
// -----------------------------------------------------------------------------

static NSString *ksLocalKey(NSString *key) {
    return [kLocalPrefix stringByAppendingString:key];
}

static id ksReadRaw(NSString *key) {
    id local = [[NSUserDefaults standardUserDefaults] objectForKey:ksLocalKey(key)];
    if (local != nil) return local;
    CFPreferencesAppSynchronize((__bridge CFStringRef)kPrefDomain);
    CFPropertyListRef v = CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                                    (__bridge CFStringRef)kPrefDomain);
    if (v != NULL) return (__bridge_transfer id)v;
    return nil;
}

static BOOL ksDefaultBoolForKey(NSString *key) {
    if ([key isEqualToString:@"toolbarStyle"]) return NO;
    if ([key isEqualToString:@"showCursorStart"] ||
        [key isEqualToString:@"showCursorEnd"] ||
        [key isEqualToString:@"showQuickAction"] ||
        [key isEqualToString:@"showWenyan"]) return NO;
    return YES;
}

static BOOL ksBoolForKey(NSString *key) {
    id v = ksReadRaw(key);
    if ([v isKindOfClass:[NSNumber class]]) return [v boolValue];
    if ([v isKindOfClass:[NSString class]]) {
        NSString *s = [(NSString *)v lowercaseString];
        if ([s isEqualToString:@"1"] || [s isEqualToString:@"true"] || [s isEqualToString:@"yes"]) return YES;
        if ([s isEqualToString:@"0"] || [s isEqualToString:@"false"] || [s isEqualToString:@"no"]) return NO;
    }
    return ksDefaultBoolForKey(key);
}

static CGFloat ksDoubleForKey(NSString *key, CGFloat def) {
    id v = ksReadRaw(key);
    if ([v respondsToSelector:@selector(doubleValue)]) return (CGFloat)[v doubleValue];
    return def;
}

static void ksWritePref(NSString *key, id value) {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    if (value != nil) [d setObject:value forKey:ksLocalKey(key)];
    else [d removeObjectForKey:ksLocalKey(key)];
    [d synchronize];

    CFPreferencesSetAppValue((__bridge CFStringRef)key,
                             (__bridge CFPropertyListRef)value,
                             (__bridge CFStringRef)kPrefDomain);
    CFPreferencesAppSynchronize((__bridge CFStringRef)kPrefDomain);
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR("com.wacljcr.keyboardstatus.prefschanged"),
                                         NULL, NULL, true);
}

// -----------------------------------------------------------------------------
// Keys / defaults
// -----------------------------------------------------------------------------

static NSArray *ksBoolKeys(void) {
    static NSArray *a = nil;
    if (!a) {
        a = [[NSArray alloc] initWithObjects:
             @"enabled", @"toolbarEnabled", @"smartHide", @"toolbarStyle",
             @"showSelectAll", @"showCut", @"showCopy", @"showPaste",
             @"showCursor", @"showCursorStart", @"showCursorEnd",
             @"showShortDelete", @"showDismiss", @"showDeleteAll",
             @"showUndo", @"showGlobe", @"hideGlobe", nil];
    }
    return a;
}

static NSArray *ksBoolTitles(void) {
    static NSArray *a = nil;
    if (!a) {
        a = [[NSArray alloc] initWithObjects:
             @"启用插件", @"显示工具栏", @"验证码/密码时自动隐藏", @"文字版样式",
             @"按钮：全选", @"按钮：剪切", @"按钮：复制", @"按钮：粘贴",
             @"按钮：光标左右移", @"按钮：最左跳文首", @"按钮：最右跳文末",
             @"按钮：短删", @"按钮：收起键盘", @"按钮：全删",
             @"按钮：撤销", @"按钮：切换输入法", @"隐藏地球键", nil];
    }
    return a;
}

static NSArray *ksNumKeys(void) {
    static NSArray *a = nil;
    if (!a) {
        a = [[NSArray alloc] initWithObjects:@"iconSize", @"toolbarSpacing", @"toolbarX", @"toolbarLift", nil];
    }
    return a;
}

static NSArray *ksNumTitles(void) {
    static NSArray *a = nil;
    if (!a) {
        a = [[NSArray alloc] initWithObjects:@"图标大小 (11-40)", @"按钮间距 (0-24)", @"左右偏移 (-120-120)", @"上下抬高 (0-120)", nil];
    }
    return a;
}

static void ksNumRange(NSUInteger idx, CGFloat *mn, CGFloat *mx, CGFloat *def) {
    switch (idx) {
        case 0: *mn = 11.0; *mx = 40.0; *def = 15.0; break;
        case 1: *mn = 0.0; *mx = 24.0; *def = 4.0; break;
        case 2: *mn = -120.0; *mx = 120.0; *def = -25.0; break;
        default: *mn = 0.0; *mx = 120.0; *def = 35.0; break;
    }
}

static NSArray *ksDefaultOrder(void) {
    static NSArray *a = nil;
    if (!a) {
        a = [[NSArray alloc] initWithObjects:
             @"showSelectAll", @"showCut", @"showCopy", @"showPaste",
             @"showClipboard", @"showPhrases", @"showCursor", @"showCursorStart",
             @"showCursorEnd", @"showShortDelete", @"showDismiss", @"showDeleteAll",
             @"showUndo", @"showQuickAction", @"showWenyan", @"showGlobe", nil];
    }
    return a;
}

static NSArray *ksOrder(void) {
    id v = ksReadRaw(@"toolbarOrder");
    if ([v isKindOfClass:[NSArray class]]) return (NSArray *)v;
    return ksDefaultOrder();
}

typedef struct {
    BOOL enabled;
    BOOL toolbarEnabled;
    BOOL smartHide;
    BOOL textMode;
    CGFloat iconSize;
    CGFloat spacing;
    CGFloat xOffset;
    CGFloat lift;
} KSQQCfg;

static CFAbsoluteTime gCfgStamp = 0;
static KSQQCfg gCfg;

static KSQQCfg ksCfg(void) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - gCfgStamp < 0.25) return gCfg;
    gCfgStamp = now;
    KSQQCfg c;
    c.enabled = ksBoolForKey(@"enabled");
    c.toolbarEnabled = ksBoolForKey(@"toolbarEnabled");
    c.smartHide = ksBoolForKey(@"smartHide");
    c.textMode = ksBoolForKey(@"toolbarStyle");
    c.iconSize = ksDoubleForKey(@"iconSize", 15.0);
    if (c.iconSize < 11.0) c.iconSize = 11.0;
    if (c.iconSize > 40.0) c.iconSize = 40.0;
    c.spacing = ksDoubleForKey(@"toolbarSpacing", 4.0);
    if (c.spacing < 0.0) c.spacing = 0.0;
    if (c.spacing > 24.0) c.spacing = 24.0;
    c.xOffset = ksDoubleForKey(@"toolbarX", -25.0);
    c.lift = ksDoubleForKey(@"toolbarLift", 35.0);
    if (c.lift < 0.0) c.lift = 0.0;
    if (c.lift > 120.0) c.lift = 120.0;
    gCfg = c;
    return gCfg;
}

// -----------------------------------------------------------------------------
// Responder / text input helpers
// -----------------------------------------------------------------------------

static UIWindow *ksKeyWindow(void) {
    UIApplication *app = [UIApplication sharedApplication];
    NSMutableArray *wins = [NSMutableArray array];
    if (@available(iOS 13.0, *)) {
        for (UIScene *sc in app.connectedScenes) {
            if ([sc isKindOfClass:[UIWindowScene class]]) {
                for (UIWindow *w in ((UIWindowScene *)sc).windows) {
                    if (w) [wins addObject:w];
                }
            }
        }
    }
    if (wins.count == 0) {
        for (UIWindow *w in app.windows) if (w) [wins addObject:w];
    }
    for (UIWindow *w in wins) if (w.isKeyWindow) return w;
    return wins.lastObject;
}

static UIView *ksFirstResponderView(void) {
    UIWindow *w = ksKeyWindow();
    if (!w) return nil;
    id fr = nil;
    @try {
        fr = [w valueForKey:@"firstResponder"];
    } @catch (__unused NSException *e) {
        fr = nil;
    }
    if ([fr isKindOfClass:[UIView class]]) return (UIView *)fr;
    return nil;
}

static id<UITextInput> ksTextInput(void) {
    UIView *fr = ksFirstResponderView();
    if (fr && [fr conformsToProtocol:@protocol(UITextInput)]) return (id<UITextInput>)fr;
    return nil;
}

static BOOL ksPrefixInClassChain(UIView *v, int maxDepth) {
    Class c = object_getClass(v);
    for (int i = 0; c && i < maxDepth; i++) {
        NSString *n = NSStringFromClass(c);
        if ([n hasPrefix:@"Flutter"] || [n hasPrefix:@"RCT"] || [n hasPrefix:@"RNC"]) return YES;
        c = class_getSuperclass(c);
    }
    return NO;
}

static BOOL ksPrefixInResponderChain(UIResponder *r, int maxDepth) {
    UIResponder *cur = r;
    for (int i = 0; cur && i < maxDepth; i++) {
        NSString *n = NSStringFromClass([cur class]);
        if ([n hasPrefix:@"Flutter"] || [n hasPrefix:@"RCT"] || [n hasPrefix:@"RNC"]) return YES;
        cur = [cur nextResponder];
    }
    return NO;
}

static BOOL ksShouldHideToolbar(KSQQCfg c) {
    if (!c.smartHide) return NO;
    UIView *fr = ksFirstResponderView();
    if (!fr) return NO;
    if (ksPrefixInClassChain(fr, 7)) return NO;
    if (ksPrefixInResponderChain(fr, 3)) return NO;
    if (fr.hidden || fr.alpha < 0.05) return YES;
    CGRect b = fr.bounds;
    if (b.size.width < 10.0 || b.size.height < 10.0) return YES;

    if ([fr conformsToProtocol:@protocol(UITextInputTraits)]) {
        id<UITextInputTraits> traits = (id<UITextInputTraits>)fr;
        if ([fr respondsToSelector:@selector(isSecureTextEntry)] && [traits isSecureTextEntry]) return YES;
        if ([fr respondsToSelector:@selector(textContentType)]) {
            NSString *tt = [traits textContentType];
            if (tt && [tt isEqualToString:UITextContentTypeOneTimeCode]) return YES;
        }
        if ([fr respondsToSelector:@selector(keyboardType)]) {
            UIKeyboardType kt = [traits keyboardType];
            if (kt == 4 || kt == 5 || kt == 8 || kt == 11) return YES;
        }
    }
    return NO;
}

// -----------------------------------------------------------------------------
// Action methods (installed on UIKeyboardDockView at runtime)
// -----------------------------------------------------------------------------

static void ksActSelectAll(id self, SEL _cmd, id sender) {
    id<UITextInput> ti = ksTextInput();
    if (!ti) { ksLog(@"ACT selectAll noTextInput"); return; }
    UITextRange *r = [ti textRangeFromPosition:ti.beginningOfDocument toPosition:ti.endOfDocument];
    if (r) [ti setSelectedTextRange:r];
    ksLog(@"ACT selectAll");
}

static void ksActCopy(id self, SEL _cmd, id sender) {
    id<UITextInput> ti = ksTextInput();
    NSString *s = nil;
    UITextRange *r = ti ? ti.selectedTextRange : nil;
    if (ti && r && ![r isEmpty]) s = [ti textInRange:r];
    if (s.length > 0) {
        [UIPasteboard generalPasteboard].string = s;
        ksLog(@"ACT copy len=%lu", (unsigned long)s.length);
    } else {
        [[UIApplication sharedApplication] sendAction:sel_registerName("copy:") to:nil from:nil forEvent:nil];
        ksLog(@"ACT copy fallback");
    }
}

static void ksActCut(id self, SEL _cmd, id sender) {
    id<UITextInput> ti = ksTextInput();
    UITextRange *r = ti ? ti.selectedTextRange : nil;
    if (ti && r && ![r isEmpty]) {
        NSString *s = [ti textInRange:r];
        if (s.length > 0) [UIPasteboard generalPasteboard].string = s;
        [ti replaceRange:r withText:@""];
        ksLog(@"ACT cut len=%lu", (unsigned long)s.length);
    } else {
        [[UIApplication sharedApplication] sendAction:sel_registerName("cut:") to:nil from:nil forEvent:nil];
        ksLog(@"ACT cut fallback");
    }
}

static void ksActPaste(id self, SEL _cmd, id sender) {
    NSString *s = [UIPasteboard generalPasteboard].string;
    id<UITextInput> ti = ksTextInput();
    if (ti) {
        UITextRange *r = ti.selectedTextRange;
        if (r) {
            [ti replaceRange:r withText:(s ? s : @"")];
            ksLog(@"ACT paste len=%lu", (unsigned long)s.length);
            return;
        }
    }
    [[UIApplication sharedApplication] sendAction:sel_registerName("paste:") to:nil from:nil forEvent:nil];
    ksLog(@"ACT paste fallback len=%lu", (unsigned long)s.length);
}

static void ksMoveCursor(int direction) {
    id<UITextInput> ti = ksTextInput();
    if (!ti) { ksLog(@"ACT cursor noTextInput"); return; }
    UITextRange *r = ti.selectedTextRange;
    if (!r) return;
    UITextPosition *from = (direction < 0) ? r.start : r.end;
    UITextPosition *p = [ti positionFromPosition:from offset:direction];
    if (!p) return;
    UITextRange *nr = [ti textRangeFromPosition:p toPosition:p];
    if (nr) [ti setSelectedTextRange:nr];
}

static void ksActCursorLeft(id self, SEL _cmd, id sender) {
    ksMoveCursor(-1);
    ksLog(@"ACT cursorLeft");
}

static void ksActCursorRight(id self, SEL _cmd, id sender) {
    ksMoveCursor(1);
    ksLog(@"ACT cursorRight");
}

static void ksActCursorStart(id self, SEL _cmd, id sender) {
    id<UITextInput> ti = ksTextInput();
    if (!ti) return;
    UITextPosition *p = [ti positionFromPosition:ti.beginningOfDocument offset:0];
    UITextRange *r = p ? [ti textRangeFromPosition:p toPosition:p] : nil;
    if (r) [ti setSelectedTextRange:r];
    ksLog(@"ACT cursorStart");
}

static void ksActCursorEnd(id self, SEL _cmd, id sender) {
    id<UITextInput> ti = ksTextInput();
    if (!ti) return;
    UITextPosition *p = [ti positionFromPosition:ti.endOfDocument offset:0];
    UITextRange *r = p ? [ti textRangeFromPosition:p toPosition:p] : nil;
    if (r) [ti setSelectedTextRange:r];
    ksLog(@"ACT cursorEnd");
}

static void ksActShortDelete(id self, SEL _cmd, id sender) {
    id<UITextInput> ti = ksTextInput();
    if (ti) {
        UITextRange *marked = ti.markedTextRange;
        if (marked && ![marked isEmpty]) {
            [ti replaceRange:marked withText:@""];
            [ti unmarkText];
            ksLog(@"ACT shortDelete marked");
            return;
        }
    }
    UIView *fr = ksFirstResponderView();
    if (fr && [fr respondsToSelector:@selector(deleteBackward)]) {
        [(id)fr deleteBackward];
        ksLog(@"ACT shortDelete backward");
    } else {
        ksLog(@"ACT shortDelete noTarget");
    }
}

static void ksActDeleteAll(id self, SEL _cmd, id sender) {
    id<UITextInput> ti = ksTextInput();
    if (!ti) {
        ksLog(@"ACT deleteAll noTextInput");
        return;
    }
    UITextRange *all = [ti textRangeFromPosition:ti.beginningOfDocument toPosition:ti.endOfDocument];
    if (all) {
        [ti replaceRange:all withText:@""];
        ksLog(@"ACT deleteAll");
    }
}

static void ksActUndo(id self, SEL _cmd, id sender) {
    UIView *fr = ksFirstResponderView();
    NSUndoManager *um = nil;
    if (fr && [fr respondsToSelector:@selector(undoManager)]) {
        um = [(id)fr undoManager];
    }
    if (um && um.canUndo) {
        [um undo];
        ksLog(@"ACT undo");
    } else {
        ksLog(@"ACT undo unavailable");
    }
}

static void ksActDismiss(id self, SEL _cmd, id sender) {
    UIView *fr = ksFirstResponderView();
    if (fr && [fr respondsToSelector:@selector(resignFirstResponder)]) [fr resignFirstResponder];
    else [[UIApplication sharedApplication] sendAction:sel_registerName("resignFirstResponder") to:nil from:nil forEvent:nil];
    ksLog(@"ACT dismiss");
}

static void ksActGlobe(id self, SEL _cmd, id sender) {
    Class impl = objc_getClass("UIKeyboardImpl");
    if (!impl) { ksLog(@"ACT globe noImpl"); return; }
    id inst = nil;
    SEL sActive = sel_registerName("activeInstance");
    if ([impl respondsToSelector:sActive]) {
        inst = ((id (*)(id, SEL))objc_msgSend)((id)impl, sActive);
    }
    if (!inst) {
        SEL sShared = sel_registerName("sharedInstance");
        if ([impl respondsToSelector:sShared]) {
            inst = ((id (*)(id, SEL))objc_msgSend)((id)impl, sShared);
        }
    }
    if (!inst) { ksLog(@"ACT globe noInstance"); return; }
    SEL sCtx = sel_registerName("setInputModeToNextInPreferredListWithExecutionContext:");
    if ([inst respondsToSelector:sCtx]) {
        ((void (*)(id, SEL, id))objc_msgSend)(inst, sCtx, nil);
        ksLog(@"ACT globe ctx");
        return;
    }
    SEL sPlain = sel_registerName("setInputModeToNextInPreferredList");
    if ([inst respondsToSelector:sPlain]) {
        ((void (*)(id, SEL))objc_msgSend)(inst, sPlain);
        ksLog(@"ACT globe plain");
    }
}

// -----------------------------------------------------------------------------
// Runtime-created settings controller
// -----------------------------------------------------------------------------

static void ksPresentSettings(void);
static void ksForceRefresh(void);
static void ksWritePref(NSString *key, id value);

static void ksSettingsLoadView(id self, SEL _cmd) {
    UIViewController *vc = (UIViewController *)self;
    UIView *v = [[UIView alloc] initWithFrame:CGRectZero];
    [vc setView:v];
}

static void ksSettingsDone(id self, SEL _cmd) {
    UIViewController *vc = (UIViewController *)self;
    UINavigationController *nav = vc.navigationController;
    if (nav) [nav dismissViewControllerAnimated:YES completion:nil];
    else [vc dismissViewControllerAnimated:YES completion:nil];
}

static void ksSettingsToggleChanged(id self, SEL _cmd, id sender) {
    UISwitch *sw = (UISwitch *)sender;
    NSArray *keys = ksBoolKeys();
    NSInteger idx = sw.tag;
    if (idx < 0 || (NSUInteger)idx >= keys.count) return;
    NSString *key = [keys objectAtIndex:(NSUInteger)idx];
    ksWritePref(key, [NSNumber numberWithBool:sw.isOn]);
    ksLog(@"SET %@=%d", key, sw.isOn ? 1 : 0);
    ksForceRefresh();
}

static void ksSettingsSliderChanged(id self, SEL _cmd, id sender) {
    UISlider *sl = (UISlider *)sender;
    NSArray *keys = ksNumKeys();
    NSInteger idx = sl.tag;
    if (idx < 0 || (NSUInteger)idx >= keys.count) return;
    NSString *key = [keys objectAtIndex:(NSUInteger)idx];
    CGFloat val = (CGFloat)sl.value;
    ksWritePref(key, [NSNumber numberWithDouble:(double)val]);
    ksLog(@"SET %@=%.1f", key, (double)val);

    UIView *row = sl.superview;
    if (row) {
        NSInteger wantTag = kQQSliderValueBase + idx;
        for (UIView *sv in row.subviews) {
            if (sv.tag == wantTag && [sv isKindOfClass:[UILabel class]]) {
                ((UILabel *)sv).text = [NSString stringWithFormat:@"%.0f", (double)val];
            }
        }
    }
    ksForceRefresh();
}

static void ksSettingsResetOverrides(id self, SEL _cmd) {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    for (NSString *k in ksBoolKeys()) [d removeObjectForKey:ksLocalKey(k)];
    for (NSString *k in ksNumKeys()) [d removeObjectForKey:ksLocalKey(k)];
    [d synchronize];
    ksLog(@"SET local overrides cleared");
    ksForceRefresh();
    UINavigationController *nav = [(UIViewController *)self navigationController];
    if (nav) [nav dismissViewControllerAnimated:YES completion:nil];
    else [(UIViewController *)self dismissViewControllerAnimated:YES completion:nil];
}

static UILabel *ksMakeLabel(NSString *text, CGFloat size, BOOL bold) {
    UILabel *l = [[UILabel alloc] initWithFrame:CGRectZero];
    l.text = text;
    l.numberOfLines = 0;
    l.font = bold ? [UIFont boldSystemFontOfSize:size] : [UIFont systemFontOfSize:size];
    l.textColor = [UIColor labelColor];
    return l;
}

static void ksSettingsViewDidLoad(id self, SEL _cmd) {
    UIViewController *vc = (UIViewController *)self;
    UIView *root = vc.view;
    root.backgroundColor = [UIColor systemGroupedBackgroundColor];

    UIScrollView *scroll = [[UIScrollView alloc] initWithFrame:CGRectZero];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.alwaysBounceVertical = YES;
    [root addSubview:scroll];

    UIStackView *content = [[UIStackView alloc] initWithFrame:CGRectZero];
    content.axis = UILayoutConstraintAxisVertical;
    content.alignment = UIStackViewAlignmentFill;
    content.spacing = 8.0;
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:content];

    [NSLayoutConstraint activateConstraints:[NSArray arrayWithObjects:
        [scroll.leadingAnchor constraintEqualToAnchor:root.safeAreaLayoutGuide.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:root.safeAreaLayoutGuide.trailingAnchor],
        [scroll.topAnchor constraintEqualToAnchor:root.safeAreaLayoutGuide.topAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:root.bottomAnchor],
        [content.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor constant:16.0],
        [content.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor constant:-16.0],
        [content.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:16.0],
        [content.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-24.0],
        [content.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor constant:-32.0],
        nil]];

    UILabel *hdr = ksMakeLabel(@"键盘下方状态（QQ 注入版）", 17.0, YES);
    [content addArrangedSubview:hdr];

    NSArray *bkeys = ksBoolKeys();
    NSArray *btitles = ksBoolTitles();
    for (NSUInteger i = 0; i < bkeys.count; i++) {
        NSString *key = [bkeys objectAtIndex:i];
        NSString *title = [btitles objectAtIndex:i];
        UIStackView *row = [[UIStackView alloc] initWithFrame:CGRectZero];
        row.axis = UILayoutConstraintAxisHorizontal;
        row.alignment = UIStackViewAlignmentCenter;
        row.spacing = 12.0;
        UILabel *l = ksMakeLabel(title, 15.0, NO);
        l.textColor = [UIColor labelColor];
        [l setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
        UISwitch *sw = [[UISwitch alloc] initWithFrame:CGRectZero];
        sw.tag = (NSInteger)i;
        sw.on = ksBoolForKey(key);
        [sw addTarget:vc action:sel_registerName("ksQQToggleChanged:") forControlEvents:UIControlEventValueChanged];
        [row addArrangedSubview:l];
        [row addArrangedSubview:sw];
        [content addArrangedSubview:row];
    }

    UILabel *secNum = ksMakeLabel(@"位置与大小", 14.0, YES);
    secNum.textColor = [UIColor secondaryLabelColor];
    [content addArrangedSubview:secNum];

    NSArray *nkeys = ksNumKeys();
    NSArray *ntitles = ksNumTitles();
    for (NSUInteger i = 0; i < nkeys.count; i++) {
        NSString *key = [nkeys objectAtIndex:i];
        CGFloat mn, mx, def;
        ksNumRange(i, &mn, &mx, &def);
        CGFloat cur = ksDoubleForKey(key, def);
        if (cur < mn) cur = mn;
        if (cur > mx) cur = mx;

        UIStackView *row = [[UIStackView alloc] initWithFrame:CGRectZero];
        row.axis = UILayoutConstraintAxisHorizontal;
        row.alignment = UIStackViewAlignmentCenter;
        row.spacing = 10.0;
        UILabel *l = ksMakeLabel([ntitles objectAtIndex:i], 14.0, NO);
        [l setContentHuggingPriority:UILayoutPriorityDefaultHigh forAxis:UILayoutConstraintAxisHorizontal];
        UISlider *sl = [[UISlider alloc] initWithFrame:CGRectZero];
        sl.minimumValue = (float)mn;
        sl.maximumValue = (float)mx;
        sl.value = (float)cur;
        sl.continuous = YES;
        sl.tag = (NSInteger)i;
        [sl setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
        [sl addTarget:vc action:sel_registerName("ksQQSliderChanged:") forControlEvents:UIControlEventValueChanged];
        UILabel *val = ksMakeLabel([NSString stringWithFormat:@"%.0f", (double)cur], 13.0, NO);
        val.textColor = [UIColor secondaryLabelColor];
        val.tag = kQQSliderValueBase + (NSInteger)i;
        val.textAlignment = NSTextAlignmentRight;
        [val setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
        [row addArrangedSubview:l];
        [row addArrangedSubview:sl];
        [row addArrangedSubview:val];
        [content addArrangedSubview:row];
    }

    UIButton *reset = [UIButton buttonWithType:UIButtonTypeSystem];
    [reset setTitle:@"清除 QQ 单独覆盖（跟随系统设置）" forState:UIControlStateNormal];
    reset.titleLabel.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightMedium];
    [reset addTarget:vc action:sel_registerName("ksQQResetOverrides") forControlEvents:UIControlEventTouchUpInside];
    [content addArrangedSubview:reset];

    NSBundle *mb = [NSBundle mainBundle];
    NSString *diag = [NSString stringWithFormat:@"进程：%@\nBundle：%@\n日志文件：\n%@",
                      [[NSProcessInfo processInfo] processName], mb.bundleIdentifier, ksLogPathsText()];
    UILabel *foot = ksMakeLabel(diag, 11.0, NO);
    foot.textColor = [UIColor secondaryLabelColor];
    [content addArrangedSubview:foot];

    UIButton *copyLog = [UIButton buttonWithType:UIButtonTypeSystem];
    [copyLog setTitle:@"复制日志到剪贴板" forState:UIControlStateNormal];
    copyLog.titleLabel.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightMedium];
    [copyLog addTarget:vc action:sel_registerName("ksQQCopyLog") forControlEvents:UIControlEventTouchUpInside];
    [content addArrangedSubview:copyLog];

    UILabel *hint = ksMakeLabel(@"提示：QQ 内此处修改写入本地覆盖，优先于系统设置里的「键盘下方状态」；清除覆盖后恢复跟随系统设置。", 11.0, NO);
    hint.textColor = [UIColor secondaryLabelColor];
    [content addArrangedSubview:hint];
}

static void ksSettingsCopyLog(id self, SEL _cmd) {
    NSString *s = (gMemLog.length > 0) ? gMemLog : @"(empty)";
    [UIPasteboard generalPasteboard].string = s;
    ksLog(@"SETTINGS log copied len=%lu", (unsigned long)s.length);
}

static Class ksSettingsClass(void) {
    static Class c = Nil;
    if (c) return c;
    c = objc_allocateClassPair([UIViewController class], "KSQQSettingsController", 0);
    if (!c) return Nil;
    class_addMethod(c, sel_registerName("loadView"), (IMP)ksSettingsLoadView, "v@:");
    class_addMethod(c, sel_registerName("viewDidLoad"), (IMP)ksSettingsViewDidLoad, "v@:");
    class_addMethod(c, sel_registerName("ksQQDone"), (IMP)ksSettingsDone, "v@:");
    class_addMethod(c, sel_registerName("ksQQToggleChanged:"), (IMP)ksSettingsToggleChanged, "v@:@");
    class_addMethod(c, sel_registerName("ksQQSliderChanged:"), (IMP)ksSettingsSliderChanged, "v@:@");
    class_addMethod(c, sel_registerName("ksQQResetOverrides"), (IMP)ksSettingsResetOverrides, "v@:");
    class_addMethod(c, sel_registerName("ksQQCopyLog"), (IMP)ksSettingsCopyLog, "v@:");
    objc_registerClassPair(c);
    return c;
}

static UIViewController *ksTopViewController(void) {
    UIWindow *w = ksKeyWindow();
    UIViewController *vc = w ? w.rootViewController : nil;
    if (!vc) return nil;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    return vc;
}

static void ksPresentSettings(void) {
    Class c = ksSettingsClass();
    if (!c) { ksLog(@"SETTINGS noClass"); return; }
    UIViewController *top = ksTopViewController();
    if (!top) { ksLog(@"SETTINGS noTopVC"); return; }
    if ([top isKindOfClass:c]) return;

    UIViewController *vc = [[c alloc] init];
    vc.title = @"键盘下方状态";
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    UIBarButtonItem *done = [[UIBarButtonItem alloc] initWithTitle:@"完成"
                                                             style:UIBarButtonItemStyleDone
                                                            target:vc
                                                            action:sel_registerName("ksQQDone")];
    vc.navigationItem.rightBarButtonItem = done;
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    [top presentViewController:nav animated:YES completion:nil];
    ksLog(@"SETTINGS opened top=%@", NSStringFromClass([top class]));
}

static void ksActOpenSettings(id self, SEL _cmd, id sender) {
    ksPresentSettings();
}

static void ksActGestureSettings(id self, SEL _cmd, id sender) {
    UIGestureRecognizer *gr = (UIGestureRecognizer *)sender;
    if (gr.state == UIGestureRecognizerStateEnded) ksPresentSettings();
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
        if (img) [b setImage:img forState:UIControlStateNormal];
        else {
            [b setTitle:title forState:UIControlStateNormal];
            b.titleLabel.font = [UIFont systemFontOfSize:(iconSize + 1.0) weight:UIFontWeightMedium];
        }
    }
    b.accessibilityLabel = title;
    if (target && action) [b addTarget:target action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}

static UIButton *ksAddButton(UIStackView *stack, NSString *title, NSString *image,
                             KSQQCfg c, id target, const char *selName) {
    UIButton *b = ksMakeButton(title, image, c.iconSize, c.textMode, target, sel_registerName(selName));
    [stack addArrangedSubview:b];
    return b;
}

static NSString *ksSignature(KSQQCfg c) {
    NSMutableString *s = [NSMutableString stringWithFormat:@"%d|%d|%d|%.1f|%.1f|%.1f|%.1f|%@",
                          c.enabled ? 1 : 0, c.toolbarEnabled ? 1 : 0, c.textMode ? 1 : 0,
                          (double)c.iconSize, (double)c.spacing, (double)c.xOffset, (double)c.lift,
                          [ksOrder() componentsJoinedByString:@","]];
    for (NSString *k in ksDefaultOrder()) {
        [s appendFormat:@"|%d", ksBoolForKey(k) ? 1 : 0];
    }
    return s;
}

static void ksRebuildBar(UIView *dock, UIView *bar, KSQQCfg c) {
    for (UIView *sv in [bar.subviews copy]) [sv removeFromSuperview];

    UIStackView *stack = [[UIStackView alloc] initWithFrame:CGRectZero];
    stack.axis = UILayoutConstraintAxisHorizontal;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.distribution = UIStackViewDistributionFillEqually;
    stack.spacing = c.spacing;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [bar addSubview:stack];

    NSArray *order = ksOrder();
    NSUInteger count = 0;
    for (id item in order) {
        if (![item isKindOfClass:[NSString class]]) continue;
        NSString *key = (NSString *)item;
        if (!ksBoolForKey(key)) continue;

        if ([key isEqualToString:@"showSelectAll"]) {
            ksAddButton(stack, @"全选", @"selection.pin.in.out", c, dock, "ksQQActSelectAll:");
            count++;
        } else if ([key isEqualToString:@"showCut"]) {
            ksAddButton(stack, @"剪切", @"scissors", c, dock, "ksQQActCut:");
            count++;
        } else if ([key isEqualToString:@"showCopy"]) {
            ksAddButton(stack, @"复制", @"doc.on.doc", c, dock, "ksQQActCopy:");
            count++;
        } else if ([key isEqualToString:@"showPaste"]) {
            ksAddButton(stack, @"粘贴", @"doc.on.clipboard", c, dock, "ksQQActPaste:");
            count++;
        } else if ([key isEqualToString:@"showCursor"]) {
            ksAddButton(stack, @"左移", @"arrow.left", c, dock, "ksQQActCursorLeft:");
            ksAddButton(stack, @"右移", @"arrow.right", c, dock, "ksQQActCursorRight:");
            count += 2;
        } else if ([key isEqualToString:@"showCursorStart"]) {
            ksAddButton(stack, @"文首", @"arrow.left.to.line", c, dock, "ksQQActCursorStart:");
            count++;
        } else if ([key isEqualToString:@"showCursorEnd"]) {
            ksAddButton(stack, @"文末", @"arrow.right.to.line", c, dock, "ksQQActCursorEnd:");
            count++;
        } else if ([key isEqualToString:@"showShortDelete"]) {
            ksAddButton(stack, @"短删", @"delete.left", c, dock, "ksQQActShortDelete:");
            count++;
        } else if ([key isEqualToString:@"showDismiss"]) {
            ksAddButton(stack, @"收起", @"keyboard.chevron.compact.down", c, dock, "ksQQActDismiss:");
            count++;
        } else if ([key isEqualToString:@"showDeleteAll"]) {
            ksAddButton(stack, @"全删", @"trash", c, dock, "ksQQActDeleteAll:");
            count++;
        } else if ([key isEqualToString:@"showUndo"]) {
            ksAddButton(stack, @"撤销", @"arrow.uturn.backward", c, dock, "ksQQActUndo:");
            count++;
        } else if ([key isEqualToString:@"showGlobe"]) {
            ksAddButton(stack, @"切换", @"globe", c, dock, "ksQQActGlobe:");
            count++;
        }
        // clipboard history / phrases / quick launch / wenyan are not in v1
    }

    // Settings gear is always appended (in-QQ panel entry).
    ksAddButton(stack, @"设置", @"gearshape", c, dock, "ksQQActOpenSettings:");
    count++;

    [NSLayoutConstraint activateConstraints:[NSArray arrayWithObjects:
        [stack.leadingAnchor constraintEqualToAnchor:bar.leadingAnchor constant:2.0],
        [stack.trailingAnchor constraintEqualToAnchor:bar.trailingAnchor constant:-2.0],
        [stack.topAnchor constraintEqualToAnchor:bar.topAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:bar.bottomAnchor],
        nil]];

    ksLog(@"BAR rebuild keys=%lu", (unsigned long)count);
}

static char kSigKey;
static char kGestureKey;
static char kDockSeenKey;

static void ksEnsureGesture(UIView *dock) {
    if (objc_getAssociatedObject(dock, &kGestureKey)) return;
    UITapGestureRecognizer *g = [[UITapGestureRecognizer alloc] initWithTarget:dock
                                                                        action:sel_registerName("ksQQGestureSettings:")];
    g.numberOfTapsRequired = 2;
    g.numberOfTouchesRequired = 2;
    g.cancelsTouchesInView = NO;
    [dock addGestureRecognizer:g];
    objc_setAssociatedObject(dock, &kGestureKey, [NSNumber numberWithBool:YES],
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static char kGlobeStateKey;

static void ksFindLeftDockItem(UIView *root, UIView *dock, Class btnCls, int depth,
                               UIView **best, CGFloat *minX) {
    for (UIView *sv in root.subviews) {
        if ([sv isKindOfClass:btnCls]) {
            CGRect r = [sv convertRect:sv.bounds toView:dock];
            CGFloat x = CGRectGetMinX(r);
            if (x < *minX) { *minX = x; *best = sv; }
        }
        if (depth < 4) ksFindLeftDockItem(sv, dock, btnCls, depth + 1, best, minX);
    }
}

static int ksApplyHideGlobe(UIView *dock, BOOL hide) {
    Class btnCls = objc_getClass("UIKeyboardDockItemButton");
    if (!btnCls) return -1;
    UIView *target = nil;
    CGFloat minX = CGFLOAT_MAX;
    ksFindLeftDockItem(dock, dock, btnCls, 0, &target, &minX);
    if (!target) return 0;
    target.hidden = hide;
    target.userInteractionEnabled = !hide;
    target.alpha = hide ? 0.0 : 1.0;
    return 1;
}

static void ksUpdateDock(UIView *dock) {
    if (!dock) return;
    gLastDock = dock;
    ksEnsureGesture(dock);

    BOOL wantHideGlobe = ksBoolForKey(@"hideGlobe");
    int globeFound = ksApplyHideGlobe(dock, wantHideGlobe);
    int globeCode = (wantHideGlobe ? 10 : 0) + globeFound;
    id lastGlobe = objc_getAssociatedObject(dock, &kGlobeStateKey);
    if (!lastGlobe || [lastGlobe intValue] != globeCode) {
        objc_setAssociatedObject(dock, &kGlobeStateKey, [NSNumber numberWithInt:globeCode],
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        ksLog(@"GLOBE wantHide=%d found=%d dockSubviews=%lu", wantHideGlobe ? 1 : 0,
              globeFound, (unsigned long)dock.subviews.count);
    }

    KSQQCfg c = ksCfg();
    if (!objc_getAssociatedObject(dock, &kDockSeenKey)) {
        objc_setAssociatedObject(dock, &kDockSeenKey, [NSNumber numberWithBool:YES],
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        NSMutableString *subs = [NSMutableString string];
        NSUInteger n = 0;
        for (UIView *sv in dock.subviews) {
            if (n >= 8) break;
            [subs appendFormat:@"%@%@ ", NSStringFromClass([sv class]), NSStringFromCGRect(sv.frame)];
            n++;
        }
        ksLog(@"DOCK first bounds=%@ enabled=%d toolbar=%d smartHide=%d smartHiddenNow=%d subs=%@",
              NSStringFromCGRect(dock.bounds), c.enabled ? 1 : 0, c.toolbarEnabled ? 1 : 0,
              c.smartHide ? 1 : 0, ksShouldHideToolbar(c) ? 1 : 0, subs);
    }
    UIView *bar = [dock viewWithTag:kQQBarTag];
    if (!c.enabled || !c.toolbarEnabled || ksShouldHideToolbar(c)) {
        if (bar) bar.hidden = YES;
        return;
    }

    CGRect db = dock.bounds;
    if (db.size.width < 20.0 || db.size.height < 20.0) return;

    NSString *sig = ksSignature(c);
    NSString *oldSig = objc_getAssociatedObject(dock, &kSigKey);
    BOOL needRebuild = (bar == nil) || ![oldSig isKindOfClass:[NSString class]] || ![oldSig isEqualToString:sig];
    if (needRebuild) {
        if (bar) [bar removeFromSuperview];
        bar = [[UIView alloc] initWithFrame:CGRectZero];
        bar.tag = kQQBarTag;
        bar.translatesAutoresizingMaskIntoConstraints = NO;
        bar.backgroundColor = [UIColor clearColor];
        bar.clipsToBounds = YES;
        [dock addSubview:bar];

        ksRebuildBar(dock, bar, c);
        objc_setAssociatedObject(dock, &kSigKey, sig, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

        CGFloat barH = c.iconSize + 14.0;
        if (barH < 26.0) barH = 26.0;
        NSLayoutConstraint *c1 = [bar.centerXAnchor constraintEqualToAnchor:dock.centerXAnchor constant:c.xOffset];
        NSLayoutConstraint *c2 = [bar.bottomAnchor constraintEqualToAnchor:dock.bottomAnchor constant:-c.lift];
        NSLayoutConstraint *c3 = [bar.heightAnchor constraintEqualToConstant:barH];
        NSLayoutConstraint *c4 = [bar.widthAnchor constraintEqualToAnchor:dock.widthAnchor constant:-10.0];
        [NSLayoutConstraint activateConstraints:[NSArray arrayWithObjects:c1, c2, c3, c4, nil]];
    }
    bar.hidden = NO;
    [dock bringSubviewToFront:bar];
}

static void ksInstallDockActions(void) {
    Class dock = objc_getClass("UIKeyboardDockView");
    if (!dock) { ksLog(@"NO UIKeyboardDockView class"); return; }
    struct {
        const char *name;
        IMP imp;
    } tbl[] = {
        { "ksQQActSelectAll:", (IMP)ksActSelectAll },
        { "ksQQActCut:", (IMP)ksActCut },
        { "ksQQActCopy:", (IMP)ksActCopy },
        { "ksQQActPaste:", (IMP)ksActPaste },
        { "ksQQActCursorLeft:", (IMP)ksActCursorLeft },
        { "ksQQActCursorRight:", (IMP)ksActCursorRight },
        { "ksQQActCursorStart:", (IMP)ksActCursorStart },
        { "ksQQActCursorEnd:", (IMP)ksActCursorEnd },
        { "ksQQActShortDelete:", (IMP)ksActShortDelete },
        { "ksQQActDeleteAll:", (IMP)ksActDeleteAll },
        { "ksQQActUndo:", (IMP)ksActUndo },
        { "ksQQActDismiss:", (IMP)ksActDismiss },
        { "ksQQActGlobe:", (IMP)ksActGlobe },
        { "ksQQActOpenSettings:", (IMP)ksActOpenSettings },
        { "ksQQGestureSettings:", (IMP)ksActGestureSettings },
    };
    for (size_t i = 0; i < sizeof(tbl) / sizeof(tbl[0]); i++) {
        class_addMethod(dock, sel_registerName(tbl[i].name), tbl[i].imp, "v@:@");
    }
}

// -----------------------------------------------------------------------------
// Runtime swizzle: UIKeyboardDockView and its own-layout subclasses
// -----------------------------------------------------------------------------

#define KSQQ_MAX_HOOKS 32
#define KSQQ_MAX_DEPTH 16

typedef struct {
    Class cls;
    IMP orig;
} KSQQHookEntry;

static KSQQHookEntry gDockHooks[KSQQ_MAX_HOOKS];
static int gDockHookCount = 0;
static Class gDockActive[KSQQ_MAX_DEPTH];
static int gDockActiveCount = 0;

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

static KSQQHookEntry *ksFindDockHook(Class cls) {
    for (int i = 0; i < gDockHookCount; i++) {
        if (gDockHooks[i].cls == cls) return &gDockHooks[i];
    }
    return NULL;
}

static BOOL ksDockActive(Class cls) {
    for (int i = 0; i < gDockActiveCount; i++) if (gDockActive[i] == cls) return YES;
    return NO;
}

static void ksDockLayoutHook(id self, SEL _cmd) {
    Class target = Nil;
    KSQQHookEntry *ent = NULL;
    Class c = object_getClass(self);
    while (c != Nil) {
        KSQQHookEntry *e = ksFindDockHook(c);
        if (e && !ksDockActive(c)) { target = c; ent = e; break; }
        c = class_getSuperclass(c);
    }
    if (!ent) return;
    if (ent->orig) {
        if (gDockActiveCount < KSQQ_MAX_DEPTH) {
            gDockActive[gDockActiveCount++] = target;
            ((void (*)(id, SEL))ent->orig)(self, _cmd);
            gDockActiveCount--;
        }
    }
    Class dockCls = objc_getClass("UIKeyboardDockView");
    if (dockCls && [self isKindOfClass:dockCls]) {
        ksUpdateDock((UIView *)self);
    }
}

static void ksHookDockClass(Class cls, SEL sel) {
    if (!cls || gDockHookCount >= KSQQ_MAX_HOOKS) return;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    IMP old = NULL;
    if (ksClassHasOwnMethod(cls, sel)) {
        old = method_setImplementation(m, (IMP)ksDockLayoutHook);
    } else {
        old = method_getImplementation(m);
        if (!class_addMethod(cls, sel, (IMP)ksDockLayoutHook, method_getTypeEncoding(m))) return;
    }
    gDockHooks[gDockHookCount].cls = cls;
    gDockHooks[gDockHookCount].orig = old;
    gDockHookCount++;
    ksLog(@"HOOK %@ -layoutSubviews", NSStringFromClass(cls));
}

static void ksInstallDockHooks(void) {
    SEL sel = sel_registerName("layoutSubviews");
    Class dock = objc_getClass("UIKeyboardDockView");
    if (!dock) return;
    ksHookDockClass(dock, sel);

    int n = objc_getClassList(NULL, 0);
    if (n > 0) {
        Class *cs = (Class *)malloc(sizeof(Class) * (size_t)n);
        if (cs) {
            n = objc_getClassList(cs, n);
            for (int i = 0; i < n; i++) {
                Class c = cs[i];
                if (c == dock) continue;
                if (!ksIsSubclass(c, dock)) continue;
                if (!ksClassHasOwnMethod(c, sel)) continue;
                ksHookDockClass(c, sel);
            }
            free(cs);
        }
    }
}

// Optional diagnostic hook for UIKeyboardImpl layoutSubviews.
static IMP gImplOrig = NULL;

static void ksImplLayoutHook(id self, SEL _cmd) {
    if (gImplOrig) ((void (*)(id, SEL))gImplOrig)(self, _cmd);
    static int logged = 0;
    if (!logged) {
        logged = 1;
        UIView *v = [self isKindOfClass:[UIView class]] ? (UIView *)self : nil;
        ksLog(@"IMPL layout class=%@ subviews=%lu", NSStringFromClass([self class]),
              (unsigned long)(v ? v.subviews.count : 0));
    }
}

static void ksInstallImplHook(void) {
    SEL sel = sel_registerName("layoutSubviews");
    Class impl = objc_getClass("UIKeyboardImpl");
    if (!impl) { ksLog(@"NO UIKeyboardImpl class"); return; }
    Method m = class_getInstanceMethod(impl, sel);
    if (!m) { ksLog(@"NO UIKeyboardImpl -layoutSubviews"); return; }
    if (ksClassHasOwnMethod(impl, sel)) {
        gImplOrig = method_setImplementation(m, (IMP)ksImplLayoutHook);
    } else {
        gImplOrig = method_getImplementation(m);
        if (!class_addMethod(impl, sel, (IMP)ksImplLayoutHook, method_getTypeEncoding(m))) return;
    }
    ksLog(@"HOOK UIKeyboardImpl -layoutSubviews");
}

// -----------------------------------------------------------------------------
// Refresh
// -----------------------------------------------------------------------------

static void ksForceRefresh(void) {
    gCfgStamp = 0;
    UIView *d = gLastDock;
    if (!d) return;
    [d setNeedsLayout];
    [d layoutIfNeeded];
    ksUpdateDock(d);
}

// -----------------------------------------------------------------------------
// Constructor
// -----------------------------------------------------------------------------

__attribute__((constructor)) static void ksInit(void) {
    @autoreleasepool {
        ksInstallDockActions();
        ksInstallDockHooks();
        ksInstallImplHook();

        NSBundle *mb = [NSBundle mainBundle];
        Class dock = objc_getClass("UIKeyboardDockView");
        Class input = objc_getClass("UIInputViewController");
        Class impl = objc_getClass("UIKeyboardImpl");
        ksLog(@"INIT pid=%d proc=%@ bundle=%@ path=%@ dockCls=%d inputVC=%d implCls=%d dockHooks=%d log=%@",
              (int)getpid(), [[NSProcessInfo processInfo] processName],
              mb.bundleIdentifier, mb.bundlePath,
              dock != nil, input != nil, impl != nil, gDockHookCount, ksLogPathsText());
        ksLog(@"PREFS enabled=%d toolbar=%d style=%d icon=%.1f spacing=%.1f x=%.1f lift=%.1f",
              ksBoolForKey(@"enabled"), ksBoolForKey(@"toolbarEnabled"),
              ksBoolForKey(@"toolbarStyle"), (double)ksDoubleForKey(@"iconSize", 15.0),
              (double)ksDoubleForKey(@"toolbarSpacing", 4.0),
              (double)ksDoubleForKey(@"toolbarX", -25.0),
              (double)ksDoubleForKey(@"toolbarLift", 35.0));
    }
}
