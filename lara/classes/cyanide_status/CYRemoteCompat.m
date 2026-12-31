//
//  CYRemoteCompat.m
//  lara — compatibility layer for ported status/theming/system tweaks.
//  Uses lara's RemoteCall primitive; contains no exploit code.
//
//  The helper implementation lives in CHRemote.m (shared with the Home /
//  SpringBoard ports). This file keeps the status-port session/lifecycle glue
//  and forwards every r_* helper to the namespaced ch_r_* implementation so
//  both halves use the same cached main-thread dispatch and error tracking.
//

#import "CYRemoteCompat.h"
#import "CYRemoteCompatBridge.h"
#import "themer.h"
#import "../../kexploit/TaskRop/RemoteCall.h"
#import "../../kexploit/krw_bridge.h"
#import "../../kexploit/decrypt.h"
#import "../../kexploit/utils.h"
#import "../../kexploit/pe/apfs.h"

#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <pthread.h>
#import <stdarg.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <unistd.h>
#import <errno.h>
#import <dispatch/dispatch.h>

NSString * const kSettingsSnowBoardLiteEnabled = @"SnowBoardLiteEnabled";
NSString * const kSettingsSnowBoardLiteSelectedThemeID = @"SnowBoardLiteSelectedThemeID";

static RemoteCall *gCYProc = nil;
static bool gCYProcOwned = false;
static pthread_mutex_t gCYProcLock = PTHREAD_MUTEX_INITIALIZER;
// Deferred explicit destroys: a RemoteCall that could not be detached/idle
// safely must stay retained until no session operation token or RPC can still
// reference it, otherwise ARC would release it immediately and run
// destroyRemoteCall synchronously on the cleanup queue (possibly after carrier
// suspend). Bounded retry drains when CHRemote reports idle.
static NSMutableArray *gCYDeferredDestroyProcs = nil;
static NSMutableArray *gCYLeakedDestroyProcs = nil;
static pthread_mutex_t gCYDeferredDestroyLock = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t gCYDeferredDestroyRunLock = PTHREAD_MUTEX_INITIALIZER;
static int gCYDeferredDestroyRetryAttempts = 0;
static void (*gCYDeferredDestroyScheduler)(void) = NULL;
static bool gCYDeferredDestroyPaused = false;

static void cy_leak_one_locked(RemoteCall *proc)
{
    if (!proc) return;
    if (!gCYLeakedDestroyProcs) {
        gCYLeakedDestroyProcs = [[NSMutableArray alloc] init];
    }
    if ([gCYLeakedDestroyProcs indexOfObjectIdenticalTo:proc] == NSNotFound) {
        [gCYLeakedDestroyProcs addObject:proc];
    }
}

void cy_set_deferred_destroy_scheduler(void (*scheduler)(void))
{
    pthread_mutex_lock(&gCYDeferredDestroyLock);
    gCYDeferredDestroyScheduler = scheduler;
    pthread_mutex_unlock(&gCYDeferredDestroyLock);
}

void cy_pause_deferred_remote_call_destroys(void)
{
    __atomic_store_n(&gCYDeferredDestroyPaused, true, __ATOMIC_SEQ_CST);
}

void cy_resume_deferred_remote_call_destroys(void)
{
    __atomic_store_n(&gCYDeferredDestroyPaused, false, __ATOMIC_SEQ_CST);
}

void cy_leak_deferred_remote_calls_at_suspend(void)
{
    // Close the destroy gate before taking the run lock so no drain can start
    // after this point; wait for an in-progress destroy to finish while the
    // carrier is still active.
    __atomic_store_n(&gCYDeferredDestroyPaused, true, __ATOMIC_SEQ_CST);
    pthread_mutex_lock(&gCYDeferredDestroyRunLock);
    NSArray *pending = nil;
    pthread_mutex_lock(&gCYDeferredDestroyLock);
    if (gCYDeferredDestroyProcs.count > 0) {
        pending = [gCYDeferredDestroyProcs copy];
        [gCYDeferredDestroyProcs removeAllObjects];
    }
    gCYDeferredDestroyRetryAttempts = 0;
    for (RemoteCall *old in pending) cy_leak_one_locked(old);
    pthread_mutex_unlock(&gCYDeferredDestroyLock);
    pthread_mutex_unlock(&gCYDeferredDestroyRunLock);
    if (pending.count > 0) {
        log_user("[RC] leaking %lu deferred RemoteCall session(s) at carrier suspend (no post-suspend destroy)\n",
                 (unsigned long)pending.count);
    }
}

