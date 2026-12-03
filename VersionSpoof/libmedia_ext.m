#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>
#import <objc/runtime.h>
#include <stdlib.h>

typedef id (*MediaInitFunction)(id, SEL, NSURL *, NSURLRequestCachePolicy, NSTimeInterval);
typedef void (*MediaSetFunction)(id, SEL, id);
typedef id (*MediaParamsFunction)(id, SEL);

static IMP mediaOriginalTTURL = NULL;
static IMP mediaOriginalTTHeaders = NULL;
static IMP mediaOriginalMutableInit = NULL;
static IMP mediaOriginalMutableURL = NULL;
static IMP mediaOriginalCommonInstance = NULL;
static IMP mediaOriginalGetCommonInstance = NULL;
static IMP mediaOriginalCommonClass = NULL;
static IMP mediaOriginalGetCommonClass = NULL;

static NSString *mediaActiveVersion = nil;
static NSString *mediaActiveCode = nil;
static NSString *const mediaCacheKey = @"libmedia_ext.target_version";

static BOOL mediaCodeForVersion(NSString *version, unsigned long long *output) {
    if (![version isKindOfClass:[NSString class]] ||
        version.length == 0 || version.length > 32 || output == NULL) {
        return NO;
    }

    unsigned long long parts[3] = {0, 0, 0};
    NSUInteger index = 0;
    BOOL hasDigit = NO;
    for (NSUInteger i = 0; i < version.length; i++) {
        unichar character = [version characterAtIndex:i];
        if (character >= '0' && character <= '9') {
            parts[index] = parts[index] * 10ULL + (unsigned long long)(character - '0');
            if (parts[index] > 999ULL) {
                return NO;
            }
            hasDigit = YES;
        } else if (character == '.' && hasDigit && index < 2) {
            index++;
            hasDigit = NO;
        } else {
            return NO;
        }
    }

    if (!hasDigit || index == 0 || parts[0] == 0) {
        return NO;
    }

    unsigned long long code = parts[0] * 1000000ULL +
                              parts[1] * 100000ULL +
                              parts[2] * 100ULL + 9900ULL;
    if (code > 99999999ULL) {
        return NO;
    }
    *output = code;
    return YES;
}

static void mediaLoadVersion(void) {
    NSString *version = [[NSUserDefaults standardUserDefaults] stringForKey:mediaCacheKey];
    unsigned long long code = 0;
    if (!mediaCodeForVersion(version, &code)) {
        version = @"41.4.0";
        mediaCodeForVersion(version, &code);
    }
    mediaActiveVersion = [version copy];
    mediaActiveCode = [[NSString stringWithFormat:@"%08llu", code] copy];
}

static BOOL mediaSelectedPath(NSString *path) {
    if (path == nil || [path containsString:@"/webcast/"]) {
        return NO;
    }
    return [path containsString:@"/passport/"] ||
           [path containsString:@"/app_alert_check/"] ||
           [path containsString:@"/check_version/"] ||
           [path containsString:@"/service/2/app_alert_check/"];
}

static int mediaKeyIndex(NSString *key) {
    if ([key isEqualToString:@"version_code"]) return 0;
    if ([key isEqualToString:@"app_version"]) return 1;
    if ([key isEqualToString:@"update_version_code"]) return 2;
    if ([key isEqualToString:@"manifest_version_code"]) return 3;
    return -1;
}

static NSString *mediaValueAtIndex(int index) {
    return index < 2 ? mediaActiveVersion : mediaActiveCode;
}

static NSString *mediaNameAtIndex(int index) {
    switch (index) {
        case 0: return @"version_code";
        case 1: return @"app_version";
        case 2: return @"update_version_code";
        default: return @"manifest_version_code";
    }
}

