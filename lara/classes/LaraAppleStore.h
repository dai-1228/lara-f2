#import <Foundation/Foundation.h>
#import "AppDowngrade.h"

NS_ASSUME_NONNULL_BEGIN

@interface LaraStoreSession : NSObject
@property (nonatomic, copy) NSString *guid;
@property (nonatomic, copy) NSString *appleID;
@property (nonatomic, copy) NSString *displayName;
@property (nonatomic, copy) NSString *password;
@property (nonatomic, copy) NSString *cookie;
@property (nonatomic, copy) NSString *dsid;
@property (nonatomic, copy) NSString *passwordToken;
@property (nonatomic, copy) NSString *storeFront;
@property (nonatomic, copy) NSString *fullStoreFront;
@property (nonatomic, copy) NSString *proofIdentifier;
@property (nonatomic, strong) NSDictionary<NSString *, NSString *> *proofFiles;
@property (nonatomic, readonly) BOOL hasValidSession;
+ (instancetype)loadSession;
- (void)save;
- (NSDictionary<NSString *, id> *)proofState;
- (void)applyProofPayload:(NSDictionary<NSString *, id> *)payload;
@end

@interface LaraAppleStore : NSObject
+ (instancetype)shared;
- (nullable LaraStoreSession *)currentSession;
- (void)signOut;
- (nullable LaraStoreSession *)signInWithAppleID:(NSString *)appleID
                                         password:(NSString *)password
                                             code:(NSString *)code
                                         progress:(nullable void (^)(NSString *message))progress
                                            error:(NSError * _Nullable * _Nullable)error;
- (nullable LaraPreparedDowngrade *)prepareDowngradeAdamID:(long long)adamID
                                        externalVersionID:(long long)externalVersionID
                                                bundleID:(NSString *)bundleID
                                                progress:(nullable void (^)(NSString *message))progress
                                                   error:(NSError * _Nullable * _Nullable)error;
- (nullable NSError *)installPreparedDowngrade:(LaraPreparedDowngrade *)prepared
                                      progress:(nullable void (^)(NSString *message))progress;
- (nullable NSError *)downgradeAppAdamID:(long long)adamID
                       externalVersionID:(long long)externalVersionID
                               bundleID:(NSString *)bundleID
                               progress:(nullable void (^)(NSString *message))progress;
@end

NS_ASSUME_NONNULL_END
