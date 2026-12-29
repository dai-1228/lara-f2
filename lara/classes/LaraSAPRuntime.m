#import "LaraStoreCore.h"
#import <WebKit/WebKit.h>
#import <UIKit/UIKit.h>

static void LaraSAPRunOnMainSync(dispatch_block_t block)
{
    if ([NSThread isMainThread]) {
        block();
    } else {
        dispatch_sync(dispatch_get_main_queue(), block);
    }
}

static UIWindow *LaraSAPWindow(void)
{
    UIWindow *window = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *windowScene = (UIWindowScene *)scene;
        for (UIWindow *candidate in windowScene.windows) {
            if (candidate.isKeyWindow) {
                window = candidate;
                break;
            }
        }
        if (!window) window = windowScene.windows.firstObject;
        if (window) break;
    }
    if (!window) window = UIApplication.sharedApplication.windows.firstObject;
    return window;
}

@interface LaraSAPRuntime () <WKNavigationDelegate, WKScriptMessageHandler>
@property (nonatomic, strong) WKWebView *webView;
@property (nonatomic, assign) BOOL loaded;
@property (nonatomic, strong) NSLock *stateLock;
@property (nonatomic, assign) NSInteger pendingKind;
@property (nonatomic, strong) dispatch_semaphore_t pendingSemaphore;
@property (nonatomic, strong) id jsResult;
@property (nonatomic, strong) NSError *jsError;
@property (nonatomic, strong) NSError *navError;
@property (nonatomic, assign) BOOL navFinished;
@end

@implementation LaraSAPRuntime

+ (instancetype)shared
{
    static LaraSAPRuntime *runtime = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        runtime = [[LaraSAPRuntime alloc] init];
    });
    return runtime;
}

- (instancetype)init
{
    self = [super init];
    if (self) {
        _stateLock = [[NSLock alloc] init];
    }
    return self;
}

- (NSString *)proxyURLString
{
    LaraLoopbackServer *server = LaraSharedLoopbackServer();
    [server startWithError:nil];
    if (!server.baseURLString.length) return @"";
    return [server.baseURLString stringByAppendingString:@"proxy"];
}

- (BOOL)ensureLoaded:(NSError **)error
{
    LaraLoopbackServer *server = LaraSharedLoopbackServer();
    NSError *serverError = nil;
    if (![server startWithError:&serverError]) {
        if (error) *error = serverError;
        return NO;
    }
    if (self.loaded && self.webView) return YES;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [self.stateLock lock];
    self.pendingKind = 1;
    self.pendingSemaphore = sem;
    self.navFinished = NO;
    self.navError = nil;
    [self.stateLock unlock];
    NSString *pageURLString = [server.baseURLString stringByAppendingString:@"runtime/index.html"];
    LaraSAPRunOnMainSync(^{
        if (self.webView) {
            [self.webView stopLoading];
            self.webView.navigationDelegate = nil;
            [self.webView.configuration.userContentController removeScriptMessageHandlerForName:@"progress"];
            [self.webView removeFromSuperview];
            self.webView = nil;
        }
        WKWebViewConfiguration *config = [[WKWebViewConfiguration alloc] init];
        config.websiteDataStore = [WKWebsiteDataStore nonPersistentDataStore];
        config.preferences.javaScriptCanOpenWindowsAutomatically = NO;
        [config.userContentController addScriptMessageHandler:self name:@"progress"];
        WKWebView *web = [[WKWebView alloc] initWithFrame:CGRectMake(0, 0, 1, 1) configuration:config];
        web.navigationDelegate = self;
        web.alpha = 0.01;
        web.opaque = NO;
        web.backgroundColor = [UIColor clearColor];
        web.userInteractionEnabled = NO;
        UIWindow *window = LaraSAPWindow();
        if (window) {
            [window addSubview:web];
        } else {
            LaraCoreLog(@"no window available for signing component");
        }
        self.webView = web;
        self.loaded = NO;
        LaraCoreLog(@"verification runtime loading page=%@", pageURLString);
        NSURL *pageURL = [NSURL URLWithString:pageURLString];
        [web loadRequest:[NSURLRequest requestWithURL:pageURL cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:60.0]];
    });
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 90 * NSEC_PER_SEC)) != 0) {
        [self.stateLock lock];
        if (self.pendingKind == 1) {
            self.pendingKind = 0;
            self.pendingSemaphore = nil;
        }
        [self.stateLock unlock];
        [self resetRuntime];
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"The Apple verification component took too long to load.");
        return NO;
    }
    [self.stateLock lock];
    NSError *navError = self.navError;
    BOOL finished = self.navFinished;
    if (self.pendingKind == 1) {
        self.pendingKind = 0;
        self.pendingSemaphore = nil;
    }
    [self.stateLock unlock];
    if (!finished || navError) {
        [self resetRuntime];
        if (error) *error = navError ?: LaraStoreError(LaraStoreErrorGeneric, @"The Apple verification component failed to load.");
        return NO;
    }
    self.loaded = YES;
    return YES;
}

