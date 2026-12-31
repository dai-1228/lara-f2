//
//  laramgr.swift
//  lara
//
//  Created by ruter on 23.03.26.
//

import Combine
import Foundation
import Darwin
import notify
import UIKit
import QuartzCore
import WebKit

private func loadMutablePropertyListDictionary(from url: URL) throws -> NSMutableDictionary {
    let data = try Data(contentsOf: url)
    var format = PropertyListSerialization.PropertyListFormat.binary
    let plist = try PropertyListSerialization.propertyList(
        from: data,
        options: [.mutableContainersAndLeaves],
        format: &format
    )
    guard let dict = plist as? NSMutableDictionary else {
        throw "Property list root is not a dictionary."
    }
    return dict
}

private func clearImmutableForOverwriteIfNeeded(path: String) -> String? {
    let majorVersion = ProcessInfo.processInfo.operatingSystemVersion.majorVersion

    if majorVersion >= 17 {
        let fm = FileManager.default
        if fm.isWritableFile(atPath: path) { return nil }
        let r1 = path.withCString { apfs_own($0, 501, 501) }
        let r2 = path.withCString { apfs_mod($0, UInt16(S_IFREG | 0o644)) }
        if r1 != 0 || r2 != 0 {
            return "apfs_own/apfs_mod failed: own=\(r1) mod=\(r2)"
        }
        return nil
    }

    guard majorVersion == 16 else { return nil }

    let fm = FileManager.default
    guard let attributes = try? fm.attributesOfItem(atPath: path) else { return nil }

    var updates: [FileAttributeKey: Any] = [:]
    if (attributes[.immutable] as? NSNumber)?.boolValue == true {
        updates[.immutable] = false
    }
    if (attributes[.appendOnly] as? NSNumber)?.boolValue == true {
        updates[.appendOnly] = false
    }
    guard !updates.isEmpty else { return nil }

    do {
        try fm.setAttributes(updates, ofItemAtPath: path)
        return nil
    } catch {
        return "clear immutable failed: \(error.localizedDescription)"
    }
}

private func laraDeferredDestroyScheduler() {
    laramgr.shared.scheduleDeferredRemoteCallDrain()
}

class laramgr: ObservableObject {
    // Not observed by any view; keeping it out of @Published avoids invalidating
    // every mgr observer on each log line. Bounded because LogsView uses lara.log.
    var log: String = ""
    // Throttled/batched log + progress pipeline (background -> main UI).
    private let pendingLogLock = NSLock()
    private var pendingLogLines: [String] = []
    private var logFlushScheduled = false
    private var lastProgressUI: Double = 0.0
    private var lastStatusUI: String = ""
    private var lastProgressDispatch: CFTimeInterval = 0.0
    private var rcInitSeq: Int = 0
    @Published var hasOffsets: Bool = false
    @Published var dsrunning: Bool = false
    @Published var dsready: Bool = false
    @Published var dsattempted: Bool = false
    @Published var dsfailed: Bool = false
    @Published var dsprogress: Double = 0.0
    @Published var dsstatus: String = ""
    @Published var kernbase: UInt64 = 0
    @Published var kernslide: UInt64 = 0
    
    @Published var kaccessready: Bool = false
    @Published var kaccesserror: String?
    @Published var fileopinprogress: Bool = false
    @Published var testresult: String?
    #if !DISABLE_REMOTECALL
    @Published var rcrunning: Bool = false
    @Published var eligibilitystate: Bool?
    @Published var eu1progress: Double = 0.0
    @Published var eu1running: Bool = false
    @Published var eu2progress: Double = 0.0
    @Published var eu2running: Bool = false
    @Published var rcLastError: String?
    #endif
    
    @Published var vfsready: Bool = false
    @Published var vfsinitlog: String = ""
    @Published var vfsattempted: Bool = false
    @Published var vfsfailed: Bool = false
    @Published var vfsrunning: Bool = false
    @Published var vfsprogress: Double = 0.0
    @Published var sbxready: Bool = false
    @Published var sbxattempted: Bool = false
    @Published var sbxfailed: Bool = false
    @Published var sbxrunning: Bool = false
    @Published var rcready: Bool = false
    @Published var rcfailed: Bool = false
    @Published var showrespring: Bool = false
    
    @Published var showLogs: Bool = false
    @Published var appInBackground: Bool = false
    @Published var profileReady: Bool = false
    @Published var mteSafeMode: Bool = false
    @Published var mteDegradedMode: Bool = false
    
    var sbProc: RemoteCall?
    var ytProc: RemoteCall?
    private let cleanupQueue = DispatchQueue(label: "com.roooot.lara.cleanup")
    private let lifecycleLock = NSLock()
    private var _lifecycleGeneration: UInt64 = 0
    var lifecycleGeneration: UInt64 {
        get {
            lifecycleLock.lock(); defer { lifecycleLock.unlock() }
            return _lifecycleGeneration
        }
        set {
            lifecycleLock.lock(); _lifecycleGeneration = newValue; lifecycleLock.unlock()
        }
    }
    private func bumpLifecycleGeneration() {
        lifecycleLock.lock()
        _lifecycleGeneration &+= 1
        lifecycleLock.unlock()
    }

    // Tracks an in-flight ds_run() and defers ds_fini until it exits. The C
    // side also tracks ds_run + active kernel reads as a second line of
    // defense, but Swift must never schedule ds_fini while ds_run is live.
    private let dsRunLock = NSLock()
    private var dsRunInFlight = false
    private var dsRunAbortRequested = false
    private var dsRunExitCallbacks: [() -> Void] = []
    private var terminationInFlight = false

    private func beginDsRunTracking() {
        dsRunLock.lock()
        dsRunInFlight = true
        dsRunAbortRequested = false
        dsRunLock.unlock()
    }

    private func requestDsRunAbort() {
        dsRunLock.lock()
        dsRunAbortRequested = true
        dsRunLock.unlock()
    }

    private func consumeDsRunStartPermission() -> Bool {
        dsRunLock.lock()
        defer { dsRunLock.unlock() }
        return !dsRunAbortRequested && !terminationInFlight
    }

    private func isDsRunActive() -> Bool {
        dsRunLock.lock()
        defer { dsRunLock.unlock() }
        return dsRunInFlight
    }

    private func isTerminationInFlight() -> Bool {
        dsRunLock.lock()
        defer { dsRunLock.unlock() }
        return terminationInFlight
    }

    private func endDsRunTracking() {
        dsRunLock.lock()
        dsRunInFlight = false
        let callbacks = dsRunExitCallbacks
        dsRunExitCallbacks.removeAll()
        dsRunLock.unlock()
        for callback in callbacks {
            cleanupQueue.async(execute: callback)
        }
    }

    // Runs block on cleanupQueue once no ds_run is in flight. If ds_run is
    // already idle this invokes block synchronously on the current queue.
    private func afterDsRunIdle(_ block: @escaping () -> Void) {
        dsRunLock.lock()
        if !dsRunInFlight {
            dsRunLock.unlock()
            block()
            return
        }
        dsRunExitCallbacks.append(block)
        dsRunLock.unlock()
    }

    private func cancelActiveDecryptForLifecycle(_ reason: String) {
        DecryptRunCoordinator.shared.cancelActiveJobForLifecycle(reason: reason)
    }

    // Must run on cleanupQueue. Does NOT join the long-running C decrypt
    // worker: lifecycle cancellation has already set the cooperative C cancel
    // flag, and blocking here on the whole decrypt was leaving SpringBoard's
    // exception port and the socket carrier live across background/termination
    // (#94 panic). Only drain admitted CHRemote operations (bounded and
    // cancellation-aware) before the SpringBoard RemoteCall is detached or
    // destroyed. Extension cleanup runs before this phase; ds_fini is deferred
    // separately until active kernel I/O has exited.
    private func prepareRemoteCallTeardown() -> Bool {
        let drained = ch_remote_wait_drain_timeout(0.75)
        if !drained {
            let activeOps = Int(ch_remote_active_operation_count())
            logmsg("lifecycle: RemoteCall operation drain timed out after 0.75s (activeOps=\(activeOps)); proceeding with bounded detach")
        }
        return drained
    }

    // Must run on cleanupQueue after cy_clear_external_proc*. Bounded detach
    // guarantees carrier teardown proceeds even if an RPC is stuck; a RemoteCall
    // that could not be drained/detached safely is retained (never destroyed
    // concurrently with a live call) instead of blocking cleanupQueue.
    private var deferredDestroyProcs: [RemoteCall] = []
    private var deferredDestroyRetryScheduled = false
    private var deferredDestroyRetryAttempts = 0
    // Set before ds_suspend_carrier(); deferred RemoteCall destroys must never
    // run after carrier suspend because destroyRemoteCall needs kernel writes
    // to restore SpringBoard thread/exception state.
    private var carrierSuspendedForLifecycle = false
    // Deferred RemoteCall sessions that could not be drained/detached within
    // the bounded carrier-active window. They are retained here (leaked) so
    // ARC can never run destroyRemoteCall after carrier suspend.
    private var leakedDestroyProcs: [RemoteCall] = []
    // Persistent fail-closed flag: set when lifecycle teardown did not finish
    // cleanly (skipped/failed ds_fini or leaked RemoteCall restore state) so a
    // later scene-active event cannot run ds_run over un-fini'd kernel state.
    private var lifecycleReinitBlocked = false

    private func drainDeferredDestroyProcs(context: String) {
        // Must run on cleanupQueue. Never destroy RemoteCall objects while the
        // carrier is suspended/tearing down or the kernel-I/O gate is closed.
        if carrierSuspendedForLifecycle || ds_is_carrier_suspended() ||
            !ds_is_ready() || !lara_ext_kernel_io_is_enabled() {
            return
        }
        if deferredDestroyProcs.isEmpty {
            cy_drain_deferred_remote_calls()
            return
        }
        let pending = deferredDestroyProcs
        deferredDestroyProcs.removeAll()
        var stillBusy: [RemoteCall] = []
        var destroyed = 0
        for old in pending {
            if carrierSuspendedForLifecycle || ds_is_carrier_suspended() ||
                !ds_is_ready() || !lara_ext_kernel_io_is_enabled() {
                stillBusy.append(old)
                continue
            }
            if let shared = ch_remote_copy_session(), shared === old {
                _ = ch_remote_detach_session_timeout(0.0)
            }
            if let shared = ch_remote_copy_session(), shared === old {
                stillBusy.append(old)
                continue
            }
            if !ch_remote_proc_idle_timeout(old, 0.0) {
                stillBusy.append(old)
                continue
            }
            old.destroy()
            destroyed += 1
        }
        if !stillBusy.isEmpty {
            deferredDestroyProcs.append(contentsOf: stillBusy)
            if !carrierSuspendedForLifecycle && deferredDestroyRetryAttempts < 40 {
                deferredDestroyRetryAttempts += 1
                scheduleDeferredDestroyRetry(context: context)
            }
        } else {
            deferredDestroyRetryAttempts = 0
        }
        cy_drain_deferred_remote_calls()
        if destroyed > 0 {
            logmsg("lifecycle: \(context) destroyed \(destroyed) previously deferred RemoteCall session(s)")
        }
    }