static bool cy_destroy_allowed_now(void)
{
    if (__atomic_load_n(&gCYDeferredDestroyPaused, __ATOMIC_SEQ_CST)) return false;
    if (!ds_is_ready() || ds_is_carrier_suspended()) return false;
    if (!lara_ext_kernel_io_is_enabled()) return false;
    return true;
}

static void cy_schedule_deferred_destroy_drain(void)
{
    if (__atomic_load_n(&gCYDeferredDestroyPaused, __ATOMIC_SEQ_CST)) return;
    void (*scheduler)(void) = NULL;
    pthread_mutex_lock(&gCYDeferredDestroyLock);
    scheduler = gCYDeferredDestroyScheduler;
    pthread_mutex_unlock(&gCYDeferredDestroyLock);
    if (scheduler) scheduler();
}

void cy_drain_deferred_remote_calls(void)
{
    if (!cy_destroy_allowed_now()) return;
    pthread_mutex_lock(&gCYDeferredDestroyRunLock);
    if (!cy_destroy_allowed_now()) {
        pthread_mutex_unlock(&gCYDeferredDestroyRunLock);
        return;
    }
    pthread_mutex_lock(&gCYDeferredDestroyLock);
    NSArray *snapshot = gCYDeferredDestroyProcs.count > 0
        ? [gCYDeferredDestroyProcs copy] : nil;
    pthread_mutex_unlock(&gCYDeferredDestroyLock);
    if (snapshot.count == 0) {
        pthread_mutex_unlock(&gCYDeferredDestroyRunLock);
        return;
    }
    // Wait only for tokens/RPCs that retain each deferred proc, not unrelated
    // new-session operations sharing the global token counter.
    bool allIdle = true;
    for (RemoteCall *old in snapshot) {
        if (!ch_remote_proc_idle_timeout(old, 0.0)) {
            allIdle = false;
            break;
        }
    }
    if (!allIdle) {
        pthread_mutex_lock(&gCYDeferredDestroyLock);
        bool retry = (gCYDeferredDestroyProcs.count > 0 &&
                      gCYDeferredDestroyRetryAttempts < 40 &&
                      !__atomic_load_n(&gCYDeferredDestroyPaused, __ATOMIC_SEQ_CST));
        if (retry) gCYDeferredDestroyRetryAttempts++;
        pthread_mutex_unlock(&gCYDeferredDestroyLock);
        pthread_mutex_unlock(&gCYDeferredDestroyRunLock);
        if (retry) cy_schedule_deferred_destroy_drain();
        return;
    }
    NSArray *pending = nil;
    pthread_mutex_lock(&gCYDeferredDestroyLock);
    if (__atomic_load_n(&gCYDeferredDestroyPaused, __ATOMIC_SEQ_CST)) {
        pthread_mutex_unlock(&gCYDeferredDestroyLock);
        pthread_mutex_unlock(&gCYDeferredDestroyRunLock);
        return;
    }
    if (gCYDeferredDestroyProcs.count > 0) {
        // Re-check procs added after the snapshot before removing anything.
        NSMutableArray *ready = [NSMutableArray array];
        for (RemoteCall *old in gCYDeferredDestroyProcs) {
            if ([snapshot containsObject:old]) [ready addObject:old];
        }
        if (ready.count > 0) {
            pending = [ready copy];
            [gCYDeferredDestroyProcs removeObjectsInArray:ready];
        }
    }
    gCYDeferredDestroyRetryAttempts = 0;
    pthread_mutex_unlock(&gCYDeferredDestroyLock);
    if (pending.count == 0) {
        pthread_mutex_unlock(&gCYDeferredDestroyRunLock);
        return;
    }
    NSMutableArray *still = nil;
    for (RemoteCall *old in pending) {
        if (!cy_destroy_allowed_now()) {
            if (!still) still = [[NSMutableArray alloc] init];
            [still addObject:old];
            continue;
        }
        if (ch_remote_copy_session() == old) {
            (void)ch_remote_detach_session_timeout(0.0);
        }
        RemoteCall *bound = ch_remote_copy_session();
        if (bound == old || !ch_remote_proc_idle_timeout(old, 0.0)) {
            bound = nil;
            if (!still) still = [[NSMutableArray alloc] init];
            [still addObject:old];
            continue;
        }
        bound = nil;
        @try {
            [old destroyRemoteCall];
        } @catch (NSException *ex) {
            (void)ex;
            // Never let ARC release a partially-destroyed RemoteCall and run
            // destroyRemoteCall again off cleanupQueue / post-suspend.
            pthread_mutex_lock(&gCYDeferredDestroyLock);
            cy_leak_one_locked(old);
            pthread_mutex_unlock(&gCYDeferredDestroyLock);
        }
    }
    if (still.count > 0) {
        bool retry = false;
        pthread_mutex_lock(&gCYDeferredDestroyLock);
        if (!cy_destroy_allowed_now()) {
            for (RemoteCall *old in still) cy_leak_one_locked(old);
        } else {
            if (!gCYDeferredDestroyProcs) {
                gCYDeferredDestroyProcs = [[NSMutableArray alloc] init];
            }
            for (RemoteCall *old in still) {
                if ([gCYDeferredDestroyProcs indexOfObjectIdenticalTo:old] == NSNotFound) {
                    [gCYDeferredDestroyProcs addObject:old];
                }
            }
            retry = (gCYDeferredDestroyProcs.count > 0 &&
                     gCYDeferredDestroyRetryAttempts < 40);
            if (retry) gCYDeferredDestroyRetryAttempts++;
        }
        pthread_mutex_unlock(&gCYDeferredDestroyLock);
        if (retry) cy_schedule_deferred_destroy_drain();
    }
    pthread_mutex_unlock(&gCYDeferredDestroyRunLock);
}

