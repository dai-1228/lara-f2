#import "AppDowngrade.h"
#import "LaraAppleStore.h"
#import "LaraStoreCore.h"
#import <objc/message.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <stdarg.h>
#import <unistd.h>

@implementation LaraDowngradeApp
@end

@implementation LaraDowngradeVersion
@end

@implementation LaraStoreAccount
@end

@implementation LaraPreparedDowngrade
@end

static void (^lara_log_handler)(NSString *message) = nil;
static NSMutableArray *lara_retained = nil;

static void lara_log(NSString *format, ...)
{
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    if ([message containsString:@"com.apple"]) {
        message = [message stringByReplacingOccurrencesOfString:@"com.apple" withString:@"c.a"];
    }
    void (^handler)(NSString *) = nil;
    @synchronized([LaraAppDowngrade class]) {
        handler = [lara_log_handler copy];
    }
    if (handler) {
        dispatch_async(dispatch_get_main_queue(), ^{
            handler(message);
        });
    }
    NSLog(@"[downgrade] %@", message);
}

static NSError *lara_error(NSInteger code, NSString *message)
{
    return [NSError errorWithDomain:@"LaraAppDowngrade" code:code userInfo:@{NSLocalizedDescriptionKey: message ?: @"App downgrade failed."}];
}

static dispatch_queue_t lara_store_queue(void)
{
    static dispatch_queue_t queue = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        queue = dispatch_queue_create("lara.appstore", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

static void lara_retain_object(id object)
{
    if (!object) return;
    @synchronized([LaraAppDowngrade class]) {
        if (!lara_retained) lara_retained = [NSMutableArray array];
        [lara_retained addObject:object];
    }
}

static void lara_load_framework(NSString *path)
{
    static NSMutableSet *attempted = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        attempted = [NSMutableSet set];
    });
    @synchronized(attempted) {
        if ([attempted containsObject:path]) return;
        [attempted addObject:path];
        void *handle = dlopen(path.UTF8String, RTLD_LAZY | RTLD_GLOBAL);
        if (!handle) {
            const char *error = dlerror();
            lara_log(@"failed to load %@: %s", [path lastPathComponent], error ?: "unknown");
        }
    }
}

static void lara_load_ls(void)
{
    lara_load_framework(@"/System/Library/Frameworks/CoreServices.framework/CoreServices");
}

static id lara_msg0(id object, NSString *selectorName)
{
    if (!object) return nil;
    SEL selector = NSSelectorFromString(selectorName);
    if (![object respondsToSelector:selector]) return nil;
    @try {
        return ((id (*)(id, SEL))objc_msgSend)(object, selector);
    } @catch (__unused NSException *exception) {
        return nil;
    }
}

static id lara_msg1(id object, NSString *selectorName, id argument)
{
    if (!object) return nil;
    SEL selector = NSSelectorFromString(selectorName);
    if (![object respondsToSelector:selector]) return nil;
    @try {
        return ((id (*)(id, SEL, id))objc_msgSend)(object, selector, argument);
    } @catch (__unused NSException *exception) {
        return nil;
    }
}

static id lara_value(id object, NSString *key)
{
    if (!object || !key.length) return nil;
    if ([object isKindOfClass:[NSDictionary class]]) return [(NSDictionary *)object objectForKey:key];
    if (![object respondsToSelector:@selector(valueForKey:)]) return nil;
    @try {
        return [object valueForKey:key];
    } @catch (__unused NSException *exception) {
        return nil;
    }
}

static id lara_first_value(id object, NSArray<NSString *> *keys)
{
    for (NSString *key in keys) {
        id value = lara_value(object, key);
        if (value && ![value isKindOfClass:[NSNull class]]) return value;
    }
    return nil;
}

