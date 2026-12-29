#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

extern NSString * const LaraStoreErrorDomain;

typedef NS_ENUM(NSInteger, LaraStoreErrorCode) {
    LaraStoreErrorGeneric = 1,
    LaraStoreErrorNetwork = 2,
    LaraStoreErrorHTTP = 3,
    LaraStoreErrorPlist = 4,
    LaraStoreErrorVerificationRequired = 1001,
    LaraStoreErrorVerificationRejected = 1002,
    LaraStoreErrorReauthRequired = 1003,
    LaraStoreErrorNotOwned = 1004,
    LaraStoreErrorInstall = 1005,
};

FOUNDATION_EXPORT void (^LaraCoreLogHandler)(NSString *message);
FOUNDATION_EXPORT void LaraCoreLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
FOUNDATION_EXPORT NSError *LaraStoreError(NSInteger code, NSString *message);
NSDictionary<NSString *, id> * _Nullable LaraPlistDictionary(NSData * _Nullable data);
NSData * _Nullable LaraEncodePlist(NSDictionary<NSString *, id> *dict);
NSData * _Nullable LaraEncodeBinaryPlist(NSDictionary<NSString *, id> *dict);
NSString * _Nullable LaraPlistString(id _Nullable value);
NSData * _Nullable LaraPlistData(id _Nullable value);
NSString * _Nullable LaraJSONString(id _Nullable object);
BOOL LaraPatchIPA(NSString *ipaPath, NSData *metadata, NSArray<NSData *> *sinfs, NSData * _Nullable artwork, NSString *expectedBundleID, NSDictionary<NSString *, id> * _Nullable * _Nullable outInfo, NSError * _Nullable * _Nullable error);

@interface LaraLoopbackServer : NSObject
@property (nonatomic, readonly) NSString *baseURLString;
- (BOOL)startWithError:(NSError * _Nullable * _Nullable)error;
- (nullable NSString *)registerFileAtURL:(NSURL *)fileURL filename:(NSString *)filename;
- (nullable NSString *)registerData:(NSData *)data contentType:(NSString *)contentType;
- (nullable NSString *)servePackageAtURL:(NSURL *)fileURL;
- (nullable NSString *)serveInstallPage:(NSString *)html;
- (NSInteger)packageRequestCount;
- (void)resetPackageRequestCount;
@end

FOUNDATION_EXPORT LaraLoopbackServer *LaraSharedLoopbackServer(void);

@interface LaraSAPRuntime : NSObject
+ (instancetype)shared;
- (nullable NSString *)signBodyData:(NSData *)body guid:(NSString *)guid error:(NSError * _Nullable * _Nullable)error;
- (nullable NSString *)kbsyncForGUID:(NSString *)guid dsid:(NSString *)dsid error:(NSError * _Nullable * _Nullable)error;
- (nullable NSDictionary<NSString *, id> *)storeProofHeadersWithState:(NSDictionary<NSString *, id> *)state error:(NSError * _Nullable * _Nullable)error;
- (nullable NSDictionary<NSString *, id> *)provisionStoreProofWithState:(NSDictionary<NSString *, id> *)state challenge:(NSString *)challenge guid:(NSString *)guid error:(NSError * _Nullable * _Nullable)error;
- (void)resetRuntime;
@end

@interface LaraHTTPResponse : NSObject
@property (nonatomic, strong) NSData *data;
@property (nonatomic, strong) NSHTTPURLResponse *response;
@property (nonatomic, strong) NSArray<NSHTTPCookie *> *cookies;
@end

@interface LaraHTTPClient : NSObject
+ (instancetype)shared;
- (nullable LaraHTTPResponse *)requestURL:(NSURL *)url
                                   method:(NSString *)method
                                  headers:(nullable NSDictionary<NSString *, NSString *> *)headers
                                     body:(nullable NSData *)body
                           allowRedirects:(BOOL)allowRedirects
                                  timeout:(NSTimeInterval)timeout
                                    error:(NSError * _Nullable * _Nullable)error;
- (BOOL)downloadURL:(NSURL *)url
             toPath:(NSString *)path
           progress:(nullable void (^)(int64_t received, int64_t total))progress
              error:(NSError * _Nullable * _Nullable)error;
@end

@interface LaraInstaller : NSObject
+ (BOOL)installIPAAtURL:(NSURL *)ipaURL
                 appName:(NSString *)appName
                bundleID:(NSString *)bundleID
                 version:(NSString *)version
                progress:(nullable void (^)(NSString *message))progress
                   error:(NSError * _Nullable * _Nullable)error;
+ (void)cleanupTemporaryPackages;
@end

NS_ASSUME_NONNULL_END
