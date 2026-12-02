//
//  VersionSpoof.m
//  兼容性测试辅助库：版本参数伪装 + 升级弹窗拦截 + App Store 实时版本同步
//
//  运行环境：iOS 14+ / 非越狱 / TrollFools 注入（LC_LOAD_DYLIB）
//  依赖：Foundation + UIKit + Objective-C Runtime，无任何第三方依赖
//        不使用 CydiaSubstrate / ElleKit / Logos（%hook / %orig）
//
//  编译：
//    SDK=$(xcrun --sdk iphoneos --show-sdk-path)
//    clang -arch arm64 -dynamiclib -fobjc-arc -O2 \
//          -isysroot "$SDK" -mios-version-min=14.0 \
//          -framework Foundation -framework UIKit -framework CoreGraphics \
//          -Wl,-undefined,dynamic_lookup \
//          -install_name @executable_path/VersionSpoof.dylib \
//          -o VersionSpoof.dylib VersionSpoof.m
//
//  配置项（写入宿主 App 的 NSUserDefaults 域）：
//    VSShortVersion     当前伪装版本号，默认 41.3.0
//    VSBundleVersion    当前伪装构建号，默认 413001
//    VSUpdateCode       当前 update_version_code，默认 41309900
//    VSAutoUpdate       每次启动联网拉取 App Store 最新版本，默认 YES
//    VSLookupID         App Store 数字 ID，默认 1142110895（抖音）
//    VSEnabled          总开关，默认 YES
//    VSBlockPopups      弹窗拦截开关，默认 YES
//    VSExtraKeywords    追加拦截关键词，英文逗号分隔
//    VSVerboseLog       输出调试日志，默认 NO
//    VSVersionSource    版本来源标记：default / remote / manual
//
//  交互：三指双击屏幕任意位置呼出设置面板。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

#pragma mark - 常量

static NSString * const VSKeyShortVersion  = @"VSShortVersion";
static NSString * const VSKeyBundleVersion = @"VSBundleVersion";
static NSString * const VSKeyUpdateCode    = @"VSUpdateCode";
static NSString * const VSKeyAutoUpdate    = @"VSAutoUpdate";
static NSString * const VSKeyLookupID      = @"VSLookupID";
static NSString * const VSKeyEnabled       = @"VSEnabled";
static NSString * const VSKeyBlockPopups   = @"VSBlockPopups";
static NSString * const VSKeyExtraKeywords = @"VSExtraKeywords";
static NSString * const VSKeyVerboseLog    = @"VSVerboseLog";
static NSString * const VSKeyVersionSource = @"VSVersionSource";

static NSString * const VSKeyLaunchTimestamp = @"VSLaunchTimestamp";
static NSString * const VSKeyLaunchSegfaults = @"VSLaunchSegfaults";

static NSString * const VSDefaultShortVersion  = @"41.3.0";
static NSString * const VSDefaultBundleVersion = @"413001";
static NSString * const VSDefaultUpdateCode    = @"41309900";
static NSString * const VSDefaultLookupID      = @"1142110895";

// 连续启动后存活不足该秒数，判定为一次异常退出
static const NSTimeInterval VSHeartbeatSeconds = 15.0;
// 连续异常退出达到该次数，自动进入安全模式（关闭全部 hook）
static const NSInteger VSSegfaultThreshold = 2;

static char VSPanelMarkerKey;
static char VSHiddenMarkerKey;

#pragma mark - 日志

static BOOL VSLogEnabled(void) {
    static BOOL enabled = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        enabled = [[NSUserDefaults standardUserDefaults] boolForKey:VSKeyVerboseLog];
    });
    return enabled;
}

#define VSLog(fmt, ...) do { if (VSLogEnabled()) { NSLog((@"[VersionSpoof] " fmt), ##__VA_ARGS__); } } while (0)

#pragma mark - 基础工具

static BOOL VSIsAllDigits(NSString *s) {
    if (s.length == 0) return NO;
    static NSCharacterSet *nonDigits;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        nonDigits = [[NSCharacterSet decimalDigitCharacterSet] invertedSet];
    });
    return [s rangeOfCharacterFromSet:nonDigits].location == NSNotFound;
}

// a.b / a.b.c / a.b.c.d
static BOOL VSIsDottedVersion(NSString *s) {
    if (s.length == 0) return NO;
    NSArray<NSString *> *parts = [s componentsSeparatedByString:@"."];
    if (parts.count < 2 || parts.count > 4) return NO;
    for (NSString *part in parts) {
        if (!VSIsAllDigits(part)) return NO;
    }
    return YES;
}

static NSString *VSTrimmed(NSString *s) {
    if (s.length == 0) return @"";
    return [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

static NSString *VSPercentDecoded(NSString *s) {
    if (s.length == 0) return s;
    if ([s rangeOfString:@"%"].location == NSNotFound) return s;
    NSString *decoded = [s stringByRemovingPercentEncoding];
    return decoded ?: s;
}

// 版本号拆成 主.次.修订，缺位补 0，多余位忽略
static BOOL VSComponentsFromVersion(NSString *version,
                                    NSInteger *outMajor,
                                    NSInteger *outMinor,
                                    NSInteger *outPatch) {
    NSString *trimmed = VSTrimmed(version);
    if (trimmed.length == 0) return NO;

    NSArray<NSString *> *parts = [trimmed componentsSeparatedByString:@"."];
    if (parts.count == 0) return NO;

    NSInteger values[3] = {0, 0, 0};
    for (NSUInteger index = 0; index < parts.count && index < 3; index++) {
        NSString *piece = parts[index];
        if (!VSIsAllDigits(piece)) return NO;
        values[index] = piece.integerValue;
    }

    if (outMajor) *outMajor = values[0];
    if (outMinor) *outMinor = values[1];
    if (outPatch) *outPatch = values[2];
    return YES;
}

// 42.1.0 -> 421001
static NSString *VSBuildFromVersion(NSString *version) {
    NSInteger major = 0, minor = 0, patch = 0;
    if (!VSComponentsFromVersion(version, &major, &minor, &patch)) return nil;
    return [NSString stringWithFormat:@"%ld%ld%03ld",
            (long)major, (long)minor, (long)patch];
}

// 42.1.0 -> 42109900 ；41.3.0 -> 41309900
static NSString *VSUpdateCodeFromVersion(NSString *version) {
    NSInteger major = 0, minor = 0, patch = 0;
    if (!VSComponentsFromVersion(version, &major, &minor, &patch)) return nil;
    return [NSString stringWithFormat:@"%ld%ld%05ld",
            (long)major, (long)minor, (long)(patch * 1000 + 9900)];
}

// 把版本号转成安全的正则替换模板（转义 \ 与 $）
static NSString *VSEscapedRegexTemplate(NSString *s) {
    if (s.length == 0) return @"";
    NSMutableString *mutable = [s mutableCopy];
    [mutable replaceOccurrencesOfString:@"\\" withString:@"\\\\"
                                options:0 range:NSMakeRange(0, mutable.length)];
    [mutable replaceOccurrencesOfString:@"$" withString:@"\\$"
                                options:0 range:NSMakeRange(0, mutable.length)];
    return mutable;
}

// 带正则缓存的正则替换
static NSString *VSRegexReplace(NSString *input, NSString *pattern, NSString *template) {
    if (input.length == 0 || pattern.length == 0) return input;

    static NSMutableDictionary<NSString *, NSRegularExpression *> *cache;
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [NSMutableDictionary dictionary];
        lock = [[NSLock alloc] init];
    });

    NSRegularExpression *regex = nil;
    [lock lock];
    regex = cache[pattern];
    [lock unlock];

    if (!regex) {
        regex = [NSRegularExpression regularExpressionWithPattern:pattern options:0 error:NULL];
        if (regex) {
            [lock lock];
            cache[pattern] = regex;
            [lock unlock];
        }
    }
    if (!regex) return input;

    return [regex stringByReplacingMatchesInString:input
                                           options:0
                                             range:NSMakeRange(0, input.length)
                                      withTemplate:template ?: @""];
}

#pragma mark - 1. 配置中心

@interface VSConfig : NSObject

