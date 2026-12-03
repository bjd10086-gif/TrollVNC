#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>
#import <objc/runtime.h>

typedef void (*MediaSetURLFunction)(id, SEL, NSURL *);

static MediaSetURLFunction mediaOriginalSetURL = NULL;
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
    mediaActiveCode = [NSString stringWithFormat:@"%08llu", code];
}

static void mediaForwardURL(id object, SEL selector, NSURL *url) {
    MediaSetURLFunction function;
    do {
        function = __atomic_load_n(&mediaOriginalSetURL, __ATOMIC_ACQUIRE);
    } while (function == NULL);
    function(object, selector, url);
}

static NSString *mediaValueForKey(NSString *key) {
    if ([key isEqualToString:@"version_code"] ||
        [key isEqualToString:@"app_version"]) {
        return mediaActiveVersion;
    }
    if ([key isEqualToString:@"update_version_code"]) {
        return mediaActiveCode;
    }
    return nil;
}

static NSURL *mediaURLWithUpdatedQuery(NSURL *url) {
    NSString *source = [url absoluteString];
    if (source == nil) {
        return nil;
    }

    NSRange question = [source rangeOfString:@"?"];
    NSRange fragment = [source rangeOfString:@"#"];
    if (question.location == NSNotFound ||
        (fragment.location != NSNotFound && question.location > fragment.location)) {
        return nil;
    }

    NSUInteger queryStart = question.location + 1;
    NSUInteger queryEnd = fragment.location == NSNotFound ? source.length : fragment.location;
    if (queryStart >= queryEnd) {
        return nil;
    }

    NSMutableString *query = [NSMutableString stringWithCapacity:queryEnd - queryStart];
    BOOL changed = NO;
    NSUInteger cursor = queryStart;

    while (cursor <= queryEnd) {
        NSUInteger segmentEnd = cursor;
        while (segmentEnd < queryEnd && [source characterAtIndex:segmentEnd] != '&') {
            segmentEnd++;
        }

        NSString *segment = [source substringWithRange:NSMakeRange(cursor, segmentEnd - cursor)];
        NSRange equals = [segment rangeOfString:@"="];
        if (equals.location == NSNotFound) {
            [query appendString:segment];
        } else {
            NSString *encodedKey = [segment substringToIndex:equals.location];
            NSString *key = [encodedKey stringByRemovingPercentEncoding];
            if (key == nil) {
                return nil;
            }

            NSString *value = [segment substringFromIndex:equals.location + 1];
            NSString *replacement = mediaValueForKey(key);
            if (replacement == nil || [value isEqualToString:replacement]) {
                [query appendString:segment];
            } else {
                [query appendString:encodedKey];
                [query appendString:@"="];
                [query appendString:replacement];
                changed = YES;
            }
        }

        if (segmentEnd == queryEnd) {
            break;
        }
        [query appendString:@"&"];
        cursor = segmentEnd + 1;
    }

    if (!changed) {
        return nil;
    }

    NSMutableString *result = [NSMutableString stringWithCapacity:source.length + 32];
    [result appendString:[source substringToIndex:queryStart]];
    [result appendString:query];
    [result appendString:[source substringFromIndex:queryEnd]];

    NSURL *updated = [NSURL URLWithString:result];
    if (updated == nil || ![[updated absoluteString] isEqualToString:result]) {
        return nil;
    }
    return updated;
}

static void mediaSetURL(id object, SEL selector, NSURL *url) {
    if (url == nil) {
        mediaForwardURL(object, selector, url);
        return;
    }

    NSString *path = [url path];
    if (path == nil || [path containsString:@"/webcast/"] ||
        (![path containsString:@"/passport/"] &&
         ![path containsString:@"/app_alert_check/"] &&
         ![path containsString:@"/check_version/"])) {
        mediaForwardURL(object, selector, url);
        return;
    }

    @autoreleasepool {
        NSURL *updated = mediaURLWithUpdatedQuery(url);
        mediaForwardURL(object, selector, updated == nil ? url : updated);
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

        Class requestClass = objc_getClass("NSMutableURLRequest");
        if (requestClass != Nil) {
            Method setURLMethod = class_getInstanceMethod(requestClass, @selector(setURL:));
            if (setURLMethod != NULL) {
                IMP previous = method_setImplementation(setURLMethod, (IMP)mediaSetURL);
                if (previous != (IMP)mediaSetURL) {
                    __atomic_store_n(&mediaOriginalSetURL, (MediaSetURLFunction)previous,
                                     __ATOMIC_RELEASE);
                }
            }
        }

        dispatch_async_f(dispatch_get_global_queue(QOS_CLASS_BACKGROUND, 0),
                         NULL, mediaBeginLookup);
    }
}