- (void)resetRuntime
{
    LaraSAPRunOnMainSync(^{
        if (self.webView) {
            [self.webView stopLoading];
            self.webView.navigationDelegate = nil;
            [self.webView.configuration.userContentController removeScriptMessageHandlerForName:@"progress"];
            [self.webView removeFromSuperview];
            self.webView = nil;
        }
        self.loaded = NO;
    });
}

- (NSString *)executeScript:(NSString *)script arguments:(NSDictionary<NSString *, id> *)arguments timeout:(NSTimeInterval)timeout error:(NSError **)error
{
    if (![self ensureLoaded:error]) return nil;
    NSMutableDictionary<NSString *, id> *finalArguments = [NSMutableDictionary dictionaryWithDictionary:arguments ?: @{}];
    NSString *proxy = [self proxyURLString];
    if (proxy.length) finalArguments[@"proxy"] = proxy;
    LaraCoreLog(@"verification request proxy=%@", proxy.length ? proxy : @"missing");
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [self.stateLock lock];
    self.pendingKind = 2;
    self.pendingSemaphore = sem;
    self.jsResult = nil;
    self.jsError = nil;
    [self.stateLock unlock];
    dispatch_async(dispatch_get_main_queue(), ^{
        WKWebView *web = self.webView;
        if (!web) {
            [self.stateLock lock];
            if (self.pendingKind == 2) {
                self.jsError = LaraStoreError(LaraStoreErrorGeneric, @"The Apple verification component is not ready.");
                self.pendingKind = 0;
                dispatch_semaphore_t pending = self.pendingSemaphore;
                self.pendingSemaphore = nil;
                [self.stateLock unlock];
                if (pending) dispatch_semaphore_signal(pending);
            } else {
                [self.stateLock unlock];
            }
            return;
        }
        [web callAsyncJavaScript:script arguments:finalArguments inFrame:nil inContentWorld:[WKContentWorld pageWorld] completionHandler:^(id result, NSError *jsError) {
            [self.stateLock lock];
            if (self.pendingKind != 2) {
                [self.stateLock unlock];
                return;
            }
            self.jsResult = result;
            self.jsError = jsError;
            self.pendingKind = 0;
            dispatch_semaphore_t pending = self.pendingSemaphore;
            self.pendingSemaphore = nil;
            [self.stateLock unlock];
            if (pending) dispatch_semaphore_signal(pending);
        }];
    });
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC))) != 0) {
        [self.stateLock lock];
        if (self.pendingKind == 2) {
            self.pendingKind = 0;
            self.pendingSemaphore = nil;
        }
        [self.stateLock unlock];
        [self resetRuntime];
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Apple verification timed out. Keep lara open and try again.");
        return nil;
    }
    [self.stateLock lock];
    id result = self.jsResult;
    NSError *jsError = self.jsError;
    [self.stateLock unlock];
    if (jsError) {
        NSString *message = jsError.userInfo[@"WKJavaScriptExceptionMessage"] ?: jsError.localizedDescription ?: @"unknown";
        if (message.length > 400) message = [message substringToIndex:400];
        LaraCoreLog(@"verification component error: %@", message);
        [self resetRuntime];
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Could not complete Apple verification. Check your connection and try again.");
        return nil;
    }
    if (![result isKindOfClass:[NSString class]] || [(NSString *)result length] == 0) {
        LaraCoreLog(@"verification component returned no result");
        [self resetRuntime];
        if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Apple verification returned no result.");
        return nil;
    }
    return (NSString *)result;
}