static void cy_defer_destroy_remote_call(RemoteCall *proc)
{
    if (!proc) return;
    pthread_mutex_lock(&gCYDeferredDestroyLock);
    if (!gCYDeferredDestroyProcs) {
        gCYDeferredDestroyProcs = [[NSMutableArray alloc] init];
    }
    if ([gCYDeferredDestroyProcs indexOfObjectIdenticalTo:proc] == NSNotFound) {
        [gCYDeferredDestroyProcs addObject:proc];
    }
    gCYDeferredDestroyRetryAttempts = 0;
    pthread_mutex_unlock(&gCYDeferredDestroyLock);
    log_user("[RC] deferring RemoteCall destroy until CHRemote is idle\n");
    cy_schedule_deferred_destroy_drain();
}
static bool gCYVarRW = false;
static bool gCYQuiesced = false;
static RemoteCallInitFailure gCYFailure = RemoteCallInitFailureNone;
static uint32_t gCYFailurePid = 0;

void cy_set_external_proc(RemoteCall *proc)
{
    RemoteCall *oldProc = nil;
    bool oldOwned = false;
    pthread_mutex_lock(&gCYProcLock);
    oldProc = gCYProc;
    oldOwned = gCYProcOwned;
    gCYProc = proc;
    gCYProcOwned = false;
    gCYFailure = RemoteCallInitFailureNone;
    pthread_mutex_unlock(&gCYProcLock);
    if (proc && [proc.processName isEqualToString:@"SpringBoard"]) {
        themer_note_session((int)proc.pid, proc.taskAddr);
    }
    // Keep the shared helper session on the same process (idempotent).
    // Do not reopen the lifecycle drain gate here: this function is called
    // from admitted operations, and a concurrent teardown that set gOpDraining
    // must not have its gate reopened underneath it.
    ch_remote_set_session(proc);
    // Only a C-owned old session may enter the C deferred-destroy list;
    // external sessions are owned and destroyed by Swift.
    if (oldProc && oldProc != proc && oldOwned &&
        (!cy_destroy_allowed_now() ||
         !ch_remote_proc_idle_timeout(oldProc, 0.0))) {
        cy_defer_destroy_remote_call(oldProc);
    }
    oldProc = nil;
}

