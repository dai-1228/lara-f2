#import "LaraAppleStore.h"
#import "LaraStoreCore.h"
#import <UIKit/UIKit.h>
#import <sys/stat.h>
#include <stdlib.h>

static NSString *LaraSessionDirectory(void)
{
    NSString *base = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    if (!base.length) base = NSTemporaryDirectory();
    return [base stringByAppendingPathComponent:@"LaraAppStore"];
}

static NSString *LaraSessionPath(void)
{
    return [LaraSessionDirectory() stringByAppendingPathComponent:@"session.plist"];
}

static BOOL LaraIsHexString(NSString *value, NSUInteger length)
{
    if (value.length != length) return NO;
    for (NSUInteger i = 0; i < value.length; i++) {
        unichar c = [value characterAtIndex:i];
        BOOL digit = (c >= '0' && c <= '9');
        BOOL upper = (c >= 'A' && c <= 'F');
        BOOL lower = (c >= 'a' && c <= 'f');
        if (!digit && !upper && !lower) return NO;
    }
    return YES;
}

static NSString *LaraGenerateGUID(void)
{
    uint8_t bytes[6];
    arc4random_buf(bytes, sizeof(bytes));
    NSMutableString *out = [NSMutableString stringWithCapacity:12];
    for (int i = 0; i < 6; i++) [out appendFormat:@"%02X", bytes[i]];
    return out;
}

static NSString *LaraGenerateProofIdentifier(void)
{
    uint8_t bytes[8];
    arc4random_buf(bytes, sizeof(bytes));
    NSMutableString *out = [NSMutableString stringWithCapacity:16];
    for (int i = 0; i < 8; i++) [out appendFormat:@"%02x", bytes[i]];
    return out;
}

static NSString *LaraStorefrontIdentifier(NSString *storefront)
{
    if (!storefront.length) return @"";
    NSArray<NSString *> *parts = [storefront componentsSeparatedByCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"-,"]];
    return [parts.firstObject stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
}

static NSString *LaraMergeCookie(NSString *existing, NSArray<NSHTTPCookie *> *received)
{
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSString *> *values = [NSMutableDictionary dictionary];
    for (NSString *part in [existing componentsSeparatedByString:@";"]) {
        NSString *pair = [part stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSRange eq = [pair rangeOfString:@"="];
        if (eq.location == NSNotFound || eq.location == 0) continue;
        NSString *name = [pair substringToIndex:eq.location];
        NSString *value = [pair substringFromIndex:eq.location + 1];
        if (!values[name]) [names addObject:name];
        values[name] = value;
    }
    for (NSHTTPCookie *cookie in received) {
        NSString *name = cookie.name;
        if (!name.length) continue;
        BOOL expired = cookie.value.length == 0 || (cookie.expiresDate && [cookie.expiresDate timeIntervalSinceNow] <= 0);
        if (expired) {
            [values removeObjectForKey:name];
            [names removeObject:name];
        } else {
            if (!values[name]) [names addObject:name];
            values[name] = cookie.value;
        }
    }
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (NSString *name in names) {
        NSString *value = values[name];
        if (value) [parts addObject:[NSString stringWithFormat:@"%@=%@", name, value]];
    }
    return [parts componentsJoinedByString:@"; "];
}

static NSString *LaraDSIDFromCookie(NSString *cookie)
{
    for (NSString *part in [cookie componentsSeparatedByString:@";"]) {
        NSString *pair = [part stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSRange eq = [pair rangeOfString:@"="];
        if (eq.location == NSNotFound) continue;
        NSString *name = [pair substringToIndex:eq.location];
        NSArray<NSString *> *prefixes = @[@"mz_at0-", @"mz_at_ssl-"];
        for (NSString *prefix in prefixes) {
            if ([name hasPrefix:prefix]) {
                NSString *suffix = [name substringFromIndex:prefix.length];
                if (suffix.length && [suffix rangeOfCharacterFromSet:[[NSCharacterSet decimalDigitCharacterSet] invertedSet]].location == NSNotFound) {
                    return suffix;
                }
            }
        }
    }
    return nil;
}

static BOOL LaraSafeURLPath(NSURL *url)
{
    NSString *path = url.path;
    if (!path.length) return NO;
    NSString *lower = path.lowercaseString;
    if ([lower containsString:@"%2f"] || [lower containsString:@"%5c"] || [path containsString:@".."]) return NO;
    return YES;
}

static BOOL LaraIsBuyHost(NSString *host)
{
    host = host.lowercaseString;
    if ([host isEqualToString:@"buy.itunes.apple.com"]) return YES;
    NSString *suffix = @"-buy.itunes.apple.com";
    if (![host hasPrefix:@"p"] || ![host hasSuffix:suffix]) return NO;
    if (host.length <= 1 + suffix.length) return NO;
    NSString *digits = [host substringWithRange:NSMakeRange(1, host.length - 1 - suffix.length)];
    if (!digits.length) return NO;
    for (NSUInteger i = 0; i < digits.length; i++) {
        unichar c = [digits characterAtIndex:i];
        if (c < '0' || c > '9') return NO;
    }
    return YES;
}

static NSSet<NSString *> *LaraAuthNativePaths(void)
{
    static NSSet<NSString *> *paths = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        paths = [NSSet setWithArray:@[@"/auth/v1/native", @"/auth/v1/native/", @"/auth/v1/native/fast", @"/auth/v1/native/fast/"]];
    });
    return paths;
}

static NSURL *LaraNormalizedAuthEndpoint(NSURL *url)
{
    if (!url) return nil;
    if (![[url.scheme lowercaseString] isEqualToString:@"https"] || !url.host.length || url.user || url.password || url.fragment) return nil;
    if (url.port && url.port.integerValue != 443) return nil;
    if (!LaraSafeURLPath(url)) return nil;
    NSString *host = url.host.lowercaseString;
    NSString *path = url.path;
    if ([host isEqualToString:@"auth.itunes.apple.com"]) {
        return [LaraAuthNativePaths() containsObject:path] ? url : nil;
    }
    if (LaraIsBuyHost(host)) {
        if ([path isEqualToString:@"/WebObjects/MZFinance.woa/wa/authenticate"] || [path isEqualToString:@"/WebObjects/MZFinance.woa/wa/authenticate/"]) {
            NSURLComponents *components = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
            components.path = @"/WebObjects/MZFinance.woa/wa/authenticate/";
            return components.URL;
        }
    }
    return nil;
}

static BOOL LaraNeedsStoreProof(NSURL *url, NSString *method)
{
    if (![[method uppercaseString] isEqualToString:@"POST"]) return NO;
    if (!url || ![[url.scheme lowercaseString] isEqualToString:@"https"] || !url.host.length || url.user || url.password || url.fragment) return NO;
    if (url.port && url.port.integerValue != 443) return NO;
    if (!LaraSafeURLPath(url)) return NO;
    NSString *host = url.host.lowercaseString;
    NSString *path = url.path;
    if ([host isEqualToString:@"auth.itunes.apple.com"]) return [LaraAuthNativePaths() containsObject:path];
    if ([host isEqualToString:@"downloaddispatch.itunes.apple.com"]) {
        NSSet *paths = [NSSet setWithArray:@[@"/WebObjects/DownloadDispatch.woa/wa/ent/download", @"/WebObjects/DownloadDispatch.woa/wa/ent/download/",
                                               @"/r/redownload", @"/r/redownload/", @"/up/updateProduct", @"/up/updateProduct/",
                                               @"/up/backgroundUpdateProduct", @"/up/backgroundUpdateProduct/"]];
        return [paths containsObject:path];
    }
    if (LaraIsBuyHost(host)) {
        NSSet *paths = [NSSet setWithArray:@[@"/WebObjects/MZFinance.woa/wa/buyProduct", @"/WebObjects/MZFinance.woa/wa/buyProduct/",
                                               @"/WebObjects/MZBuy.woa/wa/buyProduct", @"/WebObjects/MZBuy.woa/wa/buyProduct/",
                                               @"/WebObjects/MZFinance.woa/wa/volumeStoreDownloadProduct", @"/WebObjects/MZFinance.woa/wa/volumeStoreDownloadProduct/"]];
        return [paths containsObject:path];
    }
    return NO;
}