static NSURL *mediaUpdatedURL(NSURL *url) {
    if (url == nil || !mediaSelectedPath([url path])) {
        return nil;
    }
    NSString *source = [url absoluteString];
    if (source == nil) {
        return nil;
    }

    NSRange fragment = [source rangeOfString:@"#"];
    NSUInteger bodyEnd = fragment.location == NSNotFound ? source.length : fragment.location;
    NSRange question = [source rangeOfString:@"?"
                                     options:0
                                       range:NSMakeRange(0, bodyEnd)];
    BOOL hasQuestion = question.location != NSNotFound;
    NSUInteger queryStart = hasQuestion ? question.location + 1 : bodyEnd;
    NSMutableString *query = [NSMutableString stringWithCapacity:bodyEnd - queryStart + 100];
    BOOL present[4] = {NO, NO, NO, NO};
    BOOL changed = NO;

    if (queryStart < bodyEnd) {
        NSUInteger cursor = queryStart;
        while (cursor <= bodyEnd) {
            NSUInteger segmentEnd = cursor;
            while (segmentEnd < bodyEnd && [source characterAtIndex:segmentEnd] != '&') {
                segmentEnd++;
            }
            NSString *segment = [source substringWithRange:NSMakeRange(cursor, segmentEnd - cursor)];
            NSRange equals = [segment rangeOfString:@"="];
            NSString *encodedKey = equals.location == NSNotFound
                ? segment : [segment substringToIndex:equals.location];
            NSString *key = [encodedKey stringByRemovingPercentEncoding];
            if (key == nil) {
                return nil;
            }

            int index = mediaKeyIndex(key);
            if (index < 0) {
                [query appendString:segment];
            } else {
                present[index] = YES;
                NSString *replacement = mediaValueAtIndex(index);
                NSString *oldValue = equals.location == NSNotFound
                    ? nil : [segment substringFromIndex:equals.location + 1];
                if (oldValue != nil && [oldValue isEqualToString:replacement]) {
                    [query appendString:segment];
                } else {
                    [query appendString:encodedKey];
                    [query appendString:@"="];
                    [query appendString:replacement];
                    changed = YES;
                }
            }

            if (segmentEnd == bodyEnd) {
                break;
            }
            [query appendString:@"&"];
            cursor = segmentEnd + 1;
        }
    }

    for (int index = 0; index < 4; index++) {
        if (present[index]) {
            continue;
        }
        if (query.length > 0 && [query characterAtIndex:query.length - 1] != '&') {
            [query appendString:@"&"];
        }
        [query appendString:mediaNameAtIndex(index)];
        [query appendString:@"="];
        [query appendString:mediaValueAtIndex(index)];
        changed = YES;
    }
    if (!changed) {
        return nil;
    }

    NSMutableString *result = [NSMutableString stringWithCapacity:source.length + 100];
    [result appendString:[source substringToIndex:queryStart]];
    if (!hasQuestion) {
        [result appendString:@"?"];
    }
    [result appendString:query];
    [result appendString:[source substringFromIndex:bodyEnd]];

    NSURL *updated = [NSURL URLWithString:result];
    if (updated == nil || ![[updated absoluteString] isEqualToString:result]) {
        return nil;
    }
    return updated;
}

static NSURL *mediaURLFromObject(id value) {
    if ([value isKindOfClass:[NSURL class]]) {
        return value;
    }
    if ([value isKindOfClass:[NSString class]]) {
        return [NSURL URLWithString:value];
    }
    return nil;
}

static id mediaObjectFromGetter(id object, const char *name) {
    if (object == nil) {
        return nil;
    }
    SEL selector = sel_registerName(name);
    Method method = class_getInstanceMethod(object_getClass(object), selector);
    if (method == NULL || method_getNumberOfArguments(method) != 2) {
        return nil;
    }
    char *returnType = method_copyReturnType(method);
    BOOL valid = returnType != NULL && returnType[0] == '@';
    free(returnType);
    if (!valid) {
        return nil;
    }
    IMP implementation = method_getImplementation(method);
    return implementation == NULL ? nil : ((id (*)(id, SEL))implementation)(object, selector);
}

static NSURL *mediaRequestURL(id object) {
    const char *names[] = {"URL", "url", "requestURL", "requestUrl"};
    for (NSUInteger index = 0; index < sizeof(names) / sizeof(names[0]); index++) {
        NSURL *url = mediaURLFromObject(mediaObjectFromGetter(object, names[index]));
        if (url != nil) {
            return url;
        }
    }
    return nil;
}

