#import "AppDowngrade.h"
#import "krw_bridge.h"
#import "utils.h"
#import "offsets.h"
#import "offsets_profile.h"
#import <objc/message.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <stdarg.h>
#import <unistd.h>
#import <arpa/inet.h>

typedef struct __SecTask *LaraSecTaskRef;
extern LaraSecTaskRef SecTaskCreateFromSelf(CFAllocatorRef allocator);
extern CFTypeRef SecTaskCopyValueForEntitlement(LaraSecTaskRef task, CFStringRef entitlement, CFErrorRef *error);
extern int csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);

static void lara_log_process_entitlements(NSString *name);

@implementation LaraDowngradeApp
@end

@implementation LaraDowngradeVersion
@end

static void (^lara_log_handler)(NSString *message) = nil;
static NSMutableArray *lara_retained = nil;
static NSNumber *lara_fallback_dsid = nil;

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

static void lara_log_entitlements(void)
{
    lara_log(@"process uid=%d euid=%d bundle=%@", getuid(), geteuid(), [NSBundle mainBundle].bundleIdentifier ?: @"?");
    LaraSecTaskRef task = SecTaskCreateFromSelf(NULL);
    if (!task) {
        lara_log(@"SecTaskCreateFromSelf failed");
        return;
    }
    NSArray<NSString *> *keys = @[@"platform-application",
                                  @"application-identifier",
                                  @"keychain-access-groups",
                                  @"com.apple.private.accounts.allaccounts",
                                  @"com.apple.accounts.appleaccount.fullaccess",
                                  @"com.apple.private.appstored",
                                  @"com.apple.appstored.private",
                                  @"com.apple.itunesstored.private",
                                  @"com.apple.private.security.no-sandbox",
                                  @"com.apple.private.coreservices.canmaplsdatabase",
                                  @"com.apple.private.mobileinstall.allowedSPI"];
    for (NSString *key in keys) {
        CFTypeRef value = SecTaskCopyValueForEntitlement(task, (__bridge CFStringRef)key, NULL);
        if (value) {
            lara_log(@"entitlement %@ = %@", key, (__bridge id)value);
            CFRelease(value);
        } else {
            lara_log(@"entitlement %@ = missing", key);
        }
    }
    CFRelease(task);
    static BOOL loggedProcesses = NO;
    if (!loggedProcesses) {
        loggedProcesses = YES;
        for (NSString *name in @[@"SpringBoard", @"appstored", @"itunesstored", @"storekitd", @"StoreKitUIService", @"AppStore", @"accountsd"]) {
            lara_log_process_entitlements(name);
        }
    }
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
        if (handle) {
            lara_log(@"loaded framework %@", [path lastPathComponent]);
        } else {
            const char *error = dlerror();
            lara_log(@"failed to load %@: %s", [path lastPathComponent], error ?: "unknown");
        }
    }
}

static void lara_load_ls(void)
{
    lara_load_framework(@"/System/Library/Frameworks/CoreServices.framework/CoreServices");
}

static void lara_load_store(void)
{
    lara_load_ls();
    lara_load_framework(@"/System/Library/PrivateFrameworks/StoreServices.framework/StoreServices");
    lara_load_framework(@"/System/Library/PrivateFrameworks/StoreKitUI.framework/StoreKitUI");
    lara_load_framework(@"/System/Library/PrivateFrameworks/AppStoreDaemon.framework/AppStoreDaemon");
    lara_load_framework(@"/System/Library/PrivateFrameworks/AppleMediaServices.framework/AppleMediaServices");
    lara_load_framework(@"/System/Library/Frameworks/Accounts.framework/Accounts");
}

static void lara_load_storekit_ui(void)
{
    lara_load_framework(@"/System/Library/PrivateFrameworks/StoreKitUI.framework/StoreKitUI");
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

static void lara_set_object(id object, NSString *selectorName, id argument)
{
    if (!object) return;
    SEL selector = NSSelectorFromString(selectorName);
    if (![object respondsToSelector:selector]) return;
    @try {
        ((void (*)(id, SEL, id))objc_msgSend)(object, selector, argument);
    } @catch (__unused NSException *exception) {
    }
}

static void lara_set_bool(id object, NSString *selectorName, BOOL argument)
{
    if (!object) return;
    SEL selector = NSSelectorFromString(selectorName);
    if (![object respondsToSelector:selector]) return;
    @try {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(object, selector, argument);
    } @catch (__unused NSException *exception) {
    }
}

static void lara_perform0(id object, NSString *selectorName)
{
    if (!object) return;
    SEL selector = NSSelectorFromString(selectorName);
    if (![object respondsToSelector:selector]) return;
    @try {
        ((void (*)(id, SEL))objc_msgSend)(object, selector);
    } @catch (__unused NSException *exception) {
    }
}

static void lara_set_value(id object, NSString *key, id value)
{
    if (!object || !key.length) return;
    @try {
        [object setValue:value forKey:key];
    } @catch (__unused NSException *exception) {
    }
}

static id lara_value(id object, NSString *key)
{
    if (!object || !key.length) return nil;
    if ([object isKindOfClass:[NSDictionary class]]) {
        return [(NSDictionary *)object objectForKey:key];
    }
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
    if ([value isKindOfClass:[NSString class]]) return [(NSString *)value boolValue];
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
    if ([value isKindOfClass:[NSString class]]) return (NSString *)value;
    if ([value isKindOfClass:[NSNumber class]]) return [(NSNumber *)value stringValue];
    return nil;
}

static void lara_scan_plist_value(id value, NSString *source, NSMutableArray<NSNumber *> *found, NSInteger depth);

static void lara_scan_plist_dict(NSDictionary *dict, NSString *source, NSMutableArray<NSNumber *> *found, NSInteger depth)
{
    if (depth > 6 || ![dict isKindOfClass:[NSDictionary class]]) return;
    for (id keyObject in dict) {
        if (![keyObject isKindOfClass:[NSString class]]) continue;
        NSString *key = keyObject;
        id value = dict[key];
        NSString *lower = key.lowercaseString;
        if ([lower containsString:@"dsid"]) {
            if ([value isKindOfClass:[NSNumber class]] || [value isKindOfClass:[NSString class]]) {
                long long number = lara_long_long(value);
                lara_log(@"dsid source=%@ key=%@ value=%@", source, key, value);
                if (number > 0) [found addObject:@(number)];
            } else {
                lara_log(@"dsid source=%@ key=%@ class=%@", source, key, NSStringFromClass([value class]));
            }
        }
        lara_scan_plist_value(value, source, found, depth + 1);
    }
}

static void lara_scan_plist_value(id value, NSString *source, NSMutableArray<NSNumber *> *found, NSInteger depth)
{
    if (!value || depth > 6) return;
    if ([value isKindOfClass:[NSDictionary class]]) {
        lara_scan_plist_dict(value, source, found, depth);
    } else if ([value isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)value) lara_scan_plist_value(item, source, found, depth + 1);
    } else if ([value isKindOfClass:[NSData class]]) {
        NSData *data = value;
        if (data.length < 2) return;
        id plist = nil;
        @try {
            plist = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:nil];
        } @catch (__unused NSException *exception) {
            plist = nil;
        }
        if (plist) lara_scan_plist_value(plist, source, found, depth + 1);
    }
}

static id lara_decode_property_value(id value)
{
    if (![value isKindOfClass:[NSData class]]) return value;
    NSData *data = value;
    if (data.length < 2) return value;
    id plist = nil;
    @try {
        plist = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:nil];
    } @catch (__unused NSException *exception) {
        plist = nil;
    }
    if (plist) return plist;
    NSString *string = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (string.length && string.length < 512) return string;
    return value;
}