static BOOL lara_bool(id value)
{
    if ([value isKindOfClass:[NSNumber class]]) return [(NSNumber *)value boolValue];
    if ([value isKindOfClass:[NSString class]]) {
        NSString *lower = [(NSString *)value lowercaseString];
        return [lower isEqualToString:@"true"] || [lower isEqualToString:@"yes"] || [lower isEqualToString:@"1"];
    }
    return NO;
}

static long long lara_long_long(id value)
{
    if ([value isKindOfClass:[NSNumber class]]) return [(NSNumber *)value longLongValue];
    if ([value isKindOfClass:[NSString class]]) return [(NSString *)value longLongValue];
    return 0;
}

static NSString *lara_string(id value)
{
    return LaraPlistString(value);
}

static void lara_fetch_json(NSURL *url, void (^completion)(id json, NSError *error))
{
    if (!url) {
        completion(nil, lara_error(-1, @"Invalid URL."));
        return;
    }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalAndRemoteCacheData timeoutInterval:20.0];
    [request setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (error) {
            completion(nil, error);
            return;
        }
        NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]] ? [(NSHTTPURLResponse *)response statusCode] : 0;
        if (status < 200 || status >= 300) {
            completion(nil, lara_error(status, [NSString stringWithFormat:@"Server returned HTTP %ld.", (long)status]));
            return;
        }
        if (!data.length) {
            completion(nil, lara_error(-2, @"Empty server response."));
            return;
        }
        NSError *jsonError = nil;
        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:&jsonError];
        if (jsonError || !json) {
            completion(nil, jsonError ?: lara_error(-3, @"Invalid server response."));
            return;
        }
        completion(json, nil);
    }];
    [task resume];
}

static UIImage *lara_icon_from_bundle(NSString *bundlePath, NSDictionary *info)
{
    if (!bundlePath.length || !info) return nil;
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    NSDictionary *icons = [info[@"CFBundleIcons"] isKindOfClass:[NSDictionary class]] ? info[@"CFBundleIcons"] : nil;
    NSDictionary *primary = [icons[@"CFBundlePrimaryIcon"] isKindOfClass:[NSDictionary class]] ? icons[@"CFBundlePrimaryIcon"] : nil;
    if ([primary[@"CFBundleIconFiles"] isKindOfClass:[NSArray class]]) [names addObjectsFromArray:primary[@"CFBundleIconFiles"]];
    if ([primary[@"CFBundleIconName"] isKindOfClass:[NSString class]]) [names addObject:primary[@"CFBundleIconName"]];
    if ([info[@"CFBundleIconFiles"] isKindOfClass:[NSArray class]]) [names addObjectsFromArray:info[@"CFBundleIconFiles"]];
    if ([info[@"CFBundleIconFile"] isKindOfClass:[NSString class]]) [names addObject:info[@"CFBundleIconFile"]];
    for (NSString *name in [[names reverseObjectEnumerator] allObjects]) {
        if (![name isKindOfClass:[NSString class]] || !name.length) continue;
        NSString *base = [bundlePath stringByAppendingPathComponent:name];
        NSArray<NSString *> *candidates = @[base, [base stringByAppendingString:@"@2x.png"], [base stringByAppendingString:@".png"], [base stringByAppendingString:@"@3x.png"]];
        for (NSString *candidate in candidates) {
            UIImage *image = [UIImage imageWithContentsOfFile:candidate];
            if (image) return image;
        }
    }
    return nil;
}