void cy_set_var_rw(int ready)
{
    gCYVarRW = ready != 0;
}

// Wait for any in-flight ported RemoteCall (NSBar/StatBar timers etc.) and
// detach the external process pointer before the session is destroyed.
// Without this, background teardown could race an in-flight call and leave
// SpringBoard/lara wedged.
void cy_quiesce_external_proc(void)
{
    __atomic_store_n(&gCYQuiesced, true, __ATOMIC_SEQ_CST);
    // Wait (briefly bounded) for an in-flight direct-address call and drain
    // whole SpringBoard operations before clearing/destroying the session.
    // Swift already ran its bounded operation drain before this point; keep
    // this grace short so a stuck RPC holding gRemoteCallLock cannot delay
    // carrier/teardown cleanup. The gate still closes and quiesce is marked
    // even on timeout.
    pthread_mutex_lock(&gCYProcLock);
    pthread_mutex_unlock(&gCYProcLock);
    (void)ch_remote_quiesce_timeout(true, 0.10);
}

void cy_resume_external_proc(void)
{
    __atomic_store_n(&gCYQuiesced, false, __ATOMIC_SEQ_CST);
    (void)ch_remote_quiesce_timeout(false, 0.25);
    // Safe no-op if no session is bound yet; callers bind then call again.
    ch_remote_end_drain();
}

void cy_clear_external_proc_preserving_theme(bool preserveTheme)
{
    // Teardown must not wait on gRemoteCallLock after a drain timeout: a stuck
    // RPC can hold it for its full timeout. Close admission and mark quiesced
    // nonblocking, then clear the global binding under gCHRemoteLock only.
    // In-flight callers retain their own strong RemoteCall reference, and the
    // Swift cleanup path defers destroy unless drain + detach both succeed.
    __atomic_store_n(&gCYQuiesced, true, __ATOMIC_SEQ_CST);
    if (!ch_remote_is_quiesced()) {
        (void)ch_remote_quiesce_timeout(true, 0.0);
    }
    pthread_mutex_lock(&gCYProcLock);
    RemoteCall *cur = gCYProc;
    bool curOwned = gCYProcOwned;
    gCYProc = nil;
    gCYProcOwned = false;
    pthread_mutex_unlock(&gCYProcLock);
    RemoteCall *shared = ch_remote_copy_session();
    RemoteCall *active = cur ?: shared;
    bool keepTheme = preserveTheme && active != nil && !active.isBroken && active.isTargetAlive;
    if (!keepTheme) {
        // SpringBoard pid/task changed, session is broken, or explicit teardown:
        // drop cached remote pointers so later runs never touch stale objects.
        themer_forget_remote_state();
    }
    bool detached = ch_remote_detach_session_timeout(0.0);
    bool destroyAllowed = detached && cy_destroy_allowed_now();
    if (cur && curOwned &&
        (!destroyAllowed || !ch_remote_proc_idle_timeout(cur, 0.0))) {
        // Avoid dropping the last strong ref of a C-owned proc while an
        // RPC/token can still use it, or while carrier/teardown is unsafe.
        cy_defer_destroy_remote_call(cur);
    }
    // External (Swift-owned) shared sessions are deferred/destroyed by Swift;
    // holding the strong snapshot until here keeps detach safe without double
    // ownership.
    shared = nil;
}

void cy_clear_external_proc_if_matches(RemoteCall *proc, bool preserveTheme)
{
    if (!proc) return;
    pthread_mutex_lock(&gCYProcLock);
    RemoteCall *cur = gCYProc;
    pthread_mutex_unlock(&gCYProcLock);
    RemoteCall *shared = ch_remote_copy_session();
    if (cur != proc && shared != proc) return;
    cy_clear_external_proc_preserving_theme(preserveTheme);
}

void cy_clear_external_proc(void)
{
    cy_clear_external_proc_preserving_theme(false);
}

