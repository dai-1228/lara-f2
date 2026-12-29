import Foundation

struct LaraOffloadError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum LaraDowngradeOffload {
    static func prepareForInstall(bundleID: String, appName: String) async -> Result<Void, LaraOffloadError> {
        let displayName = appName.isEmpty ? bundleID : appName
        let state = await installState(bundleID)
        laramgr.shared.logmsg("(downgrade) install state installed=\(state.installed ? 1 : 0) placeholder=\(state.placeholder ? 1 : 0)")
        if !state.installed && !state.placeholder {
            return .success(())
        }
        let removed = await directUninstall(bundleID)
        laramgr.shared.logmsg("(downgrade) direct uninstall ok=\(removed ? 1 : 0)")
        if removed {
            for _ in 0..<20 {
                let updated = await installState(bundleID)
                if !updated.installed && !updated.placeholder {
                    laramgr.shared.logmsg("(downgrade) app removed")
                    return .success(())
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
        let message = "Delete \(displayName) from the Home Screen first (including an offloaded copy), then tap Downgrade again. OTA installation cannot overwrite an installed or offloaded app."
        return .failure(LaraOffloadError(message: message))
    }

    private static func directUninstall(_ bundleID: String) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            LaraAppDowngrade.uninstallApp(forBundleID: bundleID) { success in
                continuation.resume(returning: success)
            }
        }
    }

    private static func installState(_ bundleID: String) async -> (installed: Bool, placeholder: Bool) {
        await withCheckedContinuation { (continuation: CheckedContinuation<(Bool, Bool), Never>) in
            LaraAppDowngrade.installState(forBundleID: bundleID) { installed, placeholder in
                continuation.resume(returning: (installed, placeholder))
            }
        }
    }
}