static LaraDowngradeApp *lara_app_from_bundle_path(NSString *appPath)
{
    if (!appPath.length) return nil;
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:[appPath stringByAppendingPathComponent:@"Info.plist"]];
    if (![info isKindOfClass:[NSDictionary class]]) return nil;
    NSString *bundleID = lara_string(info[@"CFBundleIdentifier"]);
    if (!bundleID.length) return nil;
    NSDictionary *metadata = [NSDictionary dictionaryWithContentsOfFile:[appPath stringByAppendingPathComponent:@"iTunesMetadata.plist"]];
    if (![metadata isKindOfClass:[NSDictionary class]]) metadata = nil;
    NSString *name = lara_string(info[@"CFBundleDisplayName"]) ?: lara_string(info[@"CFBundleName"]) ?: bundleID;
    NSString *version = lara_string(info[@"CFBundleShortVersionString"]) ?: @"";
    NSString *build = lara_string(info[@"CFBundleVersion"]) ?: @"";
    long long adamID = lara_long_long(lara_first_value(metadata, @[@"itemId", @"itemID", @"adamId"]));
    long long externalID = lara_long_long(lara_first_value(metadata, @[@"softwareVersionExternalIdentifier", @"externalVersionIdentifier"]));
    LaraDowngradeApp *app = [LaraDowngradeApp new];
    app.bundleID = bundleID;
    app.name = name;
    app.version = version;
    app.build = build;
    app.adamID = adamID;
    app.externalVersionID = externalID;
    app.bundlePath = appPath;
    app.icon = lara_icon_from_bundle(appPath, info);
    return app;
}

static NSArray *lara_scan_bundle_apps(void)
{
    NSMutableDictionary<NSString *, LaraDowngradeApp *> *apps = [NSMutableDictionary dictionary];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *roots = @[@"/private/var/containers/Bundle/Application", @"/var/containers/Bundle/Application"];
    for (NSString *root in roots) {
        NSArray<NSString *> *containers = [fm contentsOfDirectoryAtPath:root error:nil];
        for (NSString *container in containers) {
            NSString *containerPath = [root stringByAppendingPathComponent:container];
            NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:containerPath error:nil];
            for (NSString *item in items) {
                if (![item hasSuffix:@".app"]) continue;
                LaraDowngradeApp *app = lara_app_from_bundle_path([containerPath stringByAppendingPathComponent:item]);
                if (app && !apps[app.bundleID]) apps[app.bundleID] = app;
            }
        }
    }
    return apps.allValues;
}

static id lara_application_proxy(NSString *bundleID)
{
    if (!bundleID.length) return nil;
    lara_load_ls();
    Class proxyClass = NSClassFromString(@"LSApplicationProxy");
    id proxy = lara_msg1((id)proxyClass, @"applicationProxyForIdentifier:", bundleID);
    if (proxy) return proxy;
    Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
    id workspace = lara_msg0((id)workspaceClass, @"defaultWorkspace");
    if (!workspace) return nil;
    id allApplications = lara_msg0(workspace, @"allApplications");
    if ([allApplications isKindOfClass:[NSArray class]]) {
        for (id candidate in (NSArray *)allApplications) {
            if ([lara_string(lara_value(candidate, @"bundleIdentifier")) isEqualToString:bundleID]) return candidate;
        }
    }
    SEL enumerateSelector = NSSelectorFromString(@"enumerateApplicationsOfType:block:");
    if ([workspace respondsToSelector:enumerateSelector]) {
        __block id found = nil;
        void (^block)(id) = ^(id candidate) {
            if (found) return;
            if ([lara_string(lara_value(candidate, @"bundleIdentifier")) isEqualToString:bundleID]) found = candidate;
        };
        ((void (*)(id, SEL, NSUInteger, id))objc_msgSend)(workspace, enumerateSelector, 0, block);
        if (found) return found;
    }
    return nil;
}

static BOOL lara_proxy_installed(id proxy)
{
    if (!proxy) return NO;
    if (lara_bool(lara_value(proxy, @"isPlaceholder"))) return NO;
    id value = lara_value(proxy, @"isInstalled");
    if (value && ![value isKindOfClass:[NSNull class]]) return lara_bool(value);
    return YES;
}

