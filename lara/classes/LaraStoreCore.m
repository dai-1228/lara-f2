#import "LaraStoreCore.h"
#import <SafariServices/SafariServices.h>
#import <zlib.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <errno.h>
#import <fcntl.h>
#import <sys/stat.h>
#import <stdarg.h>

NSString * const LaraStoreErrorDomain = @"LaraStoreErrorDomain";
void (^LaraCoreLogHandler)(NSString *message) = nil;

void LaraCoreLog(NSString *format, ...)
{
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    if ([message containsString:@"com.apple"]) {
        message = [message stringByReplacingOccurrencesOfString:@"com.apple" withString:@"c.a"];
    }
    void (^handler)(NSString *) = LaraCoreLogHandler;
    if (handler) {
        handler(message);
    } else {
        NSLog(@"[downgrade] %@", message);
    }
}

NSError *LaraStoreError(NSInteger code, NSString *message)
{
    return [NSError errorWithDomain:LaraStoreErrorDomain code:code userInfo:@{NSLocalizedDescriptionKey: message ?: @"App Store request failed."}];
}

static id LaraPlistValue(NSData *data);

@interface LaraPlistXMLNode : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, strong) NSMutableString *text;
@property (nonatomic, strong) NSMutableArray<LaraPlistXMLNode *> *children;
@end

@implementation LaraPlistXMLNode
- (instancetype)initWithName:(NSString *)name
{
    self = [super init];
    if (self) {
        _name = [name copy];
        _text = [NSMutableString string];
        _children = [NSMutableArray array];
    }
    return self;
}

- (NSString *)xmlString
{
    if ([self.name isEqualToString:@"true"] || [self.name isEqualToString:@"false"]) {
        return [NSString stringWithFormat:@"<%@/>", self.name];
    }
    NSString *escaped = [self.text stringByReplacingOccurrencesOfString:@"&" withString:@"&amp;"];
    escaped = [escaped stringByReplacingOccurrencesOfString:@"<" withString:@"&lt;"];
    escaped = [escaped stringByReplacingOccurrencesOfString:@">" withString:@"&gt;"];
    NSMutableString *out = [NSMutableString string];
    if ([self.name isEqualToString:@"plist"]) {
        [out appendString:@"<plist version=\"1.0\">"];
    } else {
        [out appendFormat:@"<%@>", self.name];
    }
    [out appendString:escaped];
    for (LaraPlistXMLNode *child in self.children) {
        [out appendString:[child xmlString]];
    }
    [out appendFormat:@"</%@>", self.name];
    return out;
}
@end

@interface LaraPlistXMLParser : NSObject <NSXMLParserDelegate>
@property (nonatomic, strong) LaraPlistXMLNode *root;
@property (nonatomic, strong) NSMutableArray<LaraPlistXMLNode *> *stack;
@property (nonatomic, assign) NSInteger count;
@property (nonatomic, assign) BOOL failed;
@end

@implementation LaraPlistXMLParser
- (instancetype)init
{
    self = [super init];
    if (self) _stack = [NSMutableArray array];
    return self;
}

- (void)parser:(NSXMLParser *)parser didStartElement:(NSString *)elementName namespaceURI:(NSString *)namespaceURI qualifiedName:(NSString *)qName attributes:(NSDictionary<NSString *, NSString *> *)attributeDict
{
    NSSet<NSString *> *allowed = [NSSet setWithArray:@[@"Document", @"Protocol", @"plist", @"dict", @"array", @"key", @"string", @"data", @"integer", @"real", @"date", @"true", @"false"]];
    self.count += 1;
    if (![allowed containsObject:elementName] || self.stack.count >= 64 || self.count > 100000) {
        self.failed = YES;
        [parser abortParsing];
        return;
    }
    LaraPlistXMLNode *node = [[LaraPlistXMLNode alloc] initWithName:elementName];
    if (self.stack.lastObject) {
        [self.stack.lastObject.children addObject:node];
    } else if (!self.root) {
        self.root = node;
    } else {
        self.failed = YES;
        [parser abortParsing];
        return;
    }
    [self.stack addObject:node];
}

- (void)parser:(NSXMLParser *)parser foundCharacters:(NSString *)string
{
    [self.stack.lastObject.text appendString:string];
}

- (void)parser:(NSXMLParser *)parser foundCDATA:(NSData *)CDATABlock
{
    NSString *text = [[NSString alloc] initWithData:CDATABlock encoding:NSUTF8StringEncoding];
    if (!text) {
        self.failed = YES;
        [parser abortParsing];
        return;
    }
    [self.stack.lastObject.text appendString:text];
}

- (void)parser:(NSXMLParser *)parser didEndElement:(NSString *)elementName namespaceURI:(NSString *)namespaceURI qualifiedName:(NSString *)qName
{
    if (self.stack.count) [self.stack removeLastObject];
}

- (void)parser:(NSXMLParser *)parser foundInternalEntityDeclarationWithName:(NSString *)name value:(NSString *)value
{
    self.failed = YES;
    [parser abortParsing];
}

- (void)parser:(NSXMLParser *)parser foundExternalEntityDeclarationWithName:(NSString *)name publicID:(NSString *)publicID systemID:(NSString *)systemID
{
    self.failed = YES;
    [parser abortParsing];
}
@end

static NSDictionary<NSString *, id> *LaraPlistDictionaryFromXML(NSData *data)
{
    if (!data.length || data.length > 8 * 1024 * 1024) return nil;
    LaraPlistXMLParser *delegate = [[LaraPlistXMLParser alloc] init];
    NSXMLParser *parser = [[NSXMLParser alloc] initWithData:data];
    parser.shouldProcessNamespaces = YES;
    parser.shouldResolveExternalEntities = NO;
    parser.delegate = delegate;
    BOOL ok = [parser parse];
    if (!ok || delegate.failed || !delegate.root) return nil;
    NSMutableArray<LaraPlistXMLNode *> *payload = [NSMutableArray arrayWithObject:delegate.root];
    NSCharacterSet *ws = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    for (NSString *wrapper in @[@"Document", @"Protocol"]) {
        if (payload.count == 1 && [payload[0].name isEqualToString:wrapper] &&
            [[payload[0].text stringByTrimmingCharactersInSet:ws] length] == 0) {
            payload = [NSMutableArray arrayWithArray:payload[0].children];
        }
    }
    NSString *xml = nil;
    if (payload.count == 1 && [payload[0].name isEqualToString:@"plist"]) {
        xml = [payload[0] xmlString];
    } else if (payload.count == 1 && [payload[0].name isEqualToString:@"dict"]) {
        xml = [NSString stringWithFormat:@"<plist version=\"1.0\">%@</plist>", [payload[0] xmlString]];
    } else if (payload.count > 0 && [payload[0].name isEqualToString:@"key"]) {
        NSMutableString *inner = [NSMutableString string];
        for (LaraPlistXMLNode *node in payload) [inner appendString:[node xmlString]];
        xml = [NSString stringWithFormat:@"<plist version=\"1.0\"><dict>%@</dict></plist>", inner];
    }
    if (!xml) return nil;
    id parsed = LaraPlistValue([xml dataUsingEncoding:NSUTF8StringEncoding]);
    return [parsed isKindOfClass:[NSDictionary class]] ? parsed : nil;
}