@property (nonatomic, copy, readonly) NSString *shortVersion;
@property (nonatomic, copy, readonly) NSString *bundleVersion;
@property (nonatomic, copy, readonly) NSString *updateCode;
@property (nonatomic, copy, readonly) NSString *versionSource;
@property (nonatomic, copy, readonly) NSString *lookupID;
@property (nonatomic, assign, readonly) BOOL enabled;
@property (nonatomic, assign, readonly) BOOL blockPopups;
@property (nonatomic, assign, readonly) BOOL autoUpdate;
@property (nonatomic, copy, readonly) NSArray<NSString *> *keywords;
@property (nonatomic, assign, readonly) NSUInteger generation;

+ (instancetype)shared;

- (NSArray<NSString *> *)buildKeywords;
- (void)reload;

- (BOOL)saveShortVersion:(NSString *)shortVersion
           bundleVersion:(NSString *)bundleVersion
              updateCode:(NSString *)updateCode;

// App Store 拉回最新版本号后调用：自动换算构建号与 update_version_code 并落盘
- (BOOL)applyRemoteVersion:(NSString *)version;

- (void)applyEnabled:(BOOL)enabled;
- (void)applyBlockPopups:(BOOL)blockPopups;
- (void)applyAutoUpdate:(BOOL)autoUpdate;
- (void)resetToDefaults;

@end

@implementation VSConfig {
    NSLock *_lock;
    NSString *_shortVersion;
    NSString *_bundleVersion;
    NSString *_updateCode;
    NSString *_versionSource;
    NSString *_lookupID;
    BOOL _enabled;
    BOOL _blockPopups;
    BOOL _autoUpdate;
    NSArray<NSString *> *_keywords;
    NSUInteger _generation;
}

+ (instancetype)shared {
    static VSConfig *instance = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        instance = [[VSConfig alloc] init];
        [instance reload];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _lock = [[NSLock alloc] init];
        _shortVersion = VSDefaultShortVersion;
        _bundleVersion = VSDefaultBundleVersion;
        _updateCode = VSDefaultUpdateCode;
        _versionSource = @"default";
        _lookupID = VSDefaultLookupID;
        _enabled = YES;
        _blockPopups = YES;
        _autoUpdate = YES;
        _keywords = [self buildKeywords];
        _generation = 1;
    }
    return self;
}

- (NSArray<NSString *> *)buildKeywords {
    NSMutableArray<NSString *> *list = [@[
        @"版本过低",
        @"客户端版本过低",
        @"版本已过期",
        @"立即升级",
        @"发现新版本",
        @"强制更新",
        @"请升级",
        @"去升级",
        @"前往升级",
        @"需要升级",
        @"更新后体验"
    ] mutableCopy];

    NSString *extra = [[NSUserDefaults standardUserDefaults] stringForKey:VSKeyExtraKeywords];
    if (extra.length > 0) {
        NSArray<NSString *> *pieces = [extra componentsSeparatedByString:@","];
        for (NSString *piece in pieces) {
            NSString *word = VSTrimmed(piece);
            if (word.length >= 2 && ![list containsObject:word]) {
                [list addObject:word];
            }
        }
    }
    return [list copy];
}

- (void)reload {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];

    NSString *shortVersion = [defaults stringForKey:VSKeyShortVersion];
    NSString *bundleVersion = [defaults stringForKey:VSKeyBundleVersion];
    NSString *updateCode = [defaults stringForKey:VSKeyUpdateCode];
    NSString *versionSource = [defaults stringForKey:VSKeyVersionSource];
    NSString *lookupID = [defaults stringForKey:VSKeyLookupID];

    id enabledObject = [defaults objectForKey:VSKeyEnabled];
    id popupObject = [defaults objectForKey:VSKeyBlockPopups];
    id autoObject = [defaults objectForKey:VSKeyAutoUpdate];

    BOOL enabled = enabledObject ? [defaults boolForKey:VSKeyEnabled] : YES;
    BOOL blockPopups = popupObject ? [defaults boolForKey:VSKeyBlockPopups] : YES;
    BOOL autoUpdate = autoObject ? [defaults boolForKey:VSKeyAutoUpdate] : YES;

    NSArray<NSString *> *keywords = [self buildKeywords];

    [_lock lock];
    _shortVersion = (shortVersion.length > 0) ? [shortVersion copy] : VSDefaultShortVersion;
    _bundleVersion = (bundleVersion.length > 0) ? [bundleVersion copy] : VSDefaultBundleVersion;
    _updateCode = (updateCode.length > 0) ? [updateCode copy] : VSDefaultUpdateCode;
    _versionSource = (versionSource.length > 0) ? [versionSource copy] : @"default";
    _lookupID = (lookupID.length > 0) ? [lookupID copy] : VSDefaultLookupID;
    _enabled = enabled;
    _blockPopups = blockPopups;
    _autoUpdate = autoUpdate;
    _keywords = keywords;
    _generation += 1;

    NSString *loggedVersion = [_shortVersion copy];
    NSString *loggedBuild = [_bundleVersion copy];
    NSString *loggedCode = [_updateCode copy];
    NSString *loggedSource = [_versionSource copy];
    [_lock unlock];

    VSLog(@"配置载入 version=%@ build=%@ code=%@ source=%@ enabled=%d popups=%d auto=%d",
          loggedVersion, loggedBuild, loggedCode, loggedSource,
          (int)enabled, (int)blockPopups, (int)autoUpdate);
}

- (BOOL)saveShortVersion:(NSString *)shortVersion
           bundleVersion:(NSString *)bundleVersion
              updateCode:(NSString *)updateCode {
    NSString *sv = VSTrimmed(shortVersion);
    NSString *bv = VSTrimmed(bundleVersion);
    NSString *uc = VSTrimmed(updateCode);

    if (!VSIsDottedVersion(sv)) return NO;
    if (!VSIsAllDigits(bv) || bv.length < 4) return NO;
    if (!VSIsAllDigits(uc)) return NO;

    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setObject:sv forKey:VSKeyShortVersion];
    [defaults setObject:bv forKey:VSKeyBundleVersion];
    [defaults setObject:uc forKey:VSKeyUpdateCode];
    [defaults setObject:@"manual" forKey:VSKeyVersionSource];
    [defaults synchronize];

    [self reload];
    return YES;
}

- (BOOL)applyRemoteVersion:(NSString *)version {
    NSString *trimmed = VSTrimmed(version);
    if (!VSIsDottedVersion(trimmed)) {
        VSLog(@"远程版本号格式非法：%@", version);
        return NO;
    }

    NSString *build = VSBuildFromVersion(trimmed);
    NSString *code = VSUpdateCodeFromVersion(trimmed);
    if (build.length == 0 || code.length == 0) return NO;

    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setObject:trimmed forKey:VSKeyShortVersion];
    [defaults setObject:build forKey:VSKeyBundleVersion];
    [defaults setObject:code forKey:VSKeyUpdateCode];
    [defaults setObject:@"remote" forKey:VSKeyVersionSource];
    [defaults synchronize];

    [self reload];
    return YES;
}

- (void)applyEnabled:(BOOL)enabled {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setBool:enabled forKey:VSKeyEnabled];
    [defaults synchronize];
    [self reload];
}

- (void)applyBlockPopups:(BOOL)blockPopups {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setBool:blockPopups forKey:VSKeyBlockPopups];
    [defaults synchronize];
    [self reload];
}

- (void)applyAutoUpdate:(BOOL)autoUpdate {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setBool:autoUpdate forKey:VSKeyAutoUpdate];
    [defaults synchronize];
    [self reload];
}

- (void)resetToDefaults {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults removeObjectForKey:VSKeyShortVersion];
    [defaults removeObjectForKey:VSKeyBundleVersion];
    [defaults removeObjectForKey:VSKeyUpdateCode];
    [defaults removeObjectForKey:VSKeyVersionSource];
    [defaults setBool:YES forKey:VSKeyEnabled];
    [defaults setBool:YES forKey:VSKeyBlockPopups];
    [defaults setBool:YES forKey:VSKeyAutoUpdate];
    [defaults synchronize];
    [self reload];
}

- (NSString *)shortVersion {
    [_lock lock];
    NSString *value = [_shortVersion copy];
    [_lock unlock];
    return value;
}

