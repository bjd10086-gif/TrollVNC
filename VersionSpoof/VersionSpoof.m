//
//  VersionSpoof.m
//  单文件 Objective-C Runtime 版本伪装
//  纯 <objc/runtime.h> 实现，不使用 %hook / %orig，不引入 CydiaSubstrate / ElleKit / Logos
//
//  链接：Foundation.framework + UIKit.framework（无其它框架、无第三方库）
//
//  四条红线对应实现：
//   1) 全局版本号恒为 28.4.0 —— 全程不触碰 NSBundle / infoDictionary / objectForInfoDictionaryKey:，
//      包括 /webcast/ 直播接口在内的所有非白名单请求都读到原生 28.4.0；
//   2) 路径白名单仅 /passport/、/app_alert_check/、/check_version/ 三个整段，
//      version_code= / app_version= / manifest_version_code= -> 41.3.0，
//      update_version_code= -> 41309900，其余请求原样放行（同一个 URL 对象都不换）；
//   3) User-Agent 只在「当前请求 URL 已确认命中白名单」时才改写，
//      且 setURL:/setValue: 两种调用顺序都覆盖；UA 里 28.4.0 -> 41.3.0、280400 -> 413001
//      带数字边界匹配，不会误伤 128.4.0 / 2804001 这类数字；
//   4) 零外部依赖，只用 objc/runtime.h + Foundation + UIKit。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

#pragma mark - 伪装常量

static NSString *const kSpoofVersion       = @"41.3.0";     // 伪装版本号
static NSString *const kSpoofUpdateCode    = @"41309900";   // update_version_code 伪装值
static NSString *const kSpoofUACode        = @"413001";     // User-Agent 数字版本伪装值

static NSString *const kRealVersion        = @"28.4.0";     // 真实版本号（全局保持不变）
static NSString *const kRealVersionCode    = @"280400";     // 真实数字版本号

static NSString *const kUserAgentField     = @"User-Agent";

#pragma mark - Hook 原实现登记表
//
// 安装时按「类 -> 原 IMP」登记；调用时沿实例真实类向上查找。
// __NSCFURLRequest 这类私有类重写了父类方法，只有把 hook 装到真实类上才拦得住。

#define SPOOF_HOOK_CAPACITY 128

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

#pragma mark - 接口路径白名单

static NSArray<NSString *> *SpoofTargetPathTokens(void) {
    static NSArray<NSString *> *tokens = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        tokens = @[@"passport", @"app_alert_check", @"check_version"];
    });
    return tokens;
}

// 路径按 "/" 切段后做整段匹配：
//   /passport/  /api/passport/login  /passport            -> 命中
//   /passport_info/  /mypassport/  /webcast/  /aweme/v1/feed/ -> 不命中，原样放行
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
        // 负向后行断言：version_code 不会命中 manifest_version_code / update_version_code 的尾巴
        NSString *pattern =
            @"(?<![A-Za-z0-9_])(version_code|app_version|manifest_version_code|update_version_code)=([^&#]*)";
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

    // 从后往前替换，前面的 match 位置不会被后面的替换推偏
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
    if (!SpoofURLNeedsRewrite(url)) return url; // 非白名单：原对象直接放行

    NSString *absolute = url.absoluteString;
    if (absolute.length == 0) return url;

    NSRange questionMark = [absolute rangeOfString:@"?"];
    if (questionMark.location == NSNotFound) return url; // 没有参数，原样返回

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

#pragma mark - User-Agent 改写（仅白名单路径调用）

static BOOL SpoofUserAgentNeedsRewrite(NSString *userAgent) {
    if (![userAgent isKindOfClass:[NSString class]] || userAgent.length == 0) return NO;
    if ([userAgent rangeOfString:kRealVersion].location != NSNotFound) return YES;
    if ([userAgent rangeOfString:kRealVersionCode].location != NSNotFound) return YES;
    return NO;
}

// 28.4.0 -> 41.3.0：前后不接数字/点，128.4.0、28.4.01 这类不会被截断改写
static NSRegularExpression *SpoofUserAgentVersionRegex(void) {
    static NSRegularExpression *regex = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        regex = [NSRegularExpression regularExpressionWithPattern:@"(?<![0-9.])28\\.4\\.0(?![0-9.])"
                                                          options:0
                                                            error:NULL];
    });
    return regex;
}

// 280400 -> 413001：前后不接数字，1280400、2804001 这类不会被误改
static NSRegularExpression *SpoofUserAgentCodeRegex(void) {
    static NSRegularExpression *regex = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        regex = [NSRegularExpression regularExpressionWithPattern:@"(?<![0-9])280400(?![0-9])"
                                                          options:0
                                                            error:NULL];
    });
    return regex;
}