static id LaraPlistValue(NSData *data)
{
    if (!data.length) return nil;
    NSError *error = nil;
    id value = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:&error];
    return value;
}

NSDictionary<NSString *, id> *LaraPlistDictionary(NSData *data)
{
    if (!data.length) return nil;
    id value = LaraPlistValue(data);
    if ([value isKindOfClass:[NSDictionary class]]) return value;
    return LaraPlistDictionaryFromXML(data);
}

NSData *LaraEncodePlist(NSDictionary<NSString *, id> *dict)
{
    if (!dict) return nil;
    NSError *error = nil;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:dict format:NSPropertyListXMLFormat_v1_0 options:0 error:&error];
    return data;
}

NSData *LaraEncodeBinaryPlist(NSDictionary<NSString *, id> *dict)
{
    if (!dict) return nil;
    NSError *error = nil;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:dict format:NSPropertyListBinaryFormat_v1_0 options:0 error:&error];
    return data;
}

NSString *LaraPlistString(id value)
{
    if ([value isKindOfClass:[NSString class]]) return value;
    if ([value isKindOfClass:[NSNumber class]]) return [(NSNumber *)value stringValue];
    return nil;
}

NSData *LaraPlistData(id value)
{
    if ([value isKindOfClass:[NSData class]]) return [(NSData *)value length] ? value : nil;
    if ([value isKindOfClass:[NSString class]]) {
        NSData *data = [[NSData alloc] initWithBase64EncodedString:(NSString *)value options:NSDataBase64DecodingIgnoreUnknownCharacters];
        return data.length ? data : nil;
    }
    return nil;
}

NSString *LaraJSONString(id object)
{
    if (!object) return nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:object options:0 error:nil];
    if (!data) return nil;
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}

@implementation LaraHTTPResponse
@end

@interface LaraHTTPTaskState : NSObject
@property (nonatomic, strong) NSMutableData *data;
@property (nonatomic, strong) NSHTTPURLResponse *response;
@property (nonatomic, copy) void (^completion)(NSData *data, NSHTTPURLResponse *response, NSError *error);
@end

@implementation LaraHTTPTaskState
- (instancetype)init
{
    self = [super init];
    if (self) _data = [NSMutableData data];
    return self;
}
@end

@interface LaraHTTPClient () <NSURLSessionDataDelegate>
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, LaraHTTPTaskState *> *tasks;
@end

@interface LaraDownloadDelegate : NSObject <NSURLSessionDownloadDelegate>
@property (nonatomic, copy) NSString *destinationPath;
@property (nonatomic, copy) void (^progress)(int64_t received, int64_t total);
@property (nonatomic, strong) dispatch_semaphore_t semaphore;
@property (nonatomic, assign) BOOL finished;
@property (nonatomic, assign) BOOL moved;
@property (nonatomic, strong) NSError *error;
@property (nonatomic, assign) int64_t lastPercent;
@property (nonatomic, assign) CFAbsoluteTime lastTime;
@property (nonatomic, assign) BOOL signaled;
@end

@implementation LaraDownloadDelegate

- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)downloadTask didWriteData:(int64_t)bytesWritten totalBytesWritten:(int64_t)totalBytesWritten totalBytesExpectedToWrite:(int64_t)totalBytesExpectedToWrite
{
    if (!self.progress) return;
    int64_t percent = totalBytesExpectedToWrite > 0 ? (totalBytesWritten * 100 / totalBytesExpectedToWrite) : -1;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (percent != self.lastPercent || now - self.lastTime >= 0.5) {
        self.lastPercent = percent;
        self.lastTime = now;
        self.progress(totalBytesWritten, totalBytesExpectedToWrite);
    }
}

- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)downloadTask didFinishDownloadingToURL:(NSURL *)location
{
    NSHTTPURLResponse *response = [downloadTask.response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)downloadTask.response : nil;
    NSInteger status = response ? response.statusCode : 0;
    if (status < 200 || status >= 300) {
        self.error = LaraStoreError(LaraStoreErrorHTTP, [NSString stringWithFormat:@"Download failed with HTTP %ld.", (long)status]);
        return;
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm removeItemAtPath:self.destinationPath error:nil];
    NSError *moveError = nil;
    if (![fm moveItemAtURL:location toURL:[NSURL fileURLWithPath:self.destinationPath] error:&moveError]) {
        self.error = LaraStoreError(LaraStoreErrorNetwork, @"Could not save the downloaded package.");
        return;
    }
    self.moved = YES;
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error
{
    if (error && !self.error) {
        if (error.code == NSURLErrorCancelled) {
            self.error = LaraStoreError(LaraStoreErrorNetwork, @"Download was cancelled.");
        } else {
            self.error = LaraStoreError(LaraStoreErrorNetwork, [NSString stringWithFormat:@"Download error (%ld).", (long)error.code]);
        }
    }
    if (!self.moved && !self.error) {
        self.error = LaraStoreError(LaraStoreErrorNetwork, @"Download did not finish.");
    }
    self.finished = YES;
    if (!self.signaled) {
        self.signaled = YES;
        dispatch_semaphore_signal(self.semaphore);
    }
}
@end

@implementation LaraHTTPClient

+ (instancetype)shared
{
    static LaraHTTPClient *client = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        client = [[LaraHTTPClient alloc] init];
    });
    return client;
}

