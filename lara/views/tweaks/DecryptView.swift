//
//  DecryptView.swift
//  lara
//
//  Created by neonmodder123 on 23.05.26.
//

import SwiftUI
import Combine

struct DecryptApp: Identifiable {
    let id = UUID()
    let name: String
    let bundleID: String
    let bundlePath: String
    let executable: String
    let icon: UIImage?
    var isEncrypted: DecryptStatus = .unknown
}

enum DecryptStatus {
    case encrypted, unencrypted, unknown
}

/// Shared, view-independent state for App Decrypt.
///
/// SwiftUI `@State` lives with a view identity and can be reset when the view is
/// recreated (navigation, parent rebuild, etc.).  Keeping the job guard, pending
/// launch state, cached app list and result messages here means recreated views
/// still see the running job and cannot start a second one.
final class DecryptRunCoordinator: ObservableObject {
    static let shared = DecryptRunCoordinator()

    @Published private(set) var apps: [DecryptApp] = []
    @Published private(set) var appsLoading = false
    @Published private(set) var isRunning = false
    @Published private(set) var decryptingBundleID: String? = nil
    @Published private(set) var statusText: String? = nil
    @Published var errormsg: String? = nil
    @Published var warnmsg: String? = nil

    private let documentspath = NSSearchPathForDirectoriesInDomains(.documentDirectory, .userDomainMask, true).first ?? ""

    private var appsLoaded = false
    private var appsGeneration: UInt64 = 0

    private var activeJobID: UUID? = nil
    private var pendingJobID: UUID? = nil
    private var pendingApp: DecryptApp? = nil
    private var decryptStartedJobID: UUID? = nil
    private var recoveryWorkItem: DispatchWorkItem? = nil
    private var pendingResolveRetryWorkItem: DispatchWorkItem? = nil
    private var lifecycleDeferLoggedJobID: UUID? = nil
    private var pendingBackgroundTask: UIBackgroundTaskIdentifier = .invalid

    private let jobStateLock = NSLock()
    private var activeDecryptGroup: DispatchGroup? = nil
    private var activeDecryptWorkItem: DispatchWorkItem? = nil
    private var pendingPidWaitGroup: DispatchGroup? = nil
    private var pendingPidWaitCount: Int = 0
    private var activeJobToken: UInt64 = 0
    private var activeJobCancelled = false
    private var activeDecryptWorkStarted = false

    // Each job gets a monotonically increasing cancellation token. A job's
    // work checks its own token so a cancelled job can never observe a reset
    // token from a later job and touch kernel state again.
    private func nextJobTokenLocked() -> UInt64 {
        activeJobToken &+= 1
        if activeJobToken == 0 { activeJobToken = 1 }
        return activeJobToken
    }

    private func currentJobToken() -> UInt64 {
        jobStateLock.lock()
        defer { jobStateLock.unlock() }
        return activeJobToken
    }

    private func isJobCancelled(_ token: UInt64) -> Bool {
        jobStateLock.lock()
        defer { jobStateLock.unlock() }
        return activeJobCancelled || token != activeJobToken
    }

    private func short(_ id: UUID) -> String {
        String(id.uuidString.prefix(8))
    }

    private func log(_ message: String) {
        laramgr.shared.logmsg("(decrypt) \(message)")
    }

    private func lifecycleAllowsDecryptStart() -> Bool {
        let mgr = laramgr.shared
        return mgr.dsready && mgr.sbxready && mgr.sceneIsActive &&
            !mgr.appInBackground && !mgr.lifecycleTeardownInFlight &&
            !mgr.sceneTransitioning && !mgr.rcrunning &&
            lara_ext_kernel_io_is_enabled()
    }

    private func lifecycleAllowsActiveWork() -> Bool {
        let mgr = laramgr.shared
        return mgr.dsready && mgr.sbxready && mgr.sceneIsActive &&
            !mgr.appInBackground && !mgr.lifecycleTeardownInFlight &&
            !mgr.sceneTransitioning && !mgr.rcrunning &&
            lara_ext_kernel_io_is_enabled()
    }

    private func appExecutablePath(_ app: DecryptApp) -> String {
        app.bundlePath + "/" + app.executable
    }

    private func appHasExtensions(_ app: DecryptApp) -> Bool {
        let fm = FileManager.default
        for sub in ["PlugIns", "Extensions"] {
            let dir = app.bundlePath + "/" + sub
            if let items = try? fm.contentsOfDirectory(atPath: dir) {
                if items.contains(where: { $0.hasSuffix(".appex") }) {
                    return true
                }
            }
        }
        return false
    }

    private func requiresRemoteCallPreflight(_ app: DecryptApp) -> Bool {
        guard appHasExtensions(app) else { return false }
        let mgr = laramgr.shared
        if mgr.rcready && mgr.sbProc != nil { return false }
        errormsg = "SpringBoard RemoteCall is not ready. Initialize RemoteCall before decrypting apps with extensions."
        log("start blocked for \(app.bundleID): extensions require a healthy SpringBoard RemoteCall session")
        return true
    }