static NSArray<NSNumber *> *lara_discover_dsid_from_preferences(void)
{
    NSMutableArray<NSNumber *> *found = [NSMutableArray array];
    NSArray<NSString *> *paths = @[@"/var/mobile/Library/Preferences/com.apple.itunesstored.plist",
                                   @"/var/mobile/Library/Preferences/com.apple.AppStore.plist",
                                   @"/var/mobile/Library/Preferences/com.apple.appstored.plist",
                                   @"/var/mobile/Library/Preferences/com.apple.storekitd.plist",
                                   @"/var/mobile/Library/Preferences/com.apple.mobile.iTunes.store.plist",
                                   @"/var/mobile/Library/Preferences/com.apple.storeagent.plist"];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *path in paths) {
        if (![fm fileExistsAtPath:path]) {
            lara_log(@"pref missing %@", path.lastPathComponent);
            continue;
        }
        NSDictionary *plist = [NSDictionary dictionaryWithContentsOfFile:path];
        if (![plist isKindOfClass:[NSDictionary class]]) {
            lara_log(@"pref unreadable %@", path.lastPathComponent);
            continue;
        }
        lara_log(@"pref exists %@ keys=%lu", path.lastPathComponent, (unsigned long)plist.count);
        lara_scan_plist_dict(plist, path.lastPathComponent, found, 0);
    }
    return found;
}

typedef struct lara_sqlite3 lara_sqlite3;
typedef struct lara_sqlite3_stmt lara_sqlite3_stmt;

static NSArray<NSNumber *> *lara_discover_dsid_from_accounts_db(void)
{
    NSMutableArray<NSNumber *> *preferred = [NSMutableArray array];
    NSMutableArray<NSNumber *> *all = [NSMutableArray array];
    void *handle = dlopen("/usr/lib/libsqlite3.dylib", RTLD_LAZY);
    if (!handle) {
        lara_log(@"sqlite3 unavailable");
        return @[];
    }
    int (*open_v2)(const char *, lara_sqlite3 **, int, const char *) = dlsym(handle, "sqlite3_open_v2");
    int (*close_db)(lara_sqlite3 *) = dlsym(handle, "sqlite3_close");
    int (*prepare_v2)(lara_sqlite3 *, const char *, int, lara_sqlite3_stmt **, const char **) = dlsym(handle, "sqlite3_prepare_v2");
    int (*step_stmt)(lara_sqlite3_stmt *) = dlsym(handle, "sqlite3_step");
    int (*finalize_stmt)(lara_sqlite3_stmt *) = dlsym(handle, "sqlite3_finalize");
    int (*column_count)(lara_sqlite3_stmt *) = dlsym(handle, "sqlite3_column_count");
    const char *(*column_name)(lara_sqlite3_stmt *, int) = dlsym(handle, "sqlite3_column_name");
    int (*column_type)(lara_sqlite3_stmt *, int) = dlsym(handle, "sqlite3_column_type");
    long long (*column_int64)(lara_sqlite3_stmt *, int) = dlsym(handle, "sqlite3_column_int64");
    const unsigned char *(*column_text)(lara_sqlite3_stmt *, int) = dlsym(handle, "sqlite3_column_text");
    const void *(*column_blob)(lara_sqlite3_stmt *, int) = dlsym(handle, "sqlite3_column_blob");
    int (*column_bytes)(lara_sqlite3_stmt *, int) = dlsym(handle, "sqlite3_column_bytes");
    if (!open_v2 || !close_db || !prepare_v2 || !step_stmt || !finalize_stmt || !column_count || !column_name || !column_type || !column_int64 || !column_text || !column_blob || !column_bytes) {
        lara_log(@"sqlite3 symbols missing");
        return @[];
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *sourceDir = @"/var/mobile/Library/Accounts";
    NSString *tempDir = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"lara-accounts-%@", [NSUUID UUID].UUIDString]];
    [fm createDirectoryAtPath:tempDir withIntermediateDirectories:YES attributes:nil error:nil];
    for (NSString *name in @[@"Accounts3.sqlite", @"Accounts3.sqlite-wal", @"Accounts3.sqlite-shm"]) {
        NSString *source = [sourceDir stringByAppendingPathComponent:name];
        if ([fm fileExistsAtPath:source]) {
            [fm copyItemAtPath:source toPath:[tempDir stringByAppendingPathComponent:name] error:nil];
        }
    }
    NSString *dbPath = [tempDir stringByAppendingPathComponent:@"Accounts3.sqlite"];
    if (![fm fileExistsAtPath:dbPath]) {
        lara_log(@"accounts sqlite missing");
        return @[];
    }
    lara_sqlite3 *db = NULL;
    int rc = open_v2(dbPath.UTF8String, &db, 2 | 0x8000, NULL);
    if (rc != 0 || !db) {
        lara_log(@"accounts sqlite open failed rc=%d", rc);
        return @[];
    }
    lara_log(@"accounts sqlite opened");
    NSMutableArray<NSNumber *> *accountIDs = [NSMutableArray array];
    NSMutableArray<NSString *> *accountTypes = [NSMutableArray array];
    const char *accountSQL = "SELECT a.Z_PK, a.ZUSERNAME, t.ZIDENTIFIER FROM ZACCOUNT a LEFT JOIN ZACCOUNTTYPE t ON a.ZACCOUNTTYPE = t.Z_PK";
    lara_sqlite3_stmt *stmt = NULL;
    if (prepare_v2(db, accountSQL, -1, &stmt, NULL) == 0 && stmt) {
        while (step_stmt(stmt) == 100) {
            long long pk = column_int64(stmt, 0);
            const unsigned char *username = column_text(stmt, 1);
            const unsigned char *type = column_text(stmt, 2);
            NSString *usernameString = username ? [NSString stringWithUTF8String:(const char *)username] : @"";
            NSString *typeString = type ? [NSString stringWithUTF8String:(const char *)type] : @"";
            lara_log(@"account row pk=%lld user=%@ type=%@", pk, usernameString, typeString);
            if (pk > 0) {
                [accountIDs addObject:@(pk)];
                [accountTypes addObject:typeString ?: @""];
            }
        }
        finalize_stmt(stmt);
    } else {
        lara_log(@"accounts sqlite account query failed");
    }
    for (NSUInteger index = 0; index < accountIDs.count; index++) {
        long long pk = [accountIDs[index] longLongValue];
        NSString *type = accountTypes[index];
        BOOL preferredType = [type.lowercaseString containsString:@"itunesstore"] || [type.lowercaseString containsString:@"appleaccount"];
        NSMutableArray<NSNumber *> *destination = preferredType ? preferred : all;
        NSString *query = [NSString stringWithFormat:@"SELECT ZKEY, ZVALUE FROM ZACCOUNTPROPERTY WHERE ZOWNER = %lld", pk];
        lara_sqlite3_stmt *propStmt = NULL;
        if (prepare_v2(db, query.UTF8String, -1, &propStmt, NULL) != 0 || !propStmt) continue;
        while (step_stmt(propStmt) == 100) {
            const unsigned char *keyBytes = column_text(propStmt, 0);
            NSString *key = keyBytes ? [NSString stringWithUTF8String:(const char *)keyBytes] : @"";
            int valueType = column_type(propStmt, 1);
            id value = nil;
            if (valueType == 1) {
                value = @(column_int64(propStmt, 1));
            } else if (valueType == 2) {
                value = @(column_int64(propStmt, 1));
            } else if (valueType == 3) {
                const unsigned char *text = column_text(propStmt, 1);
                if (text) value = [NSString stringWithUTF8String:(const char *)text];
            } else if (valueType == 4) {
                const void *blob = column_blob(propStmt, 1);
                int bytes = column_bytes(propStmt, 1);
                if (blob && bytes > 0) value = [NSData dataWithBytes:blob length:(NSUInteger)bytes];
            }
            id decodedValue = lara_decode_property_value(value);
            if (key.length) {
                NSString *lower = key.lowercaseString;
                if ([lower containsString:@"dsid"]) {
                    lara_log(@"account property pk=%lld type=%@ key=%@ value=%@", pk, type, key, decodedValue ?: @"<nil>");
                    if ([decodedValue isKindOfClass:[NSNumber class]] || [decodedValue isKindOfClass:[NSString class]]) {
                        long long number = lara_long_long(decodedValue);
                        if (number > 0) [destination addObject:@(number)];
                    }
                }
            }
            if (decodedValue) lara_scan_plist_value(decodedValue, [NSString stringWithFormat:@"acct:%lld:%@", pk, key ?: @""], destination, 0);
        }
        finalize_stmt(propStmt);
    }
    const char *scanSQL = "SELECT * FROM ZACCOUNT";
    if (prepare_v2(db, scanSQL, -1, &stmt, NULL) == 0 && stmt) {
        int columns = column_count(stmt);
        while (step_stmt(stmt) == 100) {
            for (int c = 0; c < columns; c++) {
                if (column_type(stmt, c) == 4) {
                    const void *blob = column_blob(stmt, c);
                    int bytes = column_bytes(stmt, c);
                    if (blob && bytes > 0) {
                        NSData *data = [NSData dataWithBytes:blob length:(NSUInteger)bytes];
                        const char *name = column_name(stmt, c);
                        NSString *column = name ? [NSString stringWithUTF8String:name] : @"blob";
                        lara_scan_plist_value(data, [NSString stringWithFormat:@"ZACCOUNT.%@", column], all, 0);
                    }
                }
            }
        }
        finalize_stmt(stmt);
    }
    close_db(db);
    [fm removeItemAtPath:tempDir error:nil];
    lara_log(@"accounts dsid candidates preferred=%@ all=%@", preferred, all);
    if (preferred.count) return preferred;
    return all;
}

