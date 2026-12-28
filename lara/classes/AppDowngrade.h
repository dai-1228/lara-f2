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

@interface LaraAppDowngrade : NSObject
+ (void)setLogHandler:(void (^ _Nullable)(NSString *message))handler;
+ (void)loadInstalledAppsWithCompletion:(void (^)(NSArray<LaraDowngradeApp *> *apps))completion;
+ (void)lookupAdamIDForBundleID:(NSString *)bundleID completion:(void (^)(long long adamID, NSError * _Nullable error))completion;
+ (void)lookupAppInfoForAdamID:(long long)adamID completion:(void (^)(NSString * _Nullable bundleID, NSString * _Nullable name, NSError * _Nullable error))completion;
+ (void)fetchVersionsForAdamID:(long long)adamID completion:(void (^)(NSArray<LaraDowngradeVersion *> * _Nullable versions, NSError * _Nullable error))completion;
+ (void)downgradeAppWithAdamID:(long long)adamID externalVersionID:(long long)externalVersionID bundleID:(NSString *)bundleID completion:(void (^)(NSError * _Nullable error))completion;
+ (void)installedVersionForBundleID:(NSString *)bundleID completion:(void (^)(NSString * _Nullable version, long long externalVersionID, BOOL installed))completion;
@end

NS_ASSUME_NONNULL_END