    // Every kernel pid lookup is tracked by the pending-wait group so
    // hasActiveDecryptJob()/afterActiveDecryptJob() cannot let ds_fini() run
    // while a find_process_pid() call is still in flight. The lookup verifies
    // proc_pidpath against the target bundle executable so a same-named process
    // at another path is never reused without relaunching the app.
    private func trackedFindProcessPid(_ app: DecryptApp, token: UInt64) -> pid_t {
        guard !isJobCancelled(token) else { return -1 }
        jobStateLock.lock()
        guard !activeJobCancelled, token == activeJobToken else {
            jobStateLock.unlock()
            return -1
        }
        let group = pendingPidWaitGroup ?? DispatchGroup()
        pendingPidWaitGroup = group
        pendingPidWaitCount += 1
        group.enter()
        jobStateLock.unlock()
        defer { self.finishPendingPidWait(group) }
        guard !self.isJobCancelled(token) else { return -1 }
        let pid = find_process_pid_verified(app.executable, appExecutablePath(app))
        guard !self.isJobCancelled(token) else { return -1 }
        return pid
    }

    // MARK: - App list

    func loadApps(force: Bool = false) {
        guard laramgr.shared.sbxready else { return }
        guard !appsLoading else { return }
        if !force && appsLoaded { return }

        let gen = appsGeneration
        appsLoading = true

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let started = Date()
            var results: [DecryptApp] = []
            let bundleFolder = "/private/var/containers/Bundle/Application"

            if let bundles = try? FileManager.default.contentsOfDirectory(atPath: bundleFolder) {
                for bundle in bundles {
                    let appPath = bundleFolder + "/" + bundle
                    guard let contents = try? FileManager.default.contentsOfDirectory(atPath: appPath) else { continue }
                    for item in contents {
                        guard item.hasSuffix(".app") else { continue }
                        let fullAppPath = appPath + "/" + item
                        let infoPath = fullAppPath + "/Info.plist"
                        guard let info = NSDictionary(contentsOfFile: infoPath) else { continue }

                        let executable = info["CFBundleExecutable"] as? String ?? ""
                        if executable.isEmpty { continue }
                        let bundleid = info["CFBundleIdentifier"] as? String ?? ""
                        let name = (info["CFBundleDisplayName"] as? String) ??
                                   (info["CFBundleName"] as? String) ??
                                   (item as NSString).deletingPathExtension

                        var icon: UIImage? = nil
                        if let icons = info["CFBundleIcons"] as? [String: Any],
                           let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
                           let iconfiles = primary["CFBundleIconFiles"] as? [String],
                           let iconname = iconfiles.last {
                            let iconpath = fullAppPath + "/" + iconname
                            if let img = UIImage(contentsOfFile: iconpath) { icon = img }
                            else if let img = UIImage(contentsOfFile: iconpath + "@2x.png") { icon = img }
                            else if let img = UIImage(contentsOfFile: iconpath + ".png") { icon = img }
                        }

                        let encResult = is_encrypted(fullAppPath, executable)
                        let status: DecryptStatus
                        if encResult > 0 { status = .encrypted }
                        else if encResult == 0 { status = .unencrypted }
                        else { status = .unknown }

                        results.append(DecryptApp(
                            name: name, bundleID: bundleid, bundlePath: fullAppPath,
                            executable: executable,
                            icon: icon ?? UIImage(named: "unknown"),
                            isEncrypted: status
                        ))
                        break
                    }
                }
            }

            results.sort { $0.name.lowercased() < $1.name.lowercased() }
            let elapsed = Date().timeIntervalSince(started)

            DispatchQueue.main.async {
                guard let self = self, gen == self.appsGeneration else { return }
                guard laramgr.shared.sbxready else {
                    self.appsLoading = false
                    return
                }
                self.apps = results
                self.appsLoaded = true
                self.appsLoading = false
                laramgr.shared.logmsg(String(format: "(decrypt) loaded %d apps in %.2fs", results.count, elapsed))
            }
        }
    }

    func resetApps() {
        appsGeneration &+= 1
        apps.removeAll()
        appsLoaded = false
        appsLoading = false
    }

    // MARK: - Decrypt job entry points

    func startDecrypt(_ app: DecryptApp) {
        guard activeJobID == nil else {
            log("start ignored for \(app.bundleID): job \(activeJobID.map { short($0) } ?? "?") active")
            return
        }
        guard laramgr.shared.dsready else {
            errormsg = "Kernel R/W not ready, run the exploit first."
            return
        }
        guard laramgr.shared.sbxready else {
            errormsg = "Sandbox not escaped."
            return
        }
        guard lifecycleAllowsDecryptStart() else {
            errormsg = "App Decrypt is unavailable while the app is in the background or tearing down."
            log("start ignored for \(app.bundleID): lifecycle/background gate")
            return
        }
        if requiresRemoteCallPreflight(app) { return }

        let appurl = URL(fileURLWithPath: app.bundlePath)
        var total: Int64 = 0
        if let enumerator = FileManager.default.enumerator(at: appurl, includingPropertiesForKeys: [.fileSizeKey]) {
            for case let furi as URL in enumerator {
                if let fs = (try? furi.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
                    total += Int64(fs)
                }
            }
        }
        if total > 200 * 1024 * 1024 {
            Alertinator.shared.alert(
                title: "Large App",
                body: "This app is over 200 MB, decryption may take a while.",
                actionLabel: "Continue",
                action: { [weak self] in self?.runDecrypt(app) }
            )
            return
        }
        runDecrypt(app)
    }

    func runDecrypt(_ app: DecryptApp) {
        guard activeJobID == nil else {
            log("run ignored for \(app.bundleID): job \(activeJobID.map { short($0) } ?? "?") active")
            return
        }
        guard laramgr.shared.dsready else {
            errormsg = "Kernel R/W not ready, run the exploit first."
            return
        }
        guard laramgr.shared.sbxready else {
            errormsg = "Sandbox not escaped."
            return
        }
        guard lifecycleAllowsDecryptStart() else {
            errormsg = "App Decrypt is unavailable while the app is in the background or tearing down."
            log("run ignored for \(app.bundleID): lifecycle/background gate")
            return
        }
        if requiresRemoteCallPreflight(app) { return }

        errormsg = nil
        warnmsg = nil
        let jobID = UUID()
        activeJobID = jobID
        isRunning = true
        decryptingBundleID = app.bundleID
        statusText = "Preparing \(app.name)..."
        lifecycleDeferLoggedJobID = nil
        log("job \(short(jobID)) start bundle=\(app.bundleID)")

        jobStateLock.lock()
        let jobToken = nextJobTokenLocked()
        activeJobCancelled = false
        activeDecryptWorkStarted = false
        jobStateLock.unlock()
        _ = lara_cancel_begin()

        // Kernel-backed PID lookup must never run on the main thread.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let existingPid = self.trackedFindProcessPid(app, token: jobToken)
            DispatchQueue.main.async {
                guard self.activeJobID == jobID else { return }
                self.continueRunDecrypt(app, jobID: jobID, jobToken: jobToken,
                                        existingPid: existingPid)
            }
        }
    }

    private func continueRunDecrypt(_ app: DecryptApp, jobID: UUID,
                                    jobToken: UInt64, existingPid: pid_t) {
        guard !isJobCancelled(jobToken) else {
            finishJob(jobID, error: "Decryption cancelled.", logReason: "lifecycle_cancel")
            return
        }
        if existingPid > 0 {
            // Existing-PID no-relaunch path: still bring the app foreground and
            // wait for the return so its encrypted __TEXT pages fault in before
            // process-memory copy (a prewarmed/background app may have only the
            // Mach-O header mapped, making memory==disk).
            log("job \(short(jobID)) using existing pid=\(existingPid); foregrounding \(app.bundleID) without relaunch")
            statusText = "Bringing \(app.name) to foreground..."
        } else {
            log("job \(short(jobID)) \(app.bundleID) not running; launching")
            statusText = "Waiting for \(app.name) to launch..."
        }
        pendingApp = app
        pendingJobID = jobID

        var bgTask: UIBackgroundTaskIdentifier = .invalid
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "AutoResumeDecrypt") { [weak self] in
            DispatchQueue.main.async {
                self?.handlePendingBackgroundExpired(jobID: jobID)
            }
        }
        pendingBackgroundTask = bgTask

        guard !isJobCancelled(jobToken), lifecycleAllowsDecryptStart() else {
            pendingApp = nil
            pendingJobID = nil
            endPendingBackgroundTask()
            finishJob(jobID, error: "Decryption cancelled.", logReason: "lifecycle_cancel")
            return
        }
        let ret = launch_app(app.bundleID)
        guard !isJobCancelled(jobToken) else {
            finishJob(jobID, error: "Decryption cancelled.", logReason: "lifecycle_cancel")
            return
        }
        guard ret == 0 else {
            log("job \(short(jobID)) launch/foreground failed ret=\(ret) existingPid=\(existingPid)")
            if existingPid > 0 {
                // Re-verify the existing process identity before using the
                // old PID: it may have exited/jetsammed between lookup and the
                // foreground request, and PID reuse could target an unrelated
                // process. Run the kernel-backed path lookup off the main
                // thread so launch failure recovery never blocks the UI.
                pendingApp = nil
                pendingJobID = nil
                recoveryWorkItem?.cancel()
                recoveryWorkItem = nil
                endPendingBackgroundTask()
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    guard let self else { return }
                    let verifiedPid = self.trackedFindProcessPid(app, token: jobToken)
                    DispatchQueue.main.async {
                        guard !self.isJobCancelled(jobToken), verifiedPid > 0, verifiedPid == existingPid else {
                            self.log("job \(self.short(jobID)) existing pid=\(existingPid) no longer matches after foreground failure (verified=\(verifiedPid)); failing cleanly")
                            self.finishJob(jobID, error: "App exited before it could be foregrounded. Open it manually and try again.", logReason: "launch_failed")
                            return
                        }
                        self.log("job \(self.short(jobID)) foreground request failed; proceeding with re-verified existing pid=\(verifiedPid)")
                        self.doDecrypt(app, pid: verifiedPid, jobID: jobID, token: jobToken)
                    }
                }
                return
            }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else { return }
                let fallbackPid = self.trackedFindProcessPid(app, token: jobToken)
                DispatchQueue.main.async {
                    guard !self.isJobCancelled(jobToken) else {
                        self.finishJob(jobID, error: "Decryption cancelled.", logReason: "lifecycle_cancel")
                        return
                    }
                    if fallbackPid > 0 {
                        self.pendingApp = nil
                        self.pendingJobID = nil
                        self.recoveryWorkItem?.cancel()
                        self.recoveryWorkItem = nil
                        self.endPendingBackgroundTask()
                        self.doDecrypt(app, pid: fallbackPid, jobID: jobID, token: jobToken)
                        return
                    }
                    self.finishJob(jobID, error: "Could not launch app. Open it manually.", logReason: "launch_failed")
                }
            }
            return
        }
        if existingPid > 0 {
            log("job \(short(jobID)) foregrounded \(app.bundleID) pid=\(existingPid), waiting for return")
        } else {
            log("job \(short(jobID)) launched \(app.bundleID), waiting for return")
        }

        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            DispatchQueue.main.async {
                guard self.pendingJobID == jobID, !self.isJobCancelled(jobToken) else {
                    self.log("job \(self.short(jobID)) recovery timer skipped (pending already resolved)")
                    return
                }
                let mgr = laramgr.shared
                if mgr.sceneIsActive && !mgr.appInBackground {
                    self.resolvePending(jobID: jobID, reason: "timer")
                    return
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    launch_app(Bundle.main.bundleIdentifier!)
                    usleep(500000)
                    DispatchQueue.main.async {
                        self.resolvePending(jobID: jobID, reason: "timer")
                    }
                }
            }
        }
        recoveryWorkItem = work
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    /// Called from the view's didBecomeActive observer. Safe to call from any
    /// number of (possibly recreated) views; only the first resolver wins.
    func handleDidBecomeActive() {
        guard let jobID = pendingJobID else { return }
        log("job \(short(jobID)) didBecomeActive")
        resolvePending(jobID: jobID, reason: "didBecomeActive")
    }

    private func handlePendingBackgroundExpired(jobID: UUID) {
        guard pendingJobID == jobID else {
            endPendingBackgroundTask()
            return
        }
        // Expiry is not cancellation: keep the pending launch/return job alive
        // so returning to lara later can still resolve the target app pid.
        log("job \(short(jobID)) background task expired while waiting for launch; keeping pending flow")
        endPendingBackgroundTask()
        schedulePendingResolveRetry(jobID: jobID, reason: "bg_expired")
    }

    private func schedulePendingResolveRetry(jobID: UUID, reason: String) {
        guard pendingResolveRetryWorkItem == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingResolveRetryWorkItem = nil
            guard self.activeJobID == jobID, self.pendingJobID == jobID else { return }
            let token = self.currentJobToken()
            guard !self.isJobCancelled(token) else { return }
            let retryReason = reason.hasSuffix("_retry") ? reason : reason + "_retry"
            self.resolvePending(jobID: jobID, reason: retryReason)
        }
        pendingResolveRetryWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    private func cancelPendingResolveRetry() {
        pendingResolveRetryWorkItem?.cancel()
        pendingResolveRetryWorkItem = nil
    }

    private func resolvePending(jobID: UUID, reason: String) {
        guard activeJobID == jobID, pendingJobID == jobID, let app = pendingApp else {
            log("job \(short(jobID)) pending resolve ignored reason=\(reason)")
            return
        }
        let token = currentJobToken()
        guard !isJobCancelled(token) else {
            log("job \(short(jobID)) pending resolve cancelled reason=\(reason)")
            return
        }
        guard lifecycleAllowsActiveWork() else {
            if lifecycleDeferLoggedJobID != jobID {
                lifecycleDeferLoggedJobID = jobID
                log("job \(short(jobID)) pending resolve deferred until foreground/carrier ready reason=\(reason)")
            }
            schedulePendingResolveRetry(jobID: jobID, reason: reason)
            return
        }
        lifecycleDeferLoggedJobID = nil

        // Clear pending state before doing anything that could re-enter here
        // (didBecomeActive and the recovery timer both race to resolve).
        pendingJobID = nil
        pendingApp = nil
        cancelPendingResolveRetry()
        recoveryWorkItem?.cancel()
        recoveryWorkItem = nil
        endPendingBackgroundTask()

        // Kernel-backed PID lookup must never run on the main thread.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let pid = self.trackedFindProcessPid(app, token: token)
            DispatchQueue.main.async {
                self.log("job \(self.short(jobID)) pending resolved reason=\(reason) pid=\(pid)")
                guard !self.isJobCancelled(token) else {
                    self.log("job \(self.short(jobID)) pending resolve cancelled after pid lookup reason=\(reason)")
                    return
                }
                if pid > 0 {
                    self.doDecrypt(app, pid: pid, jobID: jobID, token: token)
                } else {
                    // Returning from the launched app fires didBecomeActive before the
                    // kernel carrier resumes; find_process_pid can transiently return
                    // -1. Retry for a few seconds instead of failing the job.
                    self.waitForPid(jobID: jobID, app: app, attempt: 0, reason: reason)
                }
            }
        }
    }

    private func scheduleWaitForPidRetry(jobID: UUID, app: DecryptApp,
                                         attempt: Int, reason: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self else { return }
            self.waitForPid(jobID: jobID, app: app, attempt: attempt, reason: reason)
        }
    }

    private func waitForPid(jobID: UUID, app: DecryptApp, attempt: Int, reason: String) {
        guard activeJobID == jobID, decryptStartedJobID != jobID else { return }
        let token = currentJobToken()
        guard !isJobCancelled(token) else { return }
        guard lifecycleAllowsActiveWork() else {
            if lifecycleDeferLoggedJobID != jobID {
                lifecycleDeferLoggedJobID = jobID
                log("job \(short(jobID)) waiting for foreground/carrier before pid lookup after \(reason)")
            }
            scheduleWaitForPidRetry(jobID: jobID, app: app, attempt: attempt, reason: reason)
            return
        }
        lifecycleDeferLoggedJobID = nil
        if attempt >= 40 {
            finishJob(jobID, error: "App is not running, try again.", logReason: "pid_missing_\(reason)")
            return
        }
        if attempt == 0 || attempt % 4 == 0 {
            log("job \(short(jobID)) waiting for pid after \(reason) (attempt \(attempt))")
        }
        jobStateLock.lock()
        guard activeJobID == jobID, decryptStartedJobID != jobID,
              !activeJobCancelled, token == activeJobToken else {
            jobStateLock.unlock()
            return
        }
        let group = pendingPidWaitGroup ?? DispatchGroup()
        pendingPidWaitGroup = group
        pendingPidWaitCount += 1
        group.enter()
        jobStateLock.unlock()

        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self else {
                group.leave()
                return
            }
            defer { self.finishPendingPidWait(group) }
            guard !self.isJobCancelled(token) else { return }
            let pid = self.trackedFindProcessPid(app, token: token)
            DispatchQueue.main.async {
                guard self.activeJobID == jobID, self.decryptStartedJobID != jobID,
                      !self.isJobCancelled(token) else { return }
                if pid > 0 {
                    self.log("job \(self.short(jobID)) pid found=\(pid) after wait")
                    self.doDecrypt(app, pid: pid, jobID: jobID, token: token)
                } else if !self.lifecycleAllowsActiveWork() {
                    self.scheduleWaitForPidRetry(jobID: jobID, app: app,
                                                 attempt: attempt, reason: reason)
                } else {
                    self.waitForPid(jobID: jobID, app: app, attempt: attempt + 1, reason: reason)
                }
            }
        }
    }

    // Called from laramgr on brief inactive/background transitions. A pending
    // launch/return flow is user-driven (we just opened the target app), so it
    // must survive backgrounding. Only a decrypt worker that has actually
    // started is cancelled because the carrier has to be suspended safely.
    func suspendForBackgroundLifecycle(reason: String = "background") {
        jobStateLock.lock()
        let alreadyCancelled = activeJobCancelled
        let started = activeDecryptWorkStarted || activeDecryptGroup != nil
        jobStateLock.unlock()
        if started {
            if !alreadyCancelled {
                cancelActiveJobForLifecycle(reason: reason)
            }
            return
        }
        if let jobID = activeJobID {
            log("job \(short(jobID)) pending launch/return preserved across \(reason)")
        }
    }

    // Backgrounding must preserve a pending launch/wait (opening the target
    // app intentionally backgrounds lara). Cancel only an actually-running C
    // decrypt worker; termination/teardown still calls the full cancel below.
    func cancelRunningJobForBackground(reason: String) {
        suspendForBackgroundLifecycle(reason: reason)
    }

    // Called from laramgr lifecycle teardown on background/termination.
    // Lifecycle teardown must never join a long C decrypt: it requests
    // cooperative cancellation here and tears down RemoteCall/carrier
    // immediately. The worker and pending waitForPid timer check their job
    // token/atomic C abort flag; any deferred ds_fini waits for the active
    // work groups via afterActiveDecryptJob() instead of blocking teardown.
    func cancelActiveJobForLifecycle(reason: String) {
        lara_cancel_request()
        jobStateLock.lock()
        activeJobCancelled = true
        let workItem = activeDecryptWorkItem
        jobStateLock.unlock()
        workItem?.cancel()
        if Thread.isMainThread {
            cancelPendingLaunchOnMain(reason: reason)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.cancelPendingLaunchOnMain(reason: reason)
            }
        }
    }

    private func cancelPendingLaunchOnMain(reason: String) {
        guard let jobID = activeJobID, decryptStartedJobID == nil else { return }
        log("job \(short(jobID)) cancelled during launch (\(reason))")
        finishJob(jobID, error: "Decryption cancelled.", logReason: "lifecycle_cancel")
    }

    /// True while the C decrypt worker or a pending PID-wait timer is still
    /// running. Callers must not call ds_fini/krw_fini until this becomes false.
    func hasActiveDecryptJob() -> Bool {
        jobStateLock.lock()
        defer { jobStateLock.unlock() }
        return activeDecryptGroup != nil || pendingPidWaitCount > 0
    }

    /// Run `block` after any currently running C decrypt worker and pending
    /// PID-wait timer have exited. Does not block the caller; if a newer worker
    /// starts before the callback runs, waits for that one too.
    func afterActiveDecryptJob(_ block: @escaping () -> Void) {
        jobStateLock.lock()
        let active = activeDecryptGroup
        let pending = pendingPidWaitCount > 0 ? pendingPidWaitGroup : nil
        jobStateLock.unlock()
        guard active != nil || pending != nil else {
            block()
            return
        }
        let waitGroup = DispatchGroup()
        if let active {
            waitGroup.enter()
            active.notify(queue: DispatchQueue.global(qos: .userInitiated)) {
                waitGroup.leave()
            }
        }
        if let pending {
            waitGroup.enter()
            pending.notify(queue: DispatchQueue.global(qos: .userInitiated)) {
                waitGroup.leave()
            }
        }
        waitGroup.notify(queue: DispatchQueue.global(qos: .userInitiated)) { [weak self] in
            guard let self else {
                block()
                return
            }
            if self.hasActiveDecryptJob() {
                DispatchQueue.global(qos: .userInitiated).async {
                    self.afterActiveDecryptJob(block)
                }
            } else {
                block()
            }
        }
    }

    // Kept for compatibility with any off-main caller; lifecycle teardown now
    // uses hasActiveDecryptJob()/afterActiveDecryptJob() instead of blocking.
    func waitForActiveJobToFinish() {
        jobStateLock.lock()
        let group = activeDecryptGroup
        let waitGroup = pendingPidWaitGroup
        let pendingCount = pendingPidWaitCount
        jobStateLock.unlock()
        if pendingCount > 0 { waitGroup?.wait() }
        group?.wait()
    }

    private func finishPendingPidWait(_ group: DispatchGroup) {
        group.leave()
        jobStateLock.lock()
        pendingPidWaitCount = max(0, pendingPidWaitCount - 1)
        if pendingPidWaitCount == 0 && pendingPidWaitGroup === group {
            pendingPidWaitGroup = nil
        }
        jobStateLock.unlock()
    }

    private func endDecryptWork(_ group: DispatchGroup) {
        group.leave()
        jobStateLock.lock()
        if activeDecryptGroup === group {
            activeDecryptGroup = nil
            activeDecryptWorkItem = nil
        }
        jobStateLock.unlock()
    }

    private func doDecrypt(_ app: DecryptApp, pid: pid_t, jobID: UUID, token: UInt64) {
        guard activeJobID == jobID, decryptStartedJobID != jobID, !isJobCancelled(token) else {
            log("job \(short(jobID)) doDecrypt ignored (active=\(activeJobID.map { short($0) } ?? "none"))")
            return
        }
        guard lifecycleAllowsActiveWork() else {
            log("job \(short(jobID)) doDecrypt blocked by lifecycle/background")
            finishJob(jobID, error: "Decryption cancelled.", logReason: "lifecycle_unavailable")
            return
        }
        decryptStartedJobID = jobID
        statusText = "Decrypting \(app.name)..."

        let appName = (app.bundlePath as NSString).lastPathComponent
        let invalidNameChars = CharacterSet(charactersIn: "/:\\")
            .union(.newlines)
            .union(.controlCharacters)
        var safeName = app.name
            .components(separatedBy: invalidNameChars)
            .joined(separator: "_")
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "\t", with: "")
        while safeName.hasPrefix(".") { safeName.removeFirst() }
        if safeName.isEmpty { safeName = "DecryptedApp" }
        let ipaName = safeName + ".ipa"
        let workDir = documentspath + "/Decrypted/.tmp_" + UUID().uuidString
        let destAppPath = workDir + "/" + appName
        let payloadDir = workDir + "/Payload"
        let payloadAppPath = payloadDir + "/" + appName
        let ipaPath = documentspath + "/Decrypted/" + ipaName

        log("job \(short(jobID)) decrypting \(app.bundleID) pid=\(pid)...")

        let group = DispatchGroup()
        group.enter()
        jobStateLock.lock()
        if activeJobCancelled || token != activeJobToken {
            jobStateLock.unlock()
            group.leave()
            log("job \(short(jobID)) decrypt cancelled before worker start")
            DispatchQueue.main.async {
                self.finishJob(jobID, error: "Decryption cancelled.", logReason: "lifecycle_cancel")
            }
            return
        }
        activeDecryptGroup = group
        activeDecryptWorkStarted = true
        jobStateLock.unlock()

        let workItem = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            let fm = FileManager.default
            var ipaCreated = false
            let cleanupWork: () -> Void = {
                if fm.fileExists(atPath: workDir) {
                    do {
                        try fm.removeItem(atPath: workDir)
                    } catch {
                        self.log("cleanup failed: \(error.localizedDescription)")
                    }
                }
            }
            let abortIfCancelled: () -> Bool = {
                guard self.isJobCancelled(token) else { return false }
                lara_cancel_request()
                cleanupWork()
                if ipaCreated && fm.fileExists(atPath: ipaPath) {
                    do {
                        try fm.removeItem(atPath: ipaPath)
                    } catch {
                        self.log("stale IPA cleanup failed: \(error.localizedDescription)")
                    }
                }
                DispatchQueue.main.async {
                    self.finishJob(jobID, error: "Decryption cancelled.", logReason: "lifecycle_cancel")
                    self.log("job \(self.short(jobID)) cancelled during decrypt")
                }
                return true
            }

            if abortIfCancelled() { return }

            if fm.fileExists(atPath: workDir) {
                do {
                    try fm.removeItem(atPath: workDir)
                } catch {
                    DispatchQueue.main.async {
                        self.finishJob(jobID, error: "Failed to clean previous work directory: \(error.localizedDescription)", logReason: "preclean_failed")
                        self.log("pre-clean failed: \(error.localizedDescription)")
                    }
                    return
                }
            }
            do {
                try fm.createDirectory(atPath: payloadDir, withIntermediateDirectories: true)
            } catch {
                cleanupWork()
                DispatchQueue.main.async {
                    self.finishJob(jobID, error: "Failed to create work directory: \(error.localizedDescription)", logReason: "workdir_failed")
                    self.log("workdir failed: \(error.localizedDescription)")
                }
                return
            }

            self.log("job \(self.short(jobID)) scanning bundle...")
            var decCount: Int32 = 0
            var plainCount: Int32 = 0
            var failCount: Int32 = 0
            var dropCount: Int32 = 0
            let ret = decrypt_bundle_machos_mremap(app.bundlePath, destAppPath, pid,
                                                   &decCount, &plainCount, &failCount, &dropCount)
            if abortIfCancelled() { return }
            let remaining = count_encrypted_machos_in_bundle(destAppPath)
            self.log("job \(self.short(jobID)) bundle result ret=\(ret) decrypted=\(decCount) plain=\(plainCount) failed=\(failCount) dropped=\(dropCount) remaining=\(remaining)")

            guard ret == 0 && failCount == 0 && remaining == 0 else {
                cleanupWork()
                DispatchQueue.main.async {
                    let message: String
                    if remaining < 0 {
                        message = "Decryption verification failed: \(failCount) binary(ies) failed and bundle verification was incomplete. Check log."
                    } else {
                        message = "Decryption failed: \(failCount) binary(ies) failed, \(remaining) still encrypted. Check log."
                    }
                    self.finishJob(jobID, error: message, logReason: "bundle_failed")
                    self.log("job \(self.short(jobID)) aborting IPA: failed=\(failCount) remaining=\(remaining)")
                }
                return
            }

            if abortIfCancelled() { return }
            self.log("job \(self.short(jobID)) packing IPA...")
            do {
                try fm.moveItem(atPath: destAppPath, toPath: payloadAppPath)
            } catch {
                cleanupWork()
                DispatchQueue.main.async {
                    self.finishJob(jobID, error: "Failed to move app bundle: \(error.localizedDescription)", logReason: "move_failed")
                    self.log("move failed: \(error.localizedDescription)")
                }
                return
            }

            if abortIfCancelled() { return }
            do {
                try createZipArchive(
                    fromDirectory: URL(fileURLWithPath: workDir, isDirectory: true),
                    to: URL(fileURLWithPath: ipaPath)
                )
                ipaCreated = true
            } catch {
                cleanupWork()
                DispatchQueue.main.async {
                    self.finishJob(jobID, error: "Failed to create ipa: \(error.localizedDescription)", logReason: "zip_failed")
                    self.log("zip failed: \(error.localizedDescription)")
                }
                return
            }

            if abortIfCancelled() { return }
            cleanupWork()
            self.log("job \(self.short(jobID)) IPA packed")

            DispatchQueue.main.async {
                let warning = dropCount > 0
                    ? "IPA saved. Left out \(dropCount) app extension(s) that iOS blocked from decrypting."
                    : nil
                self.finishJob(jobID, warning: warning, logReason: "success")
                laramgr.shared.logmsg("(decrypt) ipa saved to \(ipaPath)")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    presentShareSheet(with: URL(fileURLWithPath: ipaPath))
                }
            }
        }
        jobStateLock.lock()
        activeDecryptWorkItem = workItem
        jobStateLock.unlock()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else {
                group.leave()
                return
            }
            defer { self.endDecryptWork(group) }
            if workItem.isCancelled {
                DispatchQueue.main.async {
                    self.finishJob(jobID, error: "Decryption cancelled.", logReason: "lifecycle_cancel")
                }
                return
            }
            workItem.perform()
        }
    }

    private func finishJob(_ jobID: UUID, error: String? = nil, warning: String? = nil, logReason: String) {
        guard activeJobID == jobID else {
            log("job \(short(jobID)) stale finish ignored reason=\(logReason)")
            return
        }
        activeJobID = nil
        pendingJobID = nil
        pendingApp = nil
        decryptStartedJobID = nil
        lifecycleDeferLoggedJobID = nil
        cancelPendingResolveRetry()
        jobStateLock.lock()
        activeJobCancelled = true
        activeDecryptWorkStarted = false
        jobStateLock.unlock()
        recoveryWorkItem?.cancel()
        recoveryWorkItem = nil
        endPendingBackgroundTask()
        isRunning = false
        decryptingBundleID = nil
        statusText = nil
        if let error = error { errormsg = error }
        if let warning = warning { warnmsg = warning }
        log("job \(short(jobID)) end reason=\(logReason) ok=\(error == nil)")
    }

    private func endPendingBackgroundTask() {
        let task = pendingBackgroundTask
        pendingBackgroundTask = .invalid
        if task != .invalid {
            UIApplication.shared.endBackgroundTask(task)
        }
    }
}

