//
//  VersionSpoof.m  →  libmedia_ext.dylib
//
//  低特征版本：
//   · 只做 URL 版本参数的定向改写，不改请求头；
//   · 没有任何日志输出；
//   · 不读取 Bundle 版本信息，全局版本号与 /webcast/ 直播协议恒为原生 28.4.0；
//   · 纯 <objc/runtime.h>，不使用 %hook / %orig / CydiaSubstrate。
//
//  改写规则（仅当 URL 路径整段命中 passport、app_alert_check、check_version）：
//      version_code=          -> 41.3.0
//      app_version=           -> 41.3.0
//      update_version_code=   -> 41309900
//  其余请求原对象放行，一个字节不改。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

#pragma mark - 常量

static NSString *const kSpoofVersion    = @"41.3.0";
static NSString *const kSpoofUpdateCode = @"41309900";

// 改写范围编译开关：
//   0 = 只装方法替换、完全不改任何 URL（用于定位「是不是方法替换本身把请求搞坏」）
//   1 = 只改更新检测接口 app_alert_check / check_version，不碰 passport，登录走原生（默认，最安全）
//   2 = 三个白名单全改（含 passport，登录接口也会被改，可能触发服务端签名失配）
#ifndef VS_SPOOF_MODE
#define VS_SPOOF_MODE 1
#endif

// 弹窗拦截为可选编译项，默认 0：产物里不含任何 UIViewController 方法替换。
// 需要时用 -DVS_ENABLE_POPUP_BLOCK=1（build.sh：POPUP_BLOCK=1）。
#ifndef VS_ENABLE_POPUP_BLOCK
#define VS_ENABLE_POPUP_BLOCK 0
#endif

#pragma mark - 原 IMP 登记表

#define SPOOF_HOOK_CAPACITY 64

typedef struct {
    Class cls;
    SEL   sel;
    IMP   imp;
} SpoofHookEntry;

static SpoofHookEntry SpoofHookTable[SPOOF_HOOK_CAPACITY];
static int SpoofHookCount = 0;

static BOOL SpoofRegisterOriginalIMP(Class cls, SEL sel, IMP imp) {
    if (!cls || !sel || !imp) return NO;
    if (SpoofHookCount >= SPOOF_HOOK_CAPACITY) return NO;
    SpoofHookTable[SpoofHookCount].cls = cls;
    SpoofHookTable[SpoofHookCount].sel = sel;
    SpoofHookTable[SpoofHookCount].imp = imp;
    SpoofHookCount++;
    return YES;
}

static IMP SpoofOriginalIMP(id self, SEL sel) {
    if (!self || !sel) return NULL;
    for (Class cls = object_getClass(self); cls != Nil; cls = class_getSuperclass(cls)) {
        for (int i = 0; i < SpoofHookCount; i++) {
            if (SpoofHookTable[i].cls == cls && sel_isEqual(SpoofHookTable[i].sel, sel)) {
                return SpoofHookTable[i].imp;
            }
        }
    }
    return NULL;
}

#pragma mark - 路径白名单

static NSArray<NSString *> *SpoofTargetPathTokens(void) {
    static NSArray<NSString *> *tokens = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
#if VS_SPOOF_MODE == 0
        tokens = @[];
#elif VS_SPOOF_MODE == 2
        tokens = @[@"passport", @"app_alert_check", @"check_version"];
#else
        tokens = @[@"app_alert_check", @"check_version"];
#endif
    });
    return tokens;
}

// 按 "/" 切段整段比较：/passport/、/api/passport/login 命中；
// /passport_info/、/mypassport/、/webcast/、/aweme/v1/feed/ 不命中。
static BOOL SpoofPathMatchesTarget(NSString *path) {
    if (path.length == 0) return NO;

    NSString *trimmed = path;
    if ([trimmed hasPrefix:@"/"]) trimmed = [trimmed substringFromIndex:1];
    if (trimmed.length == 0) return NO;

    NSArray<NSString *> *segments = [trimmed componentsSeparatedByString:@"/"];
    NSArray<NSString *> *tokens = SpoofTargetPathTokens();

    for (NSString *segment in segments) {
        if (segment.length == 0) continue;
        for (NSString *token in tokens) {
            if ([segment caseInsensitiveCompare:token] == NSOrderedSame) return YES;
        }
    }
    return NO;
}