static NSString *LaraPhoneNumberStorefront(NSString *appleID)
{
    NSMutableString *number = [[appleID stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]] mutableCopy];
    [number replaceOccurrencesOfString:@" " withString:@"" options:0 range:NSMakeRange(0, number.length)];
    [number replaceOccurrencesOfString:@"-" withString:@"" options:0 range:NSMakeRange(0, number.length)];
    BOOL international = NO;
    if ([number hasPrefix:@"+"]) {
        international = YES;
        [number deleteCharactersInRange:NSMakeRange(0, 1)];
    } else if ([number hasPrefix:@"00"]) {
        international = YES;
        [number deleteCharactersInRange:NSMakeRange(0, 2)];
    }
    if (!number.length) return nil;
    for (NSUInteger i = 0; i < number.length; i++) {
        unichar c = [number characterAtIndex:i];
        if (c < '0' || c > '9') return nil;
    }
    NSString *china = @"143465";
    NSString *india = @"143467";
    if (number.length == 13 && [number hasPrefix:@"861"]) return china;
    if (number.length == 12 && [number hasPrefix:@"91"]) {
        [number deleteCharactersInRange:NSMakeRange(0, 2)];
    } else if (international) {
        return nil;
    }
    if (number.length == 11 && [number hasPrefix:@"1"]) return china;
    if (!international && number.length == 11 && [number hasPrefix:@"0"]) {
        [number deleteCharactersInRange:NSMakeRange(0, 1)];
    }
    if (number.length == 10) {
        unichar first = [number characterAtIndex:0];
        if (first >= '6' && first <= '9') return india;
    }
    return nil;
}

static BOOL LaraIsSessionExpiredFailure(NSString *failureType)
{
    return [@[@"1008", @"2034", @"2042"] containsObject:failureType ?: @""];
}

static BOOL LaraNumericCode(NSString *code)
{
    if (!code.length || code.length > 12) return NO;
    NSString *digits = [code hasPrefix:@"-"] ? [code substringFromIndex:1] : code;
    if (!digits.length) return NO;
    for (NSUInteger i = 0; i < digits.length; i++) {
        unichar c = [digits characterAtIndex:i];
        if (c < '0' || c > '9') return NO;
    }
    return YES;
}

static NSError *LaraAppleFailureError(NSDictionary *dict)
{
    NSString *code = LaraPlistString(dict[@"failureType"]) ?: @"";
    NSString *message = LaraPlistString(dict[@"customerMessage"]) ?: @"";
    if ([message isEqualToString:@"Your account is disabled."]) {
        return LaraStoreError(LaraStoreErrorGeneric, @"This Apple Account is disabled. Restore it in Settings first.");
    }
    if ([message isEqualToString:@"Your password has changed."]) {
        return LaraStoreError(LaraStoreErrorReauthRequired, @"Your Apple Account password has changed. Sign in again with the new password.");
    }
    if ([message isEqualToString:@"MZFinance.BadLogin.Configurator_message"]) return nil;
    if (LaraIsSessionExpiredFailure(code)) {
        return LaraStoreError(LaraStoreErrorReauthRequired, @"App Store session expired. Sign in again.");
    }
    if ([code isEqualToString:@"2002"]) {
        return LaraStoreError(LaraStoreErrorReauthRequired, @"Apple Account needs to sign in again.");
    }
    if ([code isEqualToString:@"5002"]) {
        return LaraStoreError(LaraStoreErrorGeneric, @"Apple service is temporarily unavailable. Try again.");
    }
    if ([code isEqualToString:@"5020"]) {
        return LaraStoreError(LaraStoreErrorGeneric, @"Apple ID, password, or verification code is incorrect. Check them and try again.");
    }
    if ([code isEqualToString:@"-5000"]) {
        return LaraStoreError(LaraStoreErrorGeneric, @"Apple ID or password is incorrect.");
    }
    if ([code isEqualToString:@"2040"]) {
        return LaraStoreError(LaraStoreErrorGeneric, @"This app cannot be downloaded from Apple right now.");
    }
    if ([code isEqualToString:@"2059"]) {
        return LaraStoreError(LaraStoreErrorGeneric, @"This app cannot be downloaded right now.");
    }
    if ([code isEqualToString:@"1010"]) {
        return LaraStoreError(LaraStoreErrorGeneric, @"This app is not available in this account's App Store region.");
    }
    if ([code isEqualToString:@"2019"]) {
        return LaraStoreError(LaraStoreErrorGeneric, @"Paid apps must be purchased in the App Store first.");
    }
    if ([code isEqualToString:@"9610"]) {
        return LaraStoreError(LaraStoreErrorNotOwned, @"This account does not own this app. Get it in the App Store once first.");
    }
    if (code.length) {
        if (LaraNumericCode(code)) {
            return LaraStoreError(LaraStoreErrorGeneric, [NSString stringWithFormat:@"Apple could not complete the request (code %@).", code]);
        }
        return LaraStoreError(LaraStoreErrorGeneric, @"Apple could not complete the request.");
    }
    if (message.length && ![message hasPrefix:@"MZ"] && message.length <= 200) {
        return LaraStoreError(LaraStoreErrorGeneric, message);
    }
    return nil;
}

static NSDictionary<NSString *, NSString *> *LaraProofHeaders(LaraStoreSession *session)
{
    NSError *error = nil;
    NSDictionary *payload = [[LaraSAPRuntime shared] storeProofHeadersWithState:[session proofState] error:&error];
    if (!payload) {
        LaraCoreLog(@"device verification header load failed code=%ld", (long)(error ? error.code : 0));
        [session setProofIdentifier:LaraGenerateProofIdentifier()];
        [session setProofFiles:@{}];
        [session save];
        return @{};
    }
    [session applyProofPayload:payload];
    id headers = payload[@"headers"];
    if ([payload[@"provisioned"] boolValue] && [headers isKindOfClass:[NSDictionary class]]) {
        NSString *amd = LaraPlistString(headers[@"X-Apple-AMD"]);
        NSString *mid = LaraPlistString(headers[@"X-Apple-AMD-M"]);
        if (amd.length && mid.length) return @{@"X-Apple-AMD": amd, @"X-Apple-AMD-M": mid};
    }
    return @{};
}

static NSDictionary<NSString *, NSString *> *LaraProvisionProof(LaraStoreSession *session, NSString *challenge, NSError **error)
{
    NSError *runtimeError = nil;
    NSDictionary *payload = [[LaraSAPRuntime shared] provisionStoreProofWithState:[session proofState] challenge:challenge guid:session.guid error:&runtimeError];
    if (!payload) {
        if (error) *error = runtimeError ?: LaraStoreError(LaraStoreErrorGeneric, @"Device verification failed.");
        return nil;
    }
    [session applyProofPayload:payload];
    id headers = payload[@"headers"];
    if (![payload[@"provisioned"] boolValue] || ![headers isKindOfClass:[NSDictionary class]]) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Device verification did not complete.");
        return nil;
    }
    NSString *amd = LaraPlistString(headers[@"X-Apple-AMD"]);
    NSString *mid = LaraPlistString(headers[@"X-Apple-AMD-M"]);
    if (!amd.length || !mid.length) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Device verification returned incomplete data.");
        return nil;
    }
    return @{@"X-Apple-AMD": amd, @"X-Apple-AMD-M": mid};
}

static NSDictionary<NSString *, NSString *> *LaraAuthHeaders(LaraStoreSession *session)
{
    NSMutableDictionary<NSString *, NSString *> *headers = [NSMutableDictionary dictionary];
    headers[@"Content-Type"] = @"application/x-www-form-urlencoded";
    if (session.dsid.length) {
        headers[@"X-Dsid"] = session.dsid;
        headers[@"iCloud-DSID"] = session.dsid;
    }
    NSString *storeFront = session.fullStoreFront.length ? session.fullStoreFront : session.storeFront;
    if (storeFront.length) headers[@"X-Apple-Store-Front"] = storeFront;
    if (session.passwordToken.length) headers[@"X-Token"] = session.passwordToken;
    return headers;
}