- (NSString *)signBodyData:(NSData *)body guid:(NSString *)guid error:(NSError **)error
{
    @synchronized(self) {
        NSString *script = @"reportStage(1);\nawait sapInitialize(guid, {proxyURL: proxy});\ntry { reportStage(2); return await sapSign(body); }\nfinally { await sapClose(); }";
        NSDictionary *args = @{@"guid": guid ?: @"", @"body": [body base64EncodedStringWithOptions:0] ?: @"", @"proxy": [self proxyURLString] ?: @""};
        NSString *signature = [self executeScript:script arguments:args timeout:240.0 error:error];
        if (!signature) return nil;
        return [signature stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    }
}

- (NSString *)kbsyncForGUID:(NSString *)guid dsid:(NSString *)dsid error:(NSError **)error
{
    @synchronized(self) {
        NSString *script = @"reportStage(1);\nawait loadSapSigner();\nreportStage(2);\nreturn await sapGenerateKBSync(guid, dsid);";
        NSDictionary *args = @{@"guid": guid ?: @"", @"dsid": dsid ?: @"", @"proxy": [self proxyURLString] ?: @""};
        NSString *result = [self executeScript:script arguments:args timeout:240.0 error:error];
        if (!result) return nil;
        return [result stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    }
}

- (NSDictionary<NSString *, id> *)storeProofHeadersWithState:(NSDictionary<NSString *, id> *)state error:(NSError **)error
{
    @synchronized(self) {
        NSString *stateJSON = LaraJSONString(state);
        if (!stateJSON.length) {
            if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Could not encode device verification state.");
            return nil;
        }
        NSString *script = @"reportStage(1);\nreportStage(2);\nreturn await sapStoreProofHeaders(state, {proxyURL: proxy});";
        NSDictionary *args = @{@"state": stateJSON, @"proxy": [self proxyURLString] ?: @""};
        NSString *result = [self executeScript:script arguments:args timeout:240.0 error:error];
        if (!result) return nil;
        NSData *data = [result dataUsingEncoding:NSUTF8StringEncoding];
        id payload = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![payload isKindOfClass:[NSDictionary class]]) {
            if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Invalid device verification response.");
            return nil;
        }
        return payload;
    }
}

- (NSDictionary<NSString *, id> *)provisionStoreProofWithState:(NSDictionary<NSString *, id> *)state challenge:(NSString *)challenge guid:(NSString *)guid error:(NSError **)error
{
    @synchronized(self) {
        NSString *stateJSON = LaraJSONString(state);
        if (!stateJSON.length || !challenge.length || !guid.length) {
            if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Invalid device verification request.");
            return nil;
        }
        NSString *script = @"reportStage(1);\nreportStage(2);\nreturn await sapStoreProvision(state, challenge, guid, {proxyURL: proxy});";
        NSDictionary *args = @{@"state": stateJSON, @"challenge": challenge, @"guid": guid, @"proxy": [self proxyURLString] ?: @""};
        NSString *result = [self executeScript:script arguments:args timeout:240.0 error:error];
        if (!result) return nil;
        NSData *data = [result dataUsingEncoding:NSUTF8StringEncoding];
        id payload = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![payload isKindOfClass:[NSDictionary class]]) {
            if (error) *error = LaraStoreError(LaraStoreErrorGeneric, @"Invalid device verification response.");
            return nil;
        }
        return payload;
    }
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation
{
    if (webView != self.webView) return;
    [self.stateLock lock];
    if (self.pendingKind == 1 && !self.navFinished) {
        self.navFinished = YES;
        self.navError = nil;
        self.pendingKind = 0;
        dispatch_semaphore_t pending = self.pendingSemaphore;
        self.pendingSemaphore = nil;
        [self.stateLock unlock];
        if (pending) dispatch_semaphore_signal(pending);
        return;
    }
    [self.stateLock unlock];
}

- (void)webView:(WKWebView *)webView didFailNavigation:(WKNavigation *)navigation withError:(NSError *)error
{
    if (webView != self.webView) return;
    [self.stateLock lock];
    if (self.pendingKind == 1) {
        self.navFinished = YES;
        self.navError = LaraStoreError(LaraStoreErrorGeneric, [NSString stringWithFormat:@"Verification page failed to load (%ld).", (long)error.code]);
        self.pendingKind = 0;
        dispatch_semaphore_t pending = self.pendingSemaphore;
        self.pendingSemaphore = nil;
        [self.stateLock unlock];
        if (pending) dispatch_semaphore_signal(pending);
        return;
    }
    [self.stateLock unlock];
}

- (void)webView:(WKWebView *)webView didFailProvisionalNavigation:(WKNavigation *)navigation withError:(NSError *)error
{
    if (webView != self.webView) return;
    [self.stateLock lock];
    if (self.pendingKind == 1) {
        self.navFinished = YES;
        self.navError = LaraStoreError(LaraStoreErrorGeneric, [NSString stringWithFormat:@"Verification page failed to load (%ld).", (long)error.code]);
        self.pendingKind = 0;
        dispatch_semaphore_t pending = self.pendingSemaphore;
        self.pendingSemaphore = nil;
        [self.stateLock unlock];
        if (pending) dispatch_semaphore_signal(pending);
        return;
    }
    [self.stateLock unlock];
}

- (void)webViewWebContentProcessDidTerminate:(WKWebView *)webView
{
    if (webView != self.webView) return;
    [self.stateLock lock];
    NSInteger kind = self.pendingKind;
    if (kind == 1) {
        self.navFinished = YES;
        self.navError = LaraStoreError(LaraStoreErrorGeneric, @"Verification component stopped.");
    } else if (kind == 2) {
        self.jsError = LaraStoreError(LaraStoreErrorGeneric, @"Verification component stopped.");
    }
    self.pendingKind = 0;
    dispatch_semaphore_t pending = self.pendingSemaphore;
    self.pendingSemaphore = nil;
    [self.stateLock unlock];
    self.loaded = NO;
    if (pending) dispatch_semaphore_signal(pending);
}

- (void)userContentController:(WKUserContentController *)userContentController didReceiveScriptMessage:(WKScriptMessage *)message
{
    if ([message.name isEqualToString:@"progress"] && [message.body isKindOfClass:[NSNumber class]]) {
        LaraCoreLog(@"verification stage %@", message.body);
    }
}

@end