- (instancetype)init
{
    self = [super init];
    if (self) {
        _tasks = [NSMutableDictionary dictionary];
        NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        config.HTTPCookieStorage = nil;
        config.HTTPShouldSetCookies = NO;
        config.requestCachePolicy = NSURLRequestReloadIgnoringLocalAndRemoteCacheData;
        config.timeoutIntervalForRequest = 60.0;
        config.timeoutIntervalForResource = 3600.0;
        NSOperationQueue *queue = [[NSOperationQueue alloc] init];
        queue.maxConcurrentOperationCount = 1;
        _session = [NSURLSession sessionWithConfiguration:config delegate:self delegateQueue:queue];
    }
    return self;
}

- (NSArray<NSHTTPCookie *> *)cookiesFromResponse:(NSHTTPURLResponse *)response
{
    if (!response.URL) return @[];
    NSArray<NSHTTPCookie *> *cookies = [NSHTTPCookie cookiesWithResponseHeaderFields:response.allHeaderFields forURL:response.URL];
    return cookies ?: @[];
}

- (LaraHTTPResponse *)singleRequestURL:(NSURL *)url
                                method:(NSString *)method
                               headers:(NSDictionary<NSString *, NSString *> *)headers
                                  body:(NSData *)body
                               timeout:(NSTimeInterval)timeout
                                 error:(NSError **)error
{
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalAndRemoteCacheData timeoutInterval:timeout];
    request.HTTPMethod = method.length ? method : @"GET";
    request.HTTPBody = body;
    BOOL hasUA = NO;
    for (NSString *key in headers) {
        if ([key caseInsensitiveCompare:@"User-Agent"] == NSOrderedSame) hasUA = YES;
        [request setValue:headers[key] forHTTPHeaderField:key];
    }
    if (!hasUA) {
        [request setValue:@"Configurator/2.21 (Macintosh; OS X 15.2; 24C5089c) AppleWebKit/0620.1.16.11.6" forHTTPHeaderField:@"User-Agent"];
    }
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSData *resultData = nil;
    __block NSHTTPURLResponse *resultResponse = nil;
    __block NSError *resultError = nil;
    NSURLSessionDataTask *task = [self.session dataTaskWithRequest:request];
    LaraHTTPTaskState *state = [[LaraHTTPTaskState alloc] init];
    state.completion = ^(NSData *data, NSHTTPURLResponse *response, NSError *err) {
        resultData = data;
        resultResponse = response;
        resultError = err;
        dispatch_semaphore_signal(sem);
    };
    @synchronized(self.tasks) {
        self.tasks[@(task.taskIdentifier)] = state;
    }
    [task resume];
    int64_t waitNs = (int64_t)((timeout + 20.0) * NSEC_PER_SEC);
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, waitNs)) != 0) {
        [task cancel];
        @synchronized(self.tasks) {
            [self.tasks removeObjectForKey:@(task.taskIdentifier)];
        }
        if (error) *error = LaraStoreError(LaraStoreErrorNetwork, @"The request timed out.");
        return nil;
    }
    if (resultError) {
        if (error) *error = LaraStoreError(LaraStoreErrorNetwork, [NSString stringWithFormat:@"Network error (%ld).", (long)resultError.code]);
        return nil;
    }
    if (!resultResponse) {
        if (error) *error = LaraStoreError(LaraStoreErrorNetwork, @"No response from the server.");
        return nil;
    }
    LaraHTTPResponse *result = [[LaraHTTPResponse alloc] init];
    result.data = resultData ?: [NSData data];
    result.response = resultResponse;
    result.cookies = [self cookiesFromResponse:resultResponse];
    return result;
}

- (LaraHTTPResponse *)requestURL:(NSURL *)url
                          method:(NSString *)method
                         headers:(NSDictionary<NSString *, NSString *> *)headers
                            body:(NSData *)body
                  allowRedirects:(BOOL)allowRedirects
                         timeout:(NSTimeInterval)timeout
                           error:(NSError **)error
{
    NSMutableDictionary<NSString *, NSString *> *currentHeaders = [NSMutableDictionary dictionaryWithDictionary:headers ?: @{}];
    NSString *currentMethod = method.length ? method : @"GET";
    NSData *currentBody = body;
    NSURL *currentURL = url;
    NSMutableArray<NSHTTPCookie *> *allCookies = [NSMutableArray array];
    NSInteger hops = allowRedirects ? 6 : 1;
    for (NSInteger hop = 0; hop < hops; hop++) {
        NSError *singleError = nil;
        LaraHTTPResponse *response = [self singleRequestURL:currentURL method:currentMethod headers:currentHeaders body:currentBody timeout:timeout error:&singleError];
        if (!response) {
            if (error) *error = singleError;
            return nil;
        }
        if (response.cookies.count) [allCookies addObjectsFromArray:response.cookies];
        NSInteger status = response.response.statusCode;
        if (allowRedirects && [@[@301, @302, @303, @307, @308] containsObject:@(status)]) {
            NSString *location = [response.response valueForHTTPHeaderField:@"Location"];
            if (location.length) {
                NSURL *next = [NSURL URLWithString:location relativeToURL:currentURL].absoluteURL;
                NSString *scheme = next.scheme.lowercaseString;
                NSString *host = next.host.lowercaseString;
                BOOL hostAllowed = [host isEqualToString:currentURL.host.lowercaseString] || [host hasSuffix:@".apple.com"] || [host isEqualToString:@"apple.com"];
                if ([scheme isEqualToString:@"https"] && next.host.length && hostAllowed) {
                    if (status == 303 && ![currentMethod isEqualToString:@"GET"] && ![currentMethod isEqualToString:@"HEAD"]) {
                        currentMethod = @"GET";
                        currentBody = nil;
                        [currentHeaders removeObjectForKey:@"Content-Type"];
                        [currentHeaders removeObjectForKey:@"content-type"];
                    }
                    currentURL = next;
                    continue;
                }
            }
        }
        response.cookies = allCookies;
        return response;
    }
    if (error) *error = LaraStoreError(LaraStoreErrorNetwork, @"Too many redirects.");
    return nil;
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURLRequest * _Nullable))completionHandler
{
    completionHandler(nil);
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler
{
    LaraHTTPTaskState *state = nil;
    @synchronized(self.tasks) {
        state = self.tasks[@(dataTask.taskIdentifier)];
    }
    if ([response isKindOfClass:[NSHTTPURLResponse class]]) state.response = (NSHTTPURLResponse *)response;
    completionHandler(NSURLSessionResponseAllow);
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveData:(NSData *)data
{
    LaraHTTPTaskState *state = nil;
    @synchronized(self.tasks) {
        state = self.tasks[@(dataTask.taskIdentifier)];
    }
    if (state) [state.data appendData:data];
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error
{
    LaraHTTPTaskState *state = nil;
    @synchronized(self.tasks) {
        state = self.tasks[@(task.taskIdentifier)];
        [self.tasks removeObjectForKey:@(task.taskIdentifier)];
    }
    if (!state) return;
    if (state.completion) {
        state.completion(state.data, state.response, error);
    }
}

- (BOOL)downloadURL:(NSURL *)url toPath:(NSString *)path progress:(void (^)(int64_t, int64_t))progress error:(NSError **)error
{
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm removeItemAtPath:path error:nil];
    NSString *directory = [path stringByDeletingLastPathComponent];
    [fm createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:nil];
    NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    config.timeoutIntervalForRequest = 60.0;
    config.timeoutIntervalForResource = 3600.0;
    config.HTTPCookieStorage = nil;
    config.HTTPShouldSetCookies = NO;
    LaraDownloadDelegate *delegate = [[LaraDownloadDelegate alloc] init];
    delegate.destinationPath = path;
    delegate.progress = progress;
    delegate.semaphore = dispatch_semaphore_create(0);
    delegate.lastPercent = -1;
    NSOperationQueue *queue = [[NSOperationQueue alloc] init];
    queue.maxConcurrentOperationCount = 1;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:config delegate:delegate delegateQueue:queue];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalAndRemoteCacheData timeoutInterval:60.0];
    [request setValue:@"Configurator/2.21 (Macintosh; OS X 15.2; 24C5089c) AppleWebKit/0620.1.16.11.6" forHTTPHeaderField:@"User-Agent"];
    NSURLSessionDownloadTask *task = [session downloadTaskWithRequest:request];
    [task resume];
    int64_t waitNs = (int64_t)(3660.0 * NSEC_PER_SEC);
    if (dispatch_semaphore_wait(delegate.semaphore, dispatch_time(DISPATCH_TIME_NOW, waitNs)) != 0) {
        [task cancel];
        [session invalidateAndCancel];
        if (error) *error = LaraStoreError(LaraStoreErrorNetwork, @"The download timed out.");
        return NO;
    }
    [session finishTasksAndInvalidate];
    if (delegate.error) {
        if (error) *error = delegate.error;
        return NO;
    }
    if (!delegate.moved) {
        if (error) *error = LaraStoreError(LaraStoreErrorNetwork, @"Download did not finish.");
        return NO;
    }
    return YES;
}