static NSString *SpoofRewriteUserAgent(NSString *userAgent) {
    if (!SpoofUserAgentNeedsRewrite(userAgent)) return userAgent;

    NSMutableString *result = [userAgent mutableCopy];

    NSRegularExpression *versionRegex = SpoofUserAgentVersionRegex();
    if (versionRegex) {
        [versionRegex replaceMatchesInString:result
                                     options:0
                                       range:NSMakeRange(0, result.length)
                                withTemplate:kSpoofVersion];
    }

    NSRegularExpression *codeRegex = SpoofUserAgentCodeRegex();
    if (codeRegex) {
        [codeRegex replaceMatchesInString:result
                                  options:0
                                    range:NSMakeRange(0, result.length)
                             withTemplate:kSpoofUACode];
    }

    return [result copy];
}

static BOOL SpoofIsUserAgentField(NSString *field) {
    if (![field isKindOfClass:[NSString class]]) return NO;
    return [field caseInsensitiveCompare:kUserAgentField] == NSOrderedSame;
}

#pragma mark - 请求对象取值工具

static NSURL *SpoofRequestCurrentURL(id request) {
    if (!request) return nil;
    if (![request respondsToSelector:@selector(URL)]) return nil;
    id url = [request performSelector:@selector(URL)];
    return [url isKindOfClass:[NSURL class]] ? (NSURL *)url : nil;
}

// 时序 B：先 setValue: 后 setURL:。
// setValue: 当时 URL 还是 nil，UA 原样写入；URL 落定且命中白名单后在这里补一次改写。
static void SpoofSyncUserAgentIfNeeded(id request, NSURL *finalURL) {
    if (!request || !SpoofURLNeedsRewrite(finalURL)) return;
    if (![request respondsToSelector:@selector(valueForHTTPHeaderField:)] ||
        ![request respondsToSelector:@selector(setValue:forHTTPHeaderField:)]) {
        return;
    }

    NSString *userAgent = [request valueForHTTPHeaderField:kUserAgentField];
    if (!SpoofUserAgentNeedsRewrite(userAgent)) return;

    NSString *newUserAgent = SpoofRewriteUserAgent(userAgent);
    if ([newUserAgent isEqualToString:userAgent]) return;

    [request setValue:newUserAgent forHTTPHeaderField:kUserAgentField];
}

#pragma mark - Hook: -[NSMutableURLRequest setURL:]

static void SpoofSetURL(id self, SEL _cmd, NSURL *URL) {
    IMP original = SpoofOriginalIMP(self, _cmd);
    if (!original) return;

    NSURL *finalURL = SpoofRewriteURL(URL);
    ((void (*)(id, SEL, NSURL *))original)(self, _cmd, finalURL);

    SpoofSyncUserAgentIfNeeded(self, finalURL);
}

#pragma mark - Hook: -[NSMutableURLRequest setValue:forHTTPHeaderField:]

static void SpoofSetValueForHeaderField(id self, SEL _cmd, NSString *value, NSString *field) {
    IMP original = SpoofOriginalIMP(self, _cmd);
    if (!original) return;

    NSString *finalValue = value;

    // 时序 A：先 setURL: 后 setValue:。此刻 URL 已就位，只有命中白名单才动 UA
    if (SpoofIsUserAgentField(field)) {
        NSURL *currentURL = SpoofRequestCurrentURL(self);
        if (SpoofURLNeedsRewrite(currentURL)) {
            finalValue = SpoofRewriteUserAgent(value);
        }
    }

    ((void (*)(id, SEL, NSString *, NSString *))original)(self, _cmd, finalValue, field);
}

#pragma mark - Hook: -[NSMutableURLRequest addValue:forHTTPHeaderField:]
//
// 少数网络库用 addValue: 写 UA，同样只在白名单路径上改写，避免漏改。

static void SpoofAddValueForHeaderField(id self, SEL _cmd, NSString *value, NSString *field) {
    IMP original = SpoofOriginalIMP(self, _cmd);
    if (!original) return;

    NSString *finalValue = value;

    if (SpoofIsUserAgentField(field)) {
        NSURL *currentURL = SpoofRequestCurrentURL(self);
        if (SpoofURLNeedsRewrite(currentURL)) {
            finalValue = SpoofRewriteUserAgent(value);
        }
    }

    ((void (*)(id, SEL, NSString *, NSString *))original)(self, _cmd, finalValue, field);
}

#pragma mark - 覆盖 requestWithURL: / initWithURL: 创建路径
//
// 不少网络库直接用 [[NSMutableURLRequest alloc] initWithURL:] 建请求，
// 这条路径不经过 setURL:，URL 参数改写必须同时挂在 init 上；
// 非白名单 URL 传入什么就传什么，不做任何改动。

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

#pragma mark - Hook: -[UIViewController presentViewController:animated:completion:]