static NSArray<LaraDowngradeVersion *> *lara_parse_versions(id json)
{
    id array = nil;
    if ([json isKindOfClass:[NSArray class]]) {
        array = json;
    } else if ([json isKindOfClass:[NSDictionary class]]) {
        array = lara_first_value(json, @[@"data", @"versions", @"results"]);
    }
    if (![array isKindOfClass:[NSArray class]]) return @[];
    NSMutableDictionary<NSNumber *, LaraDowngradeVersion *> *byID = [NSMutableDictionary dictionary];
    for (id item in (NSArray *)array) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *dict = item;
        long long externalID = lara_long_long(lara_first_value(dict, @[@"external_identifier", @"externalIdentifier", @"externalVersionId", @"external_version_id", @"externalVersionID", @"id"]));
        if (externalID <= 0) continue;
        NSString *displayVersion = lara_string(lara_first_value(dict, @[@"bundle_version", @"bundleVersion", @"displayVersion", @"version", @"shortVersion"]));
        if (!displayVersion.length) displayVersion = [NSString stringWithFormat:@"%lld", externalID];
        NSString *build = lara_string(lara_first_value(dict, @[@"bundle_build", @"build"]));
        unsigned long long size = (unsigned long long)lara_long_long(lara_first_value(dict, @[@"size", @"fileSize", @"bytes"]));
        NSString *date = lara_string(lara_first_value(dict, @[@"created_at", @"createdAt", @"date", @"releaseDate"]));
        LaraDowngradeVersion *version = [LaraDowngradeVersion new];
        version.externalVersionID = externalID;
        version.displayVersion = displayVersion;
        version.build = build ?: @"";
        version.size = size;
        version.date = date ?: @"";
        byID[@(externalID)] = version;
    }
    return [byID.allValues sortedArrayUsingComparator:^NSComparisonResult(LaraDowngradeVersion *a, LaraDowngradeVersion *b) {
        if (a.externalVersionID > b.externalVersionID) return NSOrderedAscending;
        if (a.externalVersionID < b.externalVersionID) return NSOrderedDescending;
        return NSOrderedSame;
    }];
}

static LaraStoreAccount *lara_account_from_session(LaraStoreSession *session)
{
    if (!session.hasValidSession) return nil;
    LaraStoreAccount *account = [LaraStoreAccount new];
    account.appleID = session.appleID ?: @"";
    account.displayName = session.displayName.length ? session.displayName : (session.appleID ?: @"");
    account.storeFront = session.storeFront ?: @"";
    return account;
}

@implementation LaraAppDowngrade

+ (void)load
{
    LaraCoreLogHandler = ^(NSString *message) {
        lara_log(@"%@", message);
    };
}

+ (void)setLogHandler:(void (^)(NSString *))handler
{
    @synchronized([LaraAppDowngrade class]) {
        lara_log_handler = [handler copy];
    }
}