uint64_t do_remote_call_stable(int timeout, const char *name,
                               uint64_t x0, uint64_t x1, uint64_t x2, uint64_t x3,
                               uint64_t x4, uint64_t x5, uint64_t x6, uint64_t x7)
{
    return ch_r_dlsym_call(timeout, name, x0, x1, x2, x3, x4, x5, x6, x7);
}

uint64_t do_remote_call_stable_addr(int timeout, uint64_t pcAddr, const char *name,
                                    uint64_t x0, uint64_t x1, uint64_t x2, uint64_t x3,
                                    uint64_t x4, uint64_t x5, uint64_t x6, uint64_t x7)
{
    if (__atomic_load_n(&gCYQuiesced, __ATOMIC_SEQ_CST)) return 0;
    return ch_r_call_addr(timeout, pcAddr, name, x0, x1, x2, x3, x4, x5, x6, x7);
}

int init_remote_call(const char *process, bool useMigFilterBypass)
{
    if (!process || !process[0]) {
        gCYFailure = RemoteCallInitFailureProcessMissing;
        return -1;
    }
    gCYFailure = RemoteCallInitFailureNone;
    gCYFailurePid = 0;
    if (!ds_is_ready()) {
        gCYFailure = RemoteCallInitFailureKRWUnavailable;
        return -1;
    }
    if (proc_find_by_name(process) == 0) {
        gCYFailure = RemoteCallInitFailureProcessMissing;
        return -1;
    }
    RemoteCall *proc = [[RemoteCall alloc] initWithProcess:@(process)
                                         useMigFilterBypass:useMigFilterBypass];
    if (!proc) {
        gCYFailure = RemoteCallInitFailureOther;
        return -1;
    }
    pthread_mutex_lock(&gCYProcLock);
    RemoteCall *oldProc = gCYProc;
    bool oldOwned = gCYProcOwned;
    gCYProc = proc;
    gCYProcOwned = true;
    pthread_mutex_unlock(&gCYProcLock);
    if (oldProc && oldOwned) {
        bool oldDetached = true;
        RemoteCall *bound = ch_remote_copy_session();
        if (bound == oldProc) {
            oldDetached = ch_remote_detach_session_timeout(0.05);
        }
        bound = nil;
        // Require per-proc token + RPC idle in BOTH branches: detach only
        // waits on gRemoteCallLock, not on cleanup operation tokens.
        bool oldIdle = oldDetached && cy_destroy_allowed_now() &&
                       ch_remote_proc_idle_timeout(oldProc, 0.05);
        if (oldIdle) {
            [oldProc destroyRemoteCall];
        } else {
            // Old session still has a live RPC/operation token; retain it in
            // the deferred list instead of letting ARC dealloc it now.
            cy_defer_destroy_remote_call(oldProc);
        }
    }
    __atomic_store_n(&gCYQuiesced, false, __ATOMIC_SEQ_CST);
    // Do not reopen the lifecycle operation-drain gate here: init_remote_call
    // can run inside an admitted operation (e.g. cy_begin_sb), and a concurrent
    // teardown that set gOpDraining must not have admission reopened underneath
    // it. Only explicit foreground resume / rcinit paths call
    // ch_remote_end_drain() after binding the session.
    ch_remote_clear_quiesced();
    ch_remote_set_session(proc);
    return 0;
}

int init_remote_call_with_first_exception_timeout(const char *process, bool useMigFilterBypass, int timeoutMS)
{
    (void)timeoutMS;
    return init_remote_call(process, useMigFilterBypass);
}

int init_remote_call_original_thread_only_with_first_exception_timeout(const char *process, bool useMigFilterBypass, int timeoutMS)
{
    (void)timeoutMS;
    return init_remote_call(process, useMigFilterBypass);
}