    private func scheduleDeferredDestroyRetry(context: String) {
        guard !carrierSuspendedForLifecycle else { return }
        guard !deferredDestroyRetryScheduled else { return }
        deferredDestroyRetryScheduled = true
        cleanupQueue.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self else { return }
            self.deferredDestroyRetryScheduled = false
            guard !self.carrierSuspendedForLifecycle else { return }
            self.drainDeferredDestroyProcs(context: "retry")
            if !self.deferredDestroyProcs.isEmpty && self.deferredDestroyRetryAttempts < 40 {
                self.deferredDestroyRetryAttempts += 1
                self.scheduleDeferredDestroyRetry(context: context)
            }
        }
    }

    // Must run on cleanupQueue. Wait a bounded window for deferred RemoteCall
    // destruction while the carrier and kernel-I/O gate are still active, then
    // proceed to fail-closed suspend even if drain/detach is still stuck. No
    // destroy retry is ever scheduled after carrier suspend.
    private func waitForDeferredDestroyBeforeSuspend(context: String,
                                                     generation: UInt64,
                                                     deadline: CFAbsoluteTime,
                                                     then: @escaping () -> Void) {
        guard lifecycleGeneration == generation else {
            logmsg("lifecycle: \(context) deferred RemoteCall destroy wait superseded; aborting stale continuation")
            return
        }
        if deferredDestroyProcs.isEmpty {
            then()
            return
        }
        drainDeferredDestroyProcs(context: context)
        if deferredDestroyProcs.isEmpty {
            then()
            return
        }
        if CFAbsoluteTimeGetCurrent() >= deadline {
            logmsg("lifecycle: \(context) RemoteCall destroy still deferred at carrier suspend; retaining without post-suspend retry")
            then()
            return
        }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self else { return }
            self.cleanupQueue.async {
                guard self.lifecycleGeneration == generation else { return }
                self.waitForDeferredDestroyBeforeSuspend(context: context,
                                                         generation: generation,
                                                         deadline: deadline,
                                                         then: then)
            }
        }
    }

    private func deferDestroy(_ proc: RemoteCall, context: String) {
        if !deferredDestroyProcs.contains(where: { $0 === proc }) {
            deferredDestroyProcs.append(proc)
        }
        scheduleDeferredDestroyRetry(context: context)
    }

    // Retain RemoteCall objects whose lifecycle continuation was superseded or
    // aborted. Letting ARC drop the last reference here could run
    // destroyRemoteCall after the carrier was suspended or the kernel-I/O gate
    // was closed, leaving SpringBoard's JOP/exception state unresolved.
    private func retainSupersededRemoteCalls(_ procs: [RemoteCall?], context: String) {
        var retained = 0
        for case let proc? in procs {
            if deferredDestroyProcs.contains(where: { $0 === proc }) ||
               leakedDestroyProcs.contains(where: { $0 === proc }) {
                continue
            }
            leakedDestroyProcs.append(proc)
            retained += 1
        }
        if retained > 0 {
            logmsg("lifecycle: \(context) retained \(retained) superseded RemoteCall session(s) to avoid post-suspend destroy")
        }
    }

    // Safe entry point for ad-hoc RemoteCall objects created by rcinitDaemon
    // callers. Always destroys on cleanupQueue while carrier/gate are active,
    // or retains the object fail-closed if teardown has begun.
    func destroyAdHocRemoteCall(_ proc: RemoteCall) {
        cleanupQueue.async { [weak self] in
            guard let self else { return }
            self.destroyDiscardedProc(proc, context: "adhoc")
        }
    }

    private func destroyDiscardedProc(_ proc: RemoteCall, context: String) {
        // Must run on cleanupQueue. An init-discard proc that was never bound
        // to the shared session has no RPC/operation token referencing it, so
        // do not defer it just because an unrelated session's RPC is active.
        // Never run destroyRemoteCall after carrier suspend or with the gate
        // closed: retain the object until resume/process exit instead.
        if carrierSuspendedForLifecycle || ds_is_carrier_suspended() ||
            !ds_is_ready() || !lara_ext_kernel_io_is_enabled() {
            leakedDestroyProcs.append(proc)
            logmsg("lifecycle: \(context) leaking discarded RemoteCall session (carrier suspended/gate closed)")
            return
        }
        let preserveTheme = !proc.isBroken && proc.isTargetAlive
        cy_clear_external_proc_if_matches(proc, preserveTheme)
        if let shared = ch_remote_copy_session(), shared === proc {
            let detached = ch_remote_detach_session_timeout(0.25)
            if detached && ch_remote_proc_idle_timeout(proc, 0.25) {
                proc.destroy()
            } else {
                deferDestroy(proc, context: context)
            }
        } else if ch_remote_proc_idle_timeout(proc, 0.0) {
            proc.destroy()
        } else {
            deferDestroy(proc, context: context)
        }
        drainDeferredDestroyProcs(context: context)
    }

    private func destroyRemoteCallsIfSafe(_ drained: Bool, _ proc: RemoteCall?,
                                          _ yt: RemoteCall?, context: String) {
        let detached = ch_remote_detach_session_timeout(0.25)
        if drained && detached && !carrierSuspendedForLifecycle &&
           !ds_is_carrier_suspended() {
            var deferredAny = false
            if let proc {
                if ch_remote_proc_idle_timeout(proc, 0.0) {
                    proc.destroy()
                } else {
                    deferDestroy(proc, context: context)
                    deferredAny = true
                }
            }
            if let yt, yt !== proc {
                if ch_remote_proc_idle_timeout(yt, 0.0) {
                    yt.destroy()
                } else {
                    deferDestroy(yt, context: context)
                    deferredAny = true
                }
            }
            if deferredAny {
                logmsg("lifecycle: \(context) RemoteCall still had a live operation token after drain; destroy deferred")
            }
            drainDeferredDestroyProcs(context: context)
        } else {
            if let proc { deferDestroy(proc, context: context) }
            if let yt, yt !== proc { deferDestroy(yt, context: context) }
            logmsg("lifecycle: \(context) teardown did not fully drain (drain=\(drained) detach=\(detached)); carrier teardown continues, RemoteCall destroy deferred")
        }
    }

    // Must run on cleanupQueue. Schedules extension cleanup (verified PID
    // kill + local/SB cleanup) BEFORE the SpringBoard session is detached or
    // the kernel-I/O gate is closed. The fast cleanup barrier is bounded;
    // any in-flight SpringBoard cancel/release RPC runs on its own queue and
    // is awaited asynchronously so cleanupQueue is never blocked for 10 s.
    private func prepareExtensionCleanupBeforeTeardown(context: String,
                                                       generation: UInt64,
                                                       deadline: CFAbsoluteTime,
                                                       then: @escaping () -> Void) {
        guard lifecycleGeneration == generation else {
            logmsg("lifecycle: \(context) extension cleanup wait superseded; aborting stale continuation")
            return
        }
        // This function always runs on cleanupQueue, where a synchronous
        // barrier would immediately return false. Kick cleanup nonblockingly,
        // then yield cleanupQueue so the queued cleanup bodies run before the
        // generation-guarded idle check without a false timeout log or 50 ms
        // polling latency when cleanup is already fast.
        lara_cleanup_extension_sessions_kick()
        cleanupQueue.async { [weak self] in
            guard let self else { return }
            guard self.lifecycleGeneration == generation else {
                self.logmsg("lifecycle: \(context) extension cleanup wait superseded; aborting stale continuation")
                return
            }
            self.waitForExtensionCleanupIdle(context: context, logged: false,
                                             generation: generation, deadline: deadline,
                                             then: then)
        }
    }

    private func waitForExtensionCleanupIdle(context: String, logged: Bool,
                                            generation: UInt64,
                                            deadline: CFAbsoluteTime,
                                            then: @escaping () -> Void) {
        guard lifecycleGeneration == generation else {
            logmsg("lifecycle: \(context) extension cleanup wait superseded; aborting stale continuation")
            return
        }
        if lara_ext_cleanup_is_idle() {
            then()
            return
        }
        if !logged {
            logmsg("lifecycle: \(context) waiting for extension cleanup/SpringBoard RPC idle before detach")
        }
        if CFAbsoluteTimeGetCurrent() >= deadline {
            logmsg("lifecycle: \(context) extension cleanup/RPC idle wait timed out; continuing with bounded teardown")
            then()
            return
        }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self else { return }
            self.cleanupQueue.async {
                guard self.lifecycleGeneration == generation else {
                    self.logmsg("lifecycle: \(context) extension cleanup wait superseded; aborting stale continuation")
                    return
                }
                self.waitForExtensionCleanupIdle(context: context, logged: true,
                                                generation: generation, deadline: deadline,
                                                then: then)
            }
        }
    }

    private func leakDeferredDestroyProcsAtSuspend(context: String) {
        // Close the C destroy gate before snapshotting either list so no drain
        // can run between the leak snapshot and carrier suspension.
        cy_pause_deferred_remote_call_destroys()
        if !deferredDestroyProcs.isEmpty {
            let n = deferredDestroyProcs.count
            leakedDestroyProcs.append(contentsOf: deferredDestroyProcs)
            deferredDestroyProcs.removeAll()
            deferredDestroyRetryAttempts = 0
            logmsg("lifecycle: \(context) leaking \(n) deferred RemoteCall session(s) at carrier suspend (no post-suspend destroy)")
        }
        cy_leak_deferred_remote_calls_at_suspend()
    }

    // Must run on cleanupQueue after extension cleanup and RemoteCall destroy.
    // Closes the kernel-I/O gate and suspends the carrier as soon as cleanup
    // reads and kernel I/O are idle. Never gates carrier suspend on the whole
    // decrypt worker or a pending PID wait; at the hard deadline it closes the
    // gate and suspends fail-closed so an app-switcher SIGKILL cannot hit a
    // live socket carrier (#94), while always continuing teardown.
    private func closeGateAndSuspendCarrierWhenIdle(context: String, logged: Bool = false,
                                                   generation: UInt64,
                                                   deadline: CFAbsoluteTime,
                                                   then: @escaping () -> Void) {
        guard lifecycleGeneration == generation else {
            logmsg("lifecycle: \(context) carrier suspend wait superseded; aborting stale continuation")
            return
        }
        if lara_ext_cleanup_is_idle() && ds_is_kernel_io_idle() {
            let gateClosed = lara_ext_set_kernel_io_enabled(false)
            if gateClosed && ds_is_kernel_io_idle() {
                self.leakDeferredDestroyProcsAtSuspend(context: context)
                cy_pause_deferred_remote_call_destroys()
                carrierSuspendedForLifecycle = true
                ds_suspend_carrier()
                then()
                return
            }
            logmsg("lifecycle: \(context) kernel I/O gate not idle after close (closed=\(gateClosed)); waiting briefly for kernel I/O idle")
        } else if !logged {
            logmsg("lifecycle: \(context) waiting for kernel I/O/cleanup idle before carrier suspend")
        }
        if CFAbsoluteTimeGetCurrent() >= deadline {
            _ = lara_ext_set_kernel_io_enabled(false)
            if ds_is_run_active() {
                // Cancel active init before fail-closed suspend so it stops
                // touching the carrier; the bounded gSockLock wait prevents
                // cleanupQueue from wedging on in-flight kernel I/O.
                logmsg("lifecycle: \(context) active exploit init at suspend deadline; requesting cancel before fail-closed suspend")
                ds_request_cancel()
            }
            logmsg("lifecycle: \(context) kernel I/O/cleanup idle wait timed out (cleanupIdle=\(lara_ext_cleanup_is_idle()) kioIdle=\(ds_is_kernel_io_idle())); suspending carrier fail-closed")
            self.leakDeferredDestroyProcsAtSuspend(context: context)
            carrierSuspendedForLifecycle = true
            ds_suspend_carrier()
            then()
            return
        }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self else { return }
            self.cleanupQueue.async {
                guard self.lifecycleGeneration == generation else {
                    self.logmsg("lifecycle: \(context) carrier suspend wait superseded; aborting stale continuation")
                    return
                }
                self.closeGateAndSuspendCarrierWhenIdle(context: context, logged: true,
                                                        generation: generation, deadline: deadline,
                                                        then: then)
            }
        }
    }

    // Must run on cleanupQueue. Uses the nonblocking ds_fini_nowait poll and
    // retries asynchronously (never a synchronous 2 s ds_fini wait on the
    // serial cleanup queue); never reinitializes while teardown is pending.
    private func finishDsTeardownBounded(context: String, generation: UInt64,
                                         attempt: Int = 0,
                                         completion: @escaping (Bool) -> Void) {
        guard lifecycleGeneration == generation else { return }
        if DecryptRunCoordinator.shared.hasActiveDecryptJob() {
            if attempt < 40 {
                if attempt == 0 {
                    logmsg("lifecycle: \(context) decrypt worker still active; deferring ds_fini")
                }
                cleanupQueue.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    self?.finishDsTeardownBounded(context: context, generation: generation,
                                                  attempt: attempt + 1, completion: completion)
                }
                return
            }
            logmsg("lifecycle: \(context) decrypt worker still active after bounded wait; leaving kernel state fail-closed (no reinit)")
            completion(false)
            return
        }
        _ = lara_ext_set_kernel_io_enabled(false)
        let ok = ds_fini_nowait()
        if ok {
            completion(true)
            return
        }
        if attempt < 6 {
            logmsg("lifecycle: \(context) ds_fini deferred; retrying (\(attempt + 1)/6)")
            cleanupQueue.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.finishDsTeardownBounded(context: context, generation: generation,
                                              attempt: attempt + 1, completion: completion)
            }
            return
        }
        logmsg("lifecycle: \(context) ds_fini still deferred; leaving kernel state fail-closed (no reinit)")
        completion(false)
    }

    // Explicit bounded barrier retained for compatibility with non-lifecycle
    // callers. Lifecycle paths use prepareExtensionCleanupBeforeTeardown()
    // before detaching the session/closing the kernel-I/O gate.
    private func finishExtensionCleanupBarrier(_ timeoutSeconds: Double = 1.0) {
        let drained = lara_cleanup_extension_sessions_bounded(timeoutSeconds)
        if !drained {
            logmsg("lifecycle: extension cleanup barrier timed out after \(timeoutSeconds)s; continuing with deferred reset")
        }
    }
    var lifecycleTeardownInFlight = false
    var sceneIsActive = false
    var wasDsReadyBeforeLifecycle = false
    var wasRcReadyBeforeLifecycle = false
    private var vfsOpSeq = 0
    private var sbxOpSeq = 0
    var pendingTeardownReason: String?
    var pendingTeardownCompletion: (() -> Void)?
    var pendingTeardownReinitAfter: Bool = true
    var pendingTeardownWaitSeconds: Double = 3.0
    var respringInProgress: Bool = false
    @Published private(set) var backgroundSuspendInFlight = false
    private var backgroundSuspendGeneration: UInt64 = 0
    private let sceneResume = SceneResume()
    var sceneTransitioning: Bool { backgroundSuspendInFlight || sceneResume.running }
    
    static let shared = laramgr()
    static let fontpath = "/System/Library/Fonts/Core/SFUI.ttf"
    static let italicfontpath = "/System/Library/Fonts/Core/SFUIItalic.ttf"
    static let monofontpath = "/System/Library/Fonts/Core/SFUIMono.ttf"
    init() {
        cy_set_deferred_destroy_scheduler(laraDeferredDestroyScheduler)
    }

    func scheduleDeferredRemoteCallDrain() {
        // Spaced retry so a busy CHRemote RPC does not burn all 40 attempts in
        // a tight cleanupQueue loop.
        cleanupQueue.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.drainDeferredDestroyProcs(context: "deferred")
        }
    }

    struct AppInfo {
        let executable: String
        let displayName: String
        let bundleName: String
        let dataFolder: String
        let bundleFolder: String
    }
    
    func run(completion: ((Bool) -> Void)? = nil) {
        guard !lifecycleReinitBlocked else {
            print("[run] blocked: previous lifecycle teardown did not finish cleanly")
            fflush(stdout)
            dsstatus = L("Teardown did not finish cleanly — respring or relaunch lara")
            completion?(false)
            return
        }
        guard !dsrunning, !lifecycleTeardownInFlight, !isTerminationInFlight() else {
            let why = dsrunning ? "exploit already running" : "lifecycle teardown in progress"
            print("[run] blocked: \(why)")
            fflush(stdout)
            dsstatus = dsrunning ? L("Exploit already running") : L("Lifecycle teardown in progress — tap Run again")
            completion?(false)
            return
        }
        // Revalidate the signed profile on every run.  This closes the
        // fail-closed gap where a stale profile-ready flag let run() start
        // ds_run() and hit PROFILE_INCOMPLETE on an unsupported build (#106).
        let profileOK = lara_profile_init(nil, nil)
        profileReady = profileOK
        guard profileOK else {
            let machine = String(cString: lara_profile_current_machine())
            let build = String(cString: lara_profile_current_build())
            dsattempted = true
            dsfailed = true
            dsstatus = LF("Unsupported device or iOS build (%@ / %@): no signed profile available.", machine, build)
            print("[run] blocked: no signed profile for \(machine)/\(build)")
            fflush(stdout)
            logmsg("(offs) no signed profile for \(machine)/\(build); exploit disabled gracefully. Supported: iOS 27.0–27.2.1.")
            completion?(false)
            return
        }
        // A background transition before the first successful exploit can leave
        // the carrier suspended and the extension kernel-I/O gate closed. Clear
        // the carrier suspension before a fresh ds_run() while keeping the
        // bridge I/O gate fail-closed until ds_run succeeds.
        if !dsready && (carrierSuspendedForLifecycle || ds_is_carrier_suspended()) {
            ds_prepare_carrier_reinit()
            carrierSuspendedForLifecycle = false
            _ = lara_ext_set_kernel_io_enabled(true)
            wasDsReadyBeforeLifecycle = false
            wasRcReadyBeforeLifecycle = false
            logmsg("lifecycle: prepared suspended carrier for fresh exploit run")
        }
        dsrunning = true
        dsready = false
        dsfailed = false
        dsattempted = true
        dsprogress = 0.0
        dsstatus = L("Starting exploit")
        log = ""
        print("[run] starting exploit")
        fflush(stdout)
        
        ds_set_log_callback { messageCStr in
            guard let messageCStr else { return }
            let message = String(cString: messageCStr)
            if gAutorunMode {
                print("(ds) \(message)")
                fflush(stdout)
            }
            laramgr.shared.enqueueLog("(ds) \(message)")
        }
        ds_set_progress_callback { progress in
            let now = CACurrentMediaTime()
            let mgr = laramgr.shared
            guard progress - mgr.lastProgressUI >= 0.01 || progress >= 0.99 ||
                  now - mgr.lastProgressDispatch >= 0.10 else { return }
            mgr.lastProgressUI = progress
            mgr.lastProgressDispatch = now
            DispatchQueue.main.async {
                if abs(mgr.dsprogress - progress) >= 0.005 || progress >= 0.99 {
                    mgr.dsprogress = progress
                }
            }
        }
        ds_set_status_callback { statusCStr in
            guard let statusCStr else { return }
            let status = localizedStatus(String(cString: statusCStr))
            let mgr = laramgr.shared
            guard status != mgr.lastStatusUI else { return }
            mgr.lastStatusUI = status
            DispatchQueue.main.async {
                if mgr.dsstatus != status { mgr.dsstatus = status }
            }
        }
        
        // Clear any stale cancel token before scheduling this run; a cancel
        // requested after this point (including before ds_run starts) stays set
        // so the queued init aborts instead of clearing it itself.
        ds_clear_cancel()
        beginDsRunTracking()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let proceed = self.consumeDsRunStartPermission()
            let result = proceed ? ds_run() : -99
            self.endDsRunTracking()
            
            DispatchQueue.main.async {
                self.dsrunning = false
                if self.isTerminationInFlight() {
                    completion?(false)
                    return
                }
                let success = result == 0 && ds_is_ready()
                if success && self.lifecycleTeardownInFlight {
                    // Termination/teardown is already in progress (ds_fini is
                    // deferred on ds_run exit); never republish dsready now.
                    self.dsprogress = 1.0
                    completion?(success)
                    return
                }
                if success {
                    self.dsready = true
                    self.dsfailed = false
                    self.hasOffsets = true
                    if self.sceneIsActive && !self.backgroundSuspendInFlight &&
                       !self.lifecycleTeardownInFlight {
                        _ = lara_ext_set_kernel_io_enabled(true)
                        // Reinit is ready: open the carrier I/O gate and resume
                        // deferred-destroy processing.
                        ds_clear_carrier_suspension()
                        self.cleanupQueue.async { [weak self] in
                            guard let self else { return }
                            self.carrierSuspendedForLifecycle = false
                            cy_resume_deferred_remote_call_destroys()
                            self.drainDeferredDestroyProcs(context: "run-success")
                        }
                    }
                    self.mteSafeMode = ds_hw_mte_enabled() != 0 && ds_mte_carrier_only() != 0
                    self.mteDegradedMode = ds_hw_mte_enabled() != 0 && ds_mte_degraded_mode() != 0
                    if self.mteSafeMode {
                        self.logmsg("MTE hardware detected: socket-carrier-only mode (ANE DMA disabled).")
                    } else if self.mteDegradedMode {
                        self.logmsg("MTE hardware detected: socket carrier unavailable; ANE fallback active (may be unstable).")
                    }
                    self.kernbase = ds_get_kernel_base()
                    self.kernslide = ds_get_kernel_slide()
                    self.logmsg("\n(ds) exploit success!")
                    self.logmsg(String(format: "(ds) kernel_base:  0x%llx", self.kernbase))
                    self.logmsg(String(format: "(ds) kernel_slide: 0x%llx\n", self.kernslide))
                    globallogger.log("(ds) exploit success!")
                    globallogger.log(String(format: "(ds) kernel_base:  0x%llx", self.kernbase))
                    globallogger.log(String(format: "(ds) kernel_slide: 0x%llx", self.kernslide))
                    globallogger.divider()
                    if !self.sceneIsActive {
                        // The carrier was suspended (or refused setup) while
                        // backgrounded; allow the foreground path to restore it.
                        self.sceneResume.grantResume()
                    } else if !ds_carrier_active() &&
                              !self.backgroundSuspendInFlight &&
                              !self.lifecycleTeardownInFlight &&
                              self.pendingTeardownReason == nil {
                        // Setup ran while a background suspension was pending;
                        // restore the socket carrier now that we are active.
                        self.sceneResume.grantResume()
                        self.resumeAfterBackground()
                    }
                } else {
                    self.dsfailed = true
                    if self.dsstatus.isEmpty {
                        self.dsstatus = LF("Exploit failed (code %d)", result)
                    }
                    print("[run] exploit failed result=\(result) status=\(self.dsstatus)")
                    fflush(stdout)
                    self.logmsg("\nexploit failed.\n")
                    globallogger.log("exploit failed.")
                    globallogger.divider()
                }
                self.dsprogress = 1.0
                completion?(success)
                if let reason = self.pendingTeardownReason {
                    let pendingCompletion = self.pendingTeardownCompletion
                    let pendingReinit = self.pendingTeardownReinitAfter
                    let pendingWait = self.pendingTeardownWaitSeconds
                    self.pendingTeardownReason = nil
                    self.pendingTeardownCompletion = nil
                    self.pendingTeardownReinitAfter = true
                    self.pendingTeardownWaitSeconds = 3.0
                    self.performLifecycleTeardown(reason: reason, completion: pendingCompletion,
                                                  reinitAfter: pendingReinit,
                                                  waitSeconds: pendingWait)
                }
            }
        }
    }
    
    func cancelRun() {
        guard dsrunning else { return }
        requestDsRunAbort()
        ds_request_cancel()
        dsstatus = L("Cancelling...")
        print("[run] cancel requested")
        fflush(stdout)
        logmsg("(ds) cancel requested")
    }

    private static let recentLogLimit = 32_768

    // Main-thread only (called from logmsg's main-queue block).
    func appendLog(_ message: String) {
        log += message + "\n"
        if log.count > Self.recentLogLimit * 2 {
            let target = log.count - Self.recentLogLimit
            let cut = log.index(log.startIndex, offsetBy: target)
            // Prefer the next line boundary so partial lines are not shown.
            if let newline = log[cut...].firstIndex(of: "\n") {
                log = String(log[log.index(after: newline)...])
            } else {
                log = String(log[cut...])
            }
        }
    }

    func enqueueLog(_ message: String) {
        pendingLogLock.lock()
        pendingLogLines.append(message)
        let schedule = !logFlushScheduled
        if schedule { logFlushScheduled = true }
        pendingLogLock.unlock()
        if schedule {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                self?.flushLogs()
            }
        }
    }

    private func flushLogs() {
        pendingLogLock.lock()
        let lines = pendingLogLines
        pendingLogLines.removeAll(keepingCapacity: true)
        logFlushScheduled = false
        pendingLogLock.unlock()
        guard !lines.isEmpty else { return }
        let joined = lines.joined(separator: "\n")
        self.appendLog(joined)
        globallogger.logBatch(lines)
    }

    func logmsg(_ message: String) {
        enqueueLog(message)
    }
    
    func kread64(address: UInt64) -> UInt64 {
        guard dsready else { return 0 }
        return ds_kread64(address)
    }
    
    func kwrite64(address: UInt64, value: UInt64) {
        guard dsready else { return }
        ds_kwrite64(address, value)
    }
    
    func kread32(address: UInt64) -> UInt32 {
        guard dsready else { return 0 }
        return ds_kread32(address)
    }
    
    func kwrite32(address: UInt64, value: UInt32) {
        guard dsready else { return }
        ds_kwrite32(address, value)
    }
    
    func panic() {
        guard dsready else { return }
        // libkrw port: writing kernel_base would hit read-only/SPTM memory and panic.
        globallogger.log("panic disabled in data-only libkrw port (RO write not supported)")
    }

    func respring() {
        guard !showrespring, !respringInProgress else { return }
        if lifecycleTeardownInFlight {
            logmsg("(respring) waiting for lifecycle teardown to finish...")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                self?.respring()
            }
            return
        }
        respringInProgress = true
        logmsg("(respring) preparing: tearing down RemoteCall and carrier first")
        // Never trigger the respring overlay until cleanupQueue has finished
        // destroying RemoteCall and the socket carrier.  If an exploit run is
        // active, teardown is deferred until the cancelled run exits, then the
        // completion below shows the overlay.  Do not auto-reinit after a
        // respring.
        teardownForLifecycle(reason: "respring", completion: { [weak self] in
            guard let self else { return }
            self.respringInProgress = false
            guard !self.lifecycleTeardownInFlight else { return }
            self.logmsg("(respring) teardown complete; triggering respring overlay")
            self.showrespring = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                guard let self else { return }
                if self.showrespring {
                    self.showrespring = false
                    self.logmsg("(respring) overlay cleared")
                }
            }
        }, reinitAfter: false, waitSeconds: 10.0)
    }

    // MARK: - App lifecycle teardown / foreground re-init

    func teardownForLifecycle(reason: String, completion: (() -> Void)? = nil,
                              reinitAfter: Bool = true, waitSeconds: Double = 3.0) {
        print("[lifecycle] teardownForLifecycle reason=\(reason) inFlight=\(lifecycleTeardownInFlight) dsrunning=\(dsrunning) dsready=\(dsready) rcready=\(rcready) reinit=\(reinitAfter)")
        fflush(stdout)
        if lifecycleTeardownInFlight {
            logmsg("lifecycle teardown already in flight (\(reason))")
            completion?()
            return
        }
        if dsrunning {
            pendingTeardownReason = reason
            pendingTeardownCompletion = completion
            pendingTeardownReinitAfter = reinitAfter
            pendingTeardownWaitSeconds = waitSeconds
            requestDsRunAbort()
            ds_request_cancel()
            logmsg("lifecycle teardown deferred until exploit init exits (\(reason))")
            return
        }
        performLifecycleTeardown(reason: reason, completion: completion,
                                 reinitAfter: reinitAfter, waitSeconds: waitSeconds)
    }

    private func performLifecycleTeardown(reason: String, completion: (() -> Void)? = nil,
                                          reinitAfter: Bool = true, waitSeconds: Double = 3.0) {
        guard !lifecycleTeardownInFlight else {
            completion?()
            return
        }
        lifecycleTeardownInFlight = true
        cancelActiveDecryptForLifecycle(reason)
        requestDsRunAbort()
        sceneResume.invalidate()
        bumpLifecycleGeneration()
        ch_remote_begin_drain()
        let hadDs = dsready || ds_is_ready()
        let hadRc = rcready || rcrunning || sbProc != nil || ytProc != nil
        if reinitAfter {
            if hadDs { wasDsReadyBeforeLifecycle = true }
            if hadRc { wasRcReadyBeforeLifecycle = true }
        } else {
            wasDsReadyBeforeLifecycle = false
            wasRcReadyBeforeLifecycle = false
        }
        let generation = lifecycleGeneration
        let proc = sbProc
        let yt = ytProc
        sbProc = nil
        ytProc = nil
        rcready = false
        rcrunning = false
        rcLastError = nil
        dsready = false
        dsrunning = false
        dsattempted = false
        dsfailed = false
        vfsready = false
        vfsrunning = false
        sbxready = false
        sbxrunning = false
        logmsg("lifecycle teardown (\(reason)): hadDs=\(hadDs) hadRc=\(hadRc)")
        print("[lifecycle] perform teardown begin reason=\(reason) hadDs=\(hadDs) hadRc=\(hadRc) proc=\(proc != nil) yt=\(yt != nil)")
        fflush(stdout)
        // Teardown is fully asynchronous: never block the caller/main thread.
        let extensionDeadline = CFAbsoluteTimeGetCurrent() + 11.0
        cleanupQueue.async { [weak self] in
            guard let self else { return }
            guard self.lifecycleGeneration == generation else {
                self.retainSupersededRemoteCalls([proc, yt], context: "teardown \(reason)")
                return
            }
            self.drainDeferredDestroyProcs(context: "teardown-start")
            // Extension SB cancel/release and verified PID cleanup must run
            // while the session is still bound and the kernel-I/O gate is open.
            self.prepareExtensionCleanupBeforeTeardown(context: "teardown \(reason)",
                                                       generation: generation,
                                                       deadline: extensionDeadline) { [weak self] in
                guard let self else { return }
                guard self.lifecycleGeneration == generation else {
                    self.retainSupersededRemoteCalls([proc, yt], context: "teardown \(reason)")
                    return
                }
                // Destroy RemoteCall while the carrier is still active and the
                // kernel-I/O gate is open: destroyRemoteCall restores the
                // synthetic SpringBoard worker/exception port via kernel writes.
                print("[lifecycle] perform teardown (\(reason)): RemoteCall teardown before carrier suspend")
                fflush(stdout)
                let drained = self.prepareRemoteCallTeardown()
                cy_clear_external_proc()
                self.destroyRemoteCallsIfSafe(drained, proc, yt, context: "teardown \(reason)")
                print("[lifecycle] cleanupQueue: destroy remote call done")
                fflush(stdout)
                let destroyDeadline = CFAbsoluteTimeGetCurrent() + 0.5
                self.waitForDeferredDestroyBeforeSuspend(context: "teardown \(reason)",
                                                         generation: generation,
                                                         deadline: destroyDeadline) { [weak self] in
                    guard let self, self.lifecycleGeneration == generation else { return }
                    let destroyPending = !self.deferredDestroyProcs.isEmpty
                    let suspendDeadline = CFAbsoluteTimeGetCurrent() + 1.0
                    self.closeGateAndSuspendCarrierWhenIdle(context: "teardown \(reason)",
                                                            generation: generation,
                                                            deadline: suspendDeadline) { [weak self] in
                        guard let self, self.lifecycleGeneration == generation else { return }
                        print("[lifecycle] perform teardown (\(reason)): carrier suspended after RemoteCall teardown")
                        fflush(stdout)
                        self.finishDsTeardownBounded(context: "teardown \(reason)",
                                                     generation: generation) { canReinit in
                            DispatchQueue.main.async {
                                guard self.lifecycleGeneration == generation else { return }
                                let clean = canReinit && !destroyPending
                                if !clean {
                                    // Never leave reinit armed after an unclean
                                    // teardown (skipped/failed ds_fini or leaked
                                    // RemoteCall restore state).
                                    self.wasDsReadyBeforeLifecycle = false
                                    self.wasRcReadyBeforeLifecycle = false
                                    self.lifecycleReinitBlocked = true
                                    self.logmsg("lifecycle: teardown \(reason) not clean (ds_fini=\(canReinit) destroyPending=\(destroyPending)); blocking reinit until respring/relaunch")
                                }
                                self.lifecycleTeardownInFlight = false
                                self.logmsg("lifecycle teardown done (\(reason))")
                                completion?()
                                if clean && reinitAfter && self.sceneIsActive {
                                    self.maybeReinitAfterLifecycle()
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    func terminateForLifecycle() {
        print("[lifecycle] terminateForLifecycle dsrunning=\(dsrunning) dsRunActive=\(isDsRunActive())")
        fflush(stdout)
        dsRunLock.lock()
        terminationInFlight = true
        dsRunLock.unlock()
        if lifecycleTeardownInFlight {
            // Another lifecycle teardown is already running and owns the
            // cleanup -> gate-close -> suspend ordering; just propagate
            // cancellation so it can drain and suspend safely.
            cancelActiveDecryptForLifecycle("termination")
            requestDsRunAbort()
            logmsg("lifecycle termination: teardown already in flight; cancellation propagated")
            return
        }
        lifecycleTeardownInFlight = true
        cancelActiveDecryptForLifecycle("termination")
        sceneIsActive = false
        sceneResume.invalidate()
        bumpLifecycleGeneration()
        ch_remote_begin_drain()
        requestDsRunAbort()
        // Do not call ds_request_cancel() here: S79's ds_kio_allowed() rejects
        // kernel writes once krw_cancel_requested() is set, which would make
        // destroyRemoteCall unable to restore SpringBoard state. Request krw
        // cancellation only after RemoteCall destroy has completed (or let
        // ds_fini request it after carrier suspend).
        let generation = lifecycleGeneration
        let proc = sbProc
        let yt = ytProc
        sbProc = nil
        ytProc = nil
        rcready = false
        rcrunning = false
        rcLastError = nil
        dsready = false
        dsrunning = false
        // No blocking waits on the caller/main thread: extension cleanup,
        // RemoteCall destroy (while carrier/kernel writes are still active),
        // then gate close/carrier suspend and bounded ds_fini on cleanupQueue.
        let extensionDeadline = CFAbsoluteTimeGetCurrent() + 11.0
        cleanupQueue.async { [weak self] in
            guard let self else { return }
            guard self.lifecycleGeneration == generation else {
                self.retainSupersededRemoteCalls([proc, yt], context: "termination")
                return
            }
            self.drainDeferredDestroyProcs(context: "termination-start")
            self.prepareExtensionCleanupBeforeTeardown(context: "termination",
                                                       generation: generation,
                                                       deadline: extensionDeadline) { [weak self] in
                guard let self else { return }
                guard self.lifecycleGeneration == generation else {
                    self.retainSupersededRemoteCalls([proc, yt], context: "termination")
                    return
                }
                let drained = self.prepareRemoteCallTeardown()
                cy_clear_external_proc()
                self.destroyRemoteCallsIfSafe(drained, proc, yt, context: "termination")
                let destroyDeadline = CFAbsoluteTimeGetCurrent() + 0.5
                self.waitForDeferredDestroyBeforeSuspend(context: "termination",
                                                         generation: generation,
                                                         deadline: destroyDeadline) { [weak self] in
                    guard let self, self.lifecycleGeneration == generation else { return }
                    if self.deferredDestroyProcs.isEmpty {
                        // RemoteCall destroy finished while kernel writes were
                        // still allowed; now cancel any in-flight ds_run.
                        ds_request_cancel()
                    }
                    let suspendDeadline = CFAbsoluteTimeGetCurrent() + 1.0
                    self.closeGateAndSuspendCarrierWhenIdle(context: "termination",
                                                            generation: generation,
                                                            deadline: suspendDeadline) { [weak self] in
                        guard let self, self.lifecycleGeneration == generation else { return }
                        print("[lifecycle] termination: carrier suspended after RemoteCall teardown")
                        fflush(stdout)
                        self.finishDsTeardownBounded(context: "termination",
                                                     generation: generation) { _ in
                            DispatchQueue.main.async {
                                guard self.lifecycleGeneration == generation else { return }
                                self.lifecycleTeardownInFlight = false
                            }
                        }
                    }
                }
            }
        }
    }

    private func abandonSupersededBackground(generation: UInt64,
                                             completion: @escaping () -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { completion(); return }
            guard self.backgroundSuspendInFlight,
                  self.backgroundSuspendGeneration == generation else { return }
            self.backgroundSuspendInFlight = false
            self.logmsg("lifecycle background: suspend continuation superseded; cleared stale state")
            completion()
        }
    }

    // Backgrounding keeps the kernel exploit/KRW/socket carrier alive but tears
    // down the SpringBoard RemoteCall session and its status overlays.  Keeping
    // a synthetic SpringBoard worker alive while the app is suspended allowed
    // an app-switcher kill to leave SpringBoard with a dead exception port /
    // parked thread (immediate reboot, #94 v1.0.30 log).  Foreground only
    // reinitializes RemoteCall; ds_run() is never rerun.
    func suspendForBackground(completion: @escaping () -> Void) {
        // An active → inactive change can arrive before the first cleanup
        // finishes. Record the latest scene even when that cleanup is enough.
        sceneIsActive = false
        let alreadyInactive = appInBackground
        appInBackground = true
        // A brief inactive/background transition is expected when App Decrypt
        // launches the target app. Preserve pending launch/return state; only
        // an already-started decrypt worker must cancel before carrier suspend.
        DecryptRunCoordinator.shared.suspendForBackgroundLifecycle(reason: "background")
        guard !alreadyInactive, !backgroundSuspendInFlight, !lifecycleTeardownInFlight else {
            completion()
            return
        }
        backgroundSuspendInFlight = true
        sceneResume.invalidate(suspended: dsready)
        bumpLifecycleGeneration()
        ch_remote_begin_drain()
        let generation = lifecycleGeneration
        backgroundSuspendGeneration = generation
        let hadRc = wasRcReadyBeforeLifecycle || rcready || rcrunning || sbProc != nil || ytProc != nil
        if ds_hw_mte_enabled() != 0 && !rcready && sbProc == nil && ytProc == nil {
            wasRcReadyBeforeLifecycle = false
        } else {
            wasRcReadyBeforeLifecycle = hadRc
        }
        let proc = sbProc
        let yt = ytProc
        sbProc = nil
        ytProc = nil
        rcready = false
        rcrunning = false
        rcLastError = nil
        print("[lifecycle] suspendForBackground begin hadRc=\(hadRc) proc=\(proc != nil) yt=\(yt != nil)")
        fflush(stdout)
        logmsg("lifecycle background: suspending RemoteCall/carrier (hadRc=\(hadRc)); exploit context preserved")
        let extensionDeadline = CFAbsoluteTimeGetCurrent() + 11.0
        cleanupQueue.async { [weak self] in
            guard let self else { return }
            guard self.lifecycleGeneration == generation else {
                self.retainSupersededRemoteCalls([proc, yt], context: "background")
                self.logmsg("lifecycle background: cleanup superseded; aborting stale continuation")
                self.abandonSupersededBackground(generation: generation, completion: completion)
                return
            }
            self.drainDeferredDestroyProcs(context: "background-start")
            // Terminus-only safety: extension cleanup must finish while the
            // session/gate are open, then RemoteCall is destroyed while the
            // carrier is still active (destroy needs kernel writes), then
            // restore the kernel socket queue and stop the runtime on
            // background. Leaving the socket carrier active across background
            // makes an app-switcher SIGKILL tear down a socket whose receive
            // queue points at our user page (#94 panic).
            self.prepareExtensionCleanupBeforeTeardown(context: "background",
                                                       generation: generation,
                                                       deadline: extensionDeadline) { [weak self] in
                guard let self else { return }
                guard self.lifecycleGeneration == generation else {
                    self.retainSupersededRemoteCalls([proc, yt], context: "background")
                    self.abandonSupersededBackground(generation: generation, completion: completion)
                    return
                }
                let drained = self.prepareRemoteCallTeardown()
                if drained, let proc, !proc.isBroken && proc.isTargetAlive {
                    cy_stop_all_status_overlays()
                }
                let preserveTheme = (proc != nil && !proc!.isBroken && proc!.isTargetAlive)
                cy_quiesce_external_proc()
                cy_clear_external_proc_preserving_theme(preserveTheme)
                self.destroyRemoteCallsIfSafe(drained, proc, yt, context: "background")
                self.drainDeferredDestroyProcs(context: "background-end")
                let destroyDeadline = CFAbsoluteTimeGetCurrent() + 0.5
                self.waitForDeferredDestroyBeforeSuspend(context: "background",
                                                         generation: generation,
                                                         deadline: destroyDeadline) { [weak self] in
                    guard let self else { return }
                    guard self.lifecycleGeneration == generation else {
                        self.abandonSupersededBackground(generation: generation, completion: completion)
                        return
                    }
                    let suspendDeadline = CFAbsoluteTimeGetCurrent() + 1.0
                    self.closeGateAndSuspendCarrierWhenIdle(context: "background",
                                                            generation: generation,
                                                            deadline: suspendDeadline) { [weak self] in
                    guard let self else { return }
                    guard self.lifecycleGeneration == generation else {
                        self.abandonSupersededBackground(generation: generation, completion: completion)
                        return
                    }
                    print("[lifecycle] suspendForBackground: carrier suspended (socket queue restored; runtime retained)")
                    fflush(stdout)
                    if DecryptRunCoordinator.shared.hasActiveDecryptJob() {
                        self.logmsg("lifecycle background: decrypt worker still unwinding; RemoteCall already destroyed, carrier suspended")
                    }
                    DispatchQueue.main.async {
                        guard self.lifecycleGeneration == generation else { return }
                        self.backgroundSuspendInFlight = false
                        completion()
                        if self.sceneIsActive && !self.lifecycleTeardownInFlight {
                            if self.dsready { self.sceneResume.grantResume() }
                            self.handleSceneBecameActive()
                        }
                    }
                }
                }
            }
        }
    }

    private func resumeAfterBackground() {
        guard sceneIsActive, dsready, !backgroundSuspendInFlight, !lifecycleTeardownInFlight else { return }
        let generation = lifecycleGeneration
        let resumeStart = CFAbsoluteTimeGetCurrent()
        let started = sceneResume.start(on: cleanupQueue, operation: { ds_resume_carrier() }) { [weak self] result in
            guard let self, self.lifecycleGeneration == generation, self.sceneIsActive,
                  self.dsready, !self.lifecycleTeardownInFlight, !self.backgroundSuspendInFlight else { return }
            if result == 0 {
                _ = lara_ext_set_kernel_io_enabled(true)
                self.cleanupQueue.async { [weak self] in
                    guard let self else { return }
                    self.carrierSuspendedForLifecycle = false
                    cy_resume_deferred_remote_call_destroys()
                    self.drainDeferredDestroyProcs(context: "resume")
                }
            }
            self.objectWillChange.send()
            let resumeMs = (CFAbsoluteTimeGetCurrent() - resumeStart) * 1000.0
            print(String(format: "[lifecycle] resumeAfterBackground carrier=%d hadRc=%d resume_ms=%.1f", result, self.wasRcReadyBeforeLifecycle ? 1 : 0, resumeMs))
            fflush(stdout)
            guard result == 0 else {
                // Keep wasRcReadyBeforeLifecycle so the next foreground event /
                // retry still rebuilds RemoteCall instead of dropping it until
                // respring/reboot.
                self.rcLastError = "Background resume failed (\(result)); retrying."
                self.logmsg("lifecycle foreground: resume failed (\(result)); scheduling retry")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    guard let self, self.sceneIsActive, self.dsready,
                          !self.backgroundSuspendInFlight, !self.lifecycleTeardownInFlight else { return }
                    self.sceneResume.grantResume()
                    self.resumeAfterBackground()
                }
                return
            }
            if self.wasRcReadyBeforeLifecycle {
                self.wasRcReadyBeforeLifecycle = false
                self.logmsg("lifecycle foreground: carrier resumed (\(result)); reinitializing RemoteCall only")
                let reinit = { [weak self] in
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.lifecycleGeneration == generation,
                              self.sceneIsActive, self.dsready,
                              !self.lifecycleTeardownInFlight,
                              !self.backgroundSuspendInFlight else { return }
                        self.rcinitRecovering(process: "SpringBoard", migbypass: false)
                    }
                }
                if DecryptRunCoordinator.shared.hasActiveDecryptJob() {
                    DecryptRunCoordinator.shared.afterActiveDecryptJob { reinit() }
                } else {
                    reinit()
                }
            } else {
                self.logmsg("lifecycle foreground: carrier resumed (\(result)); exploit context preserved")
            }
        }
        if started {
            wasDsReadyBeforeLifecycle = false
            objectWillChange.send()
            logmsg("lifecycle foreground: resuming on cleanup queue")
        }
    }

    // Reinitialize RemoteCall with one clean retry if the first attempt fails
    // after a background/foreground cycle (stale SpringBoard exception state).
    func rcinitRecovering(process: String, migbypass: Bool = false, attempts: Int = 2) {
        rcinit(process: process, migbypass: migbypass) { [weak self] ok in
            guard let self else { return }
            if ok { return }
            // A quarantined broken session cannot be reused on the same
            // SpringBoard process; a respring clears the quarantine.
            if let error = self.rcLastError, error.contains("respring before reinitializing") {
                // Never auto-clear a quarantine while the old SpringBoard
                // task/worker may still be alive: retrying on the same
                // SpringBoard could reattach over unresolved JOP/exception
                // state. Require a respring/relaunch instead.
                self.logmsg("lifecycle foreground: RemoteCall session quarantined; respring required before retry")
                return
            }
            guard attempts > 1, self.sceneIsActive, self.dsready, !self.backgroundSuspendInFlight else { return }
            self.logmsg("lifecycle foreground: RemoteCall init failed; cleaning stale state and retrying")
            self.cleanupQueue.async {
                cy_clear_external_proc()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    guard let self, self.sceneIsActive, self.dsready,
                          !self.rcready, !self.rcrunning, !self.backgroundSuspendInFlight else { return }
                    self.rcinitRecovering(process: process, migbypass: migbypass, attempts: attempts - 1)
                }
            }
        }
    }

    private func rebuildStaleRemoteCall(_ proc: RemoteCall, reason: String) {
        logmsg("lifecycle foreground: \(reason); tearing down stale RemoteCall and reinitializing")
        cancelActiveDecryptForLifecycle("stale_remote_call")
        sceneResume.invalidate()
        bumpLifecycleGeneration()
        ch_remote_begin_drain()
        rcready = false
        rcrunning = false
        sbProc = nil
        ytProc = nil
        let generation = lifecycleGeneration
        let deadline = CFAbsoluteTimeGetCurrent() + 11.0
        cleanupQueue.async { [weak self] in
            guard let self else { return }
            guard self.lifecycleGeneration == generation else {
                self.retainSupersededRemoteCalls([proc, nil], context: "stale-remote-call")
                return
            }
            self.drainDeferredDestroyProcs(context: "stale-rc-start")
            self.prepareExtensionCleanupBeforeTeardown(context: "stale-remote-call",
                                                       generation: generation,
                                                       deadline: deadline) { [weak self] in
                guard let self else { return }
                guard self.lifecycleGeneration == generation else {
                    self.retainSupersededRemoteCalls([proc, nil], context: "stale-remote-call")
                    return
                }
                let drained = self.prepareRemoteCallTeardown()
                cy_clear_external_proc()
                self.destroyRemoteCallsIfSafe(drained, proc, nil, context: "stale-remote-call")
                self.drainDeferredDestroyProcs(context: "stale-rc-end")
                let reinit = { [weak self] in
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.lifecycleGeneration == generation,
                              self.sceneIsActive, self.dsready,
                              !self.backgroundSuspendInFlight, !self.lifecycleTeardownInFlight else { return }
                        self.rcinitRecovering(process: "SpringBoard", migbypass: false)
                    }
                }
                if DecryptRunCoordinator.shared.hasActiveDecryptJob() {
                    DecryptRunCoordinator.shared.afterActiveDecryptJob { reinit() }
                } else {
                    reinit()
                }
            }
        }
    }

    func handleSceneBecameActive() {
        print("[lifecycle] handleSceneBecameActive dsready=\(dsready) rcready=\(rcready) wasDs=\(wasDsReadyBeforeLifecycle) wasRc=\(wasRcReadyBeforeLifecycle) inFlight=\(lifecycleTeardownInFlight) suspend=\(backgroundSuspendInFlight)")
        fflush(stdout)
        sceneIsActive = true
        appInBackground = false
        if showrespring {
            showrespring = false
            logmsg("(respring) overlay cleared on foreground")
        }
        if backgroundSuspendInFlight {
            logmsg("lifecycle foreground: suspend still in flight; will resume when cleanup completes")
            return
        }
        guard !lifecycleTeardownInFlight, !sceneResume.running else { return }
        // Never rerun ds_run() on foreground: only reopen the socket carrier
        // through ds_resume_carrier() (which clears the I/O gate only after
        // success) and reinitialize RemoteCall if it was active before suspend.
        if dsready {
            if ds_is_carrier_suspended() {
                resumeAfterBackground()
                return
            }
            if let proc = sbProc, rcready {
                let pid = proc.pid
                if proc.isBroken || (pid > 0 && kill(pid, 0) != 0 && errno == ESRCH) {
                    let why = proc.isBroken ? "RemoteCall session broken" : "SpringBoard pid \(pid) gone"
                    rebuildStaleRemoteCall(proc, reason: why)
                } else {
                    cy_resume_external_proc()
                    ch_remote_end_drain()
                    logmsg("lifecycle foreground: preserving exploit and RemoteCall")
                }
            } else {
                // Foreground resume must run off-main: reopen the socket
                // carrier (39-bit) or keep the retained persistent bulk
                // session (42-bit MTE) on cleanupQueue, with SceneResume
                // generation checks.
                resumeAfterBackground()
            }
            return
        }
        maybeReinitAfterLifecycle()
    }

    func handleSceneResignedActive(reason: String) {
        sceneIsActive = false
        teardownForLifecycle(reason: reason)
    }

    func maybeReinitAfterLifecycle() {
        print("[lifecycle] maybeReinit active=\(sceneIsActive) inFlight=\(lifecycleTeardownInFlight) dsrunning=\(dsrunning) dsready=\(dsready) wasDs=\(wasDsReadyBeforeLifecycle) wasRc=\(wasRcReadyBeforeLifecycle)")
        fflush(stdout)
        guard sceneIsActive, !lifecycleTeardownInFlight, !dsrunning, !dsready,
              !lifecycleReinitBlocked else { return }
        if !wasDsReadyBeforeLifecycle {
            // Backgrounding before the first exploit run leaves the carrier
            // suspended. Recover the carrier for a manual Run without running
            // ds_run() automatically on foreground.
            if carrierSuspendedForLifecycle || ds_is_carrier_suspended() {
                ds_prepare_carrier_reinit()
                carrierSuspendedForLifecycle = false
                _ = lara_ext_set_kernel_io_enabled(true)
                wasRcReadyBeforeLifecycle = false
                logmsg("lifecycle foreground: cleared pre-exploit carrier suspension; ready for manual Run")
            }
            return
        }
        wasDsReadyBeforeLifecycle = false
        let reinitRc = wasRcReadyBeforeLifecycle
        wasRcReadyBeforeLifecycle = false
        // Allow krw_init to set up the carrier again, but keep the bridge I/O
        // gate closed until run() succeeds and reinit is actually ready.
        ds_prepare_carrier_reinit()
        logmsg("lifecycle foreground reinit (rc=\(reinitRc))")
        run { [weak self] success in
            guard let self else { return }
            if success && reinitRc {
                self.rcinitRecovering(process: "SpringBoard", migbypass: false)
            }
        }
    }
    
    func vfsinit(completion: ((Bool) -> Void)? = nil) {
        guard dsready, hasOffsets, !vfsrunning else { return }
        vfs_setlogcallback(laramgr.vfslogcallback)
        vfs_setprogresscallback { progress in
            DispatchQueue.main.async {
                laramgr.shared.vfsprogress = progress
            }
        }
        vfsattempted = true
        vfsfailed = false
        vfsrunning = true
        vfsprogress = 0.0
        vfsOpSeq += 1
        let vseq = vfsOpSeq
        DispatchQueue.main.asyncAfter(deadline: .now() + 25.0) { [weak self] in
            guard let self, self.vfsOpSeq == vseq, self.vfsrunning else { return }
            self.vfsrunning = false
            self.vfsfailed = true
            self.vfsprogress = 1.0
            self.logmsg("\nvfs init timed out after 25s\n")
            completion?(false)
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let r = vfs_init()
            DispatchQueue.main.async {
                guard let self = self, self.vfsOpSeq == vseq else { return }
                self.vfsready = (r == 0 && vfs_isready())
                if self.vfsready {
                    self.vfsfailed = false
                    self.logmsg("\nvfs ready!\n")
                } else {
                    self.vfsfailed = true
                    self.logmsg("\nvfs init failed.\n")
                }
                self.vfsrunning = false
                self.vfsprogress = 1.0
                completion?(self.vfsready)
            }
        }
    }

    func sbxescape(completion: ((Bool) -> Void)? = nil) {
        guard dsready, hasOffsets, !sbxrunning else { return }
        sbxattempted = true
        sbxfailed = false
        sbxrunning = true
        sbxOpSeq += 1
        let sseq = sbxOpSeq
        DispatchQueue.main.asyncAfter(deadline: .now() + 25.0) { [weak self] in
            guard let self, self.sbxOpSeq == sseq, self.sbxrunning else { return }
            self.sbxrunning = false
            self.sbxfailed = true
            self.logmsg("\nsandbox escape timed out after 25s\n")
            completion?(false)
        }

        sbx_setlogcallback(laramgr.sbxlogcallback)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let r = sbx_escape(ds_get_our_proc())
            DispatchQueue.main.async {
                guard let self, self.sbxOpSeq == sseq else { return }
                self.sbxready = (r == 0)
                if self.sbxready {
                    self.sbxfailed = false
                    self.logmsg("\nsandbox escape ready!\n")
                } else {
                    self.sbxfailed = true
                    self.logmsg("\nsandbox escape failed.\n")
                }
                self.sbxrunning = false
                completion?(self.sbxready)
            }
        }
    }

    private static let sbxlogcallback: @convention(c) (UnsafePointer<CChar>?) -> Void = { msg in
        guard let msg = msg else { return }
        let s = String(cString: msg)
        DispatchQueue.main.async {
            laramgr.shared.logmsg("(sbx) " + s)
        }
    }
    
    private static let vfslogcallback: @convention(c) (UnsafePointer<CChar>?) -> Void = { msg in
        guard let msg = msg else { return }
        let s = String(cString: msg)
        DispatchQueue.main.async {
            laramgr.shared.vfsinitlog += "(vfs) " + s + "\n"
            laramgr.shared.logmsg("(vfs) " + s)
        }
    }
    
    func vfslistdir(path: String) -> [(name: String, isDir: Bool)]? {
        guard vfsready else {
            logmsg(" listdir: not ready (\(path))")
            return nil
        }
        var ptr: UnsafeMutablePointer<vfs_entry_t>?
        var count: Int32 = 0
        let r = vfs_listdir(path, &ptr, &count)
        guard r == 0, let entries = ptr else {
            logmsg(" listdir failed (\(path)) r=\(r)")
            return nil
        }
        defer { vfs_freelisting(entries) }
        
        var items: [(String, Bool)] = []
        for i in 0..<Int(count) {
            let e = entries[i]
            let name = withUnsafePointer(to: e.name) { p in
                p.withMemoryRebound(to: CChar.self, capacity: 256) { String(cString: $0) }
            }
            items.append((name, e.d_type == 4))
        }
        logmsg(" listdir \(path) -> \(items.count)")
        return items.sorted { $0.0.lowercased() < $1.0.lowercased() }
    }
    
    func vfsread(path: String, maxSize: Int = 512 * 1024) -> Data? {
        guard vfsready else { return nil }
        let fsz = vfs_filesize(path)
        if fsz <= 0 { return nil }
        let toRead = min(Int(fsz), maxSize)
        var buf = [UInt8](repeating: 0, count: toRead)
        let n = vfs_read(path, &buf, toRead, 0)
        if n <= 0 { return nil }
        return Data(buf.prefix(Int(n)))
    }
    
    func vfswrite(path: String, data: Data) -> Bool {
        guard vfsready else { return false }
        return data.withUnsafeBytes { ptr in
            let n = vfs_write(path, ptr.baseAddress, data.count, 0)
            return n > 0
        }
    }
    
    func vfssize(path: String) -> Int64 {
        guard vfsready else { return -1 }
        return vfs_filesize(path)
    }
    
    func vfsoverwritefromlocalpath(target: String, source: String) -> Bool {
        print("(vfs) target \(source) -> \(target)")
        
        guard vfsready else {
            print("(vfs) not ready")
            return false
        }
        
        guard FileManager.default.fileExists(atPath: source) else {
            print("(vfs) source file not found: \(source)")
            return false
        }
        
        let r = vfs_overwritefile(target, source)
        
        print("(vfs) vfs_overwritefile returned: \(r)")
        
        if r == 0 {
            print("(vfs) file overwritten")
        } else {
            print("(vfs) failed to overwrite file")
        }
        
        return r == 0
    }
    
    func vfsoverwritewithdata(target: String, data: Data) -> Bool {
        guard vfsready else { return false }
        let tmp = NSTemporaryDirectory() + "vfs_src_\(arc4random()).bin"
        do { try data.write(to: URL(fileURLWithPath: tmp)) } catch { return false }
        let ok = vfsoverwritefromlocalpath(target: target, source: tmp)
        try? FileManager.default.removeItem(atPath: tmp)
        return ok
    }
    
    private func sbxoverwrite(path: String, data: Data) -> (ok: Bool, message: String) {
        let immutableMessage = clearImmutableForOverwriteIfNeeded(path: path)
        let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        if fd == -1 {
            let prefix = immutableMessage.map { "\($0), " } ?? ""
            return (false, "\(prefix)sbx open failed: errno=\(errno) \(String(cString: strerror(errno)))")
        }
        defer { close(fd) }
        
        var total = 0
        let wroteAll = data.withUnsafeBytes { ptr -> Bool in
            guard let base = ptr.baseAddress else { return ptr.count == 0 }
            while total < ptr.count {
                let n = write(fd, base.advanced(by: total), ptr.count - total)
                if n <= 0 { return false }
                total += n
            }
            return true
        }
        
        if !wroteAll {
            return (false, "sbx write failed: errno=\(errno) \(String(cString: strerror(errno)))")
        }

        if ftruncate(fd, off_t(total)) != 0 {
            return (false, "sbx truncate failed: errno=\(errno) \(String(cString: strerror(errno)))")
        }
        
        return (true, "ok (\(total) bytes)")
    }
    
    @discardableResult
    func lara_overwritefile(target: String, source: String, fallback_vfs: Bool = true) -> (ok: Bool, message: String) {
        guard FileManager.default.fileExists(atPath: source) else {
            return (false, "source file not found: \(source)")
        }
        
        let result: (ok: Bool, message: String)
        if sbxready {
            do {
                let data = try Data(contentsOf: URL(fileURLWithPath: source))
                result = sbxoverwrite(path: target, data: data)
            } catch {
                result = (false, "sbx read source failed: \(error.localizedDescription)")
            }
        } else {
            result = (false, "sbx not ready")
        }
        
        if result.ok {
            return result
        }

        guard fallback_vfs else {
            return result
        }
        
        guard vfsready else {
            return (false, result.message + " | vfs not ready")
        }
        
        let ok = vfsoverwritefromlocalpath(target: target, source: source)
        return ok ? (true, "ok (vfs overwrite)") : (false, result.message + " | vfs overwrite failed")
    }
    
    @discardableResult
    func lara_overwritefile(target: String, data: Data, fallback_vfs: Bool = true) -> (ok: Bool, message: String) {
        let result = sbxready ? sbxoverwrite(path: target, data: data) : (false, "sbx not ready")
        if result.0 {
            return result
        }

        guard fallback_vfs else {
            return result
        }
        
        guard vfsready else {
            return (false, result.1 + ", vfs not ready")
        }
        
        let ok = vfsoverwritewithdata(target: target, data: data)
        return ok ? (true, "vfs overwrite ok") : (false, result.1 + ", vfs overwrite failed")
    }
    
    func vfszeropage(at path: String, dumb: Bool) -> Bool {
        if dumb {
            guard vfsready else {
                self.logmsg("(vfs) zerofile failed (vfs not ready)")
                return false
            }
    
            let ok = path.withCString { vfs_zerofile($0) } == 0

            if !ok {
                self.logmsg("(vfs) zerofile failed")
                return false
            }
            
            self.logmsg("(vfs) zeroed \(path)")
            return true
        } else {
            let result = path.withCString { cpath in
                vfs_zeropage(cpath, 0)
            }

            if result != 0 {
                self.logmsg("(vfs) zeropage failed")
                return false
            }
    
            self.logmsg("(vfs) zeroed first page of \(path)")
            return true
        }
    }
    
    func sbxgettoken(pid: Int32) -> UInt64? {
        let addr = sbx_gettoken(pid)

        guard addr != 0 else {
            return nil
        }

        return addr
    }

    func sbxgettokenstring(pid: Int32) -> String? {
        guard let cstr = sbx_copytoken(pid) else {
            return nil
        }
        defer { sbx_freestr(cstr) }
        return String(cString: cstr)
    }

    func sbxissuetoken(extClass: String, path: String) -> String? {
        guard let cstr = sbx_issue_token(extClass, path) else {
            return nil
        }
        defer { sbx_freestr(cstr) }
        return String(cString: cstr)
    }
    
    func sbxelevate() {
        DispatchQueue.main.async {
            sbx_elevate();
        }
    }
    
    func isapfs(_ path: String) -> Bool {
        var s = statfs()
        guard path.withCString({ statfs($0, &s) }) == 0 else {
            return false
        }
        
        let fstypename = s.f_fstypename
        return withUnsafePointer(to: fstypename) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: fstypename)) {
                String(cString: $0) == "apfs"
            }
        }
    }

    // inspired by nugget from leminlimez
    func PPHelper() -> Bool {
        do {
            let fm = FileManager.default
            let dataFolder = "/private/var/mobile/Containers/Data/Application"
            let bundleFolder = "/private/var/containers/Bundle/Application"
            var bundleIDs = ["com.apple.PosterBoard"]
            if UIDevice.current.userInterfaceIdiom == .phone {
                bundleIDs.append("com.apple.CarPlayWallpaper")
            }
            guard let appList = getAppList() else { return false}
            var hashes: [String:String] = [:]
            for bundleID in bundleIDs {
                if let appInfo = appList[bundleID] {
                    hashes[bundleID] = appInfo.dataFolder
                } else {
                    // this shouldn't happen
                    logmsg("Could not find app with bundle ID \(bundleID).")
                    return false
                }
            }
            var PPbundleID = "com.leemin.Pocket-Poster"
            for (bundleID, info) in appList {
                if info.executable == "Pocket Poster" {
                    PPbundleID = bundleID
                    break
                } else if info.executable == "LiveContainer" {
                    PPbundleID = bundleID
                }
            }
            if let PPHash = appList[PPbundleID]?.dataFolder {
                for bundleID in hashes.keys {
                    let fileName = "Nugget" + bundleID.replacingOccurrences(of: "com.apple.", with: "") + "Hash"
                    let content = hashes[bundleID]!
                    let filePath = dataFolder + "/" + PPHash + "/Documents/" + fileName
                    try content.write(to: URL(fileURLWithPath: filePath), atomically: true, encoding: .utf8)
                    logmsg("Wrote hash \(content) to \(filePath)")
                }
                return true
            } else {
                logmsg("Please install Pocket Poster before using Pocket Poster Helper. If you do have Pocket Poster installed, make sure you did not modify the bundle ID. If you installed Pocket Poster inside of LiveContainer, make sure you also did not modify the bundle ID of LiveContainer.")
                return false
            }
        } catch {
            logmsg("Error with Pocket Poster Helper: \(error.localizedDescription)")
            return false
        }
    }

    func getAppList() -> [String:AppInfo]? {
        let fm = FileManager.default
        let dataFolder = "/private/var/mobile/Containers/Data/Application"
        let bundleFolder = "/private/var/containers/Bundle/Application"
        var appList: [String:AppInfo] = [:]
        do {
            let appData = try fm.contentsOfDirectory(atPath: dataFolder)
            for app in appData {
                if let plist = NSDictionary(contentsOf: URL(fileURLWithPath: dataFolder + "/" + app + "/.com.apple.mobile_container_manager.metadata.plist")),
                    let bundleID = plist["MCMMetadataIdentifier"] as? String {
                    appList[bundleID] = AppInfo(executable: "", displayName: "", bundleName: "", dataFolder: app, bundleFolder: "")
                }
            }

            let appBundles = try fm.contentsOfDirectory(atPath: bundleFolder)
            for app in appBundles {
                let appPath = bundleFolder + "/" + app
                let contents = try fm.contentsOfDirectory(atPath: appPath)
                for item in contents {
                    if item.hasSuffix(".app") {
                        if let plist = NSDictionary(contentsOf: URL(fileURLWithPath: appPath + "/" + item + "/Info.plist")),
                            let bundleID = plist["CFBundleIdentifier"] as? String {
                            let executable = plist["CFBundleExecutable"] as? String ?? ""
                            let displayName = plist["CFBundleDisplayName"] as? String ?? ""
                            let bundleName = plist["CFBundleName"] as? String ?? ""
                            let dataFolderID = appList[bundleID]?.dataFolder ?? ""
                            let appInfo = AppInfo(executable: executable, displayName: displayName, bundleName: bundleName, dataFolder: dataFolderID, bundleFolder: app)
                            appList[bundleID] = appInfo
                        }
                        break
                    }
                }

            }
        } catch {
            logmsg("Error getting app list: \(error.localizedDescription)")
            return nil
        }
        return appList
    }
    
    func setplistvalue(path: String, key: (key: String, value: Any?), force: Bool = false) -> (ok: Bool, message: String) {
        do {
            let fm = FileManager.default
            var dict = NSMutableDictionary()
            if !fm.fileExists(atPath: path) {
                if !force { return (false, "file at \(path) does not exist or couldn't be found") }
            } else {
                dict = try loadMutablePropertyListDictionary(from: URL(fileURLWithPath: path))
            }
            if let value = key.value {
                dict[key.key] = value
            } else {
                dict.removeObject(forKey: key.key)
            }
            let data = try PropertyListSerialization.data(
                fromPropertyList: dict,
                format: .binary,
                options: 0
            )
            let result = self.lara_overwritefile(
                target: path,
                data: data
            )
            if result.ok {
                return (true, "overwrote plist at path \(path)")
            } else {
                return(false, "overwrite failed: \(result.message)")
            }
        } catch {
            return (false, "an error occurred: \(error)")
        }
    }

    func getplistvalue(path: String, key: String) -> (ok: Bool, message: String, value: Any?) {
        do {
            let fm = FileManager.default
            if fm.fileExists(atPath: path) {
                let dict = try loadMutablePropertyListDictionary(from: URL(fileURLWithPath: path))
                if let value = dict[key] {
                    return (true, "success", value)
                } else {
                    return (false, "key \(key) not found", nil)
                }
            } else {
                return (false, "file at \(path) does not exist or couldn't be found", nil)
            }
        } catch {
            return (false, "an error occurred: \(error)", nil)
        }
    }

    @discardableResult
    func apfsown(path: String, uid: UInt32, gid: UInt32) -> Bool {
        if !isapfs(path) {
            print("\(path) is apfs!")
        }
        
        let result = path.withCString { cPath in
            apfs_own(cPath, uid_t(uid), gid_t(gid))
        }
        
        if result != 0 {
            print("failed to chown \(path)")
            return false
        }
        
        print("changed owner of \(path) to \(uid):\(gid)!")
        return true
    }
    
    #if !DISABLE_REMOTECALL
    func rcinit(process: String, migbypass: Bool = false, completion: ((Bool) -> Void)? = nil) {
        guard dsready, !rcready, !lifecycleTeardownInFlight, !rcrunning,
              !sceneTransitioning, !appInBackground else {
            completion?(false)
            return
        }
        
        rcrunning = true
        rcLastError = nil
        rcInitSeq += 1
        cleanupQueue.async { [weak self] in
            self?.drainDeferredDestroyProcs(context: "rcinit-start")
        }
        let initSeq = rcInitSeq
        let generation = lifecycleGeneration
        let rcInitStart = CFAbsoluteTimeGetCurrent()
        logmsg("initializing remote call on \(process)...")
        // Watchdog: UI must never stay "Running..." forever if a target/MTE
        // wait stalls in RemoteCall init.
        DispatchQueue.main.asyncAfter(deadline: .now() + 20.0) { [weak self] in
            guard let self else { return }
            guard self.rcrunning && self.rcInitSeq == initSeq && !self.rcready else { return }
            // Do not clear rcrunning or advance rcInitSeq here: the C init may
            // still be writing to SpringBoard. Keep rcrunning true until that
            // init actually returns so a retry cannot start a second
            // overlapping RemoteCall init on the same target.
            self.rcLastError = "RemoteCall init timed out after 20s; still waiting for init to return"
            self.logmsg("remote call init timed out after 20s on \(process) (generation \(generation)); keeping init serialized")
            completion?(false)
        }
        
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let proc = RemoteCall(process: process, useMigFilterBypass: migbypass)
            DispatchQueue.main.async {
                guard let self = self else { return }
                if self.rcInitSeq != initSeq {
                    self.logmsg("remote call init finished after timeout/supersede; discarding")
                    if let proc {
                        self.cleanupQueue.async {
                            self.destroyDiscardedProc(proc, context: "rcinit-discard")
                        }
                    }
                    return
                }
                if self.lifecycleGeneration != generation || self.lifecycleTeardownInFlight ||
                   self.backgroundSuspendInFlight || self.appInBackground {
                    self.logmsg("remote call init finished after lifecycle change; discarding")
                    self.rcrunning = false
                    if let proc {
                        self.cleanupQueue.async {
                            self.destroyDiscardedProc(proc, context: "rcinit-lifecycle-discard")
                        }
                    }
                    completion?(false)
                    return
                }
                self.sbProc = proc
                let success = proc != nil
                if success, let proc {
                    cy_resume_external_proc()
                    ch_remote_set_session(proc)
                    ch_remote_end_drain()
                    lara_retry_extension_sb_cleanup()
                    self.logmsg("remote call initialized on \(process)")
                    self.rcLastError = nil
                    self.rcrunning = false
                    self.rcready = true
                    self.cleanupQueue.async { [weak self] in
                        guard let self else { return }
                        // Successful reinit/rebind reopens deferred-destroy
                        // processing after any prior suspend.
                        self.carrierSuspendedForLifecycle = false
                        cy_resume_deferred_remote_call_destroys()
                        self.drainDeferredDestroyProcs(context: "rcinit")
                    }
                } else {
                    self.logmsg("remote call init failed on \(process)")
                    let error = RemoteCall.lastInitError()
                    self.rcLastError = error
                    if let error, !error.isEmpty {
                        self.logmsg("remote call init failed on \(process): \(error)")
                    } else {
                        self.logmsg("remote call init failed on \(process)")
                    }
                    self.rcrunning = false
                }
                completion?(success)
            }
        }
    }
    
    func rcinitDaemon(serviceName: String, framework: String? = nil, process: String, migbypass: Bool = false, completion: ((RemoteCall?) -> Void)? = nil) {
        guard dsready, let sbProc, !rcrunning, !sceneTransitioning,
              !lifecycleTeardownInFlight, !appInBackground else {
            completion?(nil)
            return
        }
        
        rcrunning = true
        let generation = lifecycleGeneration
        logmsg("initializing remote call on \(process)...")
        
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            if process.withCString({ proc_find_by_name($0) == 0 }) {
                wake_up_daemon(sbProc, serviceName, framework)
                sleep(1) // give the daemon some time to start up
            }
            
            let proc = RemoteCall(process: process, useMigFilterBypass: migbypass)
            
            DispatchQueue.main.async {
                guard let self = self else {
                    completion?(nil)
                    return
                }
                let stale = self.lifecycleGeneration != generation ||
                    self.lifecycleTeardownInFlight || self.backgroundSuspendInFlight ||
                    self.appInBackground || !self.dsready
                if stale {
                    self.rcrunning = false
                    if let proc {
                        self.cleanupQueue.async { [weak self] in
                            self?.destroyDiscardedProc(proc, context: "rcinitDaemon-lifecycle-discard")
                        }
                    }
                    self.logmsg("remote call init on \(process) finished after lifecycle change; discarding")
                    completion?(nil)
                    return
                }
                let success = proc != nil
                if success {
                    self.logmsg("remote call initialized on \(process)")
                } else {
                    let error = RemoteCall.lastInitError()
                    if let error, !error.isEmpty {
                        self.logmsg("remote call init failed on \(process): \(error)")
                    } else {
                        self.logmsg("remote call init failed on \(process)")
                    }
                }
                self.rcrunning = false
                completion?(proc)
            }
        }
    }
    
    func rcdestroy(completion: (() -> Void)? = nil) {
        guard rcready || sbProc != nil || ytProc != nil else {
            completion?()
            return
        }
        logmsg("destroying remote call session...")
        cancelActiveDecryptForLifecycle("rcdestroy")
        bumpLifecycleGeneration()
        ch_remote_begin_drain()
        let generation = lifecycleGeneration
        let deadline = CFAbsoluteTimeGetCurrent() + 11.0
        rcready = false
        let proc = sbProc
        let yt = ytProc
        sbProc = nil
        ytProc = nil
        cleanupQueue.async { [weak self] in
            guard let self else { return }
            guard self.lifecycleGeneration == generation else {
                self.retainSupersededRemoteCalls([proc, yt], context: "rcdestroy")
                return
            }
            self.drainDeferredDestroyProcs(context: "rcdestroy-start")
            self.prepareExtensionCleanupBeforeTeardown(context: "rcdestroy",
                                                       generation: generation,
                                                       deadline: deadline) { [weak self] in
                guard let self else { return }
                guard self.lifecycleGeneration == generation else {
                    self.retainSupersededRemoteCalls([proc, yt], context: "rcdestroy")
                    return
                }
                let drained = self.prepareRemoteCallTeardown()
                let preserveTheme = (proc != nil && !proc!.isBroken && proc!.isTargetAlive)
                cy_clear_external_proc_preserving_theme(preserveTheme)
                self.destroyRemoteCallsIfSafe(drained, proc, yt, context: "rcdestroy")
                self.drainDeferredDestroyProcs(context: "rcdestroy-end")
                DispatchQueue.main.async {
                    self.logmsg("remote call session destroyed")
                    completion?()
                }
            }
        }
    }

    func stashKRWToLaunchd(completion: ((Bool) -> Void)? = nil) {
        guard dsready, !rcrunning else {
            completion?(false)
            return
        }
        // libkrw port: requires RemoteCall to launchd (disabled).
        rcLastError = L("stash KRW disabled in data-only libkrw port (RemoteCall unsupported)")
        logmsg("(libkrw) stash KRW disabled (RemoteCall unsupported)")
        completion?(false)
    }

    //  params:
    //  - name: function to call
    //  - args: up to 8 args in registers (x0-x7) and extra args passed to stack pointer
    //  - timeout: timeout in ms
    //  ret: return value from rc
    func rccall(name: String, args: [UInt64] = [], timeout: Int32 = 100) -> UInt64 {
        guard rcready else { return 0 }
        let RTLD_DEFAULT = UnsafeMutableRawPointer(bitPattern: -2)
        let ptr = dlsym(RTLD_DEFAULT, name)
        var argsCopy = args
        return name.withCString { (cName: UnsafePointer<CChar>) -> UInt64 in
            UInt64(argsCopy.withUnsafeMutableBufferPointer { buffer in
                sbProc?.doStable(
                    withTimeout: timeout,
                    functionName: UnsafeMutablePointer(mutating: cName),
                    functionPointer: ptr,
                    args: buffer.baseAddress,
                    argCount: UInt(args.count)
                ) ?? 0
            })
        }
    }
    #endif
}