static LaraHTTPResponse *LaraStoreRequest(LaraStoreSession *session, NSURL *endpoint, NSString *method, NSDictionary<NSString *, NSString *> *baseHeaders, NSData *body, BOOL authRedirect, BOOL useSessionCookie, NSString **outCookie, NSError **error)
{
    NSString *cookie = useSessionCookie ? (session.cookie ?: @"") : @"";
    NSURL *currentURL = endpoint;
    NSString *currentMethod = method.length ? method : @"POST";
    NSData *currentBody = body;
    NSMutableDictionary<NSString *, NSString *> *currentBase = [NSMutableDictionary dictionaryWithDictionary:baseHeaders ?: @{}];
    NSArray<NSString *> *stripKeys = @[@"Cookie", @"cookie", @"X-Apple-AMD", @"x-apple-amd", @"X-Apple-AMD-M", @"x-apple-amd-m"];
    for (NSString *key in stripKeys) [currentBase removeObjectForKey:key];
    NSString *initialHost = endpoint.host.lowercaseString;
    NSCharacterSet *ws = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    NSDictionary<NSString *, NSString *> *bufferedProof = nil;
    for (int proofAttempt = 0; proofAttempt < 3; proofAttempt++) {
        BOOL retryProof = NO;
        for (int hop = 0; hop < 5; hop++) {
            NSMutableDictionary<NSString *, NSString *> *headers = [NSMutableDictionary dictionaryWithDictionary:currentBase];
            if (cookie.length) headers[@"Cookie"] = cookie;
            if (LaraNeedsStoreProof(currentURL, currentMethod)) {
                if (bufferedProof) {
                    for (NSString *key in bufferedProof) headers[key] = bufferedProof[key];
                    bufferedProof = nil;
                } else {
                    NSDictionary<NSString *, NSString *> *proof = LaraProofHeaders(session);
                    for (NSString *key in proof) headers[key] = proof[key];
                }
            }
            NSError *requestError = nil;
            LaraHTTPResponse *response = [[LaraHTTPClient shared] requestURL:currentURL method:currentMethod headers:headers body:currentBody allowRedirects:NO timeout:60.0 error:&requestError];
            if (!response) {
                if (error) *error = requestError;
                return nil;
            }
            if (response.cookies.count) cookie = LaraMergeCookie(cookie, response.cookies);
            NSInteger status = response.response.statusCode;
            if ([@[@301, @302, @303, @307, @308] containsObject:@(status)]) {
                NSString *location = [response.response valueForHTTPHeaderField:@"Location"];
                NSURL *next = location.length ? [NSURL URLWithString:location relativeToURL:currentURL].absoluteURL : nil;
                if (authRedirect) {
                    next = LaraNormalizedAuthEndpoint(next);
                    if (!next) {
                        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Apple returned an invalid sign-in address.");
                        return nil;
                    }
                } else {
                    if (!next || !next.host.length || ![[next.scheme lowercaseString] isEqualToString:@"https"] || next.user || next.password || (next.port && next.port.integerValue != 443)) {
                        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Apple returned an invalid redirect.");
                        return nil;
                    }
                    NSString *nextHost = next.host.lowercaseString;
                    BOOL hostAllowed = [nextHost isEqualToString:initialHost] || [nextHost hasSuffix:@".itunes.apple.com"] || [nextHost isEqualToString:@"itunes.apple.com"];
                    if (!hostAllowed) {
                        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Apple returned an invalid redirect.");
                        return nil;
                    }
                }
                if (status == 303 && ![currentMethod isEqualToString:@"GET"] && ![currentMethod isEqualToString:@"HEAD"]) {
                    currentMethod = @"GET";
                    currentBody = nil;
                    [currentBase removeObjectForKey:@"Content-Type"];
                    [currentBase removeObjectForKey:@"content-type"];
                }
                currentURL = next;
                continue;
            }
            NSString *action = [[response.response valueForHTTPHeaderField:@"X-Apple-AMD-Action"] ?: @"" stringByTrimmingCharactersInSet:ws].uppercaseString;
            if (!action.length && response.data.length) {
                NSDictionary *dict = LaraPlistDictionary(response.data);
                NSString *message = LaraPlistString(dict[@"customerMessage"]) ?: @"";
                if ([message hasPrefix:@"AMD-Action"]) {
                    NSArray<NSString *> *components = [message componentsSeparatedByString:@":"];
                    action = [[components.lastObject ?: @"" stringByTrimmingCharactersInSet:ws] uppercaseString];
                }
            }
            if ([action isEqualToString:@"SP"]) {
                NSString *challenge = [[response.response valueForHTTPHeaderField:@"X-Apple-AMD-Data"] ?: @"" stringByTrimmingCharactersInSet:ws];
                NSData *decoded = [[NSData alloc] initWithBase64EncodedString:challenge options:0];
                BOOL valid = challenge.length > 0 && challenge.length <= 16384 && challenge.length % 4 == 0 && decoded.length > 0 && [[decoded base64EncodedStringWithOptions:0] isEqualToString:challenge];
                if (!valid) {
                    if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Device verification failed.");
                    return nil;
                }
                NSError *provisionError = nil;
                NSDictionary *provisioned = LaraProvisionProof(session, challenge, &provisionError);
                if (!provisioned) {
                    if (error) *error = provisionError ?: LaraStoreError(LaraStoreErrorGeneric, @"Device verification failed.");
                    return nil;
                }
                bufferedProof = provisioned;
                retryProof = YES;
                break;
            }
            if ([action isEqualToString:@"RP"]) {
                [session setProofIdentifier:LaraGenerateProofIdentifier()];
                [session setProofFiles:@{}];
                [session save];
                bufferedProof = nil;
                retryProof = YES;
                break;
            }
            if (outCookie) *outCookie = cookie;
            return response;
        }
        if (!retryProof) {
            if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Too many redirects from Apple.");
            return nil;
        }
    }
    if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Device verification did not complete. Try again.");
    return nil;
}

static NSURL *LaraAuthenticateEndpoint(LaraStoreSession *session, NSError **error)
{
    NSString *encodedGUID = [session.guid stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLQueryAllowedCharacterSet]] ?: session.guid;
    NSURL *bagURL = [NSURL URLWithString:[NSString stringWithFormat:@"https://init.itunes.apple.com/bag.xml?guid=%@", encodedGUID]];
    NSError *requestError = nil;
    LaraHTTPResponse *response = [[LaraHTTPClient shared] requestURL:bagURL method:@"GET" headers:@{@"Accept": @"application/xml"} body:nil allowRedirects:YES timeout:30.0 error:&requestError];
    if (!response) {
        if (error) *error = requestError ?: LaraStoreError(LaraStoreErrorNetwork, @"Could not reach Apple sign-in.");
        return nil;
    }
    if (response.response.statusCode != 200) {
        if (error) *error = LaraStoreError(LaraStoreErrorHTTP, [NSString stringWithFormat:@"Apple sign-in configuration failed (HTTP %ld).", (long)response.response.statusCode]);
        return nil;
    }
    NSDictionary *dict = LaraPlistDictionary(response.data);
    if (![dict isKindOfClass:[NSDictionary class]]) {
        if (error) *error = LaraStoreError(LaraStoreErrorPlist, @"Apple returned invalid sign-in configuration.");
        return nil;
    }
    NSDictionary *bag = [dict[@"urlBag"] isKindOfClass:[NSDictionary class]] ? dict[@"urlBag"] : dict;
    NSString *address = LaraPlistString(bag[@"authenticateAccount"]);
    NSURL *url = address.length ? [NSURL URLWithString:address] : nil;
    NSURL *normalized = LaraNormalizedAuthEndpoint(url);
    if (!normalized) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Apple sign-in configuration did not include a valid address.");
        return nil;
    }
    return normalized;
}