struct DecryptView: View {
    @ObservedObject private var mgr = laramgr.shared
    @ObservedObject private var coordinator = DecryptRunCoordinator.shared
    @State private var query = ""

    private var filteredapps: [DecryptApp] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return coordinator.apps }
        let q = trimmed.lowercased()
        return coordinator.apps.filter { $0.name.lowercased().contains(q) || $0.bundleID.lowercased().contains(q) }
    }

    var body: some View {
        NavigationStack {
            List {
                if !mgr.sbxready || coordinator.statusText != nil {
                    Section {
                        if !mgr.sbxready {
                            Text("Sandbox escape not ready. Run the sandbox escape first.")
                                .foregroundColor(.secondary)
                        }
                        if let status = coordinator.statusText {
                            HStack(spacing: 10) {
                                ProgressView()
                                Text(status)
                                    .foregroundColor(.secondary)
                            }
                        }
                    } header: { Text("Status") }
                }

                HStack {
                    TextField("Search", text: $query)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button(action: { coordinator.loadApps(force: true) }) {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(!mgr.sbxready || coordinator.isRunning || coordinator.appsLoading)
                }

                if let error = coordinator.errormsg {
                    Section {
                        PlainAlert(title: "Error", icon: "exclamationmark.triangle", text: error, color: .red)
                    }
                }

                if let warning = coordinator.warnmsg {
                    Section {
                        PlainAlert(title: "Note", icon: "exclamationmark.triangle", text: warning, color: .orange)
                    }
                }

                Section {
                    if filteredapps.isEmpty {
                        Text(L(coordinator.appsLoading ? "Loading..." : (query.isEmpty ? "No apps found." : "No matches.")))
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(filteredapps) { app in
                            AppRow(
                                app: app,
                                isdecrypting: coordinator.decryptingBundleID == app.bundleID,
                                isbusy: coordinator.isRunning
                            ) {
                                coordinator.startDecrypt(app)
                            }
                        }
                    }
                } header: {
                    HeaderLabel(text: "Installed Apps", icon: "app.badge")
                }
            }
            .navigationTitle("App Decrypt")
        }
        .onAppear {
            laramgr.shared.logmsg("(decrypt) view onAppear running=\(coordinator.isRunning) bundle=\(coordinator.decryptingBundleID ?? "none") cachedApps=\(coordinator.apps.count)")
            set_log_callback { msg in
                guard let msg = msg else { return }
                let s = String(cString: msg)
                DispatchQueue.main.async {
                    laramgr.shared.logmsg("(decrypt) \(s)")
                }
            }
            if mgr.sbxready { coordinator.loadApps() }
        }
        .onDisappear {
            laramgr.shared.logmsg("(decrypt) view onDisappear running=\(coordinator.isRunning) bundle=\(coordinator.decryptingBundleID ?? "none")")
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            coordinator.handleDidBecomeActive()
        }
        .onChange(of: mgr.sbxready) { ready in
            laramgr.shared.logmsg("(decrypt) sbxready changed -> \(ready)")
            if ready { coordinator.loadApps() } else { coordinator.resetApps() }
        }
    }
}