int destroy_remote_call(void)
{
    pthread_mutex_lock(&gCYProcLock);
    RemoteCall *proc = gCYProc;
    bool owned = gCYProcOwned;
    gCYProc = nil;
    gCYProcOwned = false;
    pthread_mutex_unlock(&gCYProcLock);
    bool detached = true;
    if (proc && owned) {
        RemoteCall *bound = ch_remote_copy_session();
        if (bound == proc) {
            detached = ch_remote_detach_session_timeout(0.25);
        }
        bound = nil;
        // Detach only waits on gRemoteCallLock; also require the per-proc
        // token count and RPC lock to be idle before destroy in all cases.
        if (detached) {
            detached = cy_destroy_allowed_now() &&
                       ch_remote_proc_idle_timeout(proc, 0.25);
        }
    }
    if (proc && owned) {
        if (detached) {
            [proc destroyRemoteCall];
        } else {
            // A stuck RPC or session operation token may still reference proc;
            // retain it until CHRemote reports idle instead of letting ARC
            // run destroyRemoteCall on release.
            cy_defer_destroy_remote_call(proc);
        }
    }
    proc = nil;
    cy_drain_deferred_remote_calls();
    return 0;
}

void abandon_remote_call(void)
{
    RemoteCall *oldProc = nil;
    bool oldOwned = false;
    pthread_mutex_lock(&gCYProcLock);
    oldProc = gCYProc;
    oldOwned = gCYProcOwned;
    gCYProc = nil;
    gCYProcOwned = false;
    pthread_mutex_unlock(&gCYProcLock);
    bool detached = true;
    RemoteCall *bound = ch_remote_copy_session();
    if (oldProc && bound == oldProc) {
        detached = ch_remote_detach_session_timeout(0.25);
    }
    bound = nil;
    if (oldProc && oldOwned) {
        // Respect detach failure: a still-bound session or live RPC/token
        // must keep the object retained until CHRemote reports idle.
        if (detached && cy_destroy_allowed_now() &&
            ch_remote_proc_idle_timeout(oldProc, 0.0)) {
            [oldProc destroyRemoteCall];
        } else {
            cy_defer_destroy_remote_call(oldProc);
        }
    }
    oldProc = nil;
}

bool remote_call_has_local_state(void) { return gCYProc != nil; }
void remote_call_set_next_init_target_threads(const char *process, int count) { (void)process; (void)count; }
void remote_call_set_next_init_original_thread(void) { rc_set_next_init_no_synthetic(1); }
void remote_call_set_verbose(bool on) { (void)on; }
int remote_call_last_init_injected(void) { return 1; }
uint64_t remote_call_last_init_trap_ms(void) { return 0; }
int remote_call_current_pid(void)
{
    // The shared CHRemote session is the authoritative binding (Tweak Loader
    // and SnowBoard Lite bind it directly, not only via gCYProc).
    RemoteCall *p = ch_remote_copy_session();
    if (!p) {
        pthread_mutex_lock(&gCYProcLock);
        p = gCYProc;
        pthread_mutex_unlock(&gCYProcLock);
    }
    return p ? (int)p.pid : 0;
}
uint64_t remote_call_current_process_generation(void)
{
    // Use the shared monotonic generation: it survives a same-SpringBoard
    // session handoff (background/foreground) and increments on a respawn,
    // unlike hashing a RemoteCall object address that malloc may reuse.
    RemoteCall *p = ch_remote_copy_session();
    if (!p) return 0;
    return ch_remote_call_current_process_generation();
}
bool remote_call_current_success(void)
{
    RemoteCall *p = ch_remote_copy_session();
    return (gCYProc != nil || p != nil) && ch_r_last_call_ok();
}
bool remote_call_last_call_ok(void) { return ch_r_last_call_ok(); }
uint64_t remote_call_total_calls(void) { return ch_r_perf_round_trips(); }
bool remote_call_uses_vphone_bridge(void) { return false; }
RemoteCallInitFailure remote_call_last_init_failure(void) { return gCYFailure; }
uint32_t remote_call_last_init_failure_pid(void) { return gCYFailurePid; }

const char *remote_call_init_failure_description(RemoteCallInitFailure failure)
{
    switch (failure) {
        case RemoteCallInitFailureNone: return "none";
        case RemoteCallInitFailureKRWUnavailable: return "kernel access is not ready";
        case RemoteCallInitFailureProcessMissing: return "process not running";
        case RemoteCallInitFailureInvalidTask: return "invalid task";
        case RemoteCallInitFailureExceptionPort: return "exception port unavailable";
        case RemoteCallInitFailureTaskGuard: return "task guard unavailable";
        case RemoteCallInitFailureLocalThread: return "local thread setup failed";
        case RemoteCallInitFailureNoTargetThreads: return "no target threads";
        case RemoteCallInitFailureFirstExceptionTimeout: return "first exception timed out";
        case RemoteCallInitFailureLifecycleGated: return "app left foreground";
        case RemoteCallInitFailureHelperWedged: return "remote-call helper wedged";
        default: return "remote call init failed";
    }
}