static NSDictionary<NSString *, id> *LaraPurchaseMetadata(NSDictionary<NSString *, id> *source, LaraStoreSession *session, NSString *appID, id purchaseDate)
{
    NSMutableDictionary<NSString *, id> *metadata = [NSMutableDictionary dictionaryWithDictionary:source ?: @{}];
    NSArray<NSString *> *parts = session.displayName.length && ![session.displayName isEqualToString:session.appleID]
        ? [session.displayName componentsSeparatedByString:@" "] : @[];
    unsigned long long dsidValue = strtoull(session.dsid.UTF8String ?: "", NULL, 10);
    NSNumber *dsidNumber = [NSNumber numberWithUnsignedLongLong:dsidValue];
    NSMutableDictionary<NSString *, id> *info = [NSMutableDictionary dictionary];
    info[@"AppleID"] = session.appleID ?: @"";
    info[@"UserName"] = session.appleID ?: @"";
    info[@"DSPersonID"] = dsidNumber;
    info[@"DownloaderID"] = dsidNumber;
    info[@"PurchaserID"] = dsidNumber;
    info[@"FamilyID"] = @0;
    if (parts.count) {
        info[@"FirstName"] = parts.firstObject;
        if (parts.count > 1) info[@"LastName"] = [parts[1] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    }
    NSString *storeFront = session.fullStoreFront.length ? session.fullStoreFront : session.storeFront;
    if (storeFront.length) info[@"AccountStoreFront"] = storeFront;
    NSString *dateString = nil;
    if ([purchaseDate isKindOfClass:[NSDate class]]) {
        static NSISO8601DateFormatter *formatter = nil;
        static dispatch_once_t onceToken;
        dispatch_once(&onceToken, ^{
            formatter = [[NSISO8601DateFormatter alloc] init];
        });
        dateString = [formatter stringFromDate:(NSDate *)purchaseDate];
    } else if ([purchaseDate isKindOfClass:[NSString class]]) {
        dateString = (NSString *)purchaseDate;
    }
    if (!dateString.length) {
        static NSISO8601DateFormatter *formatter = nil;
        static dispatch_once_t onceToken;
        dispatch_once(&onceToken, ^{
            formatter = [[NSISO8601DateFormatter alloc] init];
        });
        dateString = [formatter stringFromDate:[NSDate date]];
    }
    metadata[@"com.apple.iTunesStore.downloadInfo"] = @{@"accountInfo": info, @"purchaseDate": dateString};
    metadata[@"appleId"] = session.appleID ?: @"";
    metadata[@"apple-id"] = session.appleID ?: @"";
    metadata[@"userName"] = session.appleID ?: @"";
    if (dsidValue > 0) {
        metadata[@"DSPersonID"] = dsidNumber;
        metadata[@"downloader-id"] = dsidNumber;
        metadata[@"purchaser-id"] = dsidNumber;
    }
    id currentItem = metadata[@"itemId"];
    if ([currentItem isKindOfClass:[NSString class]] && [(NSString *)currentItem length]) {
        unsigned long long itemValue = strtoull(((NSString *)currentItem).UTF8String, NULL, 10);
        if (itemValue > 0) metadata[@"itemId"] = [NSNumber numberWithUnsignedLongLong:itemValue];
    } else if (!currentItem && appID.length) {
        unsigned long long itemValue = strtoull(appID.UTF8String, NULL, 10);
        if (itemValue > 0) metadata[@"itemId"] = [NSNumber numberWithUnsignedLongLong:itemValue];
    }
    if (!metadata[@"purchaseDate"]) metadata[@"purchaseDate"] = [NSDate date];
    return metadata;
}

static BOOL LaraPurchaseStorefrontCorrection(NSDictionary *dict, NSString *currentFull, NSString *currentShort, NSString **outStoreFront, NSString **outFullStoreFront)
{
    if (![LaraPlistString(dict[@"failureType"]) isEqualToString:@"-128"]) return NO;
    NSDictionary *metrics = [dict[@"metrics"] isKindOfClass:[NSDictionary class]] ? dict[@"metrics"] : nil;
    if (![LaraPlistString(metrics[@"dialogId"]) isEqualToString:@"MZCommerce.CountryMismatch"]) return NO;
    NSDictionary *dialog = [dict[@"dialog"] isKindOfClass:[NSDictionary class]] ? dict[@"dialog"] : nil;
    NSDictionary *action = [dialog[@"okButtonAction"] isKindOfClass:[NSDictionary class]] ? dialog[@"okButtonAction"] : nil;
    if (![LaraPlistString(action[@"kind"]) isEqualToString:@"Goto"]) return NO;
    NSURL *url = [NSURL URLWithString:LaraPlistString(action[@"url"]) ?: @""];
    if (!url || ![[url.scheme lowercaseString] isEqualToString:@"https"] || ![[url.host lowercaseString] isEqualToString:@"itunes.apple.com"]) return NO;
    if ((url.port && url.port.integerValue != 443) || url.user || url.password || url.fragment) return NO;
    if (![url.path isEqualToString:@"/WebObjects/MZStore.woa/wa/resetAndRedirect"]) return NO;
    NSURLComponents *components = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    NSArray<NSURLQueryItem *> *dsfItems = [components.queryItems filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSURLQueryItem *item, NSDictionary *bindings) {
        return [item.name isEqualToString:@"dsf"];
    }]];
    if (dsfItems.count != 1 || !dsfItems.firstObject.value.length) return NO;
    NSString *identifier = dsfItems.firstObject.value;
    for (NSUInteger i = 0; i < identifier.length; i++) {
        unichar c = [identifier characterAtIndex:i];
        if (c < '0' || c > '9') return NO;
    }
    unsigned long long number = strtoull(identifier.UTF8String, NULL, 10);
    if (number == 0) return NO;
    NSString *trimmedFull = [currentFull ?: @"" stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *trimmedShort = [currentShort ?: @"" stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *current = trimmedFull.length ? trimmedFull : trimmedShort;
    NSString *previous = LaraStorefrontIdentifier(current);
    if ([identifier isEqualToString:previous]) return NO;
    NSString *suffix = [current hasPrefix:previous] ? [current substringFromIndex:previous.length] : @"";
    if (outStoreFront) *outStoreFront = identifier;
    if (outFullStoreFront) *outFullStoreFront = [identifier stringByAppendingString:suffix];
    return YES;
}

static BOOL LaraIsPurchaseTermsAction(NSDictionary *dict)
{
    if ([LaraPlistString(dict[@"failureType"]) isEqualToString:@"3038"]) return YES;
    if (![LaraPlistString(dict[@"jingleDocType"]) isEqualToString:@"buyProductFailure"]) return NO;
    NSDictionary *action = [dict[@"action"] isKindOfClass:[NSDictionary class]] ? dict[@"action"] : nil;
    if (![LaraPlistString(action[@"kind"]) isEqualToString:@"Goto"]) return NO;
    NSURL *url = [NSURL URLWithString:LaraPlistString(action[@"url"]) ?: @""];
    if (!url || !LaraIsBuyHost(url.host) || (url.port && url.port.integerValue != 443) || url.user || url.password || url.fragment) return NO;
    return [url.path isEqualToString:@"/WebObjects/MZFinance.woa/wa/com.apple.jingle.app.finance.DirectAction/termsPage"];
}

static BOOL LaraIsPurchaseSetupAction(NSDictionary *dict)
{
    NSString *code = LaraPlistString(dict[@"failureType"]) ?: @"";
    if ([@[@"5111", @"2022", @"3002", @"5062", @"5304"] containsObject:code]) return YES;
    NSDictionary *metrics = [dict[@"metrics"] isKindOfClass:[NSDictionary class]] ? dict[@"metrics"] : nil;
    NSString *dialogID = [LaraPlistString(metrics[@"dialogId"]) lowercaseString] ?: @"";
    if (dialogID.length && ![dialogID isEqualToString:@"mzcommerce.countrymismatch"]) {
        for (NSString *keyword in @[@"terms", @"billing", @"payment", @"accountreview", @"firsttime", @"review"]) {
            if ([dialogID containsString:keyword]) return YES;
        }
    }
    if (![LaraPlistString(dict[@"jingleDocType"]) isEqualToString:@"buyProductFailure"]) return NO;
    NSDictionary *dialog = [dict[@"dialog"] isKindOfClass:[NSDictionary class]] ? dict[@"dialog"] : nil;
    NSArray *actions = @[dict[@"action"] ?: [NSNull null], dialog[@"okButtonAction"] ?: [NSNull null]];
    for (id candidate in actions) {
        if (![candidate isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *action = candidate;
        if (![LaraPlistString(action[@"kind"]) isEqualToString:@"Goto"]) continue;
        NSURL *url = [NSURL URLWithString:LaraPlistString(action[@"url"]) ?: @""];
        if (!url || ![[url.scheme lowercaseString] isEqualToString:@"https"]) continue;
        NSString *host = url.host.lowercaseString;
        if (!host.length) continue;
        BOOL appleHost = LaraIsBuyHost(host) || [host isEqualToString:@"itunes.apple.com"] || [host isEqualToString:@"apps.apple.com"] || [host isEqualToString:@"finance-app.itunes.apple.com"];
        if (!appleHost) continue;
        if ([url.path isEqualToString:@"/WebObjects/MZStore.woa/wa/resetAndRedirect"]) continue;
        return YES;
    }
    return NO;
}

static BOOL LaraAcquireFreeLicense(LaraStoreSession *session, long long adamID, BOOL arcade, BOOL storefrontRecovered, NSError **error)
{
    NSString *appID = [NSString stringWithFormat:@"%lld", adamID];
    NSDictionary *payload = @{
        @"appExtVrsId": @"0",
        @"buyWithoutAuthorization": @"true",
        @"guid": session.guid ?: @"",
        @"hasAskedToFulfillPreorder": @"true",
        @"hasDoneAgeCheck": @"true",
        @"needDiv": @"0",
        @"origPage": [NSString stringWithFormat:@"Software-%@", appID],
        @"origPageLocation": @"Buy",
        @"price": @"0",
        @"pricingParameters": arcade ? @"GAME" : @"STDQ",
        @"productType": @"C",
        @"salableAdamId": appID
    };
    NSData *body = LaraEncodePlist(payload);
    if (!body.length) {
        if (error) *error = LaraStoreError(LaraStoreErrorPlist, @"Could not build the license request.");
        return NO;
    }
    NSMutableDictionary<NSString *, NSString *> *headers = [NSMutableDictionary dictionaryWithDictionary:LaraAuthHeaders(session)];
    headers[@"Content-Type"] = @"application/x-apple-plist";
    NSURL *endpoint = [NSURL URLWithString:@"https://buy.itunes.apple.com/WebObjects/MZFinance.woa/wa/buyProduct"];
    NSString *cookie = nil;
    NSError *requestError = nil;
    LaraHTTPResponse *response = LaraStoreRequest(session, endpoint, @"POST", headers, body, NO, YES, &cookie, &requestError);
    if (!response) {
        if (error) *error = requestError;
        return NO;
    }
    if (cookie.length && ![cookie isEqualToString:session.cookie]) {
        session.cookie = cookie;
        [session save];
    }
    if (response.response.statusCode != 200) {
        if (error) *error = LaraStoreError(LaraStoreErrorHTTP, [NSString stringWithFormat:@"App Store license request failed (HTTP %ld).", (long)response.response.statusCode]);
        return NO;
    }
    NSDictionary *dict = LaraPlistDictionary(response.data);
    if (![dict isKindOfClass:[NSDictionary class]]) {
        if (error) *error = LaraStoreError(LaraStoreErrorPlist, @"App Store returned an invalid license response.");
        return NO;
    }
    NSString *newStoreFront = nil;
    NSString *newFullStoreFront = nil;
    if (!storefrontRecovered && LaraPurchaseStorefrontCorrection(dict, session.fullStoreFront, session.storeFront, &newStoreFront, &newFullStoreFront)) {
        session.storeFront = newStoreFront;
        session.fullStoreFront = newFullStoreFront;
        [session save];
        return LaraAcquireFreeLicense(session, adamID, arcade, YES, error);
    }
    if (LaraIsPurchaseTermsAction(dict)) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Accept the latest App Store terms in the App Store first.");
        return NO;
    }
    if (LaraIsPurchaseSetupAction(dict)) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Complete Apple Account setup in the App Store first, then try again.");
        return NO;
    }
    NSString *failure = LaraPlistString(dict[@"failureType"]) ?: @"";
    NSString *message = LaraPlistString(dict[@"customerMessage"]) ?: @"";
    if ([message isEqualToString:@"Your password has changed."] || [failure isEqualToString:@"2002"]) {
        if (error) *error = LaraStoreError(LaraStoreErrorReauthRequired, @"Apple Account needs to sign in again.");
        return NO;
    }
    if ([failure isEqualToString:@"5002"]) return YES;
    if ([message isEqualToString:@"Subscription Required"]) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"This app requires an Apple Arcade subscription.");
        return NO;
    }
    if ([failure isEqualToString:@"2059"] && !arcade) {
        return LaraAcquireFreeLicense(session, adamID, YES, storefrontRecovered, error);
    }
    if (LaraIsSessionExpiredFailure(failure) || [message isEqualToString:@"MZFinance.BadLogin.Configurator_message"]) {
        if (error) *error = LaraStoreError(LaraStoreErrorVerificationRequired, @"Apple requires account verification. Sign in again with your verification code.");
        return NO;
    }
    NSError *failureError = LaraAppleFailureError(dict);
    if (failureError) {
        if (error) *error = failureError;
        return NO;
    }
    NSString *docType = LaraPlistString(dict[@"jingleDocType"]) ?: @"";
    NSInteger status = [dict[@"status"] isKindOfClass:[NSNumber class]] ? [dict[@"status"] integerValue] : -1;
    if ([docType isEqualToString:@"purchaseSuccess"] && status == 0) return YES;
    if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Could not get a free license for this app. Get it in the App Store once first.");
    return NO;
}

