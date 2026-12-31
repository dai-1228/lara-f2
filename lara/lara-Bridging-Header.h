//
//  lara-Bridging-Header.h
//  lara
//

@import UIKit;
#import <Foundation/Foundation.h>

#import "krw_bridge.h"
#import "offsets.h"
#import "offsets_profile.h"
#import "utils.h"
#import "vnode.h"
#import "apfs.h"
#import "vfs.h"
#import "sbx.h"
#import "IconServices.h"
#import "rc.h"
#import "RemoteCall.h"
#import "rctest.h"
#import "decrypt.h"
#import "persistence.h"
#import "ota.h"
#import "screentime.h"
#import "classes/cyanide_home/CHome.h"
#import "classes/TweakLoader.h"
void cy_clear_external_proc(void);
void cy_clear_external_proc_preserving_theme(bool preserveTheme);
void cy_clear_external_proc_if_matches(RemoteCall * _Nullable proc, bool preserveTheme);
void cy_quiesce_external_proc(void);
void cy_resume_external_proc(void);
void cy_stop_all_status_overlays(void);
bool ch_remote_begin_operation(void);
void ch_remote_end_operation(void);
void ch_remote_begin_drain(void);
void ch_remote_wait_drain(void);
bool ch_remote_wait_drain_bounded(double timeoutSeconds);
bool ch_remote_wait_drain_timeout(double timeoutSeconds);
int ch_remote_active_operation_count(void);
void ch_remote_end_drain(void);
bool ch_remote_quiesce_timeout(bool on, double timeoutSeconds);
bool ch_remote_detach_session_timeout(double timeoutSeconds);
bool ch_remote_rpc_idle_timeout(double timeoutSeconds);
bool ch_remote_proc_idle_timeout(RemoteCall * _Nullable proc, double timeoutSeconds);
RemoteCall * _Nullable ch_remote_copy_session(void) __attribute__((ns_returns_retained));
bool ch_remote_session_is_broken(void);
void cy_drain_deferred_remote_calls(void);
void cy_set_deferred_destroy_scheduler(void (*scheduler)(void));
void cy_pause_deferred_remote_call_destroys(void);
void cy_resume_deferred_remote_call_destroys(void);
void cy_leak_deferred_remote_calls_at_suspend(void);

#import <zlib.h>

long findcachedataoff(const char *mgkey);
void LaraClearIconCache(void);

@interface UIDevice(Private)
+ (BOOL)_hasHomeButton;
@end

void test(NSString *path);

NS_ASSUME_NONNULL_BEGIN

@interface VarCleanBridge : NSObject

+ (NSDictionary *)loadRulesNamed:(NSString *)resourceName
                        inBundle:(NSBundle *)bundle
                           error:(NSError * _Nullable * _Nullable)error;

+ (BOOL)probePathExists:(NSString *)path
            isDirectory:(BOOL *)isDirectory
              isSymlink:(BOOL *)isSymlink;

@end

NS_ASSUME_NONNULL_END