bool remote_read(uint64_t src, void *dst, uint64_t size) { return ch_remote_read(src, dst, size); }
uint64_t remote_read64(uint64_t src) { return ch_remote_read64(src); }
bool remote_write(uint64_t dst, const void *src, uint64_t size) { return ch_remote_write(dst, src, size); }
bool remote_write64(uint64_t dst, uint64_t val) { return ch_remote_write64(dst, val); }
bool remote_writeStr(uint64_t dst, const char *str) { return ch_remote_writeStr(dst, str); }

void log_user(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    vprintf(fmt, ap);
    va_end(ap);
    fflush(stdout);
}

// ---- Helper forwards -----------------------------------------------------

bool r_last_call_ok(void) { return ch_r_last_call_ok(); }
bool r_last_main_ok(void) { return ch_r_last_main_ok(); }
bool r_last_main_sent(void) { return ch_r_last_main_sent(); }
bool r_last_async_maybe_ran(void) { return ch_r_last_async_maybe_ran(); }

uint32_t r_settle_us(uint32_t usec) { return ch_r_settle_us(usec); }
void r_settle_set_mode(int mode) { ch_r_settle_set_mode(mode); }
int r_settle_get_mode(void) { return ch_r_settle_get_mode(); }
void r_perf_report(const char *label) { ch_r_perf_report(label); }
void r_perf_reset(void) { ch_r_perf_reset(); }
uint64_t r_perf_round_trips(void) { return ch_r_perf_round_trips(); }
void r_perf_snapshot(RPerfSnapshot *out) { ch_r_perf_snapshot((void *)out); }

bool r_is_objc_ptr(uint64_t ptr) { return ch_r_is_objc_ptr(ptr); }

uint64_t r_dlsym_call(int timeout, const char *fnName,
                      uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3,
                      uint64_t a4, uint64_t a5, uint64_t a6, uint64_t a7)
{
    return ch_r_dlsym_call(timeout, fnName, a0, a1, a2, a3, a4, a5, a6, a7);
}