- (NSString *)bundleVersion {
    [_lock lock];
    NSString *value = [_bundleVersion copy];
    [_lock unlock];
    return value;
}

- (NSString *)updateCode {
    [_lock lock];
    NSString *value = [_updateCode copy];
    [_lock unlock];
    return value;
}

- (NSString *)versionSource {
    [_lock lock];
    NSString *value = [_versionSource copy];
    [_lock unlock];
    return value;
}

- (NSString *)lookupID {
    [_lock lock];
    NSString *value = [_lookupID copy];
    [_lock unlock];
    return value;
}

- (BOOL)enabled {
    [_lock lock];
    BOOL value = _enabled;
    [_lock unlock];
    return value;
}

- (BOOL)blockPopups {
    [_lock lock];
    BOOL value = _blockPopups;
    [_lock unlock];
    return value;
}

- (BOOL)autoUpdate {
    [_lock lock];
    BOOL value = _autoUpdate;
    [_lock unlock];
    return value;
}

- (NSArray<NSString *> *)keywords {
    [_lock lock];
    NSArray<NSString *> *value = _keywords;
    [_lock unlock];
    return value;
}

- (NSUInteger)generation {
    [_lock lock];
    NSUInteger value = _generation;
    [_lock unlock];
    return value;
}

@end

#pragma mark - 2. Runtime Swizzle 基础设施

static void VSSwizzleMethod(Class cls, SEL originalSel, SEL replacementSel, BOOL isClassMethod) {
    if (!cls || !originalSel || !replacementSel) return;

    // 类方法就是元类的实例方法，统一走 class_getInstanceMethod
    Class target = isClassMethod ? object_getClass(cls) : cls;
    if (!target) return;

    Method original = class_getInstanceMethod(target, originalSel);
    Method replacement = class_getInstanceMethod(target, replacementSel);
    if (!original || !replacement) {
        VSLog(@"swizzle 跳过 %@：缺少 %@ 或 %@",
              NSStringFromClass(cls),
              NSStringFromSelector(originalSel),
              NSStringFromSelector(replacementSel));
        return;
    }

    IMP originalIMP = method_getImplementation(original);
    IMP replacementIMP = method_getImplementation(replacement);
    if (originalIMP == replacementIMP) return;

    const char *originalTypes = method_getTypeEncoding(original);
    const char *replacementTypes = method_getTypeEncoding(replacement);

    // original 若是从父类继承来的，先补一条本类实现再替换，
    // 避免直接交换父类 Method 影响其它子类。
    BOOL didAdd = class_addMethod(target, originalSel, replacementIMP, replacementTypes);
    if (didAdd) {
        class_replaceMethod(target, replacementSel, originalIMP, originalTypes);
    } else {
        method_exchangeImplementations(original, replacement);
    }
}

#pragma mark - 手势安装器前置声明

@interface VSGestureInstaller : NSObject
+ (void)installOnWindow:(UIWindow *)window;
+ (void)installOnAllWindows;
+ (void)bootstrap;
@end

#pragma mark - 3. App Store 实时版本同步

static NSString * const VSItunesLookupFormat = @"https://itunes.apple.com/cn/lookup?id=%@";

@interface VSVersionResolver : NSObject
+ (void)startAutoUpdateIfNeeded;
+ (void)refreshNowWithCompletion:(void (^)(BOOL success, NSString *message))completion;
@end

@implementation VSVersionResolver

+ (NSURLRequest *)lookupRequestForID:(NSString *)lookupID {
    if (lookupID.length == 0) return nil;
    NSString *urlString = [NSString stringWithFormat:VSItunesLookupFormat, lookupID];
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) return nil;

    NSMutableURLRequest *request =
        [NSMutableURLRequest requestWithURL:url
                                cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                            timeoutInterval:15.0];
    [request setValue:@"VersionSpoof/2.0" forHTTPHeaderField:@"User-Agent"];
    [request setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    return request;
}

+ (void)handleResponseData:(NSData *)data
                     error:(NSError *)error
                completion:(void (^)(BOOL, NSString *))completion {
    void (^finish)(BOOL, NSString *) = ^(BOOL success, NSString *message) {
        VSLog(@"版本同步结果：%@", message);
        if (!completion) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(success, message);
        });
    };

    if (error) {
        finish(NO, [NSString stringWithFormat:@"联网失败：%@", error.localizedDescription]);
        return;
    }
    if (data.length == 0) {
        finish(NO, @"服务器返回空数据");
        return;
    }

    NSError *jsonError = nil;
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:&jsonError];
    if (jsonError || ![json isKindOfClass:[NSDictionary class]]) {
        finish(NO, @"返回内容不是合法 JSON");
        return;
    }

    NSArray *results = ((NSDictionary *)json)[@"results"];
    if (![results isKindOfClass:[NSArray class]] || results.count == 0) {
        finish(NO, @"results 为空，应用 ID 可能不正确");
        return;
    }

    id first = results.firstObject;
    if (![first isKindOfClass:[NSDictionary class]]) {
        finish(NO, @"results 结构异常");
        return;
    }

    NSString *version = ((NSDictionary *)first)[@"version"];
    if (![version isKindOfClass:[NSString class]] || version.length == 0) {
        finish(NO, @"未取到 version 字段");
        return;
    }

    BOOL applied = [[VSConfig shared] applyRemoteVersion:version];
    if (!applied) {
        finish(NO, [NSString stringWithFormat:@"版本号 %@ 解析失败", version]);
        return;
    }

    VSConfig *config = [VSConfig shared];
    finish(YES, [NSString stringWithFormat:@"已同步到 %@（构建 %@ / code %@）",
                 config.shortVersion, config.bundleVersion, config.updateCode]);
}

+ (void)refreshNowWithCompletion:(void (^)(BOOL, NSString *))completion {
    VSConfig *config = [VSConfig shared];
    NSURLRequest *request = [self lookupRequestForID:config.lookupID];
    if (!request) {
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(NO, @"查询地址无效");
            });
        }
        return;
    }

    NSURLSessionDataTask *task =
        [[NSURLSession sharedSession] dataTaskWithRequest:request
                                        completionHandler:^(NSData *data,
                                                            NSURLResponse *response,
                                                            NSError *error) {
        [self handleResponseData:data error:error completion:completion];
    }];
    [task resume];
}

+ (void)startAutoUpdateIfNeeded {
    VSConfig *config = [VSConfig shared];
    if (!config.autoUpdate) {
        VSLog(@"自动更新已关闭，跳过 App Store 查询");
        return;
    }

    // 构造函数阶段网络栈尚未就绪，延后到 runloop 起来之后再发
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self refreshNowWithCompletion:nil];
    });
}

@end

#pragma mark - 4. NSBundle 版本号伪装

static NSDictionary *VSSpoofInfoDictionary(NSDictionary *original) {
    if (original == nil) return nil;

    VSConfig *config = [VSConfig shared];
    if (!config.enabled) return original;

    static NSDictionary *cachedDictionary = nil;
    static NSDictionary *cachedOrigin = nil;
    static NSUInteger cachedGeneration = 0;
    static NSLock *cacheLock = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cacheLock = [[NSLock alloc] init];
    });

    NSUInteger generation = config.generation;
    [cacheLock lock];
    NSDictionary *cached =
        (cachedGeneration == generation && cachedOrigin == original) ? cachedDictionary : nil;
    [cacheLock unlock];
    if (cached) return cached;

    NSMutableDictionary *mutable = [original mutableCopy];
    mutable[@"CFBundleShortVersionString"] = config.shortVersion;
    mutable[@"CFBundleVersion"] = config.bundleVersion;

    NSDictionary *result = [mutable copy];
    [cacheLock lock];
    cachedDictionary = result;
    cachedOrigin = original;
    cachedGeneration = generation;
    [cacheLock unlock];
    return result;
}

@interface NSBundle (VSVersionSpoof)
@end

@implementation NSBundle (VSVersionSpoof)

- (NSDictionary<NSString *, id> *)vs_infoDictionary {
    NSDictionary *dictionary = [self vs_infoDictionary];
    if (self == [NSBundle mainBundle]) {
        return VSSpoofInfoDictionary(dictionary);
    }
    return dictionary;
}