@end

static NSString *LaraHTTPReason(NSInteger status)
{
    switch (status) {
        case 200: return @"OK";
        case 204: return @"No Content";
        case 206: return @"Partial Content";
        case 400: return @"Bad Request";
        case 403: return @"Forbidden";
        case 404: return @"Not Found";
        case 405: return @"Method Not Allowed";
        case 413: return @"Payload Too Large";
        case 416: return @"Range Not Satisfiable";
        case 502: return @"Bad Gateway";
        default: return @"Error";
    }
}

static BOOL LaraSendAll(int fd, const void *bytes, size_t length)
{
    const uint8_t *ptr = (const uint8_t *)bytes;
    size_t sent = 0;
    while (sent < length) {
        ssize_t n = send(fd, ptr + sent, length - sent, 0);
        if (n > 0) {
            sent += (size_t)n;
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            return NO;
        }
    }
    return YES;
}

static NSData *LaraHTTPHeaderData(NSInteger status, uint64_t length, NSString *contentType, NSDictionary<NSString *, NSString *> *extra)
{
    NSMutableString *header = [NSMutableString stringWithFormat:@"HTTP/1.1 %ld %@\r\nContent-Length: %llu\r\nContent-Type: %@\r\nConnection: close\r\nCache-Control: no-store\r\n",
                               (long)status, LaraHTTPReason(status), (unsigned long long)length, contentType ?: @"application/octet-stream"];
    for (NSString *key in extra) {
        [header appendFormat:@"%@: %@\r\n", key, extra[key]];
    }
    [header appendString:@"\r\n"];
    return [header dataUsingEncoding:NSUTF8StringEncoding];
}

static BOOL LaraParseRange(NSString *header, uint64_t size, uint64_t *outStart, uint64_t *outEnd)
{
    if (![header hasPrefix:@"bytes="] || [header containsString:@","] || size == 0) return NO;
    NSString *spec = [header substringFromIndex:6];
    NSArray<NSString *> *parts = [spec componentsSeparatedByString:@"-"];
    if (parts.count != 2) return NO;
    if (parts[0].length == 0) {
        if (parts[1].length == 0) return NO;
        NSScanner *scanner = [NSScanner scannerWithString:parts[1]];
        unsigned long long suffix = 0;
        if (![scanner scanUnsignedLongLong:&suffix] || ![scanner isAtEnd] || suffix == 0) return NO;
        uint64_t start = suffix >= size ? 0 : size - suffix;
        *outStart = start;
        *outEnd = size - 1;
        return YES;
    }
    NSScanner *startScanner = [NSScanner scannerWithString:parts[0]];
    unsigned long long start = 0;
    if (![startScanner scanUnsignedLongLong:&start] || ![startScanner isAtEnd] || start >= size) return NO;
    uint64_t end = size - 1;
    if (parts[1].length) {
        NSScanner *endScanner = [NSScanner scannerWithString:parts[1]];
        unsigned long long parsedEnd = 0;
        if (![endScanner scanUnsignedLongLong:&parsedEnd] || ![endScanner isAtEnd]) return NO;
        end = parsedEnd >= size ? size - 1 : parsedEnd;
        if (end < start) return NO;
    }
    *outStart = start;
    *outEnd = end;
    return YES;
}

@interface LaraLoopbackServer ()
@property (nonatomic, assign) int listenFD;
@property (nonatomic, assign) uint16_t port;
@property (nonatomic, copy) NSString *token;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSURL *> *files;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDictionary *> *dataItems;
@property (nonatomic, strong) NSLock *stateLock;
@property (nonatomic, assign) NSInteger packageRequests;
@property (nonatomic, strong) NSURL *runtimeRoot;
@property (nonatomic, assign) BOOL started;
@property (nonatomic, strong) NSURL *latestPackageURL;
@property (nonatomic, strong) NSData *latestInstallPage;
@end

