import Foundation
import Darwin

struct LaraOffloadError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum LaraDowngradeOffload {
    private nonisolated(unsafe) static let remoteLock = NSRecursiveLock()

    static func prepareForInstall(bundleID: String, appName: String) async -> Result<Void, LaraOffloadError> {
        let displayName = appName.isEmpty ? bundleID : appName
        let state = await installState(bundleID)
        laramgr.shared.logmsg("(downgrade) install state installed=\(state.installed ? 1 : 0) placeholder=\(state.placeholder ? 1 : 0)")
        if !state.installed && !state.placeholder {
            return .success(())
        }
        let remote = await ensureRemoteCall()
        guard let proc = remote.0 else {
            let message = "Could not remove \(displayName) automatically. Delete \(displayName) from the Home Screen, then tap Downgrade again. \(remote.1)"
            return .failure(LaraOffloadError(message: message))
        }
        let result = await withCheckedContinuation { (continuation: CheckedContinuation<(Bool, String), Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let outcome = remoteUninstall(proc: proc, bundleID: bundleID)
                DispatchQueue.main.async {
                    continuation.resume(returning: outcome)
                }
            }
        }
        laramgr.shared.logmsg("(downgrade) uninstall result ok=\(result.0 ? 1 : 0) \(result.1)")
        await destroyRemoteCall()
        if !result.0 {
            let message = "Could not remove \(displayName) automatically. Delete \(displayName) from the Home Screen, then tap Downgrade again."
            return .failure(LaraOffloadError(message: message))
        }
        for _ in 0..<40 {
            let updated = await installState(bundleID)
            if !updated.installed && !updated.placeholder {
                laramgr.shared.logmsg("(downgrade) app removed")
                return .success(())
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        let message = "Could not remove \(displayName) automatically. Delete \(displayName) from the Home Screen, then tap Downgrade again."
        return .failure(LaraOffloadError(message: message))
    }

    private static func installState(_ bundleID: String) async -> (installed: Bool, placeholder: Bool) {
        await withCheckedContinuation { (continuation: CheckedContinuation<(Bool, Bool), Never>) in
            LaraAppDowngrade.installState(forBundleID: bundleID) { installed, placeholder in
                continuation.resume(returning: (installed, placeholder))
            }
        }
    }

    private static func ensureRemoteCall() async -> (RemoteCall?, String, Bool) {
        let mgr = laramgr.shared
        if mgr.rcready, let proc = mgr.sbProc {
            return (proc, "", false)
        }
        guard mgr.dsready else {
            return (nil, "The kernel exploit is not ready.", false)
        }
        if mgr.rcrunning {
            for _ in 0..<200 {
                if mgr.rcready, let proc = mgr.sbProc {
                    return (proc, "", false)
                }
                if !mgr.rcrunning {
                    break
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        if mgr.rcready, let proc = mgr.sbProc {
            return (proc, "", false)
        }
        let ok = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            mgr.rcinit(process: "SpringBoard", migbypass: false) { success in
                continuation.resume(returning: success)
            }
        }
        if ok, let proc = mgr.sbProc {
            return (proc, "", true)
        }
        return (nil, mgr.rcLastError ?? "RemoteCall could not connect to SpringBoard.", false)
    }

    private static func destroyRemoteCall() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            laramgr.shared.rcdestroy {
                continuation.resume()
            }
        }
    }

    private nonisolated static func remoteSend(proc: RemoteCall, target: UInt64, selector: UInt64, arguments: [UInt64], timeout: Int32) -> UInt64 {
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        guard let msgSend = dlsym(rtldDefault, "objc_msgSend") else {
            return 0
        }
        var values = [target, selector] + arguments
        let count = UInt(values.count)
        return "objc_msgSend".withCString { name -> UInt64 in
            values.withUnsafeMutableBufferPointer { buffer -> UInt64 in
                UInt64(proc.doStable(withTimeout: timeout, functionName: UnsafeMutablePointer(mutating: name), functionPointer: msgSend, args: buffer.baseAddress, argCount: count))
            }
        }
    }

    private nonisolated static func remoteSupports(proc: RemoteCall, target: UInt64, selector: UInt64) -> Bool {
        let respondsSel = "respondsToSelector:".withCString { remote_sel(proc, $0) }
        guard respondsSel != 0 else { return false }
        return (remoteSend(proc: proc, target: target, selector: respondsSel, arguments: [selector], timeout: 10) & 0xffffffff) != 0
    }

    private nonisolated static func remoteUninstall(proc: RemoteCall, bundleID: String) -> (Bool, String) {
        remoteLock.lock()
        defer { remoteLock.unlock() }
        var cls = "IXAppInstallCoordinator".withCString { remote_getClass(proc, $0) }
        if cls == 0 {
            let framework = "/System/Library/PrivateFrameworks/InstallCoordination.framework/InstallCoordination"
            let pathPtr = framework.withCString { remote_alloc_str(proc, $0) }
            let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
            if pathPtr != 0, let dlopenPtr = dlsym(rtldDefault, "dlopen") {
                var args: [UInt64] = [pathPtr, 0x102]
                _ = "dlopen".withCString { name -> UInt64 in
                    args.withUnsafeMutableBufferPointer { buffer -> UInt64 in
                        UInt64(proc.doStable(withTimeout: 10, functionName: UnsafeMutablePointer(mutating: name), functionPointer: dlopenPtr, args: buffer.baseAddress, argCount: 2))
                    }
                }
                cls = "IXAppInstallCoordinator".withCString { remote_getClass(proc, $0) }
            }
        }
        let bundle = bundleID.withCString { remote_NSString(proc, $0) }
        guard bundle != 0 else {
            return (false, "could not allocate bundle identifier")
        }
        if cls != 0 {
            let sel4 = "uninstallAppWithBundleID:requestUserConfirmation:waitForDeletion:error:".withCString { remote_sel(proc, $0) }
            if sel4 != 0 && remoteSupports(proc: proc, target: cls, selector: sel4) {
                let result = remoteSend(proc: proc, target: cls, selector: sel4, arguments: [bundle, 0, 1, 0], timeout: 60)
                if (result & 0xffffffff) != 0 {
                    return (true, "uninstall waitForDeletion")
                }
            }
            let sel2 = "uninstallAppWithBundleID:error:".withCString { remote_sel(proc, $0) }
            if sel2 != 0 && remoteSupports(proc: proc, target: cls, selector: sel2) {
                let result = remoteSend(proc: proc, target: cls, selector: sel2, arguments: [bundle, 0], timeout: 60)
                if (result & 0xffffffff) != 0 {
                    return (true, "uninstall error")
                }
            }
        }
        let workspaceClass = "LSApplicationWorkspace".withCString { remote_getClass(proc, $0) }
        if workspaceClass != 0 {
            let defaultSel = "defaultWorkspace".withCString { remote_sel(proc, $0) }
            if defaultSel != 0 && remoteSupports(proc: proc, target: workspaceClass, selector: defaultSel) {
                let workspace = remoteSend(proc: proc, target: workspaceClass, selector: defaultSel, arguments: [], timeout: 10)
                if workspace != 0 {
                    let sel3 = "uninstallApplication:withOptions:error:".withCString { remote_sel(proc, $0) }
                    if sel3 != 0 && remoteSupports(proc: proc, target: workspace, selector: sel3) {
                        let result = remoteSend(proc: proc, target: workspace, selector: sel3, arguments: [bundle, 0, 0], timeout: 60)
                        if (result & 0xffffffff) != 0 {
                            return (true, "workspace uninstall error")
                        }
                    }
                    let sel2 = "uninstallApplication:withOptions:".withCString { remote_sel(proc, $0) }
                    if sel2 != 0 && remoteSupports(proc: proc, target: workspace, selector: sel2) {
                        let result = remoteSend(proc: proc, target: workspace, selector: sel2, arguments: [bundle, 0], timeout: 60)
                        if (result & 0xffffffff) != 0 {
                            return (true, "workspace uninstall")
                        }
                    }
                }
            }
        }
        return (false, "uninstall method failed")
    }
}