- (id)vs_objectForInfoDictionaryKey:(NSString *)key {
    if (self == [NSBundle mainBundle]) {
        VSConfig *config = [VSConfig shared];
        if (config.enabled) {
            if ([key isEqualToString:@"CFBundleShortVersionString"]) return config.shortVersion;
            if ([key isEqualToString:@"CFBundleVersion"]) return config.bundleVersion;
        }
    }
    return [self vs_objectForInfoDictionaryKey:key];
}

- (NSDictionary<NSString *, id> *)vs_localizedInfoDictionary {
    NSDictionary *dictionary = [self vs_localizedInfoDictionary];
    if (self == [NSBundle mainBundle]) {
        return VSSpoofInfoDictionary(dictionary);
    }
    return dictionary;
}

@end

static void VSInstallBundleHooks(void) {
    Class bundleClass = [NSBundle class];
    VSSwizzleMethod(bundleClass, @selector(infoDictionary),
                    @selector(vs_infoDictionary), NO);
    VSSwizzleMethod(bundleClass, @selector(objectForInfoDictionaryKey:),
                    @selector(vs_objectForInfoDictionaryKey:), NO);
    VSSwizzleMethod(bundleClass, @selector(localizedInfoDictionary),
                    @selector(vs_localizedInfoDictionary), NO);
    VSLog(@"NSBundle hooks 安装完成");
}

#pragma mark - 5. URL / User-Agent 参数改写

typedef NS_ENUM(NSInteger, VSValueKind) {
    VSValueKindNone = 0,
    VSValueKindShortVersion,
    VSValueKindBuildCode
};

static VSValueKind VSKindForQueryKey(NSString *key) {
    static NSDictionary<NSString *, NSNumber *> *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        map = @{
            @"version_code"               : @(VSValueKindBuildCode),
            @"update_version_code"        : @(VSValueKindBuildCode),
            @"app_version_code"           : @(VSValueKindBuildCode),
            @"versioncode"                : @(VSValueKindBuildCode),
            @"build"                      : @(VSValueKindBuildCode),
            @"build_number"               : @(VSValueKindBuildCode),
            @"cfbundleversion"            : @(VSValueKindBuildCode),
            @"short_version"              : @(VSValueKindShortVersion),
            @"cfbundleshortversionstring" : @(VSValueKindShortVersion),
            @"app_version"                : @(VSValueKindShortVersion),
            @"app_version_name"           : @(VSValueKindShortVersion),
            @"app_ver"                    : @(VSValueKindShortVersion),
            @"appversion"                 : @(VSValueKindShortVersion),
            @"client_version"             : @(VSValueKindShortVersion),
            @"client_ver"                 : @(VSValueKindShortVersion),
            @"version_name"               : @(VSValueKindShortVersion),
            @"version"                    : @(VSValueKindShortVersion)
        };
    });
    NSNumber *kind = map[[key lowercaseString]];
    return kind ? (VSValueKind)kind.integerValue : VSValueKindNone;
}

static BOOL VSValueLooksLikeVersion(NSString *value, VSValueKind kind) {
    if (kind == VSValueKindShortVersion) {
        return VSIsDottedVersion(value);
    }
    return VSIsAllDigits(value) && value.length >= 4;
}

static NSString *VSReplacementForQueryKey(NSString *name, NSString *value) {
    if (name.length == 0) return nil;

    VSConfig *config = [VSConfig shared];
    if (!config.enabled) return nil;

    VSValueKind kind = VSKindForQueryKey(name);
    if (kind == VSValueKindNone) return nil;

    NSString *decodedValue = VSPercentDecoded(value ?: @"");
    if (decodedValue.length == 0) return nil;

    NSString *target = (kind == VSValueKindBuildCode) ? config.updateCode : config.shortVersion;
    if (target.length == 0) return nil;
    if ([decodedValue isEqualToString:target]) return nil;
    if (!VSValueLooksLikeVersion(decodedValue, kind)) return nil;

    return target;
}

static NSString *VSRewriteQueryString(NSString *query) {
    if (query.length == 0) return query;

    NSArray<NSString *> *pairs = [query componentsSeparatedByString:@"&"];
    NSMutableArray<NSString *> *output = [NSMutableArray arrayWithCapacity:pairs.count];

    for (NSString *pair in pairs) {
        NSRange equals = [pair rangeOfString:@"="];
        if (equals.location == NSNotFound) {
            [output addObject:pair];
            continue;
        }
        NSString *rawKey = [pair substringToIndex:equals.location];
        NSString *rawValue = [pair substringFromIndex:equals.location + 1];
        NSString *replacement = VSReplacementForQueryKey(VSPercentDecoded(rawKey), rawValue);
        if (replacement) {
            [output addObject:[NSString stringWithFormat:@"%@=%@", rawKey, replacement]];
        } else {
            [output addObject:pair];
        }
    }
    return [output componentsJoinedByString:@"&"];
}

static NSString *VSRewriteURLString(NSString *urlString) {
    if (urlString.length == 0) return urlString;

    NSRange questionMark = [urlString rangeOfString:@"?"];
    if (questionMark.location == NSNotFound) return urlString;

    NSString *head = [urlString substringToIndex:questionMark.location];
    NSString *tail = [urlString substringFromIndex:questionMark.location + 1];

    NSString *query = tail;
    NSString *fragment = @"";
    NSRange hash = [tail rangeOfString:@"#"];
    if (hash.location != NSNotFound) {
        query = [tail substringToIndex:hash.location];
        fragment = [tail substringFromIndex:hash.location];
    }

    NSString *newQuery = VSRewriteQueryString(query);
    if ([newQuery isEqualToString:query]) return urlString;

    return [NSString stringWithFormat:@"%@?%@%@", head, newQuery, fragment];
}

static NSURL *VSRewriteURL(NSURL *url) {
    if (!url) return url;

    VSConfig *config = [VSConfig shared];
    if (!config.enabled) return url;

    NSString *absolute = url.absoluteString;
    if (absolute.length == 0) return url;
    if ([absolute rangeOfString:@"?"].location == NSNotFound) return url;

    NSURLComponents *components = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    if (components && components.query.length > 0) {
        NSURL *roundTrip = components.URL;
        BOOL lossless = (roundTrip != nil) && [roundTrip.absoluteString isEqualToString:absolute];

        if (lossless) {
            NSArray<NSURLQueryItem *> *items = components.queryItems;
            if (items.count > 0) {
                NSMutableArray<NSURLQueryItem *> *newItems = [NSMutableArray arrayWithCapacity:items.count];
                BOOL changed = NO;
                for (NSURLQueryItem *item in items) {
                    NSString *replacement = VSReplacementForQueryKey(item.name, item.value);
                    if (replacement) {
                        [newItems addObject:[NSURLQueryItem queryItemWithName:item.name value:replacement]];
                        changed = YES;
                    } else {
                        [newItems addObject:item];
                    }
                }
                if (changed) {
                    components.queryItems = newItems;
                    NSURL *rebuilt = components.URL;
                    if (rebuilt) {
                        VSLog(@"URL 改写(components) %@ -> %@", absolute, rebuilt.absoluteString);
                        return rebuilt;
                    }
                }
            }
        }
    }

    NSString *rewritten = VSRewriteURLString(absolute);
    if ([rewritten isEqualToString:absolute]) return url;

    NSURL *newURL = [NSURL URLWithString:rewritten];
    if (!newURL) return url;
    VSLog(@"URL 改写(string) %@ -> %@", absolute, newURL.absoluteString);
    return newURL;
}

