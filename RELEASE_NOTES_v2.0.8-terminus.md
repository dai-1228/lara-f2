# v2.0.8-terminus — MTE socket-carrier lifecycle fix

Off-main prerelease on `terminus-only`.

## Root cause of the v2.0.7 `sbflush` panic

The Terminus runtime creates a CPU-mediated socket carrier during `tr_init()`
before the MTE ANE pipe-count patch and before the classic libkrw carrier.
On failure/exit paths that carrier was not restored:

- `krw_init()` returned `-14` on MTE mitigation failure without tearing down
  the Terminus runtime.
- `krw_atexit_cleanup()`, `krw_socket_signal_cleanup()`, and
  `krw_suspend_carrier()` only closed the classic libkrw carrier, not the
  Terminus runtime carrier.
- `krw_fini()` could return early on a retained classic carrier before calling
  `tr_fini()`.
- `KRWAPICleanupContext()` skipped socket teardown if bulk-session restore
  failed.

When the process exited, the kernel closed a socket whose receive queue still
pointed at the app-page fake mbuf (`cc=8`), panicking in `sbflush()`.

## Fixes

- Restore/close the Terminus runtime socket carrier on every init failure,
  atexit, signal cleanup, background suspend, and teardown.
- Add `tr_restore_socket_carrier()` / `tr_reopen_socket_carrier()` so
  background suspend restores the queue and foreground resume can reopen it.
- Make `teardownWithError:` attempt socket restoration even when bulk-session
  restore fails, and make `KRWAPICleanupContext()` retain the context only if
  the socket carrier itself could not be restored.
- Make `krw_fini()` attempt Terminus teardown even when the classic carrier is
  retained.
- Make classic `krw_socket_setup()` rollback restore the six receive-queue
  words through the fake mbuf (kernel +48 count teardown), verify readback,
  and never close a socket whose queue rollback failed.
- Accept 42-bit physical-aperture aliases (`0xfffffd...` / tagged
  `0xfXfffd...`) in the classic page-table walk and PTOV alias checks.
- On MTE, if the classic second carrier cannot be built, fall back to the
  already-active Terminus runtime socket carrier instead of failing init.
- Log the resolved IPC-space/table/port/kobject values for the MTE ANE
  resolver.

Version bumped to 2.0.8 (56).