+ (void)loadInstalledAppsWithCompletion:(void (^)(NSArray<LaraDowngradeApp *> *))completion
{
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        lara_load_ls();
        NSMutableDictionary<NSString *, LaraDowngradeApp *> *apps = [NSMutableDictionary dictionary];
        Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
        id workspace = lara_msg0((id)workspaceClass, @"defaultWorkspace");
        SEL enumerateSelector = NSSelectorFromString(@"enumerateApplicationsOfType:block:");
        if (workspace && [workspace respondsToSelector:enumerateSelector]) {
            void (^block)(id) = ^(id proxy) {
                @try {
                    if (lara_bool(lara_value(proxy, @"isPlaceholder"))) return;
                    NSString *bundleID = lara_string(lara_value(proxy, @"bundleIdentifier"));
                    if (!bundleID.length) return;
                    if ([bundleID hasPrefix:@"com.apple."]) return;
                    NSURL *bundleURL = lara_value(proxy, @"bundleURL");
                    NSString *bundlePath = [bundleURL isKindOfClass:[NSURL class]] ? [(NSURL *)bundleURL path] : nil;
                    if (!bundlePath.length) bundlePath = lara_string(lara_value(proxy, @"bundlePath"));
                    NSDictionary *info = bundlePath.length ? [NSDictionary dictionaryWithContentsOfFile:[bundlePath stringByAppendingPathComponent:@"Info.plist"]] : nil;
                    if (![info isKindOfClass:[NSDictionary class]]) info = nil;
                    NSDictionary *metadata = bundlePath.length ? [NSDictionary dictionaryWithContentsOfFile:[bundlePath stringByAppendingPathComponent:@"iTunesMetadata.plist"]] : nil;
                    if (![metadata isKindOfClass:[NSDictionary class]]) metadata = nil;
                    NSString *name = lara_string(lara_value(proxy, @"localizedName"));
                    if (!name.length) name = lara_string(info[@"CFBundleDisplayName"]) ?: lara_string(info[@"CFBundleName"]) ?: bundleID;
                    NSString *version = lara_string(lara_value(proxy, @"shortVersionString"));
                    if (!version.length) version = lara_string(info[@"CFBundleShortVersionString"]) ?: @"";
                    NSString *build = lara_string(lara_value(proxy, @"bundleVersion"));
                    if (!build.length) build = lara_string(info[@"CFBundleVersion"]) ?: @"";
                    long long adamID = lara_long_long(lara_value(proxy, @"itemID"));
                    if (adamID <= 0) adamID = lara_long_long(lara_first_value(metadata, @[@"itemId", @"itemID", @"adamId"]));
                    long long externalID = lara_long_long(lara_value(proxy, @"externalVersionIdentifier"));
                    if (externalID <= 0) externalID = lara_long_long(lara_first_value(metadata, @[@"softwareVersionExternalIdentifier", @"externalVersionIdentifier"]));
                    LaraDowngradeApp *app = [LaraDowngradeApp new];
                    app.bundleID = bundleID;
                    app.name = name;
                    app.version = version;
                    app.build = build;
                    app.adamID = adamID;
                    app.externalVersionID = externalID;
                    app.bundlePath = bundlePath ?: @"";
                    if (bundlePath.length && info) app.icon = lara_icon_from_bundle(bundlePath, info);
                    if (!apps[bundleID]) apps[bundleID] = app;
                } @catch (__unused NSException *exception) {
                }
            };
            ((void (*)(id, SEL, NSUInteger, id))objc_msgSend)(workspace, enumerateSelector, 0, block);
        }
        if (apps.count == 0) {
            for (LaraDowngradeApp *app in lara_scan_bundle_apps()) {
                if (app.bundleID.length && !apps[app.bundleID]) apps[app.bundleID] = app;
            }
        }
        NSArray<LaraDowngradeApp *> *sorted = [apps.allValues sortedArrayUsingComparator:^NSComparisonResult(LaraDowngradeApp *a, LaraDowngradeApp *b) {
            NSComparisonResult result = [a.name localizedCaseInsensitiveCompare:b.name];
            if (result == NSOrderedSame) return [a.bundleID compare:b.bundleID];
            return result;
        }];
        dispatch_async(dispatch_get_main_queue(), ^{
            SEL iconSelector = NSSelectorFromString(@"_applicationIconImageForBundleIdentifier:format:scale:");
            if ([[UIImage class] respondsToSelector:iconSelector]) {
                for (LaraDowngradeApp *app in sorted) {
                    @try {
                        UIImage *image = ((id (*)(id, SEL, NSString *, int, CGFloat))objc_msgSend)([UIImage class], iconSelector, app.bundleID, 2, UIScreen.mainScreen.scale);
                        if (image) app.icon = image;
                    } @catch (__unused NSException *exception) {
                    }
                }
            }
            completion(sorted);
        });
    });
}

