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
    private var pendingBackgroundTask: UIBackgroundTaskIdentifier = .invalid

    private func short(_ id: UUID) -> String {
        String(id.uuidString.prefix(8))
    }

    private func log(_ message: String) {
        laramgr.shared.logmsg("(decrypt) \(message)")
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

        errormsg = nil
        warnmsg = nil
        let jobID = UUID()
        activeJobID = jobID
        isRunning = true
        decryptingBundleID = app.bundleID
        statusText = "Preparing \(app.name)..."
        log("job \(short(jobID)) start bundle=\(app.bundleID)")

        let existingPid = find_process_pid(app.executable)
        if existingPid > 0 {
            log("job \(short(jobID)) using existing pid=\(existingPid); not launching \(app.bundleID)")
            doDecrypt(app, pid: existingPid, jobID: jobID)
            return
        }
        log("job \(short(jobID)) \(app.bundleID) not running; launching")
        pendingApp = app
        pendingJobID = jobID
        statusText = "Waiting for \(app.name) to launch..."

        var bgTask: UIBackgroundTaskIdentifier = .invalid
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "AutoResumeDecrypt") { [weak self] in
            DispatchQueue.main.async {
                self?.handlePendingBackgroundExpired(jobID: jobID)
            }
        }
        pendingBackgroundTask = bgTask

        let ret = launch_app(app.bundleID)
        guard ret == 0 else {
            log("job \(short(jobID)) launch failed ret=\(ret) existingPid=\(existingPid)")
            if existingPid > 0 {
                pendingApp = nil
                pendingJobID = nil
                recoveryWorkItem?.cancel()
                recoveryWorkItem = nil
                endPendingBackgroundTask()
                doDecrypt(app, pid: existingPid, jobID: jobID)
                return
            }
            finishJob(jobID, error: "Could not launch app. Open it manually.", logReason: "launch_failed")
            return
        }
        log("job \(short(jobID)) launched \(app.bundleID), waiting for return")

        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            DispatchQueue.main.async {
                guard self.pendingJobID == jobID else {
                    self.log("job \(self.short(jobID)) recovery timer skipped (pending already resolved)")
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
        log("job \(short(jobID)) background task expired while waiting for launch")
        finishJob(jobID, error: "Could not return to app in time. Try again.", logReason: "bg_expired")
    }

    private func resolvePending(jobID: UUID, reason: String) {
        guard activeJobID == jobID, pendingJobID == jobID, let app = pendingApp else {
            log("job \(short(jobID)) pending resolve ignored reason=\(reason)")
            return
        }

        // Clear pending state before doing anything that could re-enter here
        // (didBecomeActive and the recovery timer both race to resolve).
        pendingJobID = nil
        pendingApp = nil
        recoveryWorkItem?.cancel()
        recoveryWorkItem = nil
        endPendingBackgroundTask()

        let pid = find_process_pid(app.executable)
        log("job \(short(jobID)) pending resolved reason=\(reason) pid=\(pid)")
        if pid > 0 {
            doDecrypt(app, pid: pid, jobID: jobID)
        } else {
            // Returning from the launched app fires didBecomeActive before the
            // kernel carrier resumes; find_process_pid can transiently return
            // -1. Retry for a few seconds instead of failing the job.
            waitForPid(jobID: jobID, app: app, attempt: 0, reason: reason)
        }
    }

    private func waitForPid(jobID: UUID, app: DecryptApp, attempt: Int, reason: String) {
        guard activeJobID == jobID, decryptStartedJobID != jobID else { return }
        if attempt >= 40 {
            finishJob(jobID, error: "App is not running, try again.", logReason: "pid_missing_\(reason)")
            return
        }
        if attempt == 0 || attempt % 4 == 0 {
            log("job \(short(jobID)) waiting for pid after \(reason) (attempt \(attempt))")
        }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self = self else { return }
            let pid = find_process_pid(app.executable)
            DispatchQueue.main.async {
                guard self.activeJobID == jobID, self.decryptStartedJobID != jobID else { return }
                if pid > 0 {
                    self.log("job \(self.short(jobID)) pid found=\(pid) after wait")
                    self.doDecrypt(app, pid: pid, jobID: jobID)
                } else {
                    self.waitForPid(jobID: jobID, app: app, attempt: attempt + 1, reason: reason)
                }
            }
        }
    }

    private func doDecrypt(_ app: DecryptApp, pid: pid_t, jobID: UUID) {
        guard activeJobID == jobID, decryptStartedJobID != jobID else {
            log("job \(short(jobID)) doDecrypt ignored (active=\(activeJobID.map { short($0) } ?? "none"))")
            return
        }
        decryptStartedJobID = jobID
        statusText = "Decrypting \(app.name)..."

        let appName = (app.bundlePath as NSString).lastPathComponent
        let ipaName = app.name
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "\t", with: "")
            .appending(".ipa")
        let workDir = documentspath + "/Decrypted/.tmp_" + UUID().uuidString
        let destAppPath = workDir + "/" + appName
        let payloadDir = workDir + "/Payload"
        let payloadAppPath = payloadDir + "/" + appName
        let ipaPath = documentspath + "/Decrypted/" + ipaName

        log("job \(short(jobID)) decrypting \(app.bundleID) pid=\(pid)...")

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let fm = FileManager.default
            let cleanupWork: () -> Void = {
                if fm.fileExists(atPath: workDir) {
                    do {
                        try fm.removeItem(atPath: workDir)
                    } catch {
                        self.log("cleanup failed: \(error.localizedDescription)")
                    }
                }
            }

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

            do {
                try createZipArchive(
                    fromDirectory: URL(fileURLWithPath: workDir, isDirectory: true),
                    to: URL(fileURLWithPath: ipaPath)
                )
            } catch {
                cleanupWork()
                DispatchQueue.main.async {
                    self.finishJob(jobID, error: "Failed to create ipa: \(error.localizedDescription)", logReason: "zip_failed")
                    self.log("zip failed: \(error.localizedDescription)")
                }
                return
            }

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