@implementation LaraLoopbackServer

- (instancetype)init
{
    self = [super init];
    if (self) {
        _listenFD = -1;
        _files = [NSMutableDictionary dictionary];
        _dataItems = [NSMutableDictionary dictionary];
        _stateLock = [[NSLock alloc] init];
        _token = [[NSUUID UUID] UUIDString];
    }
    return self;
}

- (NSString *)baseURLString
{
    if (!self.port) return @"";
    return [NSString stringWithFormat:@"http://127.0.0.1:%u/%@/", (unsigned)self.port, self.token];
}

- (BOOL)startWithError:(NSError **)error
{
    @synchronized(self) {
        if (self.started && self.listenFD >= 0) return YES;
        int fd = socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) {
            if (error) *error = LaraStoreError(LaraStoreErrorNetwork, @"Could not create local server socket.");
            return NO;
        }
        int one = 1;
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
        struct sockaddr_in addr;
        memset(&addr, 0, sizeof(addr));
        addr.sin_family = AF_INET;
        addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        addr.sin_port = 0;
        if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0 || listen(fd, 128) != 0) {
            close(fd);
            if (error) *error = LaraStoreError(LaraStoreErrorNetwork, @"Could not start local server.");
            return NO;
        }
        socklen_t len = sizeof(addr);
        if (getsockname(fd, (struct sockaddr *)&addr, &len) != 0) {
            close(fd);
            if (error) *error = LaraStoreError(LaraStoreErrorNetwork, @"Could not read local server port.");
            return NO;
        }
        self.listenFD = fd;
        self.port = ntohs(addr.sin_port);
        self.runtimeRoot = [[NSBundle mainBundle] URLForResource:@"SAPRuntime" withExtension:nil];
        if (!self.runtimeRoot) {
            // Xcode's synchronized folder copies SAPRuntime's files directly
            // into the bundle root instead of preserving the directory.
            self.runtimeRoot = [[NSBundle mainBundle] resourceURL];
        }
        self.started = YES;
        LaraCoreLog(@"local server ready port=%u", (unsigned)self.port);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            while (self.listenFD >= 0) {
                int client = accept(self.listenFD, NULL, NULL);
                if (client < 0) {
                    if (errno == EINTR) continue;
                    if (self.listenFD < 0) break;
                    usleep(10000);
                    continue;
                }
                int nosigpipe = 1;
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, sizeof(nosigpipe));
                struct timeval tv = {30, 0};
                setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
                setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                    [self handleConnection:client];
                });
            }
        });
        return YES;
    }
}

- (NSInteger)packageRequestCount
{
    [self.stateLock lock];
    NSInteger count = self.packageRequests;
    [self.stateLock unlock];
    return count;
}

- (void)resetPackageRequestCount
{
    [self.stateLock lock];
    self.packageRequests = 0;
    [self.stateLock unlock];
}

- (NSString *)registerFileAtURL:(NSURL *)fileURL filename:(NSString *)filename
{
    if (![self startWithError:nil] || !fileURL.isFileURL) return nil;
    NSString *key = [[NSUUID UUID] UUIDString];
    NSString *name = filename.length ? filename : fileURL.lastPathComponent;
    [self.stateLock lock];
    self.files[key] = fileURL;
    [self.stateLock unlock];
    return [self.baseURLString stringByAppendingFormat:@"files/%@/%@", key, name];
}

- (NSString *)registerData:(NSData *)data contentType:(NSString *)contentType
{
    if (![self startWithError:nil] || !data) return nil;
    NSString *key = [[NSUUID UUID] UUIDString];
    [self.stateLock lock];
    self.dataItems[key] = @{@"data": data, @"type": contentType ?: @"application/octet-stream"};
    [self.stateLock unlock];
    return [self.baseURLString stringByAppendingFormat:@"data/%@", key];
}

- (NSString *)servePackageAtURL:(NSURL *)fileURL
{
    if (![self startWithError:nil] || !fileURL.isFileURL || !self.port) return nil;
    [self.stateLock lock];
    self.latestPackageURL = fileURL;
    [self.stateLock unlock];
    return [NSString stringWithFormat:@"http://127.0.0.1:%u/signed.ipa", (unsigned)self.port];
}

- (NSString *)serveInstallPage:(NSString *)html
{
    if (![self startWithError:nil] || !html.length || !self.port) return nil;
    [self.stateLock lock];
    self.latestInstallPage = [html dataUsingEncoding:NSUTF8StringEncoding];
    [self.stateLock unlock];
    return [NSString stringWithFormat:@"http://127.0.0.1:%u/install", (unsigned)self.port];
}

