# v2.0.14-terminus — fix RemoteCall helper-exit MTE panic

Off-main prerelease on `terminus-only`.

## Fixes

- Fixed the v2.0.13 RemoteCall init `Kernel tag check fault` at
  `setExceptionPortOnThread +0xdf0` (thread tag `0xa` vs memory tag `0x7`).
  The fault was in the final helper-exit wait loop, after the helper had been
  released and exited: the kernel freed/re-tagged the helper thread object, and
  `thread_get_kstackptr_checked(machThreadAddr)` dereferenced the stale tagged
  pointer. Removed all post-release helper-pointer reads; helper lifetime is
  now only touched while it is suspended or proven parked on the dummy mutex.
- Added a verified mutex-handoff sequence for the TRO helper:
  validates the signed-profile ctid/mutex offsets (`0x4f8`/`0x448`), requires a
  nonzero in-range caller ctid, requires the dummy mutex to be initially clear,
  verifies the arm write by readback, waits for the exact parked lock word
  (`0x40000000 | ctid`), verifies the release write and wake return, and fails
  closed instead of touching a dead helper.
- Replaced the heuristic stack scan with the profile-driven exact TRO locator:
  walks the blocked helper's frame chain, identifies the
  `thread_set_exception_ports_internal` caller frame by its saved
  PAC-signed LR (`rc_tro_lock_return + slide`), reads the x27 spill at
  `fp + rc_tro_spill_from_fp` (`-72` on 24A446), and verifies the patched slot
  by readback. Removed the ambiguous generic stack scanner and saved-x27
  fallback.
- Fixed exception-action verification against PAC-signed
  `exception_action.port` fields. Verification now normalizes both sides with
  `rc_same_ptr`, uses the signed-profile action size/offset, and checks both
  `EXC_GUARD` (action 12) and `EXC_BAD_ACCESS` (action 1). Clear paths now poll
  until the actions are actually zero instead of assuming success.
- Hardened RemoteCall session/cleanup liveness:
  - session call/stop/resume/synthetic-resume paths gate target thread access
    on target-task/thread liveness; timeout diagnostics skip thread reads when
    the thread is gone;
  - destroy clears installed exception actions before destroying the exception
    port and quarantines the port/session if clearing cannot be confirmed;
  - synthetic failure cleanup clears the synthetic thread action independently
    of the earlier action-check result;
  - guard clear skips invalid/dead thread TROs, and CPU active-thread checks
    normalize tags instead of comparing raw tagged pointers.

Version bumped to 2.0.14 (62).