static NSDictionary *LaraFetchSongRaw(LaraStoreSession *session, long long adamID, long long externalVersionID, BOOL fallback, NSString **outFailure, NSError **error)
{
    NSMutableDictionary<NSString *, id> *payload = [NSMutableDictionary dictionary];
    payload[@"guid"] = session.guid ?: @"";
    payload[@"salableAdamId"] = @(adamID);
    payload[@"serialNumber"] = @"0";
    if (fallback) {
        payload[@"appExtVrsId"] = [NSString stringWithFormat:@"%lld", externalVersionID];
    } else {
        payload[@"externalVersionId"] = [NSString stringWithFormat:@"%lld", externalVersionID];
        NSError *kbsyncError = nil;
        NSString *kbsync = [[LaraSAPRuntime shared] kbsyncForGUID:session.guid dsid:session.dsid error:&kbsyncError];
        if (!kbsync.length) {
            if (error) *error = kbsyncError ?: LaraStoreError(LaraStoreErrorGeneric, @"Could not generate the download token.");
            return nil;
        }
        payload[@"kbsync"] = kbsync;
    }
    NSData *body = LaraEncodePlist(payload);
    if (!body.length) {
        if (error) *error = LaraStoreError(LaraStoreErrorPlist, @"Could not build the download request.");
        return nil;
    }
    NSString *base = fallback
        ? @"https://downloaddispatch.itunes.apple.com/up/backgroundUpdateProduct"
        : @"https://downloaddispatch.itunes.apple.com/WebObjects/DownloadDispatch.woa/wa/ent/download";
    NSURL *endpoint = [NSURL URLWithString:[NSString stringWithFormat:@"%@?guid=%@", base, session.guid ?: @""]];
    NSDictionary<NSString *, NSString *> *headers = LaraAuthHeaders(session);
    NSString *cookie = nil;
    NSError *requestError = nil;
    LaraHTTPResponse *response = LaraStoreRequest(session, endpoint, @"POST", headers, body, NO, YES, &cookie, &requestError);
    if (!response) {
        if (error) *error = requestError;
        return nil;
    }
    if (cookie.length && ![cookie isEqualToString:session.cookie]) {
        session.cookie = cookie;
        [session save];
    }
    if (response.response.statusCode != 200) {
        if (error) *error = LaraStoreError(LaraStoreErrorHTTP, [NSString stringWithFormat:@"App Store download request failed (HTTP %ld).", (long)response.response.statusCode]);
        return nil;
    }
    NSDictionary *dict = LaraPlistDictionary(response.data);
    if (![dict isKindOfClass:[NSDictionary class]]) {
        if (error) *error = LaraStoreError(LaraStoreErrorPlist, @"App Store returned an invalid download response.");
        return nil;
    }
    if (outFailure) *outFailure = LaraPlistString(dict[@"failureType"]) ?: @"";
    return dict;
}

static BOOL LaraStoreRequestAuthenticate(LaraStoreSession *session, NSString *appleID, NSString *password, NSString *code, void (^progress)(NSString *message), NSError **error);

