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
        laramgr.shared.logmsg("(downgrade) offload state installed=\(state.installed ? 1 : 0) placeholder=\(state.placeholder ? 1 : 0)")
        if !state.installed || state.placeholder {
            return .success(())
        }
        let remote = await ensureRemoteCall()
        guard let proc = remote.0 else {
            let message = "Could not connect to SpringBoard to offload \(displayName). Open Settings → General → iPhone Storage → \(displayName) → Offload App (this keeps your app data), then tap Downgrade again. \(remote.1)"
            return .failure(LaraOffloadError(message: message))
        }
        let result = await withCheckedContinuation { (continuation: CheckedContinuation<(Bool, String), Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let outcome = remoteDemote(proc: proc, bundleID: bundleID)
                DispatchQueue.main.async {
                    continuation.resume(returning: outcome)
                }
            }
        }
        laramgr.shared.logmsg("(downgrade) offload result ok=\(result.0 ? 1 : 0) \(result.1)")
        if !result.0 {
            let message = "Could not offload \(displayName) automatically. Open Settings → General → iPhone Storage → \(displayName) → Offload App (this keeps your app data), then tap Downgrade again."
            return .failure(LaraOffloadError(message: message))
        }
        for _ in 0..<10 {
            let updated = await installState(bundleID)
            if updated.placeholder || !updated.installed {
                laramgr.shared.logmsg("(downgrade) app offloaded")
                return .success(())
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        laramgr.shared.logmsg("(downgrade) offload requested; continuing to installer")
        return .success(())
    }

    private static func installState(_ bundleID: String) async -> (installed: Bool, placeholder: Bool) {
        await withCheckedContinuation { (continuation: CheckedContinuation<(Bool, Bool), Never>) in
            LaraAppDowngrade.installState(forBundleID: bundleID) { installed, placeholder in
                continuation.resume(returning: (installed, placeholder))
            }
        }
    }

    private static func ensureRemoteCall() async -> (RemoteCall?, String) {
        let mgr = laramgr.shared
        if mgr.rcready, let proc = mgr.sbProc {
            return (proc, "")
        }
        guard mgr.dsready else {
            return (nil, "The kernel exploit is not ready.")
        }
        if mgr.rcrunning {
            for _ in 0..<200 {
                if mgr.rcready, let proc = mgr.sbProc {
                    return (proc, "")
                }
                if !mgr.rcrunning {
                    break
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        if mgr.rcready, let proc = mgr.sbProc {
            return (proc, "")
        }
        let ok = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            mgr.rcinit(process: "SpringBoard", migbypass: false) { success in
                continuation.resume(returning: success)
            }
        }
        if ok, let proc = mgr.sbProc {
            return (proc, "")
        }
        return (nil, mgr.rcLastError ?? "RemoteCall could not connect to SpringBoard.")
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

    private nonisolated static func remoteDemote(proc: RemoteCall, bundleID: String) -> (Bool, String) {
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
        guard cls != 0 else {
            return (false, "InstallCoordination class unavailable in SpringBoard")
        }
        let respondsSel = "respondsToSelector:".withCString { remote_sel(proc, $0) }
        guard respondsSel != 0 else {
            return (false, "respondsToSelector unavailable")
        }
        let bundle = bundleID.withCString { remote_NSString(proc, $0) }
        guard bundle != 0 else {
            return (false, "could not allocate bundle identifier")
        }
        let sel4 = "demoteAppToPlaceholderWithBundleID:forReason:waitForDeletion:error:".withCString { remote_sel(proc, $0) }
        if sel4 != 0 {
            let supports = (remote_msg(proc, cls, respondsSel, sel4, 0, 0, 0) & 0xffffffff) != 0
            if supports {
                for reason: UInt64 in [0, 1, 2, 3, 4] {
                    let result = remoteSend(proc: proc, target: cls, selector: sel4, arguments: [bundle, reason, 1, 0], timeout: 60)
                    if (result & 0xffffffff) != 0 {
                        return (true, "demote reason=\(reason)")
                    }
                }
            }
        }
        let sel3 = "demoteAppToPlaceholderWithBundleID:forReason:error:".withCString { remote_sel(proc, $0) }
        if sel3 != 0 {
            let supports = (remote_msg(proc, cls, respondsSel, sel3, 0, 0, 0) & 0xffffffff) != 0
            if supports {
                for reason: UInt64 in [0, 1, 2, 3, 4] {
                    let result = remoteSend(proc: proc, target: cls, selector: sel3, arguments: [bundle, reason, 0], timeout: 60)
                    if (result & 0xffffffff) != 0 {
                        return (true, "demote3 reason=\(reason)")
                    }
                }
            }
        }
        return (false, "demote method failed")
    }
}