static BOOL SpoofURLNeedsRewrite(NSURL *url) {
    if (![url isKindOfClass:[NSURL class]]) return NO;
    return SpoofPathMatchesTarget(url.path);
}

#pragma mark - 版本参数正则

static NSRegularExpression *SpoofVersionQueryRegex(void) {
    static NSRegularExpression *regex = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // 负向后行断言：version_code 不会命中 update_version_code 的尾巴
        NSString *pattern =
            @"(?<![A-Za-z0-9_])(version_code|app_version|update_version_code)=([^&#]*)";
        regex = [NSRegularExpression regularExpressionWithPattern:pattern
                                                          options:NSRegularExpressionCaseInsensitive
                                                            error:NULL];
    });
    return regex;
}

static NSString *SpoofRewriteQuery(NSString *query) {
    if (query.length == 0) return query;

    NSRegularExpression *regex = SpoofVersionQueryRegex();
    if (!regex) return query;

    NSArray<NSTextCheckingResult *> *matches =
        [regex matchesInString:query options:0 range:NSMakeRange(0, query.length)];
    if (matches.count == 0) return query;

    NSMutableString *result = [query mutableCopy];

    // 从后往前替换，避免前面的替换推偏后面的 range
    for (NSTextCheckingResult *match in [matches reverseObjectEnumerator]) {
        if (match.numberOfRanges < 3) continue;

        NSRange keyRange = [match rangeAtIndex:1];
        NSRange valueRange = [match rangeAtIndex:2];
        if (keyRange.location == NSNotFound || valueRange.location == NSNotFound) continue;

        NSString *key = [[query substringWithRange:keyRange] lowercaseString];
        NSString *newValue = [key isEqualToString:@"update_version_code"] ? kSpoofUpdateCode : kSpoofVersion;

        [result replaceCharactersInRange:valueRange withString:newValue];
    }

    return [result copy];
}

static NSURL *SpoofRewriteURL(NSURL *url) {
    if (!SpoofURLNeedsRewrite(url)) return url;

    NSString *absolute = url.absoluteString;
    if (absolute.length == 0) return url;

    NSRange questionMark = [absolute rangeOfString:@"?"];
    if (questionMark.location == NSNotFound) return url;

    NSUInteger queryStart = questionMark.location + 1;
    NSUInteger queryEnd = absolute.length;

    NSRange tail = NSMakeRange(queryStart, absolute.length - queryStart);
    NSRange hashMark = [absolute rangeOfString:@"#" options:0 range:tail];
    if (hashMark.location != NSNotFound) queryEnd = hashMark.location;

    NSRange queryRange = NSMakeRange(queryStart, queryEnd - queryStart);
    NSString *query = [absolute substringWithRange:queryRange];
    NSString *newQuery = SpoofRewriteQuery(query);
    if ([newQuery isEqualToString:query]) return url;

    NSString *newAbsolute = [NSString stringWithFormat:@"%@%@%@",
                             [absolute substringToIndex:queryStart],
                             newQuery,
                             [absolute substringFromIndex:queryEnd]];

    NSURL *newURL = [NSURL URLWithString:newAbsolute];
    return newURL ?: url;
}

#pragma mark - Hook: -[NSMutableURLRequest setURL:]

static void SpoofSetURL(id self, SEL _cmd, NSURL *URL) {
    IMP original = SpoofOriginalIMP(self, _cmd);
    if (!original) return;

    NSURL *finalURL = SpoofRewriteURL(URL);
    ((void (*)(id, SEL, NSURL *))original)(self, _cmd, finalURL);
}

#pragma mark - 覆盖 requestWithURL: / initWithURL: 创建路径

static id SpoofRequestInitWithURL(id self, SEL _cmd, NSURL *URL) {
    IMP original = SpoofOriginalIMP(self, _cmd);
    NSURL *finalURL = SpoofRewriteURL(URL);
    if (!original) return self;
    return ((id (*)(id, SEL, NSURL *))original)(self, _cmd, finalURL);
}