static NSNumber *lara_discover_dsid_from_files(void)
{
    NSArray<NSNumber *> *dbCandidates = lara_discover_dsid_from_accounts_db();
    for (NSNumber *candidate in dbCandidates) {
        if ([candidate longLongValue] > 0) return candidate;
    }
    NSArray<NSNumber *> *prefCandidates = lara_discover_dsid_from_preferences();
    for (NSNumber *candidate in prefCandidates) {
        if ([candidate longLongValue] > 0) return candidate;
    }
    return nil;
}

static void lara_log_process_entitlements(NSString *name)
{
    if (!ds_is_ready()) return;
    uint64_t proc = procbyname(name.UTF8String);
    if (!proc) {
        lara_log(@"proc %@ missing", name);
        return;
    }
    uint32_t pid = ds_kread32(proc + off_proc_p_pid);
    uint64_t rawText = ds_kread64(proc + off_proc_p_textvp);
    uint64_t normText = lara_profile_normalize_ptr(rawText);
    lara_log(@"proc %@ pid=%u p_textvp=0x%llx norm=0x%llx", name, pid, rawText, normText);
    size_t size = 256 * 1024;
    uint8_t *buffer = malloc(size);
    if (!buffer) return;
    memset(buffer, 0, size);
    int result = csops((pid_t)pid, 7, buffer, size);
    if (result == 0) {
        uint32_t magic = ntohl(*(uint32_t *)buffer);
        uint32_t length = ntohl(*(uint32_t *)(buffer + 4));
        if (magic == 0xfade7171 && length > 8 && length <= size) {
            NSData *xml = [NSData dataWithBytes:buffer + 8 length:length - 8];
            id plist = nil;
            @try {
                plist = [NSPropertyListSerialization propertyListWithData:xml options:NSPropertyListImmutable format:NULL error:nil];
            } @catch (__unused NSException *exception) {
                plist = nil;
            }
            if ([plist isKindOfClass:[NSDictionary class]]) {
                NSMutableArray<NSString *> *interesting = [NSMutableArray array];
                for (NSString *key in (NSDictionary *)plist) {
                    NSString *lower = key.lowercaseString;
                    if ([lower containsString:@"itunesstored"] || [lower containsString:@"appstored"] || [lower containsString:@"allaccounts"] || [lower containsString:@"no-sandbox"] || [lower containsString:@"platform-application"] || [lower containsString:@"appleaccount"]) {
                        [interesting addObject:key];
                    }
                }
                lara_log(@"proc %@ entitlements count=%lu match=%@", name, (unsigned long)[(NSDictionary *)plist count], [interesting componentsJoinedByString:@","]);
            } else {
                lara_log(@"proc %@ entitlements parse failed", name);
            }
        } else {
            lara_log(@"proc %@ entitlements blob magic=0x%x length=%u", name, magic, length);
        }
    } else {
        lara_log(@"proc %@ csops failed errno=%d", name, errno);
    }
    free(buffer);
}

static NSError *lara_error(NSInteger code, NSString *message)
{
    return [NSError errorWithDomain:@"LaraAppDowngrade" code:code userInfo:@{NSLocalizedDescriptionKey: message ?: @"App downgrade failed."}];
}

static NSString *lara_form_encode(id value)
{
    NSString *string = [value isKindOfClass:[NSString class]] ? (NSString *)value : [value description];
    if (!string) string = @"";
    NSMutableCharacterSet *allowed = [[NSCharacterSet URLQueryAllowedCharacterSet] mutableCopy];
    [allowed removeCharactersInString:@"&=+?"];
    return [string stringByAddingPercentEncodingWithAllowedCharacters:allowed] ?: @"";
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
    if ([primary[@"CFBundleIconFiles"] isKindOfClass:[NSArray class]]) {
        [names addObjectsFromArray:primary[@"CFBundleIconFiles"]];
    }
    if ([primary[@"CFBundleIconName"] isKindOfClass:[NSString class]]) {
        [names addObject:primary[@"CFBundleIconName"]];
    }
    if ([info[@"CFBundleIconFiles"] isKindOfClass:[NSArray class]]) {
        [names addObjectsFromArray:info[@"CFBundleIconFiles"]];
    }
    if ([info[@"CFBundleIconFile"] isKindOfClass:[NSString class]]) {
        [names addObject:info[@"CFBundleIconFile"]];
    }
    for (NSString *name in [[names reverseObjectEnumerator] allObjects]) {
        if (![name isKindOfClass:[NSString class]] || !name.length) continue;
        NSString *base = [bundlePath stringByAppendingPathComponent:name];
        NSArray<NSString *> *candidates = @[base,
                                           [base stringByAppendingString:@"@2x.png"],
                                           [base stringByAppendingString:@".png"],
                                           [base stringByAppendingString:@"@3x.png"]];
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
    NSArray<NSString *> *roots = @[@"/private/var/containers/Bundle/Application",
                                   @"/var/containers/Bundle/Application"];
    for (NSString *root in roots) {
        NSArray<NSString *> *containers = [fm contentsOfDirectoryAtPath:root error:nil];
        for (NSString *container in containers) {
            NSString *containerPath = [root stringByAppendingPathComponent:container];
            NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:containerPath error:nil];
            for (NSString *item in items) {
                if (![item hasSuffix:@".app"]) continue;
                NSString *appPath = [containerPath stringByAppendingPathComponent:item];
                LaraDowngradeApp *app = lara_app_from_bundle_path(appPath);
                if (app && !apps[app.bundleID]) apps[app.bundleID] = app;
            }
        }
    }
    return apps.allValues;
}

static id lara_capture_request_properties(id object, NSUInteger depth)
{
    if (!object || depth > 2) return nil;
    NSString *className = NSStringFromClass([object class]);
    if ([className containsString:@"URLRequestProperties"]) return object;
    if ([object isKindOfClass:[NSURLRequest class]]) {
        Class propertiesClass = NSClassFromString(@"SSURLRequestProperties");
        if (propertiesClass) {
            id properties = lara_msg1((id)[propertiesClass alloc], @"initWithURLRequest:", object);
            if (properties) return properties;
        }
    }
    id properties = lara_value(object, @"requestProperties");
    if (properties && properties != object && ![properties isKindOfClass:[NSNull class]]) {
        id nested = lara_capture_request_properties(properties, depth + 1);
        if (nested) return nested;
    }
    for (NSString *key in @[@"purchase", @"request", @"item", @"offer"]) {
        id nestedObject = lara_value(object, key);
        if (nestedObject && nestedObject != object) {
            id nested = lara_capture_request_properties(nestedObject, depth + 1);
            if (nested) return nested;
        }
    }
    return nil;
}