static NSDictionary *LaraTicketForVersion(LaraStoreSession *session, long long adamID, long long externalVersionID, NSString *bundleID, void (^progress)(NSString *message), NSError **error)
{
    NSDictionary *song = nil;
    BOOL purchased = NO;
    BOOL refreshed = NO;
    BOOL triedFallback = NO;
    NSInteger postRetries = 3;
    for (int attempt = 0; attempt < 14 && !song; attempt++) {
        NSString *failure = @"";
        NSError *requestError = nil;
        NSDictionary *dict = LaraFetchSongRaw(session, adamID, externalVersionID, triedFallback, &failure, &requestError);
        if (!dict) {
            if (error) *error = requestError;
            return nil;
        }
        NSArray *songList = [dict[@"songList"] isKindOfClass:[NSArray class]] ? dict[@"songList"] : nil;
        if (songList.count && [songList.firstObject isKindOfClass:[NSDictionary class]]) {
            song = songList.firstObject;
            break;
        }
        if (failure.length) {
            LaraCoreLog(@"download response failure=%@", LaraNumericCode(failure) ? failure : @"unknown");
        }
        if ([failure isEqualToString:@"9610"]) {
            if (!purchased) {
                if (progress) progress(@"Getting app license...");
                NSError *licenseError = nil;
                if (!LaraAcquireFreeLicense(session, adamID, NO, NO, &licenseError)) {
                    if (error) *error = licenseError;
                    return nil;
                }
                purchased = YES;
                continue;
            }
            if (postRetries > 0) {
                double delays[3] = {0.8, 1.5, 2.5};
                NSInteger index = MAX(0, MIN(2, 3 - postRetries));
                usleep((useconds_t)(delays[index] * 1000000.0));
                postRetries -= 1;
                continue;
            }
            if (error) *error = LaraStoreError(LaraStoreErrorNotOwned, @"This account does not own this app. Get it in the App Store once first.");
            return nil;
        }
        if (LaraIsSessionExpiredFailure(failure) || [failure isEqualToString:@"2002"]) {
            if (!refreshed && session.appleID.length && session.password.length) {
                if (progress) progress(@"Refreshing App Store session...");
                NSError *authError = nil;
                if (!LaraStoreRequestAuthenticate(session, session.appleID, session.password, @"", progress, &authError)) {
                    if (authError.code == LaraStoreErrorVerificationRequired) {
                        if (error) *error = LaraStoreError(LaraStoreErrorVerificationRequired, @"App Store session expired. Enter the verification code Apple sent to your devices and sign in again.");
                    } else if (error) {
                        *error = authError;
                    }
                    return nil;
                }
                refreshed = YES;
                continue;
            }
            if (error) *error = LaraStoreError(LaraStoreErrorReauthRequired, @"App Store session expired. Sign in again.");
            return nil;
        }
        if (failure.length) {
            NSError *failureError = LaraAppleFailureError(dict);
            if (error) *error = failureError ?: LaraStoreError(LaraStoreErrorGeneric, @"Apple could not complete the download request.");
            return nil;
        }
        if (!triedFallback) {
            triedFallback = YES;
            continue;
        }
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Apple did not return a download for this version.");
        return nil;
    }
    if (!song) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Apple did not return a download for this version.");
        return nil;
    }
    NSString *urlString = LaraPlistString(song[@"URL"]) ?: @"";
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url || ![[url.scheme lowercaseString] isEqualToString:@"https"]) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Apple returned an invalid download address.");
        return nil;
    }
    NSDictionary *metadata = [song[@"metadata"] isKindOfClass:[NSDictionary class]] ? song[@"metadata"] : nil;
    if (!metadata) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Apple did not return package metadata.");
        return nil;
    }
    NSString *metadataVersion = LaraPlistString(metadata[@"softwareVersionExternalIdentifier"]) ?: @"";
    if (externalVersionID > 0 && metadataVersion.length && metadataVersion.longLongValue != externalVersionID) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Apple returned a different version than requested. Try another version ID.");
        return nil;
    }
    NSString *metadataBundleID = LaraPlistString(metadata[@"softwareVersionBundleId"]) ?: @"";
    if (bundleID.length && metadataBundleID.length && ![metadataBundleID isEqualToString:bundleID]) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Apple returned a different app than requested.");
        return nil;
    }
    NSArray *sinfRecords = [song[@"sinfs"] isKindOfClass:[NSArray class]] ? song[@"sinfs"] : nil;
    NSMutableArray<NSData *> *sinfs = [NSMutableArray array];
    for (id record in sinfRecords) {
        if (![record isKindOfClass:[NSDictionary class]]) continue;
        NSData *sinf = LaraPlistData(record[@"sinf"]);
        if (!sinf) {
            if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Apple returned an incomplete download license.");
            return nil;
        }
        [sinfs addObject:sinf];
    }
    if (!sinfs.count) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Apple did not return a download license.");
        return nil;
    }
    NSDictionary *finalMetadata = LaraPurchaseMetadata(metadata, session, [NSString stringWithFormat:@"%lld", adamID], song[@"purchaseDate"]);
    NSData *metadataData = LaraEncodePlist(finalMetadata);
    if (!metadataData.length) {
        if (error) *error = LaraStoreError(LaraStoreErrorPlist, @"Could not encode package metadata.");
        return nil;
    }
    NSString *itemName = LaraPlistString(finalMetadata[@"itemName"]) ?: LaraPlistString(metadata[@"bundleDisplayName"]) ?: bundleID;
    LaraCoreLog(@"download ticket ready version=%@", metadataVersion.length ? metadataVersion : @"unknown");
    return @{@"url": url, @"metadataData": metadataData, @"metadata": finalMetadata, @"sinfs": sinfs, @"name": itemName ?: bundleID};
}