static id SpoofRequestInitWithURLAndPolicy(id self, SEL _cmd, NSURL *URL,
                                           NSURLRequestCachePolicy policy, NSTimeInterval timeout) {
    IMP original = SpoofOriginalIMP(self, _cmd);
    NSURL *finalURL = SpoofRewriteURL(URL);
    if (!original) return self;
    return ((id (*)(id, SEL, NSURL *, NSURLRequestCachePolicy, NSTimeInterval))original)(self, _cmd,
                                                                                         finalURL, policy, timeout);
}

#pragma mark - 可选：更新弹窗拦截（默认不编译）

#if VS_ENABLE_POPUP_BLOCK

static NSArray<NSString *> *SpoofPromptKeywords(void) {
    static NSArray<NSString *> *keywords = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        keywords = @[@"版本过低", @"发现新版本", @"强制更新", @"立即升级", @"前往升级",
                     @"去升级", @"需要升级", @"请升级", @"升级后", @"更新到", @"更新至",
                     @"无法继续使用", @"不再支持"];
    });
    return keywords;
}

static BOOL SpoofClassLooksLikeLoginFlow(NSString *className) {
    if (className.length == 0) return NO;
    static NSArray<NSString *> *tokens = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        tokens = @[@"login", @"signin", @"sign_in", @"auth", @"passport", @"account",
                   @"webview", @"webcontroller", @"browser", @"safari", @"document",
                   @"agreement", @"privacy", @"permission", @"verify", @"captcha",
                   @"sheet", @"picker", @"keyboard"];
    });
    NSString *lower = className.lowercaseString;
    for (NSString *token in tokens) {
        if ([lower rangeOfString:token].location != NSNotFound) return YES;
    }
    return NO;
}

static BOOL SpoofTextMatchesAny(NSString *text) {
    if (![text isKindOfClass:[NSString class]] || text.length == 0) return NO;
    if (text.length > 400) return NO;
    for (NSString *keyword in SpoofPromptKeywords()) {
        if ([text rangeOfString:keyword].location != NSNotFound) return YES;
    }
    return NO;
}

static void SpoofCollectTextsFromView(UIView *view, NSMutableArray<NSString *> *collector) {
    if (!view || !collector) return;

    if ([view isKindOfClass:[UILabel class]]) {
        NSString *text = ((UILabel *)view).text;
        if (text.length) [collector addObject:text];
        NSString *attributed = ((UILabel *)view).attributedText.string;
        if (attributed.length) [collector addObject:attributed];
    }
    if ([view isKindOfClass:[UITextView class]]) {
        NSString *text = ((UITextView *)view).text;
        if (text.length) [collector addObject:text];
    }
    if ([view isKindOfClass:[UIButton class]]) {
        UIButton *button = (UIButton *)view;
        NSString *title = [button titleForState:UIControlStateNormal];
        if (title.length) [collector addObject:title];
        if (button.titleLabel.text.length) [collector addObject:button.titleLabel.text];
    }

    for (UIView *subview in view.subviews) {
        SpoofCollectTextsFromView(subview, collector);
    }
}

static NSUInteger SpoofViewNodeCount(UIView *root, NSUInteger cap) {
    if (!root) return 0;
    NSUInteger count = 0;
    NSUInteger index = 0;
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:root];
    while (index < queue.count && count <= cap) {
        UIView *node = queue[index];
        index += 1;
        count += 1;
        for (UIView *child in node.subviews) {
            [queue addObject:child];
        }
    }
    return count;
}

static BOOL SpoofViewControllerIsUpdatePrompt(UIViewController *controller) {
    if (![controller isKindOfClass:[UIViewController class]]) return NO;
    if (SpoofClassLooksLikeLoginFlow(NSStringFromClass([controller class]))) return NO;

    if ([controller isKindOfClass:[UIAlertController class]]) {
        UIAlertController *alert = (UIAlertController *)controller;
        NSMutableString *joined = [NSMutableString string];
        if (alert.title.length) [joined appendString:alert.title];
        if (alert.message.length) [joined appendString:alert.message];
        for (UIAlertAction *action in alert.actions) {
            if (action.title.length) [joined appendString:action.title];
        }
        return SpoofTextMatchesAny(joined);
    }

    // 不主动 loadView，避免打断 present 流程
    if (!controller.isViewLoaded) return NO;

    UIView *view = controller.view;
    if (!view) return NO;
    if (SpoofViewNodeCount(view, 80) > 80) return NO;

    NSMutableArray<NSString *> *texts = [NSMutableArray array];
    SpoofCollectTextsFromView(view, texts);
    if (texts.count == 0 || texts.count > 40) return NO;

    for (NSString *text in texts) {
        if (SpoofTextMatchesAny(text)) return YES;
    }
    return NO;
}

