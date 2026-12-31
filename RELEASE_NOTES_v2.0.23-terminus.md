# lara-f2 v2.0.23 (Terminus)

## Extension decryption via process launch

- On iOS 18+ (including iOS 27), `mremap_encrypted` is disabled: it can return
  `ENOMEM` or stall in the kernel/FairPlay path. Main/framework binaries decrypt
  from the target process's memory, and app extensions decrypt by launching
  their process and copying the mapped image from its memory. On pre-iOS 18,
  staged-SINF mremap and recursive `SC_Info` staging remain available for
  main/framework binaries only; app extensions still use process launch.
- Extension launch tries existing running processes first, then bounded
  fallbacks:
  - widget/other SpringBoard-hostable, non-locally-hostable extensions:
    SpringBoard `NSExtension` via RemoteCall first (with a direct fallback
    reserve), then direct `fork` + `PT_TRACE_ME` + `execve` (ptrace) and
    `posix_spawn`. Local ExtensionKit is attempted only as a last resort for
    non-locally-hostable appexes and only works when lara is the extension's
    container app (its own bundled appex); third-party appexes requiring a
    container host fail that check;
  - other non-locally-hostable extensions: ptrace, `posix_spawn`, then the same
    container-only local ExtensionKit attempt (SpringBoard is skipped when the
    extension point is not SpringBoard-hostable);
  - locally hostable extensions: local `NSExtension` + PlugInKit `PKHost`
    `readyPlugIns`, local `NSExtension` `beginExtensionRequest`, SpringBoard
    `NSExtension` when the point is SpringBoard-hostable and budget allows,
    then direct ptrace/posix fallback. Local ExtensionKit is skipped for these
    points (the code logs it as not ExtensionKit-hostable).
- Launch attempts have hard per-appex (30 s) and launch-only (28 s) budgets,
  with a 4.5 s direct ptrace/posix fallback reserve kept intact across
  SpringBoard/PKHost/NSExtension attempts; SpringBoard cancel/release is
  deferred to the async cleanup queue when the remaining launch budget cannot
  absorb RemoteCall's 10 s floor.
  Each mechanism logs its result, and failures report the exact stage
  (`dlopen`, `lookup`, `attemptOptIn`, `begin`, `retry-begin`, `pidForRequest`,
  `plugInPid`, `pid-path`, etc.), timeout budget and remaining time.
- No-relaunch behavior: a target app that already has a running verified PID is
  activated/foregrounded in place (without relaunching its process) so its
  encrypted pages fault in, and the PID is re-verified before reuse if the
  foreground request fails. An already-running extension PID is reused. An
  extension launch record prevents duplicate launches; at most one bounded
  relaunch (2 total attempts) is allowed only if the prior attempt failed or
  its prior process exited or was confirmed dead. A still-alive prior extension
  PID is never relaunched, including after a failed attempt.

## Lifecycle teardown and cancellation hardening

- RemoteCall session bind/rebind now uses a bounded trylock wait on the direct
  RPC lock; a stuck in-flight RPC can no longer wedge resume/reinit. Session
  clear/detach and drain-gate transitions are nonblocking under their own locks.
- Lifecycle teardown keeps the drain gate closed on timeout and bounds the
  extension cleanup barrier so background/termination paths cannot hang.
  `RemoteCall` destroy/restore runs before carrier suspend while kernel writes
  are still active; if drain/detach is stuck it waits a bounded carrier-active
  window, then suspends fail-closed and never retries destroy after suspend.
- The kernel-I/O gate is closed before carrier suspend/exploit teardown and
  waits briefly for in-flight extension cleanup reads, preventing stale
  `procbypid`/`ds_kread` access after exploit state is gone.
- Cooperative cancellation (`lara_cancel_begin`/`lara_cancel_request`) is polled
  by decrypt loops, extension launch waits and child spawns. Decrypt UI blocks
  new jobs during background/teardown and cancels active workers with explicit
  lifecycle reasons. Owned ptrace/posix children are killed and reaped with a
  bounded wait (deferred if still pending); hosted extension PIDs are killed
  only after identity verification, and sessions reusing a pre-existing PID are
  never signalled.

## Diagnostics and known limitations

- Extension scan/resume/cleanup diagnostics now include pid, method, extension
  point, round, stage, remaining budget, and `sbPending` cleanup state.
- Extension decryption still depends on one of the launch mechanisms succeeding
  for the extension point; sandbox/entitlement/OS policy can reject local
  hosting or direct spawns, local ExtensionKit only works for lara's own
  container-hosted appex, and SpringBoard hosting requires an active
  RemoteCall/CHRemote session and kernel R/W.
- Launch/copy work is bounded by fixed budgets and RemoteCall's 10 s minimum
  call floor; slow or unresponsive extension launches can time out. Extension
  binaries that cannot be launched/decrypted cause their `.appex`/Watch bundle
  to be left out of the staged IPA rather than producing a broken IPA.
- mremap-based staged decryption is unavailable on iOS 18+; on those versions
  extensions require process-memory extraction, and main/framework binaries
  require a running (or successfully launched) target app.

## Build and release

- Version 2.0.23 (71), read from `lara.xcodeproj/project.pbxproj` by the build
  workflow and `scripts/build_ipa.sh`; both fail if the version/build fields
  cannot be read.
- CI deliberately keeps `-configuration Debug` (GCC `-O0`, Swift `-Onone`,
  `DEBUG=1`) for this release. `#if DEBUG` changes runtime behavior (debug UI
  flag and dirtyZero compatibility gating) and Release optimization of the
  kernel/decrypt paths has not been validated on device. `scripts/build_ipa.sh`
  accepts `CONFIGURATION=Release` as an explicit opt-in for validation only;
  the workflow does not switch the default.
- GitHub Actions `build` workflow supports push to `main` (nightly), `v*` tags,
  PR artifacts (14-day retention), and `workflow_dispatch` with an optional
  `release_tag` input. Existing release tags use the `-terminus` suffix
  (e.g. `v2.0.23-terminus`); the workflow trims whitespace, accepts a tag or
  `release_tag` with or without that suffix, and normalizes it once so notes
  resolve to `RELEASE_NOTES_<base-tag>-terminus.md` without doubling
  `-terminus`. Versioned tags must match `vX.Y.Z` or `vX.Y.Z-terminus` and
  their base must equal the project version, and an existing tag must point at
  the workflow commit (dispatch from the tag ref to rebuild it).
- Artifacts include `lara.ipa`, `lara.ipa.sha256`, and `version.txt` (non-PR
  retention 30 days). The release job verifies the IPA with
  `sha256sum -c lara.ipa.sha256` before publishing or uploading to an existing
  release.

## Rollback

- To roll back, reinstall the previously downloaded v2.0.22-terminus (70) IPA
  (release assets use `--clobber`, so do not re-run the current workflow on
  `main` expecting 2.0.22: it builds the current 2.0.23 project). The v2.0.22
  source is commit `b2143c8`; the local clone has no `v2.0.22-terminus` tag,
  and the workflow at that commit predates versioned tag dispatch, so rebuild
  from a `b2143c8` checkout with `scripts/build_ipa.sh` and manually upload
  `lara.ipa`, `lara.ipa.sha256`, and `version.txt` to the rollback release
  (or create/push `v2.0.22-terminus` at `b2143c8`).
- If extension decryption or lifecycle teardown regresses, avoid decrypting
  apps with encrypted extensions on this build until v2.0.22 is restored; do
  not mix v2.0.23 binaries with older staged artifacts. Reverting the
  release-notes/workflow part of this patch does not change runtime behavior.