static NSDictionary *lara_parse_redownload_parameters(id raw)
{
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    NSDictionary *source = nil;
    if ([raw isKindOfClass:[NSDictionary class]]) {
        source = raw;
    } else if ([raw isKindOfClass:[NSString class]] && [(NSString *)raw length]) {
        NSString *query = (NSString *)raw;
        if ([query hasPrefix:@"?"]) query = [query substringFromIndex:1];
        NSURLComponents *components = [[NSURLComponents alloc] init];
        components.query = query;
        NSMutableDictionary *parsed = [NSMutableDictionary dictionary];
        for (NSURLQueryItem *item in components.queryItems) {
            if (item.name.length && item.value.length) parsed[item.name] = item.value;
        }
        source = parsed;
    }
    if (!source) return result;
    NSArray<NSString *> *allowed = @[@"appExtVrsId", @"pg", @"price", @"pricingParameters", @"productType", @"salableAdamId"];
    for (NSString *key in allowed) {
        id value = source[key];
        if ([value isKindOfClass:[NSString class]] && [(NSString *)value length]) {
            result[key] = value;
        } else if ([value isKindOfClass:[NSNumber class]]) {
            result[key] = [(NSNumber *)value stringValue];
        }
    }
    return result;
}

static NSString *lara_build_buy_parameters(long long adamID, long long externalVersionID, NSDictionary *redownloadParameters, BOOL installed)
{
    NSMutableDictionary *params = [NSMutableDictionary dictionaryWithDictionary:redownloadParameters ?: @{}];
    if (redownloadParameters.count > 0) {
        if (!params[@"productType"]) params[@"productType"] = @"C";
        if (!params[@"price"]) params[@"price"] = @"0";
        if (!params[@"pricingParameters"]) params[@"pricingParameters"] = @"STDRDL";
    } else {
        params[@"productType"] = @"C";
        params[@"price"] = @"0";
        params[@"pricingParameters"] = @"STDQ";
    }
    params[@"salableAdamId"] = [NSString stringWithFormat:@"%lld", adamID];
    params[@"appExtVrsId"] = [NSString stringWithFormat:@"%lld", externalVersionID];
    if (!params[@"clientBuyId"]) params[@"clientBuyId"] = @"1";
    params[@"appstoreplus"] = @"1";
    params[@"installed"] = installed ? @"1" : @"0";
    if ([params[@"pricingParameters"] isEqualToString:@"STDRDL"] && ![params[@"pg"] length]) {
        params[@"pg"] = @"default";
    }
    NSArray<NSString *> *keys = [[params allKeys] sortedArrayUsingSelector:@selector(compare:)];
    NSMutableArray<NSString *> *parts = [NSMutableArray arrayWithCapacity:keys.count];
    for (NSString *key in keys) {
        [parts addObject:[NSString stringWithFormat:@"%@=%@", lara_form_encode(key), lara_form_encode(params[key])]];
    }
    return [parts componentsJoinedByString:@"&"];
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

static BOOL lara_first_bool(id object, NSArray<NSString *> *keys)
{
    for (NSString *key in keys) {
        id value = lara_value(object, key);
        if (value && ![value isKindOfClass:[NSNull class]]) return lara_bool(value);
    }
    return NO;
}

static NSNumber *lara_dsid_from_account(id account)
{
    if (!account) return nil;
    for (NSString *key in @[@"uniqueIdentifier", @"dsid", @"DSID", @"accountIdentifier", @"ams_DSID", @"ams_dsid"]) {
        id value = lara_value(account, key);
        if ([value isKindOfClass:[NSNumber class]] || [value isKindOfClass:[NSString class]]) {
            long long dsid = lara_long_long(value);
            if (dsid > 0) return @(dsid);
        }
    }
    id properties = lara_value(account, @"properties");
    if ([properties isKindOfClass:[NSDictionary class]]) {
        for (NSString *key in @[@"dsid", @"DSID", @"uniqueIdentifier", @"accountIdentifier"]) {
            long long dsid = lara_long_long(properties[key]);
            if (dsid > 0) return @(dsid);
        }
    }
    for (NSString *key in @[@"dsid", @"DSID", @"uniqueIdentifier"]) {
        id value = lara_msg1(account, @"accountPropertyForKey:", key);
        long long dsid = lara_long_long(value);
        if (dsid > 0) return @(dsid);
    }
    return nil;
}

static id lara_select_store_account(id store)
{
    if (!store) return nil;
    lara_perform0(store, @"reloadAccounts");
    id active = lara_msg0(store, @"activeAccount");
    lara_log(@"SSAccountStore activeAccount=%@", active ? NSStringFromClass([active class]) : @"nil");
    if (active) {
        NSNumber *dsid = lara_dsid_from_account(active);
        lara_log(@"SSAccountStore activeAccount dsid=%@", dsid ?: @0);
        if (dsid) return active;
    }
    id accountsObject = lara_msg0(store, @"accounts");
    NSArray *accounts = [accountsObject isKindOfClass:[NSArray class]] ? accountsObject : nil;
    lara_log(@"SSAccountStore accounts count=%lu", (unsigned long)accounts.count);
    id fallback = nil;
    for (id account in accounts) {
        NSNumber *dsid = lara_dsid_from_account(account);
        BOOL activeFlag = lara_first_bool(account, @[@"isActive", @"active"]);
        BOOL authenticatedFlag = lara_first_bool(account, @[@"isAuthenticated", @"authenticated"]);
        NSString *name = lara_string(lara_first_value(account, @[@"accountName", @"username"]));
        lara_log(@"SSAccount candidate class=%@ name=%@ dsid=%@ active=%d auth=%d", NSStringFromClass([account class]), name ?: @"?", dsid ?: @0, activeFlag, authenticatedFlag);
        if (activeFlag && dsid) return account;
        if (!fallback && dsid && authenticatedFlag) fallback = account;
        if (!fallback && dsid) fallback = account;
    }
    if (fallback) return fallback;
    id localAccount = lara_msg0(store, @"localiTunesAccount");
    if (localAccount && lara_dsid_from_account(localAccount)) return localAccount;
    return nil;
}

static id lara_select_ac_account_from_store(id accountStore)
{
    if (!accountStore) return nil;
    lara_log(@"ACAccountStore instance=%@ amsActive=%d amsList=%d icActive=%d", NSStringFromClass([accountStore class]), [accountStore respondsToSelector:NSSelectorFromString(@"ams_activeiTunesAccount")], [accountStore respondsToSelector:NSSelectorFromString(@"ams_iTunesAccounts")], [accountStore respondsToSelector:NSSelectorFromString(@"ic_activeStoreAccount")]);
    id account = lara_msg0(accountStore, @"ams_activeiTunesAccount");
    if (!account) account = lara_msg0(accountStore, @"ic_activeStoreAccount");
    if (!account) account = lara_msg0(accountStore, @"ams_localiTunesAccount");
    if (!account) account = lara_msg0(accountStore, @"ams_activeiCloudAccount");
    if (account) {
        NSNumber *dsid = lara_dsid_from_account(account);
        lara_log(@"ACAccountStore active class=%@ dsid=%@", NSStringFromClass([account class]), dsid ?: @0);
        if (dsid) return account;
    }
    for (NSString *selectorName in @[@"ams_iTunesAccounts", @"ic_allStoreAccounts"]) {
        id list = lara_msg0(accountStore, selectorName);
        if (![list isKindOfClass:[NSArray class]]) {
            lara_log(@"ACAccountStore %@ list unavailable", selectorName);
            continue;
        }
        lara_log(@"ACAccountStore %@ count=%lu", selectorName, (unsigned long)[(NSArray *)list count]);
        for (id candidate in (NSArray *)list) {
            NSNumber *dsid = lara_dsid_from_account(candidate);
            lara_log(@"ACAccount candidate sel=%@ class=%@ dsid=%@", selectorName, NSStringFromClass([candidate class]), dsid ?: @0);
            if (dsid) return candidate;
        }
    }
    for (NSString *typeID in @[@"com.apple.account.iTunesStore", @"com.apple.account.AppleAccount"]) {
        id accountType = lara_msg1(accountStore, @"accountTypeWithAccountTypeIdentifier:", typeID);
        id list = lara_msg1(accountStore, @"accountsWithAccountType:", accountType);
        if (![list isKindOfClass:[NSArray class]]) continue;
        lara_log(@"ACAccountStore type=%@ count=%lu", typeID, (unsigned long)[(NSArray *)list count]);
        for (id candidate in (NSArray *)list) {
            NSNumber *dsid = lara_dsid_from_account(candidate);
            lara_log(@"ACAccount type candidate class=%@ dsid=%@", NSStringFromClass([candidate class]), dsid ?: @0);
            if (dsid) return candidate;
        }
    }
    return nil;
}

static id lara_select_ac_account(void)
{
    lara_load_framework(@"/System/Library/Frameworks/Accounts.framework/Accounts");
    Class accountStoreClass = NSClassFromString(@"ACAccountStore");
    lara_log(@"ACAccountStore class=%@", accountStoreClass ? @"YES" : @"NO");
    if (!accountStoreClass) return nil;
    id accountStore = nil;
    @try {
        accountStore = [[accountStoreClass alloc] init];
    } @catch (NSException *exception) {
        lara_log(@"ACAccountStore init exception: %@", exception.reason ?: @"unknown");
        accountStore = nil;
    }
    if (!accountStore) {
        lara_log(@"ACAccountStore init failed");
    } else {
        id account = lara_select_ac_account_from_store(accountStore);
        if (account) return account;
    }
    Class storeClass = NSClassFromString(@"SSAccountStore");
    id store = lara_msg0((id)storeClass, @"defaultStore");
    id backingStore = lara_msg0(store, @"backingAccountStore");
    if (backingStore) {
        lara_log(@"SSAccountStore backingAccountStore=%@", NSStringFromClass([backingStore class]));
        id account = lara_select_ac_account_from_store(backingStore);
        if (account) return account;
    } else {
        lara_log(@"SSAccountStore backingAccountStore unavailable");
    }
    return nil;
}

static void lara_log_account_files(void)
{
    NSArray<NSString *> *paths = @[@"/var/mobile/Library/Preferences/com.apple.itunesstored.plist",
                                   @"/var/mobile/Library/Preferences/com.apple.AppStore.plist",
                                   @"/var/mobile/Library/Preferences/com.apple.appstored.plist",
                                   @"/var/mobile/Library/Preferences/com.apple.storekitd.plist",
                                   @"/var/mobile/Library/Accounts/Accounts3.sqlite",
                                   @"/var/mobile/Library/Accounts/Accounts3.sqlite-wal"];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *path in paths) {
        BOOL isDirectory = NO;
        if (![fm fileExistsAtPath:path isDirectory:&isDirectory]) {
            lara_log(@"account file missing %@", path);
            continue;
        }
        if (isDirectory) {
            lara_log(@"account dir exists %@", path);
            continue;
        }
        NSDictionary *attributes = [fm attributesOfItemAtPath:path error:nil];
        lara_log(@"account file exists %@ size=%llu", path, [attributes[NSFileSize] unsignedLongLongValue]);
        if ([path hasSuffix:@".plist"]) {
            NSDictionary *plist = [NSDictionary dictionaryWithContentsOfFile:path];
            if ([plist isKindOfClass:[NSDictionary class]]) {
                NSMutableArray<NSString *> *keys = [NSMutableArray array];
                for (NSString *key in plist) {
                    NSString *lower = key.lowercaseString;
                    if ([lower containsString:@"token"] || [lower containsString:@"password"] || [lower containsString:@"secret"]) continue;
                    if ([lower containsString:@"dsid"] || [lower containsString:@"account"] || [lower containsString:@"active"] || [lower containsString:@"store"]) {
                        id value = plist[key];
                        if ([value isKindOfClass:[NSNumber class]] || [value isKindOfClass:[NSString class]]) {
                            [keys addObject:[NSString stringWithFormat:@"%@=%@", key, value]];
                        } else {
                            [keys addObject:key];
                        }
                    }
                }
                lara_log(@"account plist %@ keys=%@", path, [keys componentsJoinedByString:@", "]);
            }
        }
    }
}