static BOOL LaraStoreRequestAuthenticate(LaraStoreSession *session, NSString *appleID, NSString *password, NSString *code, void (^progress)(NSString *message), NSError **error)
{
    appleID = [appleID stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
    code = [code stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
    if (!appleID.length || !password.length) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Enter your Apple ID and password.");
        return NO;
    }
    if (code.length && (code.length != 6 || [code rangeOfCharacterFromSet:[[NSCharacterSet decimalDigitCharacterSet] invertedSet]].location != NSNotFound)) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Enter the 6-digit verification code.");
        return NO;
    }
    if (!LaraIsHexString(session.guid, 12)) {
        session.guid = LaraGenerateGUID();
        [session save];
    }
    if (progress) progress(@"Getting Apple sign-in configuration...");
    NSError *endpointError = nil;
    NSURL *endpoint = LaraAuthenticateEndpoint(session, &endpointError);
    if (!endpoint) {
        if (error) *error = endpointError;
        return NO;
    }
    NSDictionary *bodyDict = @{
        @"appleId": appleID,
        @"attempt": code.length ? @"2" : @"1",
        @"guid": session.guid,
        @"password": [password stringByAppendingString:code],
        @"rmp": @"0",
        @"why": @"signIn"
    };
    NSData *bodyData = LaraEncodePlist(bodyDict);
    if (!bodyData.length) {
        if (error) *error = LaraStoreError(LaraStoreErrorPlist, @"Could not build the sign-in request.");
        return NO;
    }
    LaraCoreLog(@"sign-in endpoint host=%@", endpoint.host ?: @"unknown");
    if (progress) progress(@"Signing in with Apple...");
    NSError *signError = nil;
    NSString *signature = [[LaraSAPRuntime shared] signBodyData:bodyData guid:session.guid error:&signError];
    if (!signature.length) {
        if (error) *error = signError ?: LaraStoreError(LaraStoreErrorGeneric, @"Could not sign the Apple sign-in request.");
        return NO;
    }
    NSMutableDictionary<NSString *, NSString *> *headers = [NSMutableDictionary dictionary];
    headers[@"Content-Type"] = @"application/x-apple-plist";
    headers[@"X-Apple-ActionSignature"] = signature;
    NSString *phoneStorefront = LaraPhoneNumberStorefront(appleID);
    if (phoneStorefront.length) headers[@"X-Apple-Store-Front"] = phoneStorefront;
    LaraHTTPResponse *response = nil;
    NSError *requestError = nil;
    NSString *loginCookie = nil;
    for (int attempt = 0; attempt < 2; attempt++) {
        NSString *cookie = nil;
        requestError = nil;
        response = LaraStoreRequest(session, endpoint, @"POST", headers, bodyData, YES, NO, &cookie, &requestError);
        if (!response) {
            if (error) *error = requestError;
            return NO;
        }
        if (cookie.length) loginCookie = cookie;
        NSInteger status = response.response.statusCode;
        if (attempt == 0 && (status == 403 || status == 404 || (status >= 500 && status <= 599))) {
            usleep(1000000);
            continue;
        }
        break;
    }
    if (!response) {
        if (error) *error = requestError;
        return NO;
    }
    NSInteger status = response.response.statusCode;
    if (status != 200) {
        LaraCoreLog(@"sign-in response http=%ld", (long)status);
        if (error) *error = LaraStoreError(LaraStoreErrorHTTP, [NSString stringWithFormat:@"Apple sign-in failed (HTTP %ld).", (long)status]);
        return NO;
    }
    NSDictionary *dict = LaraPlistDictionary(response.data);
    if (![dict isKindOfClass:[NSDictionary class]]) {
        if (error) *error = LaraStoreError(LaraStoreErrorPlist, @"Apple returned invalid sign-in data.");
        return NO;
    }
    NSString *message = LaraPlistString(dict[@"customerMessage"]) ?: @"";
    NSString *failureType = LaraPlistString(dict[@"failureType"]) ?: @"";
    LaraCoreLog(@"sign-in response failure=%@", LaraNumericCode(failureType) ? failureType : @"none");
    if ([message isEqualToString:@"MZFinance.BadLogin.Configurator_message"]) {
        if (code.length) {
            if (error) *error = LaraStoreError(LaraStoreErrorVerificationRejected, @"Apple did not accept that verification code. Check the code and password, then try again.");
        } else {
            if (error) *error = LaraStoreError(LaraStoreErrorVerificationRequired, @"Apple sent a verification code to your trusted devices. Enter the 6-digit code and tap Sign In again.");
        }
        return NO;
    }
    if ([message hasPrefix:@"AMD-Action"]) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Device verification did not complete. Try again.");
        return NO;
    }
    NSError *failureError = LaraAppleFailureError(dict);
    if (failureError) {
        if (error) *error = failureError;
        return NO;
    }
    NSDictionary *accountInfo = [dict[@"accountInfo"] isKindOfClass:[NSDictionary class]] ? dict[@"accountInfo"] : nil;
    NSString *reportedID = LaraPlistString(accountInfo[@"appleId"]) ?: @"";
    NSString *passwordToken = LaraPlistString(dict[@"passwordToken"]) ?: @"";
    if (!reportedID.length && !passwordToken.length) {
        if (message.length && ![message hasPrefix:@"MZ"] && message.length <= 200) {
            if (error) *error = LaraStoreError(LaraStoreErrorGeneric, message);
        } else if (error) {
            *error = LaraStoreError(LaraStoreErrorGeneric, @"Apple did not return sign-in information.");
        }
        return NO;
    }
    NSString *resolvedDSID = LaraPlistString(dict[@"dsPersonId"]) ?: @"";
    if (!resolvedDSID.length && [dict[@"download-queue-info"] isKindOfClass:[NSDictionary class]]) {
        resolvedDSID = LaraPlistString(dict[@"download-queue-info"][@"dsid"]) ?: @"";
    }
    if (!resolvedDSID.length) resolvedDSID = [[response.response valueForHTTPHeaderField:@"X-Dsid"] ?: @"" stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *cookieString = loginCookie ?: @"";
    if (!resolvedDSID.length) resolvedDSID = LaraDSIDFromCookie(cookieString) ?: @"";
    if (!cookieString.length) {
        NSMutableArray<NSString *> *parts = [NSMutableArray array];
        for (NSHTTPCookie *cookie in response.cookies) {
            [parts addObject:[NSString stringWithFormat:@"%@=%@", cookie.name, cookie.value]];
        }
        cookieString = [parts componentsJoinedByString:@"; "];
        if (!resolvedDSID.length) resolvedDSID = LaraDSIDFromCookie(cookieString) ?: @"";
    }
    if (!cookieString.length) {
        NSString *setCookie = [response.response valueForHTTPHeaderField:@"Set-Cookie"];
        if (setCookie.length) {
            NSArray<NSHTTPCookie *> *parsed = [NSHTTPCookie cookiesWithResponseHeaderFields:@{@"Set-Cookie": setCookie} forURL:response.response.URL];
            NSMutableArray<NSString *> *parts = [NSMutableArray array];
            for (NSHTTPCookie *cookie in parsed) [parts addObject:[NSString stringWithFormat:@"%@=%@", cookie.name, cookie.value]];
            cookieString = [parts componentsJoinedByString:@"; "];
            if (!resolvedDSID.length) resolvedDSID = LaraDSIDFromCookie(cookieString) ?: @"";
        }
    }
    NSString *resolvedID = reportedID.length ? reportedID : ((resolvedDSID.length && passwordToken.length) ? appleID : @"");
    if (!resolvedID.length) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Apple did not return complete sign-in information. Try again.");
        return NO;
    }
    if (!resolvedDSID.length || !passwordToken.length) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Apple returned incomplete sign-in credentials. Try again.");
        return NO;
    }
    NSDictionary *address = [accountInfo[@"address"] isKindOfClass:[NSDictionary class]] ? accountInfo[@"address"] : nil;
    NSString *firstName = LaraPlistString(address[@"firstName"]) ?: @"";
    NSString *lastName = LaraPlistString(address[@"lastName"]) ?: @"";
    NSString *displayName = [[@[firstName, lastName] filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSString *value, NSDictionary *bindings) {
        return value.length > 0;
    }]] componentsJoinedByString:@" "];
    if (!displayName.length) displayName = session.appleID.length && [session.appleID caseInsensitiveCompare:resolvedID] == NSOrderedSame ? session.displayName : resolvedID;
    if (!displayName.length) displayName = resolvedID;
    NSString *setStore = [[response.response valueForHTTPHeaderField:@"X-Set-Apple-Store-Front"] ?: @"" stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *requestStore = [[response.response valueForHTTPHeaderField:@"X-Apple-Request-Store-Front"] ?: @"" stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *fullStore = setStore;
    if (!fullStore.length) {
        if ([session.dsid isEqualToString:resolvedDSID] && session.fullStoreFront.length) {
            fullStore = session.fullStoreFront;
        } else if (session.fullStoreFront.length && [session.appleID caseInsensitiveCompare:resolvedID] == NSOrderedSame) {
            fullStore = session.fullStoreFront;
        } else {
            fullStore = requestStore;
        }
    }
    if (!fullStore.length) fullStore = [[response.response valueForHTTPHeaderField:@"X-Apple-Store-Front"] ?: @"" stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!fullStore.length) fullStore = LaraPlistString(dict[@"storeFront"]) ?: @"";
    if (!cookieString.length && [session.dsid isEqualToString:resolvedDSID]) cookieString = session.cookie ?: @"";
    session.appleID = resolvedID;
    session.displayName = displayName;
    session.password = password;
    session.cookie = cookieString ?: @"";
    session.dsid = resolvedDSID;
    session.passwordToken = passwordToken;
    session.fullStoreFront = fullStore ?: @"";
    session.storeFront = LaraStorefrontIdentifier(fullStore);
    [session save];
    LaraCoreLog(@"signed in dsid=%@ storefront=%@", resolvedDSID, session.storeFront.length ? session.storeFront : @"none");
    if (progress) progress([NSString stringWithFormat:@"Signed in as %@", displayName]);
    return YES;
}

@implementation LaraStoreSession

+ (instancetype)loadSession
{
    LaraStoreSession *session = [[LaraStoreSession alloc] init];
    NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:LaraSessionPath()];
    if ([dict isKindOfClass:[NSDictionary class]]) {
        session.guid = LaraPlistString(dict[@"guid"]) ?: @"";
        session.appleID = LaraPlistString(dict[@"appleID"]) ?: @"";
        session.displayName = LaraPlistString(dict[@"displayName"]) ?: @"";
        session.password = LaraPlistString(dict[@"password"]) ?: @"";
        session.cookie = LaraPlistString(dict[@"cookie"]) ?: @"";
        session.dsid = LaraPlistString(dict[@"dsid"]) ?: @"";
        session.passwordToken = LaraPlistString(dict[@"passwordToken"]) ?: @"";
        session.storeFront = LaraPlistString(dict[@"storeFront"]) ?: @"";
        session.fullStoreFront = LaraPlistString(dict[@"fullStoreFront"]) ?: @"";
        session.proofIdentifier = LaraPlistString(dict[@"proofIdentifier"]) ?: @"";
        NSDictionary *files = [dict[@"proofFiles"] isKindOfClass:[NSDictionary class]] ? dict[@"proofFiles"] : nil;
        NSMutableDictionary<NSString *, NSString *> *cleanFiles = [NSMutableDictionary dictionary];
        for (id key in files) {
            id value = files[key];
            if ([key isKindOfClass:[NSString class]] && [value isKindOfClass:[NSString class]]) cleanFiles[key] = value;
        }
        session.proofFiles = cleanFiles;
    }
    if (!session.proofFiles) session.proofFiles = @{};
    BOOL changed = NO;
    if (!LaraIsHexString(session.guid, 12)) {
        session.guid = LaraGenerateGUID();
        changed = YES;
    }
    if (!LaraIsHexString(session.proofIdentifier, 16)) {
        session.proofIdentifier = LaraGenerateProofIdentifier();
        changed = YES;
    }
    if (changed) [session save];
    return session;
}

- (instancetype)init
{
    self = [super init];
    if (self) {
        _guid = @"";
        _appleID = @"";
        _displayName = @"";
        _password = @"";
        _cookie = @"";
        _dsid = @"";
        _passwordToken = @"";
        _storeFront = @"";
        _fullStoreFront = @"";
        _proofIdentifier = @"";
        _proofFiles = @{};
    }
    return self;
}

- (BOOL)hasValidSession
{
    return self.dsid.length > 0 && self.passwordToken.length > 0;
}