static NSString *VSRewriteUserAgent(NSString *userAgent) {
    if (userAgent.length < 8) return userAgent;

    VSConfig *config = [VSConfig shared];
    if (!config.enabled) return userAgent;

    if ([userAgent rangeOfString:@"CFNetwork/"].location != NSNotFound) return userAgent;
    if ([userAgent rangeOfString:@"Darwin/"].location != NSNotFound) return userAgent;
    if ([userAgent rangeOfString:@"Safari/"].location != NSNotFound) return userAgent;

    NSString *result = userAgent;

    result = VSRegexReplace(result,
                            @"(?<=/)[0-9]{5,9}(?=[\\s;()/]|$)",
                            VSEscapedRegexTemplate(config.bundleVersion));

    result = VSRegexReplace(result,
                            @"(?<=[/= ])[0-9]{1,4}\\.[0-9]{1,4}\\.[0-9]{1,4}(?=[\\s;)/]|$)",
                            VSEscapedRegexTemplate(config.shortVersion));

    if (![result isEqualToString:userAgent]) {
        VSLog(@"UA 改写 %@ -> %@", userAgent, result);
    }
    return result;
}

static BOOL VSHeaderFieldIsUserAgent(NSString *field) {
    if (field.length == 0) return NO;
    return [field caseInsensitiveCompare:@"User-Agent"] == NSOrderedSame;
}

@interface NSURLRequest (VSVersionSpoof)
+ (instancetype)vs_requestWithURL:(NSURL *)URL;
+ (instancetype)vs_requestWithURL:(NSURL *)URL
                      cachePolicy:(NSURLRequestCachePolicy)cachePolicy
                  timeoutInterval:(NSTimeInterval)timeoutInterval;
- (instancetype)vs_initWithURL:(NSURL *)URL;
- (instancetype)vs_initWithURL:(NSURL *)URL
                   cachePolicy:(NSURLRequestCachePolicy)cachePolicy
               timeoutInterval:(NSTimeInterval)timeoutInterval;
@end

@implementation NSURLRequest (VSVersionSpoof)

+ (instancetype)vs_requestWithURL:(NSURL *)URL {
    return [self vs_requestWithURL:VSRewriteURL(URL)];
}

+ (instancetype)vs_requestWithURL:(NSURL *)URL
                      cachePolicy:(NSURLRequestCachePolicy)cachePolicy
                  timeoutInterval:(NSTimeInterval)timeoutInterval {
    return [self vs_requestWithURL:VSRewriteURL(URL)
                       cachePolicy:cachePolicy
                   timeoutInterval:timeoutInterval];
}

- (instancetype)vs_initWithURL:(NSURL *)URL {
    return [self vs_initWithURL:VSRewriteURL(URL)];
}

- (instancetype)vs_initWithURL:(NSURL *)URL
                   cachePolicy:(NSURLRequestCachePolicy)cachePolicy
               timeoutInterval:(NSTimeInterval)timeoutInterval {
    return [self vs_initWithURL:VSRewriteURL(URL)
                    cachePolicy:cachePolicy
                timeoutInterval:timeoutInterval];
}

@end

@interface NSMutableURLRequest (VSVersionSpoof)
- (void)vs_setURL:(NSURL *)URL;
- (void)vs_setValue:(NSString *)value forHTTPHeaderField:(NSString *)field;
- (void)vs_addValue:(NSString *)value forHTTPHeaderField:(NSString *)field;
- (void)vs_setAllHTTPHeaderFields:(NSDictionary<NSString *, NSString *> *)headerFields;
@end

@implementation NSMutableURLRequest (VSVersionSpoof)

- (void)vs_setURL:(NSURL *)URL {
    [self vs_setURL:VSRewriteURL(URL)];
}

- (void)vs_setValue:(NSString *)value forHTTPHeaderField:(NSString *)field {
    if (VSHeaderFieldIsUserAgent(field)) {
        value = VSRewriteUserAgent(value);
    }
    [self vs_setValue:value forHTTPHeaderField:field];
}

- (void)vs_addValue:(NSString *)value forHTTPHeaderField:(NSString *)field {
    if (VSHeaderFieldIsUserAgent(field)) {
        value = VSRewriteUserAgent(value);
    }
    [self vs_addValue:value forHTTPHeaderField:field];
}

- (void)vs_setAllHTTPHeaderFields:(NSDictionary<NSString *, NSString *> *)headerFields {
    if (headerFields.count == 0) {
        [self vs_setAllHTTPHeaderFields:headerFields];
        return;
    }
    NSMutableDictionary<NSString *, NSString *> *rewritten = [headerFields mutableCopy];
    for (NSString *field in headerFields) {
        if (!VSHeaderFieldIsUserAgent(field)) continue;
        NSString *userAgent = VSRewriteUserAgent(headerFields[field]);
        if (userAgent) rewritten[field] = userAgent;
    }
    [self vs_setAllHTTPHeaderFields:[rewritten copy]];
}

@end

static void VSInstallNetworkHooks(void) {
    VSSwizzleMethod([NSURLRequest class], @selector(requestWithURL:),
                    @selector(vs_requestWithURL:), YES);
    VSSwizzleMethod([NSURLRequest class], @selector(requestWithURL:cachePolicy:timeoutInterval:),
                    @selector(vs_requestWithURL:cachePolicy:timeoutInterval:), YES);

    VSSwizzleMethod([NSURLRequest class], @selector(initWithURL:),
                    @selector(vs_initWithURL:), NO);
    VSSwizzleMethod([NSURLRequest class], @selector(initWithURL:cachePolicy:timeoutInterval:),
                    @selector(vs_initWithURL:cachePolicy:timeoutInterval:), NO);

    VSSwizzleMethod([NSMutableURLRequest class], @selector(setURL:),
                    @selector(vs_setURL:), NO);
    VSSwizzleMethod([NSMutableURLRequest class], @selector(setValue:forHTTPHeaderField:),
                    @selector(vs_setValue:forHTTPHeaderField:), NO);
    VSSwizzleMethod([NSMutableURLRequest class], @selector(addValue:forHTTPHeaderField:),
                    @selector(vs_addValue:forHTTPHeaderField:), NO);
    VSSwizzleMethod([NSMutableURLRequest class], @selector(setAllHTTPHeaderFields:),
                    @selector(vs_setAllHTTPHeaderFields:), NO);

    VSLog(@"网络 hooks 安装完成");
}

#pragma mark - 6. 弹窗拦截

static BOOL VSStringMatchesKeywords(NSString *text) {
    if (text.length < 2) return NO;
    if (text.length > 8000) return NO;

    NSArray<NSString *> *keywords = [VSConfig shared].keywords;
    for (NSString *keyword in keywords) {
        if (keyword.length == 0) continue;
        if ([text rangeOfString:keyword].location != NSNotFound) return YES;
    }
    return NO;
}

static BOOL VSClassLooksLikeOverlayContainer(NSString *className) {
    if (className.length == 0) return NO;

    static NSArray<NSString *> *tokens;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        tokens = @[@"alert", @"popup", @"popover", @"hud", @"toast", @"dialog",
                   @"overlay", @"modal", @"maskview", @"updateview", @"updatetip",
                   @"upgradetip", @"tipsview", @"tipview", @"guideview"];
    });

    NSString *lower = className.lowercaseString;
    for (NSString *token in tokens) {
        if ([lower containsString:token]) return YES;
    }
    return NO;
}

static BOOL VSIsInsideCell(UIView *view) {
    UIView *cursor = view;
    NSInteger depth = 0;
    while (cursor && depth++ < 14) {
        NSString *className = NSStringFromClass([cursor class]);
        if ([className containsString:@"Cell"]) return YES;
        cursor = cursor.superview;
    }
    return NO;
}

static NSUInteger VSSubtreeNodeCount(UIView *root, NSUInteger cap) {
    if (!root) return 0;
    NSUInteger count = 0;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:root];
    while (stack.count > 0) {
        UIView *node = stack.lastObject;
        [stack removeLastObject];
        count += 1;
        if (count > cap) break;
        for (UIView *child in node.subviews) {
            [stack addObject:child];
        }
    }
    return count;
}

static BOOL VSViewNodeMatchesKeywords(UIView *view) {
    if ([view isKindOfClass:[UILabel class]]) {
        UILabel *label = (UILabel *)view;
        if (VSStringMatchesKeywords(label.text)) return YES;
        if (VSStringMatchesKeywords(label.attributedText.string)) return YES;
    }
    if ([view isKindOfClass:[UITextView class]]) {
        UITextView *textView = (UITextView *)view;
        if (VSStringMatchesKeywords(textView.text)) return YES;
        if (VSStringMatchesKeywords(textView.attributedText.string)) return YES;
    }
    if ([view isKindOfClass:[UITextField class]]) {
        UITextField *textField = (UITextField *)view;
        if (VSStringMatchesKeywords(textField.text)) return YES;
        if (VSStringMatchesKeywords(textField.placeholder)) return YES;
    }
    if ([view isKindOfClass:[UIButton class]]) {
        UIButton *button = (UIButton *)view;
        if (VSStringMatchesKeywords([button titleForState:button.state])) return YES;
        if (VSStringMatchesKeywords([button titleForState:UIControlStateNormal])) return YES;
    }
    return NO;
}