uint64_t r_alloc_str(const char *s) { return ch_r_alloc_str(s); }
void r_free(uint64_t ptr) { ch_r_free(ptr); }
uint64_t r_sel(const char *name) { return ch_r_sel(name); }
uint64_t r_class(const char *name) { return ch_r_class(name); }
uint64_t r_msg(uint64_t obj, uint64_t sel,
               uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3)
{
    return ch_r_msg(obj, sel, a0, a1, a2, a3);
}
uint64_t r_msg2(uint64_t obj, const char *selName,
                uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3)
{
    return ch_r_msg2(obj, selName, a0, a1, a2, a3);
}
uint64_t r_msg_main_raw(uint64_t obj, uint64_t sel,
                        const void *a0, size_t a0Size,
                        const void *a1, size_t a1Size,
                        const void *a2, size_t a2Size,
                        const void *a3, size_t a3Size)
{
    return ch_r_msg_main_raw(obj, sel, a0, a0Size, a1, a1Size, a2, a2Size, a3, a3Size);
}
uint64_t r_msg2_main_raw(uint64_t obj, const char *selName,
                         const void *a0, size_t a0Size,
                         const void *a1, size_t a1Size,
                         const void *a2, size_t a2Size,
                         const void *a3, size_t a3Size)
{
    return ch_r_msg2_main_raw(obj, selName, a0, a0Size, a1, a1Size, a2, a2Size, a3, a3Size);
}
uint64_t r_msg_main(uint64_t obj, uint64_t sel,
                    uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3)
{
    return ch_r_msg_main(obj, sel, a0, a1, a2, a3);
}
uint64_t r_msg2_main(uint64_t obj, const char *selName,
                     uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3)
{
    return ch_r_msg2_main(obj, selName, a0, a1, a2, a3);
}
bool r_msg2_main_async(uint64_t obj, const char *selName,
                       uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3)
{
    return ch_r_msg2_main_async(obj, selName, a0, a1, a2, a3);
}
bool r_msg2_main_raw_async(uint64_t obj, const char *selName,
                           const void *a0, size_t a0Size,
                           const void *a1, size_t a1Size,
                           const void *a2, size_t a2Size,
                           const void *a3, size_t a3Size)
{
    return ch_r_msg2_main_raw_async(obj, selName, a0, a0Size, a1, a1Size, a2, a2Size, a3, a3Size);
}
bool r_msg2_main_struct_ret(uint64_t obj, const char *selName,
                            void *outBuf, size_t outSize,
                            const void *a0, size_t a0Size,
                            const void *a1, size_t a1Size,
                            const void *a2, size_t a2Size,
                            const void *a3, size_t a3Size)
{
    return ch_r_msg2_main_struct_ret(obj, selName, outBuf, outSize,
                                     a0, a0Size, a1, a1Size, a2, a2Size, a3, a3Size);
}
int r_invoke_after_delay(uint64_t obj, const char *selName, const void *a0, size_t a0Size, double delay)
{
    return ch_r_invoke_after_delay(obj, selName, a0, a0Size, delay);
}
uint64_t r_perform_main(uint64_t obj, uint64_t sel, uint64_t object, bool wait)
{
    return ch_r_perform_main(obj, sel, object, wait);
}
uint64_t r_cfstr(const char *s) { return ch_r_cfstr(s); }
uint64_t r_nsstr_retained(const char *s) { return ch_r_nsstr_retained(s); }
bool r_responds(uint64_t obj, const char *selName) { return ch_r_responds(obj, selName); }
bool r_responds_main(uint64_t obj, const char *selName) { return ch_r_responds_main(obj, selName); }
uint64_t r_ivar_value(uint64_t obj, const char *ivarName) { return ch_r_ivar_value(obj, ivarName); }
uint64_t r_msg2_main_retained(uint64_t obj, const char *selName)
{
    return ch_r_msg2_main_retained(obj, selName);
}
void r_release(uint64_t obj) { ch_r_release(obj); }
int r_array_items_of_class(uint64_t array, uint64_t cls, uint64_t *out, int cap)
{
    return ch_r_array_items_of_class(array, cls, out, cap);
}
uint64_t r_invocation_retained(uint64_t sample, const char *selName,
                               const void *arg, size_t argSize)
{
    return ch_r_invocation_retained(sample, selName, arg, argSize);
}
bool r_invocation_invoke_main(uint64_t inv, uint64_t target)
{
    return ch_r_invocation_invoke_main(inv, target);
}
bool r_read_nsstring(uint64_t str, char *out, size_t outLen)
{
    return ch_r_read_nsstring(str, out, outLen);
}

// ---- file-system / platform shims --------------------------------------

int check_sandbox_var_rw(void)
{
    if (gCYVarRW) return 0;
    if (access("/private/var/mobile/Library/Preferences", R_OK | W_OK | X_OK) == 0) return 0;
    return -1;
}

bool cy_prepare_var_rw(void)
{
    if (gCYVarRW) return true;
    if (check_sandbox_var_rw() == 0) { gCYVarRW = true; return true; }
    return false;
}

int borrow_sandbox_ext(const char *donor) { (void)donor; return check_sandbox_var_rw(); }
int patch_sandbox_ext(void) { return check_sandbox_var_rw(); }
bool krw_persistence_consume_launchd_root_file_token(void) { return check_sandbox_var_rw() == 0; }

int vnode_apfs_chmod(const char *path, mode_t mode)
{
    if (!path) return -1;
    if (ds_is_ready()) {
        int r = apfs_mod(path, mode);
        if (r == 0) return 0;
    }
    return chmod(path, mode);
}

int vnode_apfs_chown(const char *path, uid_t uid, gid_t gid)
{
    if (!path) return -1;
    if (ds_is_ready()) {
        int r = apfs_own(path, uid, gid);
        if (r == 0) return 0;
    }
    return chown(path, uid, gid);
}

bool excport_gate_blocked(void) { return false; }