- (void)save
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *directory = LaraSessionDirectory();
    if (![fm fileExistsAtPath:directory]) {
        [fm createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:@{NSFileProtectionKey: NSFileProtectionCompleteUntilFirstUserAuthentication} error:nil];
    }
    NSMutableDictionary<NSString *, id> *dict = [NSMutableDictionary dictionary];
    dict[@"guid"] = self.guid ?: @"";
    dict[@"appleID"] = self.appleID ?: @"";
    dict[@"displayName"] = self.displayName ?: @"";
    dict[@"password"] = self.password ?: @"";
    dict[@"cookie"] = self.cookie ?: @"";
    dict[@"dsid"] = self.dsid ?: @"";
    dict[@"passwordToken"] = self.passwordToken ?: @"";
    dict[@"storeFront"] = self.storeFront ?: @"";
    dict[@"fullStoreFront"] = self.fullStoreFront ?: @"";
    dict[@"proofIdentifier"] = self.proofIdentifier ?: @"";
    dict[@"proofFiles"] = self.proofFiles ?: @{};
    NSData *data = LaraEncodePlist(dict);
    if (!data.length) return;
    [data writeToFile:LaraSessionPath() atomically:YES];
    [fm setAttributes:@{NSFileProtectionKey: NSFileProtectionCompleteUntilFirstUserAuthentication} ofItemAtPath:LaraSessionPath() error:nil];
}

- (NSDictionary<NSString *, id> *)proofState
{
    if (!LaraIsHexString(self.proofIdentifier, 16)) self.proofIdentifier = LaraGenerateProofIdentifier();
    return @{@"identifier": self.proofIdentifier ?: @"", @"files": self.proofFiles ?: @{}};
}

- (void)applyProofPayload:(NSDictionary<NSString *, id> *)payload
{
    if (![payload isKindOfClass:[NSDictionary class]]) return;
    NSDictionary *state = [payload[@"state"] isKindOfClass:[NSDictionary class]] ? payload[@"state"] : nil;
    if (!state) return;
    BOOL changed = NO;
    NSString *identifier = LaraPlistString(state[@"identifier"]);
    if (LaraIsHexString(identifier, 16) && ![identifier isEqualToString:self.proofIdentifier]) {
        self.proofIdentifier = identifier.lowercaseString;
        changed = YES;
    }
    NSDictionary *files = [state[@"files"] isKindOfClass:[NSDictionary class]] ? state[@"files"] : nil;
    if (files) {
        NSMutableDictionary<NSString *, NSString *> *clean = [NSMutableDictionary dictionary];
        for (id key in files) {
            id value = files[key];
            if ([key isKindOfClass:[NSString class]] && [value isKindOfClass:[NSString class]]) clean[key] = value;
        }
        if (![clean isEqualToDictionary:self.proofFiles ?: @{}]) {
            self.proofFiles = clean;
            changed = YES;
        }
    }
    if (changed) [self save];
}

@end

@implementation LaraAppleStore

+ (instancetype)shared
{
    static LaraAppleStore *store = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        store = [[LaraAppleStore alloc] init];
    });
    return store;
}

- (LaraStoreSession *)currentSession
{
    LaraStoreSession *session = [LaraStoreSession loadSession];
    return session.hasValidSession ? session : nil;
}

- (void)signOut
{
    LaraStoreSession *session = [LaraStoreSession loadSession];
    session.appleID = @"";
    session.displayName = @"";
    session.password = @"";
    session.cookie = @"";
    session.dsid = @"";
    session.passwordToken = @"";
    session.storeFront = @"";
    session.fullStoreFront = @"";
    [session save];
}

- (LaraStoreSession *)signInWithAppleID:(NSString *)appleID password:(NSString *)password code:(NSString *)code progress:(void (^)(NSString *))progress error:(NSError **)error
{
    LaraStoreSession *session = [LaraStoreSession loadSession];
    if (!LaraStoreRequestAuthenticate(session, appleID ?: @"", password ?: @"", code ?: @"", progress, error)) {
        return nil;
    }
    return session.hasValidSession ? session : nil;
}

- (LaraPreparedDowngrade *)prepareDowngradeAdamID:(long long)adamID externalVersionID:(long long)externalVersionID bundleID:(NSString *)bundleID progress:(void (^)(NSString *))progress error:(NSError **)error
{
    if (adamID <= 0 || externalVersionID <= 0 || !bundleID.length) {
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Missing App Store or app identifiers.");
        return nil;
    }
    LaraStoreSession *session = [LaraStoreSession loadSession];
    if (!session.hasValidSession) {
        if (error) *error = LaraStoreError(LaraStoreErrorReauthRequired, @"Sign in to your Apple ID in App Downgrade first.");
        return nil;
    }
    [LaraInstaller cleanupTemporaryPackages];
    if (progress) progress(@"Preparing App Store download...");
    NSError *ticketError = nil;
    NSDictionary *ticket = LaraTicketForVersion(session, adamID, externalVersionID, bundleID, progress, &ticketError);
    if (!ticket) {
        if (error) *error = ticketError ?: LaraStoreError(LaraStoreErrorGeneric, @"Could not get the App Store download.");
        return nil;
    }
    NSURL *downloadURL = ticket[@"url"];
    NSData *metadataData = ticket[@"metadataData"];
    NSArray<NSData *> *sinfs = ticket[@"sinfs"];
    NSString *displayName = ticket[@"name"] ?: bundleID;
    NSString *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    NSString *directory = [caches stringByAppendingPathComponent:@"LaraDowngrade"];
    [[NSFileManager defaultManager] createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *safeBundle = [[bundleID componentsSeparatedByCharactersInSet:[[NSCharacterSet alphanumericCharacterSet] invertedSet]] componentsJoinedByString:@"_"];
    if (!safeBundle.length) safeBundle = @"app";
    NSString *path = [directory stringByAppendingPathComponent:[NSString stringWithFormat:@"%@-%lld-%lld.ipa", safeBundle, externalVersionID, (long long)[[NSDate date] timeIntervalSince1970]]];
    if (progress) progress([NSString stringWithFormat:@"Downloading %@...", displayName]);
    __block NSInteger lastPercent = -1;
    NSError *downloadError = nil;
    BOOL downloaded = [[LaraHTTPClient shared] downloadURL:downloadURL toPath:path progress:^(int64_t received, int64_t total) {
        NSInteger percent = total > 0 ? (NSInteger)(received * 100 / total) : 0;
        if (percent != lastPercent) {
            lastPercent = percent;
            if (progress) progress([NSString stringWithFormat:@"Downloading %@... %ld%%", displayName, (long)percent]);
        }
    } error:&downloadError];
    if (!downloaded) {
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
        if (error) *error = downloadError ?: LaraStoreError(LaraStoreErrorNetwork, @"Download failed.");
        return nil;
    }
    unsigned long long downloadedSize = [[[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil][NSFileSize] unsignedLongLongValue];
    LaraCoreLog(@"package downloaded bytes=%llu", downloadedSize);
    if (progress) progress(@"Preparing installation package...");
    NSDictionary *info = nil;
    NSError *patchError = nil;
    if (!LaraPatchIPA(path, metadataData, sinfs, bundleID, &info, &patchError)) {
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
        if (error) *error = patchError ?: LaraStoreError(LaraStoreErrorGeneric, @"Could not prepare the installation package.");
        return nil;
    }
    LaraPreparedDowngrade *prepared = [[LaraPreparedDowngrade alloc] init];
    prepared.ipaPath = path;
    prepared.appName = info[@"name"];
    prepared.version = info[@"version"];
    prepared.bundleID = info[@"bundleID"];
    if (!prepared.appName.length) prepared.appName = displayName;
    if (!prepared.version.length) prepared.version = [NSString stringWithFormat:@"%lld", externalVersionID];
    if (!prepared.bundleID.length) prepared.bundleID = bundleID;
    return prepared;
}

- (NSError *)installPreparedDowngrade:(LaraPreparedDowngrade *)prepared progress:(void (^)(NSString *))progress
{
    if (!prepared.ipaPath.length || !prepared.bundleID.length) {
        return LaraStoreError(LaraStoreErrorInstall, @"The prepared package is incomplete.");
    }
    NSError *installError = nil;
    if (![LaraInstaller installIPAAtURL:[NSURL fileURLWithPath:prepared.ipaPath] appName:prepared.appName ?: prepared.bundleID bundleID:prepared.bundleID version:prepared.version ?: @"" progress:progress error:&installError]) {
        return installError ?: LaraStoreError(LaraStoreErrorInstall, @"Could not open the installer.");
    }
    return nil;
}

- (NSError *)downgradeAppAdamID:(long long)adamID externalVersionID:(long long)externalVersionID bundleID:(NSString *)bundleID progress:(void (^)(NSString *))progress
{
    NSError *error = nil;
    LaraPreparedDowngrade *prepared = [self prepareDowngradeAdamID:adamID externalVersionID:externalVersionID bundleID:bundleID progress:progress error:&error];
    if (!prepared) return error ?: LaraStoreError(LaraStoreErrorGeneric, @"Could not prepare the downgrade.");
    return [self installPreparedDowngrade:prepared progress:progress];
}

@end