- (void)handleConnection:(int)fd
{
    NSMutableData *buffer = [NSMutableData data];
    NSData *separator = [@"\r\n\r\n" dataUsingEncoding:NSUTF8StringEncoding];
    NSRange headerRange = NSMakeRange(NSNotFound, 0);
    while (buffer.length < 2 * 1024 * 1024) {
        uint8_t chunk[8192];
        ssize_t n = recv(fd, chunk, sizeof(chunk), 0);
        if (n <= 0) {
            close(fd);
            return;
        }
        [buffer appendBytes:chunk length:(NSUInteger)n];
        headerRange = [buffer rangeOfData:separator options:0 range:NSMakeRange(0, buffer.length)];
        if (headerRange.location != NSNotFound) break;
    }
    if (headerRange.location == NSNotFound) {
        close(fd);
        return;
    }
    NSData *headerData = [buffer subdataWithRange:NSMakeRange(0, headerRange.location)];
    NSString *headerText = [[NSString alloc] initWithData:headerData encoding:NSUTF8StringEncoding];
    if (!headerText) {
        close(fd);
        return;
    }
    NSArray<NSString *> *lines = [headerText componentsSeparatedByString:@"\r\n"];
    NSArray<NSString *> *firstParts = [lines.firstObject componentsSeparatedByString:@" "];
    if (firstParts.count != 3) {
        close(fd);
        return;
    }
    NSString *method = firstParts[0];
    NSString *target = firstParts[1];
    NSMutableDictionary<NSString *, NSString *> *headers = [NSMutableDictionary dictionary];
    for (NSUInteger i = 1; i < lines.count; i++) {
        NSString *line = lines[i];
        NSRange colon = [line rangeOfString:@":"];
        if (colon.location == NSNotFound) continue;
        NSString *name = [[line substringToIndex:colon.location] lowercaseString];
        NSString *value = [[line substringFromIndex:colon.location + 1] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        headers[name] = value;
    }
    NSInteger contentLength = headers[@"content-length"] ? headers[@"content-length"].integerValue : 0;
    if (contentLength < 0 || contentLength > 2 * 1024 * 1024) {
        NSData *resp = LaraHTTPHeaderData(413, 0, @"text/plain", @{});
        LaraSendAll(fd, resp.bytes, resp.length);
        close(fd);
        return;
    }
    NSUInteger bodyStart = headerRange.location + headerRange.length;
    while (buffer.length - bodyStart < (NSUInteger)contentLength) {
        uint8_t chunk[8192];
        ssize_t n = recv(fd, chunk, sizeof(chunk), 0);
        if (n <= 0) break;
        [buffer appendBytes:chunk length:(NSUInteger)n];
    }
    NSData *body = contentLength > 0 && buffer.length >= bodyStart + (NSUInteger)contentLength
        ? [buffer subdataWithRange:NSMakeRange(bodyStart, (NSUInteger)contentLength)]
        : [NSData data];
    [self routeMethod:method target:target headers:headers body:body fd:fd];
    close(fd);
}

- (void)replyFD:(int)fd status:(NSInteger)status body:(NSData *)body contentType:(NSString *)contentType extra:(NSDictionary<NSString *, NSString *> *)extra
{
    NSData *header = LaraHTTPHeaderData(status, body.length, contentType, extra);
    LaraSendAll(fd, header.bytes, header.length);
    if (body.length) LaraSendAll(fd, body.bytes, body.length);
}

- (void)serveFileFD:(int)fd url:(NSURL *)fileURL range:(NSString *)rangeHeader head:(BOOL)head isPackage:(BOOL)isPackage
{
    int fileFD = open(fileURL.path.fileSystemRepresentation, O_RDONLY);
    if (fileFD < 0) {
        NSData *body = [@"Not Found" dataUsingEncoding:NSUTF8StringEncoding];
        [self replyFD:fd status:404 body:body contentType:@"text/plain" extra:@{}];
        return;
    }
    struct stat st;
    if (fstat(fileFD, &st) != 0) {
        close(fileFD);
        NSData *body = [@"Not Found" dataUsingEncoding:NSUTF8StringEncoding];
        [self replyFD:fd status:404 body:body contentType:@"text/plain" extra:@{}];
        return;
    }
    uint64_t size = (uint64_t)st.st_size;
    uint64_t start = 0;
    uint64_t end = size > 0 ? size - 1 : 0;
    BOOL partial = NO;
    if (rangeHeader.length && !isPackage) {
        if (!LaraParseRange(rangeHeader, size, &start, &end)) {
            NSString *contentRange = [NSString stringWithFormat:@"bytes */%llu", (unsigned long long)size];
            NSData *body = [@"Range Not Satisfiable" dataUsingEncoding:NSUTF8StringEncoding];
            [self replyFD:fd status:416 body:body contentType:@"text/plain" extra:@{@"Content-Range": contentRange}];
            close(fileFD);
            return;
        }
        partial = YES;
    }
    uint64_t length = size == 0 ? 0 : end - start + 1;
    NSString *ext = fileURL.pathExtension.lowercaseString;
    NSString *mime = @"application/octet-stream";
    if ([ext isEqualToString:@"html"]) mime = @"text/html; charset=utf-8";
    else if ([ext isEqualToString:@"js"]) mime = @"text/javascript";
    else if ([ext isEqualToString:@"wasm"]) mime = @"application/wasm";
    else if ([ext isEqualToString:@"plist"]) mime = @"application/xml";
    else if ([ext isEqualToString:@"png"]) mime = @"image/png";
    NSMutableDictionary<NSString *, NSString *> *extra = [NSMutableDictionary dictionary];
    if (!isPackage) extra[@"Accept-Ranges"] = @"bytes";
    if (partial) {
        extra[@"Content-Range"] = [NSString stringWithFormat:@"bytes %llu-%llu/%llu", (unsigned long long)start, (unsigned long long)end, (unsigned long long)size];
    }
    NSData *header = LaraHTTPHeaderData(partial ? 206 : 200, length, mime, extra);
    if (!LaraSendAll(fd, header.bytes, header.length)) {
        close(fileFD);
        return;
    }
    if (head || length == 0) {
        close(fileFD);
        return;
    }
    if (lseek(fileFD, (off_t)start, SEEK_SET) < 0) {
        close(fileFD);
        return;
    }
    if (isPackage) {
        [self.stateLock lock];
        self.packageRequests += 1;
        [self.stateLock unlock];
        LaraCoreLog(@"package request partial=%d start=%llu length=%llu", partial ? 1 : 0, (unsigned long long)start, (unsigned long long)length);
    }
    uint64_t remaining = length;
    uint8_t *buf = malloc(256 * 1024);
    if (!buf) {
        close(fileFD);
        return;
    }
    while (remaining > 0) {
        size_t want = (size_t)MIN(remaining, (uint64_t)(256 * 1024));
        ssize_t got = read(fileFD, buf, want);
        if (got > 0) {
            if (!LaraSendAll(fd, buf, (size_t)got)) break;
            remaining -= (uint64_t)got;
        } else if (got < 0 && errno == EINTR) {
            continue;
        } else {
            break;
        }
    }
    if (isPackage) {
        LaraCoreLog(@"package response done sent=%llu total=%llu", (unsigned long long)(length - remaining), (unsigned long long)length);
    }
    free(buf);
    close(fileFD);
}

- (void)routeMethod:(NSString *)method target:(NSString *)target headers:(NSDictionary<NSString *, NSString *> *)headers body:(NSData *)body fd:(int)fd
{
    if (![method isEqualToString:@"GET"] && ![method isEqualToString:@"HEAD"] && ![method isEqualToString:@"POST"] && ![method isEqualToString:@"OPTIONS"]) {
        [self replyFD:fd status:405 body:[NSData data] contentType:@"text/plain" extra:@{}];
        return;
    }
    if ([method isEqualToString:@"OPTIONS"]) {
        [self replyFD:fd status:204 body:[NSData data] contentType:@"text/plain" extra:@{}];
        return;
    }
    NSString *base = @"http://localhost";
    NSURLComponents *components = [NSURLComponents componentsWithString:[base stringByAppendingString:target]];
    if (!components) {
        [self replyFD:fd status:400 body:[NSData data] contentType:@"text/plain" extra:@{}];
        return;
    }
    if ([components.path isEqualToString:@"/signed.ipa"]) {
        NSURL *fileURL = nil;
        [self.stateLock lock];
        fileURL = self.latestPackageURL;
        [self.stateLock unlock];
        if (!fileURL) {
            [self replyFD:fd status:404 body:[NSData data] contentType:@"text/plain" extra:@{}];
            return;
        }
        [self serveFileFD:fd url:fileURL range:nil head:[method isEqualToString:@"HEAD"] isPackage:YES];
        return;
    }
    if ([components.path isEqualToString:@"/install"]) {
        NSData *page = nil;
        [self.stateLock lock];
        page = self.latestInstallPage;
        [self.stateLock unlock];
        if (!page) {
            [self replyFD:fd status:404 body:[NSData data] contentType:@"text/plain" extra:@{}];
            return;
        }
        NSData *header = LaraHTTPHeaderData(200, page.length, @"text/html; charset=utf-8", @{});
        LaraSendAll(fd, header.bytes, header.length);
        if (![method isEqualToString:@"HEAD"]) LaraSendAll(fd, page.bytes, page.length);
        return;
    }
    NSString *prefix = [NSString stringWithFormat:@"/%@/", self.token];
    if (![components.path hasPrefix:prefix]) {
        LaraCoreLog(@"local request prefix mismatch path=%@", components.path);
        [self replyFD:fd status:404 body:[NSData data] contentType:@"text/plain" extra:@{}];
        return;
    }
    NSString *path = [components.path substringFromIndex:prefix.length];
    if ([path isEqualToString:@"proxy"]) {
        NSString *upstream = nil;
        for (NSURLQueryItem *item in components.queryItems) {
            if ([item.name isEqualToString:@"url"]) upstream = item.value;
        }
        BOOL isFinish = [upstream hasSuffix:@"/finish"];
        BOOL allowed = NO;
        if ([method isEqualToString:@"GET"] && [upstream isEqualToString:@"https://s.mzstatic.com/sap/setupCert.plist"]) allowed = YES;
        if ([method isEqualToString:@"POST"] && [upstream isEqualToString:@"https://fpinit.itunes.apple.com/v1/signSapSetup/legacy"]) allowed = YES;
        if ([method isEqualToString:@"POST"] && [upstream isEqualToString:@"https://auth.itunes.apple.com/auth/v1/otp/1.5/finish"]) allowed = YES;
        NSURL *url = allowed ? [NSURL URLWithString:upstream] : nil;
        if (!url) {
            LaraCoreLog(@"proxy request rejected method=%@ upstream=%@", method, upstream ?: @"missing");
            [self replyFD:fd status:403 body:[NSData data] contentType:@"text/plain" extra:@{}];
            return;
        }
        LaraCoreLog(@"proxy request method=%@ upstream=%@", method, upstream);
        NSDictionary *proxyHeaders = isFinish
            ? @{@"Content-Type": @"application/x-apple-plist", @"Accept": @"*/*"}
            : @{@"Content-Type": @"application/x-plist"};
        NSError *requestError = nil;
        LaraHTTPResponse *response = [[LaraHTTPClient shared] requestURL:url method:method headers:proxyHeaders body:[method isEqualToString:@"POST"] ? body : nil allowRedirects:!isFinish timeout:60.0 error:&requestError];
        if (!response) {
            LaraCoreLog(@"proxy upstream failed code=%ld", (long)(requestError ? requestError.code : 0));
            [self replyFD:fd status:502 body:[NSData data] contentType:@"text/plain" extra:@{}];
            return;
        }
        LaraCoreLog(@"proxy upstream status=%ld", (long)response.response.statusCode);
        NSData *outData = response.data ?: [NSData data];
        NSString *outType = [response.response valueForHTTPHeaderField:@"Content-Type"] ?: @"application/octet-stream";
        if (isFinish) {
            NSDictionary *dict = LaraPlistDictionary(outData);
            NSData *xml = dict ? LaraEncodePlist(dict) : nil;
            if (xml) {
                outData = xml;
                outType = @"application/x-apple-plist";
            }
        }
        [self replyFD:fd status:response.response.statusCode body:outData contentType:outType extra:@{}];
        return;
    }
    if (![method isEqualToString:@"GET"] && ![method isEqualToString:@"HEAD"]) {
        [self replyFD:fd status:405 body:[NSData data] contentType:@"text/plain" extra:@{}];
        return;
    }
    NSArray<NSString *> *parts = [path componentsSeparatedByString:@"/"];
    if (parts.count == 2 && [parts[0] isEqualToString:@"runtime"]) {
        NSSet<NSString *> *allowedFiles = [NSSet setWithArray:@[@"index.html", @"sap-signer.js", @"wasm_exec.js", @"unicorn_x86.js", @"sap.wasm", @"libCoreADI.so", @"libstoreservicescore.so"]];
        NSString *name = parts[1];
        if (![allowedFiles containsObject:name] || [name containsString:@".."] || !self.runtimeRoot) {
            [self replyFD:fd status:404 body:[NSData data] contentType:@"text/plain" extra:@{}];
            return;
        }
        NSURL *fileURL = [self.runtimeRoot URLByAppendingPathComponent:name];
        [self serveFileFD:fd url:fileURL range:headers[@"range"] head:[method isEqualToString:@"HEAD"] isPackage:NO];
        return;
    }
    if (parts.count == 3 && [parts[0] isEqualToString:@"files"]) {
        NSString *key = parts[1];
        NSURL *fileURL = nil;
        [self.stateLock lock];
        fileURL = self.files[key];
        [self.stateLock unlock];
        if (!fileURL || ![fileURL.lastPathComponent isEqualToString:parts[2]]) {
            [self replyFD:fd status:404 body:[NSData data] contentType:@"text/plain" extra:@{}];
            return;
        }
        [self serveFileFD:fd url:fileURL range:headers[@"range"] head:[method isEqualToString:@"HEAD"] isPackage:YES];
        return;
    }
    if (parts.count == 2 && [parts[0] isEqualToString:@"data"]) {
        NSDictionary *item = nil;
        [self.stateLock lock];
        item = self.dataItems[parts[1]];
        [self.stateLock unlock];
        if (!item) {
            [self replyFD:fd status:404 body:[NSData data] contentType:@"text/plain" extra:@{}];
            return;
        }
        NSData *data = item[@"data"];
        NSString *type = item[@"type"];
        NSData *header = LaraHTTPHeaderData(200, data.length, type, @{});
        LaraSendAll(fd, header.bytes, header.length);
        if (![method isEqualToString:@"HEAD"] && data.length) LaraSendAll(fd, data.bytes, data.length);
        return;
    }
    LaraCoreLog(@"local request 404 path=%@", path ?: @"?");
    [self replyFD:fd status:404 body:[NSData data] contentType:@"text/plain" extra:@{}];
}

@end

LaraLoopbackServer *LaraSharedLoopbackServer(void)
{
    static LaraLoopbackServer *server = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        server = [[LaraLoopbackServer alloc] init];
    });
    return server;
}