static BOOL VSViewTreeMatchesKeywords(UIView *root, NSUInteger budget) {
    if (!root) return NO;

    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:root];
    NSUInteger head = 0;
    NSUInteger visited = 0;

    while (head < queue.count && visited < budget) {
        UIView *node = queue[head];
        head += 1;
        visited += 1;
        if (VSViewNodeMatchesKeywords(node)) return YES;
        if (node.subviews.count > 0) {
            [queue addObjectsFromArray:node.subviews];
        }
    }
    return NO;
}

static UIView *VSFindOverlayContainer(UIView *view) {
    if (!view) return nil;

    UIWindow *window = view.window;
    if (!window) return nil;
    if (VSIsInsideCell(view)) return nil;

    UIViewController *rootViewController = window.rootViewController;
    UIView *rootView = rootViewController ? rootViewController.view : nil;

    CGRect windowBounds = window.bounds;
    CGFloat windowArea = windowBounds.size.width * windowBounds.size.height;
    if (windowArea <= 0) return nil;

    UIView *classMatch = nil;
    UIView *cardMatch = nil;
    UIView *cursor = view;
    NSInteger depth = 0;

    while (cursor && depth++ < 18) {
        if ([cursor isKindOfClass:[UIWindow class]]) break;
        if (rootView && cursor == rootView) break;

        NSString *className = NSStringFromClass([cursor class]);
        if ([className containsString:@"TransitionView"]) break;

        if (VSClassLooksLikeOverlayContainer(className)) {
            classMatch = cursor;
        } else if (!classMatch && cursor != view) {
            CGRect frame = [cursor convertRect:cursor.bounds toView:window];
            CGFloat area = frame.size.width * frame.size.height;

            BOOL hasSurface = NO;
            if (cursor.backgroundColor) {
                hasSurface = CGColorGetAlpha(cursor.backgroundColor.CGColor) > 0.05f;
            }
            if (!hasSurface && cursor.layer.cornerRadius > 0.5f) hasSurface = YES;
            if (!hasSurface && cursor.layer.borderWidth > 0.5f) hasSurface = YES;
            if (!hasSurface && cursor.layer.contents != NULL) hasSurface = YES;

            if (hasSurface && area > 400.0f && area < windowArea * 0.92f) {
                cardMatch = cursor;
            }
        }
        cursor = cursor.superview;
    }

    return classMatch ?: cardMatch;
}

static void VSHandleSuspectView(UIView *view) {
    if (!view) return;
    if (![NSThread isMainThread]) return;

    VSConfig *config = [VSConfig shared];
    if (!config.enabled || !config.blockPopups) return;

    if (objc_getAssociatedObject(view, &VSHiddenMarkerKey)) return;

    UIView *container = VSFindOverlayContainer(view);
    if (!container) return;
    if (objc_getAssociatedObject(container, &VSHiddenMarkerKey)) return;

    objc_setAssociatedObject(container, &VSHiddenMarkerKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    container.hidden = YES;
    container.alpha = 0.0;
    container.userInteractionEnabled = NO;

    VSLog(@"隐藏自定义弹窗容器：%@", NSStringFromClass([container class]));

    __weak UIView *weakContainer = container;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        UIView *strongContainer = weakContainer;
        if (!strongContainer) return;
        strongContainer.hidden = YES;
        strongContainer.alpha = 0.0;
    });
}

static void VSConsiderText(UIView *view, NSString *text) {
    if (!view || text.length < 2) return;
    if (![NSThread isMainThread]) return;
    if (!VSStringMatchesKeywords(text)) return;

    __weak UIView *weakView = view;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIView *strongView = weakView;
        if (!strongView || !strongView.window) return;
        VSHandleSuspectView(strongView);
    });
}

@interface UIViewController (VSVersionSpoof)
- (void)vs_presentViewController:(UIViewController *)viewControllerToPresent
                        animated:(BOOL)flag
                      completion:(void (^)(void))completion;
- (BOOL)vs_shouldIgnoreViewController:(UIViewController *)viewController;
- (BOOL)vs_isUpgradePrompt:(UIViewController *)viewController;
@end

@implementation UIViewController (VSVersionSpoof)

- (void)vs_presentViewController:(UIViewController *)viewControllerToPresent
                        animated:(BOOL)flag
                      completion:(void (^)(void))completion {
    if (viewControllerToPresent &&
        ![self vs_shouldIgnoreViewController:viewControllerToPresent] &&
        [self vs_isUpgradePrompt:viewControllerToPresent]) {
        VSLog(@"拦截系统弹窗：%@", NSStringFromClass([viewControllerToPresent class]));
        if (completion) completion();
        return;
    }
    [self vs_presentViewController:viewControllerToPresent animated:flag completion:completion];
}

- (BOOL)vs_shouldIgnoreViewController:(UIViewController *)viewController {
    return objc_getAssociatedObject(viewController, &VSPanelMarkerKey) != nil;
}

- (BOOL)vs_isUpgradePrompt:(UIViewController *)viewController {
    VSConfig *config = [VSConfig shared];
    if (!config.enabled || !config.blockPopups) return NO;

    if ([viewController isKindOfClass:[UIAlertController class]]) {
        UIAlertController *alert = (UIAlertController *)viewController;
        if (VSStringMatchesKeywords(alert.title)) return YES;
        if (VSStringMatchesKeywords(alert.message)) return YES;
        for (UIAlertAction *action in alert.actions) {
            if (VSStringMatchesKeywords(action.title)) return YES;
        }
        return NO;
    }

    if (viewController.isViewLoaded) {
        UIView *view = viewController.view;
        if (view && VSViewTreeMatchesKeywords(view, 200)) return YES;
    }
    return NO;
}

@end

@interface UIView (VSVersionSpoof)
- (void)vs_didMoveToSuperview;
@end

@implementation UIView (VSVersionSpoof)

- (void)vs_didMoveToSuperview {
    [self vs_didMoveToSuperview];

    if (![NSThread isMainThread]) return;

    VSConfig *config = [VSConfig shared];
    if (!config.enabled || !config.blockPopups) return;
    if (!self.window) return;
    if (self.subviews.count == 0) return;
    if (VSSubtreeNodeCount(self, 40) > 40) return;
    if (VSIsInsideCell(self)) return;

    __weak UIView *weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIView *strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.window) return;
        if (strongSelf.hidden || strongSelf.alpha < 0.01) return;
        if (!VSViewTreeMatchesKeywords(strongSelf, 60)) return;
        VSHandleSuspectView(strongSelf);
    });
}

@end

@interface UILabel (VSVersionSpoof)
- (void)vs_setText:(NSString *)text;
- (void)vs_setAttributedText:(NSAttributedString *)attributedText;
@end

@implementation UILabel (VSVersionSpoof)

- (void)vs_setText:(NSString *)text {
    [self vs_setText:text];
    VSConsiderText(self, text);
}

- (void)vs_setAttributedText:(NSAttributedString *)attributedText {
    [self vs_setAttributedText:attributedText];
    VSConsiderText(self, attributedText.string);
}

@end

@interface UITextView (VSVersionSpoof)
- (void)vs_setText:(NSString *)text;
- (void)vs_setAttributedText:(NSAttributedString *)attributedText;
@end

@implementation UITextView (VSVersionSpoof)

- (void)vs_setText:(NSString *)text {
    [self vs_setText:text];
    VSConsiderText(self, text);
}

- (void)vs_setAttributedText:(NSAttributedString *)attributedText {
    [self vs_setAttributedText:attributedText];
    VSConsiderText(self, attributedText.string);
}

@end