static NSArray<NSString *> *SpoofUpdateKeywords(void) {
    static NSArray<NSString *> *keywords = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        keywords = @[@"更新", @"升级", @"版本过低"];
    });
    return keywords;
}

static BOOL SpoofTextLooksLikeUpdatePrompt(NSString *text) {
    if (![text isKindOfClass:[NSString class]] || text.length == 0) return NO;
    for (NSString *keyword in SpoofUpdateKeywords()) {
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

    if ([view isKindOfClass:[UITextField class]]) {
        UITextField *field = (UITextField *)view;
        if (field.text.length) [collector addObject:field.text];
        if (field.placeholder.length) [collector addObject:field.placeholder];
    }

    for (UIView *subview in view.subviews) {
        SpoofCollectTextsFromView(subview, collector);
    }
}

static BOOL SpoofViewControllerIsUpdatePrompt(UIViewController *controller) {
    if (![controller isKindOfClass:[UIViewController class]]) return NO;

    NSMutableArray<NSString *> *texts = [NSMutableArray array];

    if (controller.title.length) [texts addObject:controller.title];

    if ([controller isKindOfClass:[UIAlertController class]]) {
        UIAlertController *alert = (UIAlertController *)controller;
        if (alert.title.length) [texts addObject:alert.title];
        if (alert.message.length) [texts addObject:alert.message];
        for (UIAlertAction *action in alert.actions) {
            if (action.title.length) [texts addObject:action.title];
        }
    } else {
        // 自定义弹窗控制器：按常见文案属性兜底读取
        NSArray<NSString *> *candidateKeys = @[@"message", @"text", @"content", @"contentText", @"alertText", @"tipText"];
        for (NSString *key in candidateKeys) {
            if (![controller respondsToSelector:NSSelectorFromString(key)]) continue;
            id value = nil;
            @try {
                value = [controller valueForKey:key];
            } @catch (__unused NSException *exception) {
                value = nil;
            }
            if ([value isKindOfClass:[NSString class]] && [(NSString *)value length]) {
                [texts addObject:(NSString *)value];
            }
        }
    }

    // present 前强制取一次 view，从视图树里捡 UILabel / UIButton / UITextView 文案
    @try {
        UIView *view = controller.isViewLoaded ? controller.view : [controller view];
        if (view) SpoofCollectTextsFromView(view, texts);
    } @catch (__unused NSException *exception) {
        // 视图加载失败时只依赖已收集的文案
    }

    for (NSString *text in texts) {
        if (SpoofTextLooksLikeUpdatePrompt(text)) return YES;
    }

    return NO;
}

static void SpoofPresentViewController(id self, SEL _cmd, UIViewController *viewController,
                                       BOOL animated, void (^completion)(void)) {
    IMP original = SpoofOriginalIMP(self, _cmd);
    if (!original) return;

    if (SpoofViewControllerIsUpdatePrompt(viewController)) {
        NSLog(@"[VersionSpoof] 已拦截更新弹窗：%@", NSStringFromClass([viewController class]));
        // 让调用方的 completion 照常回调，避免其内部状态卡在“等待弹出完成”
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

#pragma mark - Hook 安装器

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

    if (!target) return; // 方法继承自父类，由父类那一份负责

    IMP original = method_getImplementation(target);
    if (!SpoofRegisterOriginalIMP(cls, selector, original)) return;

    method_setImplementation(target, replacement);
}

// 对 rootClass 以及所有已注册子类（含 __NSCFURLRequest 这类私有实现类）安装 hook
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
        SpoofInstallSelectorInFamily(mutableRequestClass,
                                     @selector(setValue:forHTTPHeaderField:),
                                     (IMP)(void *)SpoofSetValueForHeaderField);
        SpoofInstallSelectorInFamily(mutableRequestClass,
                                     @selector(addValue:forHTTPHeaderField:),
                                     (IMP)(void *)SpoofAddValueForHeaderField);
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
    Class viewControllerClass = objc_getClass("UIViewController");
    if (!viewControllerClass) return;

    SpoofInstallSelectorInFamily(viewControllerClass,
                                 @selector(presentViewController:animated:completion:),
                                 (IMP)(void *)SpoofPresentViewController);
}

#pragma mark - 入口

__attribute__((constructor))
static void VersionSpoofInitialize(void) {
    @autoreleasepool {
        SpoofInstallRequestHooks();
        SpoofInstallAlertHooks();

        NSLog(@"[VersionSpoof] loaded: 全局保持 %@ 不变（含 /webcast/ 直播）；仅 passport / app_alert_check / "
              @"check_version 伪装为 %@（update_version_code=%@，UA 数字码=%@），共登记 %d 处 hook",
              kRealVersion, kSpoofVersion, kSpoofUpdateCode, kSpoofUACode, SpoofHookCount);
    }
}