static NSDictionary *mediaUpdatedHeaders(id headers) {
    if (![headers isKindOfClass:[NSDictionary class]]) {
        return nil;
    }
    NSMutableDictionary *updated = nil;
    for (id key in (NSDictionary *)headers) {
        if (![key isKindOfClass:[NSString class]] ||
            [key caseInsensitiveCompare:@"User-Agent"] != NSOrderedSame) {
            continue;
        }
        id value = [(NSDictionary *)headers objectForKey:key];
        if (![value isKindOfClass:[NSString class]] ||
            [value rangeOfString:@"28.4.0"].location == NSNotFound) {
            continue;
        }
        if (updated == nil) {
            updated = [(NSDictionary *)headers mutableCopy];
        }
        [updated setObject:[value stringByReplacingOccurrencesOfString:@"28.4.0"
                                                            withString:mediaActiveVersion]
                   forKey:key];
    }
    return [updated autorelease];
}

static void mediaRefreshTTHeaders(id object) {
    IMP previous = __atomic_load_n(&mediaOriginalTTHeaders, __ATOMIC_ACQUIRE);
    if (previous == NULL) {
        return;
    }
    id headers = mediaObjectFromGetter(object, "allHTTPHeaderFields");
    NSDictionary *updated = mediaUpdatedHeaders(headers);
    if (updated != nil) {
        ((MediaSetFunction)previous)(object, @selector(setAllHTTPHeaderFields:), updated);
    }
}

static void mediaTTSetURL(id object, SEL selector, id value) {
    IMP previous = __atomic_load_n(&mediaOriginalTTURL, __ATOMIC_ACQUIRE);
    if (previous == NULL) {
        return;
    }
    if (![value isKindOfClass:[NSURL class]] &&
        ![value isKindOfClass:[NSString class]]) {
        ((MediaSetFunction)previous)(object, selector, value);
        return;
    }
    @autoreleasepool {
        NSURL *url = mediaURLFromObject(value);
        if (url == nil || !mediaSelectedPath([url path])) {
            ((MediaSetFunction)previous)(object, selector, value);
            return;
        }
        NSURL *updatedURL = mediaUpdatedURL(url);
        id updated = [value isKindOfClass:[NSString class]]
            ? [updatedURL absoluteString] : updatedURL;
        ((MediaSetFunction)previous)(object, selector, updated == nil ? value : updated);
        mediaRefreshTTHeaders(object);
    }
}

static void mediaTTSetHeaders(id object, SEL selector, id headers) {
    IMP previous = __atomic_load_n(&mediaOriginalTTHeaders, __ATOMIC_ACQUIRE);
    if (previous == NULL) {
        return;
    }
    if (![headers isKindOfClass:[NSDictionary class]]) {
        ((MediaSetFunction)previous)(object, selector, headers);
        return;
    }
    @autoreleasepool {
        if (!mediaSelectedPath([mediaRequestURL(object) path])) {
            ((MediaSetFunction)previous)(object, selector, headers);
            return;
        }
        NSDictionary *updated = mediaUpdatedHeaders(headers);
        ((MediaSetFunction)previous)(object, selector, updated == nil ? headers : updated);
    }
}

static id mediaMutableInit(id object, SEL selector, NSURL *url,
                           NSURLRequestCachePolicy policy, NSTimeInterval timeout) {
    IMP previous = __atomic_load_n(&mediaOriginalMutableInit, __ATOMIC_ACQUIRE);
    if (previous == NULL) {
        return nil;
    }
    if (url == nil || !mediaSelectedPath([url path])) {
        return ((MediaInitFunction)previous)(object, selector, url, policy, timeout);
    }
    @autoreleasepool {
        NSURL *updated = mediaUpdatedURL(url);
        return ((MediaInitFunction)previous)(object, selector,
                                             updated == nil ? url : updated,
                                             policy, timeout);
    }
}

static void mediaMutableSetURL(id object, SEL selector, id value) {
    IMP previous = __atomic_load_n(&mediaOriginalMutableURL, __ATOMIC_ACQUIRE);
    if (previous == NULL) {
        return;
    }
    if (![value isKindOfClass:[NSURL class]] ||
        !mediaSelectedPath([(NSURL *)value path])) {
        ((MediaSetFunction)previous)(object, selector, value);
        return;
    }
    @autoreleasepool {
        NSURL *updated = mediaUpdatedURL(value);
        ((MediaSetFunction)previous)(object, selector, updated == nil ? value : updated);
    }
}