@interface UITextField (VSVersionSpoof)
- (void)vs_setText:(NSString *)text;
@end

@implementation UITextField (VSVersionSpoof)

- (void)vs_setText:(NSString *)text {
    [self vs_setText:text];
    VSConsiderText(self, text);
}

@end

@interface UIButton (VSVersionSpoof)
- (void)vs_setTitle:(NSString *)title forState:(UIControlState)state;
@end

@implementation UIButton (VSVersionSpoof)

- (void)vs_setTitle:(NSString *)title forState:(UIControlState)state {
    [self vs_setTitle:title forState:state];
    VSConsiderText(self, title);
}

@end

@interface UIWindow (VSVersionSpoof)
- (void)vs_makeKeyAndVisible;
@end

@implementation UIWindow (VSVersionSpoof)

- (void)vs_makeKeyAndVisible {
    [self vs_makeKeyAndVisible];
    [VSGestureInstaller installOnWindow:self];
}

@end

static void VSInstallUIHooks(void) {
    VSSwizzleMethod([UIViewController class],
                    @selector(presentViewController:animated:completion:),
                    @selector(vs_presentViewController:animated:completion:), NO);

    VSSwizzleMethod([UIView class], @selector(didMoveToSuperview),
                    @selector(vs_didMoveToSuperview), NO);

    VSSwizzleMethod([UILabel class], @selector(setText:), @selector(vs_setText:), NO);
    VSSwizzleMethod([UILabel class], @selector(setAttributedText:), @selector(vs_setAttributedText:), NO);

    VSSwizzleMethod([UITextView class], @selector(setText:), @selector(vs_setText:), NO);
    VSSwizzleMethod([UITextView class], @selector(setAttributedText:), @selector(vs_setAttributedText:), NO);

    VSSwizzleMethod([UITextField class], @selector(setText:), @selector(vs_setText:), NO);

    VSSwizzleMethod([UIButton class], @selector(setTitle:forState:), @selector(vs_setTitle:forState:), NO);

    VSSwizzleMethod([UIWindow class], @selector(makeKeyAndVisible), @selector(vs_makeKeyAndVisible), NO);

    VSLog(@"UI hooks 安装完成");
}

#pragma mark - 7. 窗口 / 顶层控制器定位

// 通过运行时取值读取 connectedScenes / scene.windows，全程不出现 UIScene / UIWindowScene 类型。
// 原因：部分 iOS SDK 的 UIKit.tbd 未导出这两个类的符号，静态引用会导致
//   Undefined symbols for architecture arm64: "_OBJC_CLASS_$_UIScene"
// 链接失败；改成动态查类后与 SDK 版本解耦。
static NSArray *VSSceneList(UIApplication *application) {
    if (!application) return @[];
    if (![application respondsToSelector:NSSelectorFromString(@"connectedScenes")]) return @[];
    id scenes = [application valueForKey:@"connectedScenes"];
    if ([scenes isKindOfClass:[NSSet class]]) return [(NSSet *)scenes allObjects];
    if ([scenes isKindOfClass:[NSArray class]]) return (NSArray *)scenes;
    return @[];
}

static NSArray<UIWindow *> *VSSceneWindows(id scene) {
    if (!scene) return @[];
    if (![scene respondsToSelector:NSSelectorFromString(@"windows")]) return @[];
    id windows = [scene valueForKey:@"windows"];
    if ([windows isKindOfClass:[NSArray class]]) return (NSArray<UIWindow *> *)windows;
    if ([windows isKindOfClass:[NSSet class]]) return [(NSSet *)windows allObjects];
    return @[];
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

static UIWindow *VSFindKeyWindow(void) {
    UIApplication *application = [UIApplication sharedApplication];
    if (!application) return nil;

    Class windowSceneClass = NSClassFromString(@"UIWindowScene");
    if (windowSceneClass) {
        NSArray *scenes = VSSceneList(application);
        for (id scene in scenes) {
            if (![scene isKindOfClass:windowSceneClass]) continue;
            for (UIWindow *window in VSSceneWindows(scene)) {
                if (window.isKeyWindow) return window;
            }
        }
        for (id scene in scenes) {
            if (![scene isKindOfClass:windowSceneClass]) continue;
            NSArray<UIWindow *> *sceneWindows = VSSceneWindows(scene);
            if (sceneWindows.count > 0) return sceneWindows.firstObject;
        }
    }

    if (application.keyWindow) return application.keyWindow;
    NSArray<UIWindow *> *windows = application.windows;
    return windows.count > 0 ? windows.firstObject : nil;
}

#pragma clang diagnostic pop

static UIViewController *VSFindTopViewController(void);

static void VSShowSimpleAlert(NSString *title, NSString *message) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        UIViewController *top = VSFindTopViewController();
        if (!top) return;

        UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                      message:message
                                                               preferredStyle:UIAlertControllerStyleAlert];
        objc_setAssociatedObject(alert, &VSPanelMarkerKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleCancel handler:nil]];
        [top presentViewController:alert animated:YES completion:nil];
    });
}

static UIViewController *VSFindTopViewController(void) {
    UIWindow *window = VSFindKeyWindow();
    UIViewController *controller = window.rootViewController;

    NSInteger guard = 0;
    while (controller && guard++ < 32) {
        UIViewController *next = controller.presentedViewController;
        if (!next) {
            if ([controller isKindOfClass:[UINavigationController class]]) {
                next = ((UINavigationController *)controller).visibleViewController;
            } else if ([controller isKindOfClass:[UITabBarController class]]) {
                next = ((UITabBarController *)controller).selectedViewController;
            }
        }
        if (!next || next == controller) break;
        controller = next;
    }
    return controller;
}

static NSString *VSVersionSourceDisplayName(NSString *source) {
    if ([source isEqualToString:@"remote"]) return @"App Store 实时获取";
    if ([source isEqualToString:@"manual"]) return @"面板手动设置";
    if ([source isEqualToString:@"default"]) return @"内置默认值";
    return @"本地缓存";
}

#pragma mark - 8. 三指双击手势 + 设置面板

@interface VSGestureHandler : NSObject <UIGestureRecognizerDelegate>
+ (instancetype)shared;
- (void)handleTripleFingerDoubleTap:(UITapGestureRecognizer *)recognizer;
- (void)presentSettingsPanel;
@end

@implementation VSGestureHandler

+ (instancetype)shared {
    static VSGestureHandler *instance = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        instance = [[VSGestureHandler alloc] init];
    });
    return instance;
}

- (void)handleTripleFingerDoubleTap:(UITapGestureRecognizer *)recognizer {
    if (recognizer.state != UIGestureRecognizerStateRecognized) return;
    [self presentSettingsPanel];
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    return YES;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
shouldBeRequiredToFailByGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    return NO;
}