static NSString *LaraStrictQueryEncode(NSString *value)
{
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"];
    return [value stringByAddingPercentEncodingWithAllowedCharacters:allowed] ?: @"";
}

static NSString *LaraHTMLEscape(NSString *value)
{
    NSString *out = [value stringByReplacingOccurrencesOfString:@"&" withString:@"&amp;"];
    out = [out stringByReplacingOccurrencesOfString:@"<" withString:@"&lt;"];
    out = [out stringByReplacingOccurrencesOfString:@">" withString:@"&gt;"];
    out = [out stringByReplacingOccurrencesOfString:@"\"" withString:@"&quot;"];
    out = [out stringByReplacingOccurrencesOfString:@"'" withString:@"&#39;"];
    return out;
}

static UIViewController *LaraTopViewController(void)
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
    UIViewController *controller = window.rootViewController;
    while (controller.presentedViewController) controller = controller.presentedViewController;
    return controller;
}

@implementation LaraInstaller

+ (BOOL)installIPAAtURL:(NSURL *)ipaURL appName:(NSString *)appName bundleID:(NSString *)bundleID version:(NSString *)version progress:(void (^)(NSString *))progress error:(NSError **)error
{
    LaraLoopbackServer *server = LaraSharedLoopbackServer();
    if (![server startWithError:error]) return NO;
    [server resetPackageRequestCount];
    NSString *packageURL = [server servePackageAtURL:ipaURL];
    if (!packageURL.length) {
        if (error) *error = LaraStoreError(LaraStoreErrorInstall, @"Could not prepare the local package server.");
        return NO;
    }
    NSString *manifest = [NSString stringWithFormat:@"https://api.palera.in/genPlist?bundleid=%@&name=%@&version=%@&fetchurl=%@",
                          LaraStrictQueryEncode(bundleID), LaraStrictQueryEncode(appName), LaraStrictQueryEncode(version), LaraStrictQueryEncode(packageURL)];
    NSString *itms = [@"itms-services://?action=download-manifest&url=" stringByAppendingString:LaraStrictQueryEncode(manifest)];
    NSString *escapedITMS = LaraHTMLEscape(itms);
    NSString *jsITMS = [itms stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"];
    jsITMS = [jsITMS stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];
    jsITMS = [jsITMS stringByReplacingOccurrencesOfString:@"</" withString:@"<\\/"];
    NSString *html = [NSString stringWithFormat:
        @"<!doctype html><html><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">"
         "<title>Install</title>"
         "<style>body{margin:0;min-height:100vh;display:flex;align-items:center;justify-content:center;font-family:-apple-system,system-ui;background:#f2f2f7;color:#000}"
         "main{text-align:center;padding:24px;max-width:420px}p{color:#6e6e73;line-height:1.5}"
         "a{display:inline-block;margin-top:12px;padding:12px 40px;border-radius:999px;background:#007aff;color:#fff;font-weight:600;text-decoration:none}"
         "@media(prefers-color-scheme:dark){body{background:#000;color:#fff}p{color:#98989d}}</style></head>"
         "<body><main><h2>%@</h2><p>If no install prompt appears, tap Install.</p><a href=\"%@\">Install</a></main>"
         "<script>window.location.href = \"%@\";</script></body></html>",
        LaraHTMLEscape(appName.length ? appName : bundleID), escapedITMS, jsITMS];
    NSString *browserURLString = [server serveInstallPage:html];
    NSURL *itmsURL = [NSURL URLWithString:itms];
    NSURL *browserURL = browserURLString.length ? [NSURL URLWithString:browserURLString] : nil;
    if (!itmsURL) {
        if (error) *error = LaraStoreError(LaraStoreErrorInstall, @"Could not build the install link.");
        return NO;
    }
    if (progress) progress(@"Opening installer...");

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block BOOL presented = NO;
    dispatch_async(dispatch_get_main_queue(), ^{
        static UIBackgroundTaskIdentifier bgTask = 0;
        static BOOL bgTaskActive = NO;
        if (!bgTaskActive) {
            bgTask = [[UIApplication sharedApplication] beginBackgroundTaskWithName:@"LaraInstall" expirationHandler:^{
                if (bgTaskActive) {
                    [[UIApplication sharedApplication] endBackgroundTask:bgTask];
                    bgTaskActive = NO;
                    bgTask = 0;
                }
            }];
            bgTaskActive = (bgTask != UIBackgroundTaskInvalid);
        }
        UIViewController *top = LaraTopViewController();
        if (top && browserURL) {
            SFSafariViewController *safari = [[SFSafariViewController alloc] initWithURL:browserURL];
            [top presentViewController:safari animated:YES completion:^{
                presented = YES;
                dispatch_semaphore_signal(sem);
            }];
        } else {
            [[UIApplication sharedApplication] openURL:itmsURL options:@{} completionHandler:^(BOOL success) {
                if (success) presented = YES;
                dispatch_semaphore_signal(sem);
            }];
        }
    });
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC)) != 0) {
        if (error) *error = LaraStoreError(LaraStoreErrorInstall, @"Could not open the installer.");
        return NO;
    }
    if (!presented) {
        if (error) *error = LaraStoreError(LaraStoreErrorInstall, @"Could not open the installer.");
        return NO;
    }
    LaraCoreLog(@"installer presented");
    if (progress) progress(@"Confirm the install prompt, then return to lara.");
    return YES;
}

+ (void)cleanupTemporaryPackages
{
    NSString *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    NSString *dir = [caches stringByAppendingPathComponent:@"LaraDowngrade"];
    [[NSFileManager defaultManager] removeItemAtPath:dir error:nil];
}

@end