static BOOL mediaLiveCaller(void) {
    @autoreleasepool {
        NSArray *frames = [NSThread callStackSymbols];
        for (id item in frames) {
            if (![item isKindOfClass:[NSString class]]) {
                continue;
            }
            NSString *frame = item;
            if ([frame rangeOfString:@"webcast" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                [frame rangeOfString:@"TTLive" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                [frame rangeOfString:@"LiveRoom" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                [frame rangeOfString:@"LiveStream" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                [frame rangeOfString:@"LiveSDK" options:NSCaseInsensitiveSearch].location != NSNotFound) {
                return YES;
            }
        }
    }
    return NO;
}

static id mediaUpdatedCommonParams(id value) {
    if (![value isKindOfClass:[NSDictionary class]]) {
        return value;
    }
    NSDictionary *params = value;
    BOOL needsChange = NO;
    for (int index = 0; index < 4; index++) {
        id oldValue = [params objectForKey:mediaNameAtIndex(index)];
        if (oldValue != nil && ![oldValue isEqual:mediaValueAtIndex(index)]) {
            needsChange = YES;
            break;
        }
    }
    if (!needsChange || mediaLiveCaller()) {
        return value;
    }

    NSMutableDictionary *updated = nil;
    for (int index = 0; index < 4; index++) {
        NSString *key = mediaNameAtIndex(index);
        id oldValue = [params objectForKey:key];
        NSString *replacement = mediaValueAtIndex(index);
        if (oldValue != nil && ![oldValue isEqual:replacement]) {
            if (updated == nil) {
                updated = [params mutableCopy];
            }
            [updated setObject:replacement forKey:key];
        }
    }
    return updated == nil ? value : [updated autorelease];
}

static id mediaCallCommon(id object, SEL selector, IMP *slot) {
    IMP previous = __atomic_load_n(slot, __ATOMIC_ACQUIRE);
    if (previous == NULL) {
        return nil;
    }
    id value = ((MediaParamsFunction)previous)(object, selector);
    return mediaUpdatedCommonParams(value);
}

static id mediaCommonInstance(id object, SEL selector) {
    return mediaCallCommon(object, selector, &mediaOriginalCommonInstance);
}

static id mediaGetCommonInstance(id object, SEL selector) {
    return mediaCallCommon(object, selector, &mediaOriginalGetCommonInstance);
}

static id mediaCommonClass(id object, SEL selector) {
    return mediaCallCommon(object, selector, &mediaOriginalCommonClass);
}

static id mediaGetCommonClass(id object, SEL selector) {
    return mediaCallCommon(object, selector, &mediaOriginalGetCommonClass);
}

static BOOL mediaMethodShape(Method method, unsigned int count,
                             char returnKind, char thirdKind) {
    if (method == NULL || method_getNumberOfArguments(method) != count) {
        return NO;
    }
    char *returnType = method_copyReturnType(method);
    BOOL valid = returnType != NULL && returnType[0] == returnKind;
    free(returnType);
    if (valid && count > 2) {
        char *argumentType = method_copyArgumentType(method, 2);
        valid = argumentType != NULL && argumentType[0] == thirdKind;
        free(argumentType);
    }
    return valid;
}

static void mediaInstall(Class target, SEL selector, IMP replacement, IMP *slot,
                         unsigned int count, char returnKind, char thirdKind) {
    if (target == Nil) {
        return;
    }
    Method method = class_getInstanceMethod(target, selector);
    if (!mediaMethodShape(method, count, returnKind, thirdKind)) {
        return;
    }
    IMP current = method_getImplementation(method);
    const char *types = method_getTypeEncoding(method);
    if (current == NULL || current == replacement || types == NULL) {
        return;
    }
    __atomic_store_n(slot, current, __ATOMIC_RELEASE);
    if (class_addMethod(target, selector, replacement, types)) {
        return;
    }

    Method owned = class_getInstanceMethod(target, selector);
    Class parent = class_getSuperclass(target);
    Method inherited = parent == Nil ? NULL : class_getInstanceMethod(parent, selector);
    if (owned == NULL || owned == inherited ||
        !mediaMethodShape(owned, count, returnKind, thirdKind)) {
        return;
    }
    current = method_getImplementation(owned);
    if (current == NULL || current == replacement) {
        return;
    }
    __atomic_store_n(slot, current, __ATOMIC_RELEASE);
    IMP displaced = method_setImplementation(owned, replacement);
    if (displaced != NULL && displaced != replacement) {
        __atomic_store_n(slot, displaced, __ATOMIC_RELEASE);
    }
}

static void mediaStoreLookup(NSData *data, NSURLResponse *response, NSError *error) {
    @autoreleasepool {
        if (error != nil || data.length == 0 ||
            ![response isKindOfClass:[NSHTTPURLResponse class]] ||
            ((NSHTTPURLResponse *)response).statusCode != 200) {
            return;
        }
        id payload = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
        if (![payload isKindOfClass:[NSDictionary class]]) {
            return;
        }
        id results = [(NSDictionary *)payload objectForKey:@"results"];
        if (![results isKindOfClass:[NSArray class]] || [(NSArray *)results count] == 0) {
            return;
        }
        id first = [(NSArray *)results objectAtIndex:0];
        if (![first isKindOfClass:[NSDictionary class]]) {
            return;
        }
        id trackID = [(NSDictionary *)first objectForKey:@"trackId"];
        if (![trackID isKindOfClass:[NSNumber class]] ||
            [trackID unsignedLongLongValue] != 1142110895ULL) {
            return;
        }
        id version = [(NSDictionary *)first objectForKey:@"version"];
        unsigned long long code = 0;
        if (!mediaCodeForVersion(version, &code)) {
            return;
        }
        [[NSUserDefaults standardUserDefaults] setObject:version forKey:mediaCacheKey];
    }
}

static void mediaBeginLookup(void *context) {
    (void)context;
    @autoreleasepool {
        NSURL *url = [NSURL URLWithString:@"https://itunes.apple.com/cn/lookup?id=1142110895"];
        if (url == nil) {
            return;
        }
        NSURLRequest *request =
            [NSURLRequest requestWithURL:url
                             cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                         timeoutInterval:8.0];
        if (request == nil) {
            return;
        }
        NSURLSessionDataTask *task =
            [[NSURLSession sharedSession] dataTaskWithRequest:request
                                            completionHandler:^(NSData *data,
                                                                NSURLResponse *response,
                                                                NSError *error) {
                mediaStoreLookup(data, response, error);
            }];
        if (task != nil) {
            task.priority = NSURLSessionTaskPriorityLow;
            [task resume];
        }
    }
}

__attribute__((constructor))
static void mediaInitialize(void) {
    @autoreleasepool {
        mediaLoadVersion();

        Class requestClass = objc_getClass("TTHttpRequest");
        mediaInstall(requestClass, @selector(setURL:), (IMP)mediaTTSetURL,
                     &mediaOriginalTTURL, 3, 'v', '@');
        mediaInstall(requestClass, @selector(setAllHTTPHeaderFields:),
                     (IMP)mediaTTSetHeaders, &mediaOriginalTTHeaders, 3, 'v', '@');

        Class mutableClass = objc_getClass("NSMutableURLRequest");
        mediaInstall(mutableClass, @selector(initWithURL:cachePolicy:timeoutInterval:),
                     (IMP)mediaMutableInit, &mediaOriginalMutableInit, 5, '@', '@');
        mediaInstall(mutableClass, @selector(setURL:), (IMP)mediaMutableSetURL,
                     &mediaOriginalMutableURL, 3, 'v', '@');

        Class managerClass = objc_getClass("TTNetworkManager");
        mediaInstall(managerClass, @selector(commonParams), (IMP)mediaCommonInstance,
                     &mediaOriginalCommonInstance, 2, '@', 0);
        mediaInstall(managerClass, @selector(getCommonParams), (IMP)mediaGetCommonInstance,
                     &mediaOriginalGetCommonInstance, 2, '@', 0);
        if (managerClass != Nil) {
            Class metaClass = object_getClass(managerClass);
            mediaInstall(metaClass, @selector(commonParams), (IMP)mediaCommonClass,
                         &mediaOriginalCommonClass, 2, '@', 0);
            mediaInstall(metaClass, @selector(getCommonParams), (IMP)mediaGetCommonClass,
                         &mediaOriginalGetCommonClass, 2, '@', 0);
        }

        dispatch_async_f(dispatch_get_global_queue(QOS_CLASS_BACKGROUND, 0),
                         NULL, mediaBeginLookup);
    }
}