static id lara_select_ak_account(void)
{
    lara_load_framework(@"/System/Library/PrivateFrameworks/AuthKit.framework/AuthKit");
    Class managerClass = NSClassFromString(@"AKAccountManager");
    lara_log(@"AKAccountManager class=%@", managerClass ? @"YES" : @"NO");
    id manager = lara_msg0((id)managerClass, @"sharedInstance");
    if (!manager) return nil;
    NSMutableArray *candidates = [NSMutableArray array];
    id preferred = lara_msg0(manager, @"preferredAccountUsingStoreService");
    if (preferred) [candidates addObject:preferred];
    id recent = lara_msg0(manager, @"mostRecentlyUsedAuthKitAccount");
    if (recent && ![candidates containsObject:recent]) [candidates addObject:recent];
    id all = lara_msg0(manager, @"allAuthKitAccounts");
    if ([all isKindOfClass:[NSArray class]]) {
        for (id candidate in (NSArray *)all) {
            if (candidate && ![candidates containsObject:candidate]) [candidates addObject:candidate];
        }
    }
    lara_log(@"AKAccountManager candidates=%lu", (unsigned long)candidates.count);
    for (id candidate in candidates) {
        id dsidValue = lara_msg1(manager, @"DSIDForAccount:", candidate);
        NSNumber *dsid = lara_dsid_from_account(candidate);
        if (!dsid) {
            long long number = lara_long_long(dsidValue);
            if (number > 0) dsid = @(number);
        }
        NSString *altDSID = lara_string(lara_msg1(manager, @"altDSIDForAccount:", candidate));
        lara_log(@"AKAccount candidate class=%@ dsid=%@ altDSID=%@", NSStringFromClass([candidate class]), dsid ?: @0, altDSID ? @"YES" : @"NO");
        if (dsid) {
            @synchronized([LaraAppDowngrade class]) {
                lara_fallback_dsid = dsid;
            }
            return candidate;
        }
    }
    return nil;
}

static id lara_active_store_account(void)
{
    lara_load_store();
    Class storeClass = NSClassFromString(@"SSAccountStore");
    lara_log(@"SSAccountStore class=%@", storeClass ? @"YES" : @"NO");
    id store = lara_msg0((id)storeClass, @"defaultStore");
    lara_log(@"SSAccountStore defaultStore=%@", store ? NSStringFromClass([store class]) : @"nil");
    id account = lara_select_store_account(store);
    if (!account) {
        account = lara_select_ac_account();
        if (account) lara_log(@"using ACAccountStore fallback account");
    }
    if (!account) {
        account = lara_select_ak_account();
        if (account) lara_log(@"using AKAccountManager fallback account");
    }
    if (account) {
        NSNumber *dsid = lara_dsid_from_account(account);
        lara_log(@"resolved store account class=%@ dsid=%@", NSStringFromClass([account class]), dsid ?: @0);
    } else {
        NSNumber *fallback = nil;
        @synchronized([LaraAppDowngrade class]) {
            fallback = lara_fallback_dsid;
        }
        lara_log(@"no store account resolved fallbackDSID=%@", fallback ?: @0);
    }
    return account;
}

static NSNumber *lara_active_dsid(void)
{
    id account = lara_active_store_account();
    NSNumber *dsid = lara_dsid_from_account(account);
    if (dsid) {
        @synchronized([LaraAppDowngrade class]) {
            lara_fallback_dsid = dsid;
        }
        return dsid;
    }
    NSNumber *fallback = nil;
    @synchronized([LaraAppDowngrade class]) {
        fallback = lara_fallback_dsid;
    }
    if (fallback) return fallback;
    NSNumber *discovered = lara_discover_dsid_from_files();
    if (discovered) {
        lara_log(@"using discovered dsid=%@", discovered);
        @synchronized([LaraAppDowngrade class]) {
            lara_fallback_dsid = discovered;
        }
        return discovered;
    }
    return nil;
}