+ (void)lookupAdamIDForBundleID:(NSString *)bundleID completion:(void (^)(long long, NSError *))completion
{
    if (!bundleID.length) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(0, lara_error(30, @"Missing bundle identifier."));
        });
        return;
    }
    NSString *encoded = [bundleID stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLQueryAllowedCharacterSet]] ?: bundleID;
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"https://itunes.apple.com/lookup?bundleId=%@&limit=1&media=software", encoded]];
    lara_fetch_json(url, ^(id json, NSError *error) {
        NSArray *results = [json isKindOfClass:[NSDictionary class]] && [json[@"results"] isKindOfClass:[NSArray class]] ? json[@"results"] : nil;
        NSDictionary *app = results.count ? results[0] : nil;
        long long adamID = [app isKindOfClass:[NSDictionary class]] ? lara_long_long(lara_first_value(app, @[@"trackId", @"collectionId"])) : 0;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (adamID > 0) completion(adamID, nil);
            else completion(0, error ?: lara_error(31, @"Could not find this app on the App Store."));
        });
    });
}

+ (void)lookupAppInfoForAdamID:(long long)adamID completion:(void (^)(NSString *, NSString *, NSError *))completion
{
    if (adamID <= 0) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(nil, nil, lara_error(32, @"Invalid App Store ID."));
        });
        return;
    }
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"https://itunes.apple.com/lookup?id=%lld&limit=1&media=software", adamID]];
    lara_fetch_json(url, ^(id json, NSError *error) {
        NSArray *results = [json isKindOfClass:[NSDictionary class]] && [json[@"results"] isKindOfClass:[NSArray class]] ? json[@"results"] : nil;
        NSDictionary *app = results.count ? results[0] : nil;
        NSString *bundleID = [app isKindOfClass:[NSDictionary class]] ? lara_string(app[@"bundleId"]) : nil;
        NSString *name = [app isKindOfClass:[NSDictionary class]] ? (lara_string(app[@"trackName"]) ?: lara_string(app[@"trackCensoredName"])) : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (bundleID.length) completion(bundleID, name ?: bundleID, nil);
            else completion(nil, nil, error ?: lara_error(33, @"Could not find this app on the App Store."));
        });
    });
}

+ (void)fetchVersionsForAdamID:(long long)adamID completion:(void (^)(NSArray<LaraDowngradeVersion *> *, NSError *))completion
{
    if (adamID <= 0) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(nil, lara_error(40, @"Invalid App Store ID."));
        });
        return;
    }
    NSURL *bilinURL = [NSURL URLWithString:[NSString stringWithFormat:@"https://apis.bilin.eu.org/history/%lld", adamID]];
    lara_fetch_json(bilinURL, ^(id json, NSError *firstError) {
        NSArray<LaraDowngradeVersion *> *versions = lara_parse_versions(json);
        if (versions.count > 0) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(versions, nil);
            });
            return;
        }
        NSURL *timbrdURL = [NSURL URLWithString:[NSString stringWithFormat:@"https://api.timbrd.com/apple/app-version/index.php?id=%lld", adamID]];
        lara_fetch_json(timbrdURL, ^(id json2, NSError *secondError) {
            NSArray<LaraDowngradeVersion *> *versions2 = lara_parse_versions(json2);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (versions2.count > 0) completion(versions2, nil);
                else completion(nil, secondError ?: firstError ?: lara_error(41, @"No version history found for this app."));
            });
        });
    });
}

