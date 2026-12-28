#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface LaraDowngradeApp : NSObject
@property (nonatomic, copy) NSString *bundleID;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *version;
@property (nonatomic, copy) NSString *build;
@property (nonatomic, assign) long long adamID;
@property (nonatomic, assign) long long externalVersionID;
@property (nonatomic, copy) NSString *bundlePath;
@property (nonatomic, strong, nullable) UIImage *icon;
@end

@interface LaraDowngradeVersion : NSObject
@property (nonatomic, copy) NSString *displayVersion;
@property (nonatomic, copy) NSString *build;
@property (nonatomic, assign) long long externalVersionID;
@property (nonatomic, assign) unsigned long long size;
@property (nonatomic, copy) NSString *date;
@end

@interface LaraStoreAccount : NSObject
@property (nonatomic, copy) NSString *appleID;
@property (nonatomic, copy) NSString *displayName;
@property (nonatomic, copy) NSString *storeFront;
@end

@interface LaraPreparedDowngrade : NSObject
@property (nonatomic, copy) NSString *ipaPath;
@property (nonatomic, copy) NSString *appName;
@property (nonatomic, copy) NSString *bundleID;
@property (nonatomic, copy) NSString *version;
@end

@interface LaraAppDowngrade : NSObject
+ (void)setLogHandler:(void (^ _Nullable)(NSString *message))handler;
+ (void)loadInstalledAppsWithCompletion:(void (^)(NSArray<LaraDowngradeApp *> *apps))completion;
+ (void)lookupAdamIDForBundleID:(NSString *)bundleID completion:(void (^)(long long adamID, NSError * _Nullable error))completion;
+ (void)lookupAppInfoForAdamID:(long long)adamID completion:(void (^)(NSString * _Nullable bundleID, NSString * _Nullable name, NSError * _Nullable error))completion;
+ (void)fetchVersionsForAdamID:(long long)adamID completion:(void (^)(NSArray<LaraDowngradeVersion *> * _Nullable versions, NSError * _Nullable error))completion;
+ (void)installedVersionForBundleID:(NSString *)bundleID completion:(void (^)(NSString * _Nullable version, long long externalVersionID, BOOL installed))completion;
+ (void)currentAccountWithCompletion:(void (^)(LaraStoreAccount * _Nullable account))completion;
+ (void)signInWithAppleID:(NSString *)appleID
                 password:(NSString *)password
                     code:(NSString *)code
                 progress:(void (^ _Nullable)(NSString *message))progress
               completion:(void (^)(LaraStoreAccount * _Nullable account, NSError * _Nullable error))completion;
+ (void)signOut;
+ (void)installStateForBundleID:(NSString *)bundleID completion:(void (^)(BOOL installed, BOOL placeholder))completion;
+ (void)uninstallAppForBundleID:(NSString *)bundleID completion:(void (^)(BOOL success))completion;
+ (void)prepareDowngradeForAdamID:(long long)adamID
                         versionID:(long long)versionID
                          bundleID:(NSString *)bundleID
                          progress:(void (^ _Nullable)(NSString *message))progress
                        completion:(void (^)(LaraPreparedDowngrade * _Nullable prepared, NSError * _Nullable error))completion;
+ (void)installPreparedDowngrade:(LaraPreparedDowngrade *)prepared
                        progress:(void (^ _Nullable)(NSString *message))progress
                      completion:(void (^)(NSError * _Nullable error))completion;
+ (void)downgradeAppWithAdamID:(long long)adamID
             externalVersionID:(long long)externalVersionID
                     bundleID:(NSString *)bundleID
                     progress:(void (^ _Nullable)(NSString *message))progress
                   completion:(void (^)(NSError * _Nullable error))completion;
+ (void)downgradeAppWithAdamID:(long long)adamID externalVersionID:(long long)externalVersionID bundleID:(NSString *)bundleID completion:(void (^)(NSError * _Nullable error))completion;
@end

NS_ASSUME_NONNULL_END