static NSNumber *lara_account_identifier(id activeAccount)
{
    NSNumber *dsid = lara_dsid_from_account(activeAccount);
    if (!dsid) {
        @synchronized([LaraAppDowngrade class]) {
            dsid = lara_fallback_dsid;
        }
    }
    if (!dsid) {
        id value = lara_first_value(activeAccount, @[@"uniqueIdentifier", @"dsid", @"DSID", @"accountIdentifier"]);
        long long number = lara_long_long(value);
        if (number > 0) dsid = @(number);
    }
    return dsid;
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
            NSString *candidateID = lara_string(lara_value(candidate, @"bundleIdentifier"));
            if ([candidateID isEqualToString:bundleID]) return candidate;
        }
    }
    SEL enumerateSelector = NSSelectorFromString(@"enumerateApplicationsOfType:block:");
    if ([workspace respondsToSelector:enumerateSelector]) {
        __block id found = nil;
        void (^block)(id) = ^(id candidate) {
            if (found) return;
            NSString *candidateID = lara_string(lara_value(candidate, @"bundleIdentifier"));
            if ([candidateID isEqualToString:bundleID]) found = candidate;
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

static NSDictionary *lara_entry_from_history_row(id row, long long adamID, NSString *bundleID)
{
    NSDictionary *dict = nil;
    id value = lara_value(row, @"dictionary");
    if ([value isKindOfClass:[NSDictionary class]]) dict = value;
    if (!dict) {
        value = lara_value(row, @"rawDictionary");
        if ([value isKindOfClass:[NSDictionary class]]) dict = value;
    }
    if (!dict && [row isKindOfClass:[NSDictionary class]]) dict = row;
    long long rowID = lara_long_long(lara_value(row, @"storeItemID"));
    if (rowID <= 0 && dict) rowID = lara_long_long(lara_first_value(dict, @[@"storeItemID", @"itemId", @"adamId", @"salableAdamId"]));
    NSString *rowBundleID = lara_string(lara_value(row, @"bundleID"));
    if (!rowBundleID.length && dict) rowBundleID = lara_string(lara_first_value(dict, @[@"bundleID", @"bundleId"]));
    if (rowID > 0 && rowID != adamID) return nil;
    if (rowID <= 0 && bundleID.length && rowBundleID.length && ![rowBundleID isEqualToString:bundleID]) return nil;
    if (rowID <= 0 && !rowBundleID.length && !dict) return nil;
    id rawParameters = lara_value(row, @"cleanedRedownloadParams");
    if (!rawParameters) rawParameters = lara_value(row, @"redownloadParams");
    if (!rawParameters && dict) rawParameters = lara_first_value(dict, @[@"cleanedRedownloadParams", @"redownloadParams"]);
    NSDictionary *parameters = lara_parse_redownload_parameters(rawParameters);
    id owner = lara_value(row, @"purchaserDSID");
    if (!owner && dict) owner = lara_first_value(dict, @[@"purchaserDSID", @"ownerAccountDSID"]);
    long long ownerDSID = lara_long_long(owner);
    id capabilities = lara_value(row, @"requiredCapabilities");
    if (!capabilities && dict) capabilities = lara_first_value(dict, @[@"requiredCapabilities", @"required_capabilities"]);
    if (![capabilities isKindOfClass:[NSArray class]]) capabilities = nil;
    NSMutableDictionary *entry = [NSMutableDictionary dictionary];
    entry[@"adamID"] = @(adamID);
    if (rowBundleID.length) entry[@"bundleID"] = rowBundleID;
    if (parameters.count) entry[@"redownloadParameters"] = parameters;
    if (ownerDSID > 0) entry[@"ownerAccountDSID"] = @(ownerDSID);
    if (capabilities) entry[@"requiredCapabilities"] = capabilities;
    return entry;
}

static NSArray *lara_history_rows(id results)
{
    if ([results isKindOfClass:[NSArray class]]) return results;
    if ([results isKindOfClass:[NSSet class]]) return [(NSSet *)results allObjects];
    if ([results isKindOfClass:[NSDictionary class]]) {
        id nested = lara_first_value(results, @[@"apps", @"items", @"results", @"purchases"]);
        if ([nested isKindOfClass:[NSArray class]]) return nested;
        return @[results];
    }
    if (results) return @[results];
    return @[];
}

static void lara_query_purchased_entry(long long adamID, NSString *bundleID, void (^completion)(NSDictionary *entry, NSError *error))
{
    lara_load_store();
    Class queryClass = NSClassFromString(@"ASDPurchaseHistoryQuery");
    Class historyClass = NSClassFromString(@"ASDPurchaseHistory");
    lara_log(@"purchase history classes query=%@ history=%@", queryClass ? @"YES" : @"NO", historyClass ? @"YES" : @"NO");
    NSNumber *dsid = lara_active_dsid();
    lara_log(@"purchase history query dsid=%@", dsid ?: @0);
    if (!queryClass || !historyClass) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(nil, lara_error(11, @"App Store purchase history is unavailable on this device."));
        });
        return;
    }
    id query = [[queryClass alloc] init];
    if (dsid) {
        @try {
            [query setValue:dsid forKey:@"accountID"];
        } @catch (__unused NSException *exception) {
            lara_log(@"purchase history query set accountID failed: %@", exception.reason ?: @"unknown");
        }
    } else {
        lara_log(@"purchase history query proceeding without accountID");
    }
    id service = lara_msg0((id)historyClass, @"sharedInstance");
    SEL executeSelector = NSSelectorFromString(@"executeQuery:withResultHandler:");
    lara_log(@"purchase history service=%@ execute=%@", service ? NSStringFromClass([service class]) : @"nil", [service respondsToSelector:executeSelector] ? @"YES" : @"NO");
    if (!service || ![service respondsToSelector:executeSelector]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(nil, lara_error(13, @"App Store purchase history service is unavailable."));
        });
        return;
    }
    NSObject *token = [NSObject new];
    __block BOOL finished = NO;
    __block BOOL queryStarted = NO;
    void (^finish)(NSDictionary *, NSError *) = ^(NSDictionary *entry, NSError *error) {
        @synchronized(token) {
            if (finished) return;
            finished = YES;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(entry, error);
        });
    };
    void (^processResults)(id, id) = ^(id results, id errorObject) {
        NSArray *rows = lara_history_rows(results);
        NSError *error = [errorObject isKindOfClass:[NSError class]] ? (NSError *)errorObject : nil;
        lara_log(@"purchase history results rows=%lu error=%@", (unsigned long)rows.count, error.localizedDescription ?: @"none");
        NSDictionary *best = nil;
        for (id row in rows) {
            NSDictionary *entry = lara_entry_from_history_row(row, adamID, bundleID);
            if (!entry) continue;
            if (!best || (!best[@"redownloadParameters"] && entry[@"redownloadParameters"])) {
                best = entry;
            }
            if (best[@"redownloadParameters"]) break;
        }
        if (best) {
            NSDictionary *params = best[@"redownloadParameters"];
            lara_log(@"purchase history matched entry params=%@ owner=%@", params ? [[params allKeys] componentsJoinedByString:@","] : @"none", best[@"ownerAccountDSID"] ?: @0);
            finish(best, nil);
            return;
        }
        finish(nil, error ?: lara_error(14, @"This app is not in the active App Store account's purchase history."));
    };
    void (^startQuery)(void) = ^{
        @synchronized(token) {
            if (finished || queryStarted) return;
            queryStarted = YES;
        }
        void (^resultHandler)(id, id) = ^(id results, id errorObject) {
            processResults(results, errorObject);
        };
        @try {
            ((void (*)(id, SEL, id, id))objc_msgSend)(service, executeSelector, query, resultHandler);
        } @catch (NSException *exception) {
            finish(nil, lara_error(15, exception.reason ?: @"Purchase history query failed."));
        }
    };
    int64_t historyTimeout = dsid ? 30 : 10;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, historyTimeout * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        finish(nil, lara_error(16, @"Timed out reading App Store purchase history."));
    });
    SEL updateSelector = NSSelectorFromString(@"updateForAccountID:withCompletionHandler:");
    if (dsid && [service respondsToSelector:updateSelector]) {
        void (^updateHandler)(id) = ^(id errorObject) {
            dispatch_async(dispatch_get_main_queue(), ^{
                startQuery();
            });
        };
        dispatch_async(dispatch_get_main_queue(), ^{
            @try {
                ((void (*)(id, SEL, id, id))objc_msgSend)(service, updateSelector, dsid, updateHandler);
            } @catch (__unused NSException *exception) {
                startQuery();
            }
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            startQuery();
        });
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            startQuery();
        });
    }
}