+ (void)installedVersionForBundleID:(NSString *)bundleID completion:(void (^)(NSString *, long long, BOOL))completion
{
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        id proxy = lara_application_proxy(bundleID);
        BOOL installed = lara_proxy_installed(proxy);
        NSString *version = proxy ? lara_string(lara_value(proxy, @"shortVersionString")) : nil;
        long long externalID = proxy ? lara_long_long(lara_value(proxy, @"externalVersionIdentifier")) : 0;
        NSString *bundlePath = nil;
        NSURL *bundleURL = proxy ? lara_value(proxy, @"bundleURL") : nil;
        if ([bundleURL isKindOfClass:[NSURL class]]) bundlePath = [(NSURL *)bundleURL path];
        if (bundlePath.length) {
            NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:[bundlePath stringByAppendingPathComponent:@"Info.plist"]];
            NSDictionary *metadata = [NSDictionary dictionaryWithContentsOfFile:[bundlePath stringByAppendingPathComponent:@"iTunesMetadata.plist"]];
            if ([info isKindOfClass:[NSDictionary class]]) {
                NSString *infoVersion = lara_string(info[@"CFBundleShortVersionString"]);
                if (infoVersion.length) version = infoVersion;
                installed = YES;
            }
            if ([metadata isKindOfClass:[NSDictionary class]]) {
                long long metadataID = lara_long_long(lara_first_value(metadata, @[@"softwareVersionExternalIdentifier", @"externalVersionIdentifier"]));
                if (metadataID > 0) externalID = metadataID;
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(version ?: @"", externalID, installed);
        });
    });
}

+ (void)installStateForBundleID:(NSString *)bundleID completion:(void (^)(BOOL, BOOL))completion
{
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        id proxy = bundleID.length ? lara_application_proxy(bundleID) : nil;
        BOOL installed = lara_proxy_installed(proxy);
        BOOL placeholder = NO;
        if (proxy) {
            if (lara_bool(lara_value(proxy, @"isPlaceholder"))) placeholder = YES;
            if (lara_bool(lara_value(proxy, @"isDemotedApp"))) placeholder = YES;
            if (!installed) placeholder = YES;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(installed, placeholder);
        });
    });
}

+ (void)uninstallAppForBundleID:(NSString *)bundleID completion:(void (^)(BOOL))completion
{
    if (!bundleID.length) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(NO);
        });
        return;
    }
    NSLock *lock = [[NSLock alloc] init];
    __block BOOL finished = NO;
    void (^finish)(BOOL) = ^(BOOL success) {
        [lock lock];
        if (finished) {
            [lock unlock];
            return;
        }
        finished = YES;
        [lock unlock];
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(success);
        });
    };
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8.0 * NSEC_PER_SEC)), dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        finish(NO);
    });
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL ok = NO;
        lara_load_ls();
        Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
        id workspace = lara_msg0((id)workspaceClass, @"defaultWorkspace");
        if (workspace) {
            SEL selector = NSSelectorFromString(@"uninstallApplication:withOptions:error:");
            if ([workspace respondsToSelector:selector]) {
                NSError *error = nil;
                @try {
                    ok = ((BOOL (*)(id, SEL, id, id, NSError **))objc_msgSend)(workspace, selector, bundleID, nil, &error);
                } @catch (__unused NSException *exception) {
                    ok = NO;
                }
                lara_log(@"direct uninstall workspace error=%@", error ? error.localizedDescription : @"none");
            }
            if (!ok) {
                SEL selector2 = NSSelectorFromString(@"uninstallApplication:withOptions:");
                if ([workspace respondsToSelector:selector2]) {
                    @try {
                        ok = ((BOOL (*)(id, SEL, id, id))objc_msgSend)(workspace, selector2, bundleID, nil);
                    } @catch (__unused NSException *exception) {
                        ok = NO;
                    }
                }
            }
        }
        if (!ok) {
            lara_load_framework(@"/System/Library/PrivateFrameworks/InstallCoordination.framework/InstallCoordination");
            Class coordinatorClass = NSClassFromString(@"IXAppInstallCoordinator");
            SEL selector = NSSelectorFromString(@"uninstallAppWithBundleID:error:");
            if (coordinatorClass && [coordinatorClass respondsToSelector:selector]) {
                NSError *error = nil;
                @try {
                    ok = ((BOOL (*)(id, SEL, id, NSError **))objc_msgSend)(coordinatorClass, selector, bundleID, &error);
                } @catch (__unused NSException *exception) {
                    ok = NO;
                }
                lara_log(@"direct uninstall coordinator error=%@", error ? error.localizedDescription : @"none");
            }
        }
        finish(ok);
    });
}