static void SpoofPresentViewController(id self, SEL _cmd, UIViewController *viewController,
                                       BOOL animated, void (^completion)(void)) {
    IMP original = SpoofOriginalIMP(self, _cmd);
    if (!original) return;

    BOOL shouldBlock = NO;
    @try {
        shouldBlock = SpoofViewControllerIsUpdatePrompt(viewController);
    } @catch (__unused NSException *exception) {
        shouldBlock = NO;
    }

    if (shouldBlock) {
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion();
            });
        }
        return;
    }

    ((void (*)(id, SEL, UIViewController *, BOOL, void (^)(void)))original)(self, _cmd,
                                                                            viewController, animated, completion);
}

#endif /* VS_ENABLE_POPUP_BLOCK */

#pragma mark - 安装器

static void SpoofHookClassIfOwnsSelector(Class cls, SEL selector, IMP replacement) {
    if (!cls || !selector || !replacement) return;

    unsigned int methodCount = 0;
    Method *methods = class_copyMethodList(cls, &methodCount);
    if (!methods) return;

    Method target = NULL;
    for (unsigned int i = 0; i < methodCount; i++) {
        if (sel_isEqual(method_getName(methods[i]), selector)) {
            target = methods[i];
            break;
        }
    }
    free(methods);

    if (!target) return;

    IMP original = method_getImplementation(target);
    if (!SpoofRegisterOriginalIMP(cls, selector, original)) return;

    method_setImplementation(target, replacement);
}

static void SpoofInstallSelectorInFamily(Class rootClass, SEL selector, IMP replacement) {
    if (!rootClass || !selector || !replacement) return;

    SpoofHookClassIfOwnsSelector(rootClass, selector, replacement);

    int classCount = objc_getClassList(NULL, 0);
    if (classCount <= 0) return;

    Class *classes = (Class *)calloc((size_t)classCount, sizeof(Class));
    if (!classes) return;

    int actualCount = objc_getClassList(classes, classCount);
    for (int i = 0; i < actualCount; i++) {
        Class cls = classes[i];
        for (Class super = class_getSuperclass(cls); super != Nil; super = class_getSuperclass(super)) {
            if (super == rootClass) {
                SpoofHookClassIfOwnsSelector(cls, selector, replacement);
                break;
            }
        }
    }

    free(classes);
}

static void SpoofInstallRequestHooks(void) {
    Class mutableRequestClass = objc_getClass("NSMutableURLRequest");
    Class requestClass = objc_getClass("NSURLRequest");

    if (mutableRequestClass) {
        SpoofInstallSelectorInFamily(mutableRequestClass,
                                     @selector(setURL:),
                                     (IMP)(void *)SpoofSetURL);
    }

    if (requestClass) {
        SpoofInstallSelectorInFamily(requestClass,
                                     @selector(initWithURL:),
                                     (IMP)(void *)SpoofRequestInitWithURL);
        SpoofInstallSelectorInFamily(requestClass,
                                     @selector(initWithURL:cachePolicy:timeoutInterval:),
                                     (IMP)(void *)SpoofRequestInitWithURLAndPolicy);
    }
}

static void SpoofInstallAlertHooks(void) {
#if VS_ENABLE_POPUP_BLOCK
    Class viewControllerClass = objc_getClass("UIViewController");
    if (!viewControllerClass) return;
    SpoofInstallSelectorInFamily(viewControllerClass,
                                 @selector(presentViewController:animated:completion:),
                                 (IMP)(void *)SpoofPresentViewController);
#endif
}

#pragma mark - 入口

__attribute__((constructor))
static void VersionSpoofInitialize(void) {
    @autoreleasepool {
        SpoofInstallRequestHooks();
        SpoofInstallAlertHooks();
    }
}