static BOOL lara_try_storekit_ui(long long adamID, long long externalVersionID, NSString *bundleID, NSString *buyParameters, NSDictionary *entry, id activeAccount, BOOL installed, void (^completion)(NSError *error))
{
    lara_load_storekit_ui();
    Class offerClass = NSClassFromString(@"SKUIItemOffer");
    Class itemClass = NSClassFromString(@"SKUIItem");
    Class centerClass = NSClassFromString(@"SKUIItemStateCenter");
    Class contextClass = NSClassFromString(@"SKUIClientContext");
    if (!offerClass || !itemClass || !centerClass || !contextClass) {
        lara_log(@"StoreKitUI classes unavailable");
        return NO;
    }
    id offer = nil;
    id item = nil;
    id center = nil;
    id purchases = nil;
    @try {
        offer = lara_msg1((id)[offerClass alloc], @"initWithLookupDictionary:", @{@"buyParams": buyParameters});
        item = lara_msg1((id)[itemClass alloc], @"initWithLookupDictionary:", @{@"id": @(adamID)});
        if (!offer || !item) {
            lara_log(@"StoreKitUI offer/item creation failed");
            return NO;
        }
        lara_set_object(item, @"setItemIdentifier:", @(adamID));
        lara_set_value(item, @"_itemIdentifier", @(adamID));
        lara_set_value(item, @"_itemOffer", offer);
        lara_set_value(item, @"_itemKindString", @"iosSoftware");
        lara_set_value(item, @"_versionIdentifier", @(externalVersionID));
        center = lara_msg0((id)centerClass, @"defaultCenter");
        if (!center) {
            lara_log(@"StoreKitUI state center unavailable");
            return NO;
        }
        purchases = lara_msg1(center, @"_newPurchasesWithItems:", @[item]);
        if (![purchases isKindOfClass:[NSArray class]] || [(NSArray *)purchases count] == 0) {
            lara_log(@"StoreKitUI created no purchases");
            return NO;
        }
        id accountIdentifier = lara_account_identifier(activeAccount);
        NSNumber *ownerDSID = entry[@"ownerAccountDSID"];
        if ([ownerDSID longLongValue] <= 0) ownerDSID = accountIdentifier;
        NSArray *capabilities = entry[@"requiredCapabilities"];
        BOOL usesLocalRedownload = [entry[@"redownloadParameters"] isKindOfClass:[NSDictionary class]] && [(NSDictionary *)entry[@"redownloadParameters"] count] > 0;
        id requestProperties = nil;
        for (id purchase in (NSArray *)purchases) {
            requestProperties = lara_capture_request_properties(purchase, 0);
            if (requestProperties) break;
        }
        for (id purchase in (NSArray *)purchases) {
            lara_set_bool(purchase, @"setCreatesDownloads:", YES);
            lara_set_bool(purchase, @"setCreatesInstallJobs:", YES);
            lara_set_bool(purchase, @"setCreatesJobs:", YES);
            lara_set_bool(purchase, @"setBackgroundPurchase:", YES);
            if (accountIdentifier) lara_set_object(purchase, @"setAccountIdentifier:", accountIdentifier);
            if (usesLocalRedownload) lara_set_bool(purchase, @"setIsRedownload:", YES);
            lara_set_object(purchase, @"setItemID:", @(adamID));
            lara_set_object(purchase, @"setBundleID:", bundleID);
            if ([capabilities isKindOfClass:[NSArray class]]) lara_set_object(purchase, @"setRequiredCapabilities:", capabilities);
            if ([ownerDSID longLongValue] > 0) lara_set_object(purchase, @"setOwnerAccountDSID:", ownerDSID);
            if (requestProperties) lara_set_object(purchase, @"setRequestProperties:", requestProperties);
            lara_set_bool(purchase, @"setUsesLocalRedownloadParametersIfPossible:", usesLocalRedownload);
        }
        SEL performSelector = NSSelectorFromString(@"_performPurchases:hasBundlePurchase:withClientContext:completionBlock:");
        if (![center respondsToSelector:performSelector]) {
            lara_log(@"StoreKitUI _performPurchases unavailable");
            return NO;
        }
        id context = lara_msg0((id)contextClass, @"defaultContext");
        NSObject *token = [NSObject new];
        __block BOOL finished = NO;
        void (^finish)(NSError *) = ^(NSError *error) {
            @synchronized(token) {
                if (finished) return;
                finished = YES;
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(error);
            });
        };
        void (^done)(void) = ^{
            lara_log(@"StoreKitUI purchase completion fired");
            finish(nil);
        };
        lara_retain_object(center);
        lara_retain_object(purchases);
        lara_retain_object(item);
        lara_retain_object(offer);
        lara_log(@"starting StoreKitUI purchase adamID=%lld externalID=%lld bundleID=%@ params=%lu owner=%lld local=%d", adamID, externalVersionID, bundleID, (unsigned long)[(NSArray *)purchases count], [ownerDSID longLongValue], usesLocalRedownload);
        ((void (*)(id, SEL, id, BOOL, id, id))objc_msgSend)(center, performSelector, purchases, NO, context, done);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(30 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            @synchronized(token) {
                if (finished) return;
                finished = YES;
            }
            lara_log(@"StoreKitUI purchase callback timed out; request may still be active");
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(nil);
            });
        });
        return YES;
    } @catch (NSException *exception) {
        lara_log(@"StoreKitUI purchase exception: %@", exception.reason ?: @"unknown");
        return NO;
    }
}