+ (void)currentAccountWithCompletion:(void (^)(LaraStoreAccount *))completion
{
    dispatch_async(lara_store_queue(), ^{
        LaraStoreAccount *account = lara_account_from_session([[LaraAppleStore shared] currentSession]);
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(account);
        });
    });
}

+ (void)signInWithAppleID:(NSString *)appleID password:(NSString *)password code:(NSString *)code progress:(void (^)(NSString *))progress completion:(void (^)(LaraStoreAccount *, NSError *))completion
{
    dispatch_async(lara_store_queue(), ^{
        NSError *error = nil;
        LaraStoreSession *session = [[LaraAppleStore shared] signInWithAppleID:appleID ?: @"" password:password ?: @"" code:code ?: @"" progress:^(NSString *message) {
            if (progress) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    progress(message);
                });
            }
        } error:&error];
        LaraStoreAccount *account = session ? lara_account_from_session(session) : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(account, error);
        });
    });
}

+ (void)signOut
{
    dispatch_async(lara_store_queue(), ^{
        [[LaraAppleStore shared] signOut];
    });
}

+ (void)prepareDowngradeForAdamID:(long long)adamID versionID:(long long)externalVersionID bundleID:(NSString *)bundleID progress:(void (^)(NSString *))progress completion:(void (^)(LaraPreparedDowngrade *, NSError *))completion
{
    if (adamID <= 0 || externalVersionID <= 0 || !bundleID.length) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(nil, LaraStoreError(LaraStoreErrorGeneric, @"Missing App Store or app identifiers."));
        });
        return;
    }
    dispatch_async(lara_store_queue(), ^{
        lara_log(@"preparing downgrade adamID=%lld externalID=%lld bundle=%@", adamID, externalVersionID, bundleID);
        NSError *error = nil;
        LaraPreparedDowngrade *prepared = [[LaraAppleStore shared] prepareDowngradeAdamID:adamID externalVersionID:externalVersionID bundleID:bundleID progress:^(NSString *message) {
            if (progress) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    progress(message);
                });
            }
        } error:&error];
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(prepared, error);
        });
    });
}

+ (void)installPreparedDowngrade:(LaraPreparedDowngrade *)prepared progress:(void (^)(NSString *))progress completion:(void (^)(NSError *))completion
{
    if (!prepared) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(LaraStoreError(LaraStoreErrorInstall, @"The prepared package is missing."));
        });
        return;
    }
    dispatch_async(lara_store_queue(), ^{
        NSError *error = [[LaraAppleStore shared] installPreparedDowngrade:prepared progress:^(NSString *message) {
            if (progress) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    progress(message);
                });
            }
        }];
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(error);
        });
    });
}

+ (void)downgradeAppWithAdamID:(long long)adamID externalVersionID:(long long)externalVersionID bundleID:(NSString *)bundleID progress:(void (^)(NSString *))progress completion:(void (^)(NSError *))completion
{
    if (adamID <= 0 || externalVersionID <= 0 || !bundleID.length) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(LaraStoreError(LaraStoreErrorGeneric, @"Missing App Store or app identifiers."));
        });
        return;
    }
    dispatch_async(lara_store_queue(), ^{
        lara_log(@"starting downgrade adamID=%lld externalID=%lld bundle=%@", adamID, externalVersionID, bundleID);
        NSError *error = [[LaraAppleStore shared] downgradeAppAdamID:adamID externalVersionID:externalVersionID bundleID:bundleID progress:^(NSString *message) {
            if (progress) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    progress(message);
                });
            }
        }];
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(error);
        });
    });
}

+ (void)downgradeAppWithAdamID:(long long)adamID externalVersionID:(long long)externalVersionID bundleID:(NSString *)bundleID completion:(void (^)(NSError *))completion
{
    [self downgradeAppWithAdamID:adamID externalVersionID:externalVersionID bundleID:bundleID progress:nil completion:completion];
}

@end