- (void)presentSettingsPanel {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self presentSettingsPanel];
        });
        return;
    }

    UIViewController *top = VSFindTopViewController();
    if (!top) {
        VSLog(@"没有可用的顶层控制器，面板未展示");
        return;
    }
    if (top.presentedViewController) return;

    VSConfig *config = [VSConfig shared];

    NSString *message = [NSString stringWithFormat:
                         @"来源：%@\n构建号 %@ · code %@\n自动更新：%@",
                         VSVersionSourceDisplayName(config.versionSource),
                         config.bundleVersion,
                         config.updateCode,
                         config.autoUpdate ? @"开启" : @"关闭"];

    UIAlertController *panel = [UIAlertController alertControllerWithTitle:@"VersionSpoof 设置"
                                                                  message:message
                                                           preferredStyle:UIAlertControllerStyleAlert];
    objc_setAssociatedObject(panel, &VSPanelMarkerKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    __block UITextField *shortVersionField = nil;
    __block UITextField *bundleVersionField = nil;
    __block UITextField *updateCodeField = nil;

    void (^applyStyle)(UITextField *) = ^(UITextField *textField) {
        textField.keyboardType = UIKeyboardTypeASCIICapable;
        textField.autocorrectionType = UITextAutocorrectionTypeNo;
        textField.autocapitalizationType = UITextAutocapitalizationTypeNone;
        textField.spellCheckingType = UITextSpellCheckingTypeNo;
        textField.clearButtonMode = UITextFieldViewModeWhileEditing;
        textField.font = [UIFont monospacedDigitSystemFontOfSize:14 weight:UIFontWeightRegular];
    };

    [panel addTextFieldWithConfigurationHandler:^(UITextField *textField) {
        applyStyle(textField);
        textField.placeholder = @"版本号（如 42.1.0）";
        textField.text = config.shortVersion;
        textField.accessibilityIdentifier = @"vs.shortVersion";
        shortVersionField = textField;
    }];

    [panel addTextFieldWithConfigurationHandler:^(UITextField *textField) {
        applyStyle(textField);
        textField.placeholder = @"构建号（如 421001）";
        textField.text = config.bundleVersion;
        textField.accessibilityIdentifier = @"vs.bundleVersion";
        bundleVersionField = textField;
    }];

    [panel addTextFieldWithConfigurationHandler:^(UITextField *textField) {
        applyStyle(textField);
        textField.placeholder = @"update_version_code（如 42109900）";
        textField.text = config.updateCode;
        textField.accessibilityIdentifier = @"vs.updateCode";
        updateCodeField = textField;
    }];

    [panel addAction:[UIAlertAction actionWithTitle:@"保存"
                                             style:UIAlertActionStyleDefault
                                           handler:^(UIAlertAction *action) {
        BOOL saved = [config saveShortVersion:shortVersionField.text
                                bundleVersion:bundleVersionField.text
                                   updateCode:updateCodeField.text];
        if (saved) {
            VSShowSimpleAlert(@"已保存",
                              [NSString stringWithFormat:@"%@ (%@) / %@\n\n网络参数已实时生效；Info.plist 版本号重启 App 后生效。",
                               config.shortVersion, config.bundleVersion, config.updateCode]);
        } else {
            VSShowSimpleAlert(@"保存失败",
                              @"格式要求：\n· 版本号形如 42.1.0（点分段纯数字）\n· 构建号为不少于 4 位数字\n· update_version_code 为纯数字");
        }
    }]];

    [panel addAction:[UIAlertAction actionWithTitle:@"联网刷新版本"
                                             style:UIAlertActionStyleDefault
                                           handler:^(UIAlertAction *action) {
        [VSVersionResolver refreshNowWithCompletion:^(BOOL success, NSString *text) {
            VSShowSimpleAlert(success ? @"同步成功" : @"同步失败", text);
        }];
    }]];

    NSString *autoTitle = config.autoUpdate ? @"关闭自动更新" : @"开启自动更新";
    [panel addAction:[UIAlertAction actionWithTitle:autoTitle
                                             style:UIAlertActionStyleDefault
                                           handler:^(UIAlertAction *action) {
        [config applyAutoUpdate:!config.autoUpdate];
        VSShowSimpleAlert(@"已切换",
                          config.autoUpdate ? @"每次启动会自动拉取 App Store 最新版本号。" : @"已停止自动拉取，使用当前缓存值。");
    }]];

    [panel addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];

    [top presentViewController:panel animated:YES completion:nil];
}

@end

@implementation VSGestureInstaller

+ (void)installOnWindow:(UIWindow *)window {
    if (!window) return;

    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self installOnWindow:window];
        });
        return;
    }

    for (UIGestureRecognizer *recognizer in window.gestureRecognizers) {
        if (![recognizer isKindOfClass:[UITapGestureRecognizer class]]) continue;
        UITapGestureRecognizer *tap = (UITapGestureRecognizer *)recognizer;
        if (tap.numberOfTouchesRequired == 3 && tap.numberOfTapsRequired == 2) return;
    }

    UITapGestureRecognizer *tap =
        [[UITapGestureRecognizer alloc] initWithTarget:[VSGestureHandler shared]
                                               action:@selector(handleTripleFingerDoubleTap:)];
    tap.numberOfTouchesRequired = 3;
    tap.numberOfTapsRequired = 2;
    tap.cancelsTouchesInView = NO;
    tap.delaysTouchesBegan = NO;
    tap.delaysTouchesEnded = NO;
    tap.delegate = [VSGestureHandler shared];
    [window addGestureRecognizer:tap];

    VSLog(@"三指双击手势已安装到窗口：%@", NSStringFromClass([window class]));
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

+ (void)installOnAllWindows {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self installOnAllWindows];
        });
        return;
    }

    UIApplication *application = [UIApplication sharedApplication];
    if (!application) return;

    NSMutableArray<UIWindow *> *windows = [NSMutableArray array];

    Class windowSceneClass = NSClassFromString(@"UIWindowScene");
    if (windowSceneClass) {
        for (id scene in VSSceneList(application)) {
            if (![scene isKindOfClass:windowSceneClass]) continue;
            [windows addObjectsFromArray:VSSceneWindows(scene)];
        }
    }
    for (UIWindow *window in application.windows) {
        if (![windows containsObject:window]) {
            [windows addObject:window];
        }
    }

    for (UIWindow *window in windows) {
        [self installOnWindow:window];
    }
}

#pragma clang diagnostic pop

+ (void)bootstrap {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self installOnAllWindows];
    });

    for (NSInteger index = 1; index <= 20; index++) {
        int64_t delay = (int64_t)(0.25 * (double)index * (double)NSEC_PER_SEC);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay),
                       dispatch_get_main_queue(), ^{
            [self installOnAllWindows];
        });
    }
}

@end

#pragma mark - 9. 启动崩溃看门狗

// 每次启动写时间戳，存活满 VSHeartbeatSeconds 后再写一次。
// 下次启动若发现距离上次时间戳不足 VSHeartbeatSeconds，判定为异常退出；
// 连续 VSSegfaultThreshold 次则自动关闭全部 hook，避免无限闪退。
static void VSLaunchWatchdogStart(void) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    NSTimeInterval last = [defaults doubleForKey:VSKeyLaunchTimestamp];
    NSInteger segfaults = [defaults integerForKey:VSKeyLaunchSegfaults];

    if (last > 0 && (now - last) < VSHeartbeatSeconds) {
        segfaults += 1;
    } else {
        segfaults = 0;
    }

    [defaults setInteger:segfaults forKey:VSKeyLaunchSegfaults];
    [defaults setDouble:now forKey:VSKeyLaunchTimestamp];
    [defaults synchronize];

    if (segfaults >= VSSegfaultThreshold) {
        [defaults setBool:NO forKey:VSKeyEnabled];
        [defaults setBool:NO forKey:VSKeyBlockPopups];
        [defaults setInteger:0 forKey:VSKeyLaunchSegfaults];
        [defaults synchronize];
        VSLog(@"检测到连续异常退出，已自动进入安全模式（伪装与弹窗拦截已关闭）");
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(VSHeartbeatSeconds * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        NSUserDefaults *store = [NSUserDefaults standardUserDefaults];
        [store setDouble:[NSDate date].timeIntervalSince1970 forKey:VSKeyLaunchTimestamp];
        [store setInteger:0 forKey:VSKeyLaunchSegfaults];
        [store synchronize];
    });
}

#pragma mark - 10. 入口

__attribute__((constructor))
static void VSInitVersionSpoof(void) {
    @autoreleasepool {
        // ① 崩溃看门狗：先判断是不是连续闪退，必要时自动降级
        VSLaunchWatchdogStart();

        // ② 先读本地缓存（首次运行会退回内置默认值 41.3.0 / 413001 / 41309900）
        [[VSConfig shared] reload];

        // ③ 只有总开关打开时才安装 hook
        if ([VSConfig shared].enabled) {
            VSInstallBundleHooks();
            VSInstallNetworkHooks();
            VSInstallUIHooks();
            [VSGestureInstaller bootstrap];
        } else {
            VSLog(@"安全模式：伪装总开关为关闭状态，跳过全部 hook");
        }

        // ④ 联网拉取 App Store 最新版本号，命中后覆盖内存与缓存
        [VSVersionResolver startAutoUpdateIfNeeded];

        VSLog(@"VersionSpoof 初始化完成 version=%@ build=%@ code=%@ source=%@",
              [VSConfig shared].shortVersion,
              [VSConfig shared].bundleVersion,
              [VSConfig shared].updateCode,
              [VSConfig shared].versionSource);
    }
}
