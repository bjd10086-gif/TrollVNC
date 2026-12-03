#import <Foundation/Foundation.h>
#import <objc/runtime.h>

typedef void (*MediaSetURLFunction)(id, SEL, NSURL *);

static MediaSetURLFunction mediaOriginalSetURL = NULL;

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
        return @"41.3.0";
    }
    if ([key isEqualToString:@"update_version_code"]) {
        return @"41309900";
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

__attribute__((constructor))
static void mediaInitialize(void) {
    Class requestClass = objc_getClass("NSMutableURLRequest");
    if (requestClass == Nil) {
        return;
    }

    Method setURLMethod = class_getInstanceMethod(requestClass, @selector(setURL:));
    if (setURLMethod == NULL) {
        return;
    }

    IMP previous = method_setImplementation(setURLMethod, (IMP)mediaSetURL);
    if (previous != (IMP)mediaSetURL) {
        __atomic_store_n(&mediaOriginalSetURL, (MediaSetURLFunction)previous,
                         __ATOMIC_RELEASE);
    }
}