static BOOL lara_try_store_services(long long adamID, long long externalVersionID, NSString *bundleID, NSString *buyParameters, NSDictionary *entry, id activeAccount, BOOL installed, void (^completion)(NSError *error))
{
    lara_load_store();
    Class purchaseClass = NSClassFromString(@"SSPurchase");
    Class requestClass = NSClassFromString(@"SSPurchaseRequest");
    if (!purchaseClass || !requestClass) {
        lara_log(@"StoreServices purchase classes unavailable");
        return NO;
    }
    @try {
        id purchase = [[purchaseClass alloc] init];
        if (!purchase) return NO;
        lara_set_object(purchase, @"setBuyParameters:", buyParameters);
        lara_set_bool(purchase, @"setCreatesDownloads:", YES);
        lara_set_bool(purchase, @"setCreatesInstallJobs:", YES);
        lara_set_bool(purchase, @"setCreatesJobs:", YES);
        lara_set_bool(purchase, @"setBackgroundPurchase:", YES);
        id accountIdentifier = lara_account_identifier(activeAccount);
        NSNumber *ownerDSID = entry[@"ownerAccountDSID"];
        if ([ownerDSID longLongValue] <= 0) ownerDSID = accountIdentifier;
        NSArray *capabilities = entry[@"requiredCapabilities"];
        BOOL usesLocalRedownload = [entry[@"redownloadParameters"] isKindOfClass:[NSDictionary class]] && [(NSDictionary *)entry[@"redownloadParameters"] count] > 0;
        if (usesLocalRedownload) lara_set_bool(purchase, @"setIsRedownload:", YES);
        lara_set_object(purchase, @"setItemID:", @(adamID));
        lara_set_object(purchase, @"setBundleID:", bundleID);
        if ([capabilities isKindOfClass:[NSArray class]]) lara_set_object(purchase, @"setRequiredCapabilities:", capabilities);
        if ([ownerDSID longLongValue] > 0) lara_set_object(purchase, @"setOwnerAccountDSID:", ownerDSID);
        lara_set_bool(purchase, @"setUsesLocalRedownloadParametersIfPossible:", usesLocalRedownload);
        if (accountIdentifier) lara_set_object(purchase, @"setAccountIdentifier:", accountIdentifier);
        id request = lara_msg1((id)[requestClass alloc], @"initWithPurchases:", @[purchase]);
        if (!request) return NO;
        lara_set_bool(request, @"setCreatesDownloads:", YES);
        lara_set_bool(request, @"setCreatesJobs:", YES);
        lara_set_bool(request, @"setShouldValidatePurchases:", NO);
        SEL startSelector = NSSelectorFromString(@"startWithPurchaseResponseBlock:completionBlock:");
        NSObject *token = [NSObject new];
        __block BOOL finished = NO;
        __block BOOL gotResponse = NO;
        void (^finish)(NSError *) = ^(NSError *error) {
            @synchronized(token) {
                if (finished) return;
                finished = YES;
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(error);
            });
        };
        lara_retain_object(request);
        lara_retain_object(purchase);
        if ([request respondsToSelector:startSelector]) {
            void (^responseBlock)(id) = ^(id response) {
                @synchronized(token) {
                    if (gotResponse) return;
                    gotResponse = YES;
                }
                id errorObject = lara_value(response, @"error");
                if (!errorObject && [response isKindOfClass:[NSError class]]) errorObject = response;
                NSError *error = [errorObject isKindOfClass:[NSError class]] ? (NSError *)errorObject : nil;
                if (error) {
                    NSString *description = error.localizedDescription ?: @"";
                    if ([description rangeOfString:@"Download an older version" options:NSCaseInsensitiveSearch].location != NSNotFound) {
                        lara_log(@"StoreServices historical-version offer returned compatibility notice");
                        finish(nil);
                    } else {
                        lara_log(@"StoreServices purchase response error: %@", description);
                        finish(error);
                    }
                } else {
                    lara_log(@"StoreServices purchase response accepted");
                    finish(nil);
                }
            };
            void (^completionBlock)(void) = ^{
                BOOL responded;
                @synchronized(token) {
                    responded = gotResponse;
                }
                if (!responded) {
                    lara_log(@"StoreServices request finished without response");
                    finish(lara_error(21, @"The App Store request finished without a response."));
                }
            };
            lara_log(@"starting StoreServices purchase adamID=%lld externalID=%lld bundleID=%@ local=%d owner=%lld", adamID, externalVersionID, bundleID, usesLocalRedownload, [ownerDSID longLongValue]);
            ((void (*)(id, SEL, id, id))objc_msgSend)(request, startSelector, responseBlock, completionBlock);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(45 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                finish(lara_error(22, @"Timed out waiting for the App Store purchase response."));
            });
            return YES;
        }
        SEL startCompletionSelector = NSSelectorFromString(@"startWithCompletionBlock:");
        if ([request respondsToSelector:startCompletionSelector]) {
            void (^completionBlock)(id) = ^(id response) {
                id errorObject = lara_value(response, @"error");
                if (!errorObject && [response isKindOfClass:[NSError class]]) errorObject = response;
                NSError *error = [errorObject isKindOfClass:[NSError class]] ? (NSError *)errorObject : nil;
                finish(error);
            };
            lara_log(@"starting StoreServices purchase adamID=%lld externalID=%lld bundleID=%@ local=%d owner=%lld", adamID, externalVersionID, bundleID, usesLocalRedownload, [ownerDSID longLongValue]);
            ((void (*)(id, SEL, id))objc_msgSend)(request, startCompletionSelector, completionBlock);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(45 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                finish(lara_error(22, @"Timed out waiting for the App Store purchase response."));
            });
            return YES;
        }
        lara_log(@"StoreServices purchase request has no start selector");
        return NO;
    } @catch (NSException *exception) {
        lara_log(@"StoreServices purchase exception: %@", exception.reason ?: @"unknown");
        return NO;
    }
}

@implementation LaraAppDowngrade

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
            if (adamID > 0) {
                completion(adamID, nil);
            } else {
                completion(0, error ?: lara_error(31, @"Could not find this app on the App Store."));
            }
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
            if (bundleID.length) {
                completion(bundleID, name ?: bundleID, nil);
            } else {
                completion(nil, nil, error ?: lara_error(33, @"Could not find this app on the App Store."));
            }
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
                if (versions2.count > 0) {
                    completion(versions2, nil);
                } else {
                    completion(nil, secondError ?: firstError ?: lara_error(41, @"No version history found for this app."));
                }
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
        static NSString *lastState = nil;
        NSString *state = [NSString stringWithFormat:@"%@|%lld|%d", bundleID, externalID, installed];
        @synchronized([LaraAppDowngrade class]) {
            if (![state isEqualToString:lastState]) {
                lastState = state;
                lara_log(@"install state bundle=%@ version=%@ externalID=%lld installed=%d proxy=%@", bundleID, version ?: @"", externalID, installed, proxy ? @"YES" : @"NO");
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(version ?: @"", externalID, installed);
        });
    });
}

+ (void)downgradeAppWithAdamID:(long long)adamID externalVersionID:(long long)externalVersionID bundleID:(NSString *)bundleID completion:(void (^)(NSError *))completion
{
    if (adamID <= 0 || externalVersionID <= 0 || !bundleID.length) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(lara_error(50, @"Missing App Store or app identifiers."));
        });
        return;
    }
    lara_log(@"starting downgrade request adamID=%lld externalID=%lld bundleID=%@", adamID, externalVersionID, bundleID);
    lara_log_entitlements();
    lara_log_account_files();
    lara_query_purchased_entry(adamID, bundleID, ^(NSDictionary *entry, NSError *historyError) {
        lara_load_store();
        id activeAccount = lara_active_store_account();
        if (!activeAccount) {
            lara_log(@"continuing without resolved store account");
        }
        id proxy = lara_application_proxy(bundleID);
        BOOL installed = lara_proxy_installed(proxy);
        lara_log(@"app proxy=%@ installed=%d", proxy ? NSStringFromClass([proxy class]) : @"nil", installed);
        NSDictionary *redownloadParameters = [entry[@"redownloadParameters"] isKindOfClass:[NSDictionary class]] ? entry[@"redownloadParameters"] : @{};
        if (entry) {
            lara_log(@"purchase history entry found params=%lu owner=%lld", (unsigned long)redownloadParameters.count, [entry[@"ownerAccountDSID"] longLongValue]);
        } else {
            lara_log(@"purchase history entry unavailable (%@); using fallback parameters", historyError.localizedDescription ?: @"unknown");
        }
        NSString *buyParameters = lara_build_buy_parameters(adamID, externalVersionID, redownloadParameters, installed);
        lara_log(@"buy parameters ready length=%lu installed=%d", (unsigned long)buyParameters.length, installed);
        BOOL storeKitStarted = lara_try_storekit_ui(adamID, externalVersionID, bundleID, buyParameters, entry ?: @{}, activeAccount, installed, completion);
        if (storeKitStarted) return;
        BOOL storeServicesStarted = lara_try_store_services(adamID, externalVersionID, bundleID, buyParameters, entry ?: @{}, activeAccount, installed, completion);
        if (storeServicesStarted) return;
        if (!activeAccount) {
            completion(lara_error(51, @"No active App Store account was found and the App Store installation APIs failed. Make sure Settings > Media & Purchases is signed in."));
        } else {
            completion(lara_error(52, @"The App Store installation APIs are unavailable on this iOS version."));
        }
    });
}

@end