struct AppRow: View {
    let app: DecryptApp
    let isdecrypting: Bool
    let isbusy: Bool
    let ondecrypt: () -> Void

    var body: some View {
        HStack {
            if let icon = app.icon {
                Image(uiImage: icon)
                    .resizable().frame(width: 40, height: 40)
                    .clipShape(RoundedRectangle(cornerRadius: 9))
            } else {
                Image("unknown")
                    .resizable().frame(width: 40, height: 40)
                    .clipShape(RoundedRectangle(cornerRadius: 9))
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(app.name).font(.headline)
                Text(app.bundleID).font(.caption).foregroundColor(.gray)
                HStack(spacing: 4) {
                    switch app.isEncrypted {
                    case .encrypted:
                        Text("Encrypted").font(.caption2).foregroundStyle(.orange)
                    case .unencrypted:
                        Text("Unencrypted").font(.caption2).foregroundStyle(.green)
                    case .unknown:
                        Text("Unknown").font(.caption2).foregroundStyle(.gray)
                    }
                }
            }

            Spacer()

            switch app.isEncrypted {
            case .encrypted:
                Button(action: ondecrypt) {
                    if isdecrypting { ProgressView() }
                    else { Text("Decrypt") }
                }
                .disabled(isdecrypting || isbusy)
            case .unknown:
                Button(action: ondecrypt) {
                    if isdecrypting { ProgressView() }
                    else { Text("Decrypt") }
                }
                .disabled(isdecrypting || isbusy)
            case .unencrypted:
                Image(systemName: "checkmark.circle").foregroundColor(.green)
            }
        }
        .opacity(isdecrypting ? 0.6 : 1.0)
    }
}
