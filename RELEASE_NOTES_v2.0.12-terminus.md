# v2.0.12-terminus — quiesced program-cache ANE mitigation

Off-main prerelease on `terminus-only`.

## Fixes

- Fixed the v2.0.11 `Kernel tag check fault` (`host_statistics64` copyout,
  pointer tag `0xe` vs memory tag `0x5`). The v2.0.11 mitigation walked the
  unlocked ANE client/process maps while Terminus bulk-read setup was loading
  and unloading ANE write models, so a map node could be freed and reallocated
  between `kread64` calls.
- On MTE hardware with the Terminus socket carrier active, `libkrw` now skips
  the temporary bulk setup session entirely. Bulk sessions are also refused in
  `krw_socket_setup` and on forced-bulk paths whenever MTE is active.
- Requires the Terminus socket carrier to be active, non-bulk and quiesced
  (`tr_quiesce`) before the mitigation, and applies the mitigation immediately
  after Terminus activation, before the kernel process walk.
- Replaced the ANE client/process map walk with a targeted lookup in the
  verified 24A446 `ANEDriver+0x760` program cache keyed by `programHandle`
  values recorded when our models were loaded. The cache walk validates the
  bucket table, bucket guard, node links, node key/hash, and lock interlock/
  owner/recursion state, and revalidates the header and lock around lookups.
- Validates `ANEProgramResource` with the exact 24A446 vtables
  `0xfffffe0008056910` / `0xfffffe0008056d78`, the `+0x1f20` program handle,
  and the `+0x18` ANEDriver / `+0x38` ANEScheduler owners. Only the verified
  `+0x1fb4` pipe count and `+0x1fb8` pipe array are used; the invalid
  `+0x1fec` fallback and the `+0x78` handle check are removed.
- Hardens the mitigation fail-closed behavior: handle-table overflow and any
  missing recorded handle are fatal, and the `+0x1fb4` qword RMW re-reads the
  field immediately before the write, verifies the adjacent field, and
  revalidates the cache node/resource and lock state before and after.
- Enforces the MTE socket-only write invariant. `kwrite64`, `kwrite64_exact`,
  `kwrite64_exact_noreadback`, `kwrite64_exact_blocked` and the Terminus write
  APIs no longer fall back to ANE exact/bulk/zero/max/composed carriers on MTE.
- Preserves legacy ANE models, daemon/IOKit connections, and recorded program
  handles across `krw_fini`/init retries on MTE, records partially hydrated
  clone/direct loads, and skips daemon connection rotation while retained
  models exist.
- Accepts the verified 24A446 build aliases (`24A435`/`24A437`) and matching
  same-build device profiles through `KRWOffsetsBuild`; the mitigation remains
  gated to the 42-bit tagged wide-VA profile and the verified 24A446 layout.
- Keeps the 42-bit kernel VA band fix from v2.0.9 and the MTE-safe carrier
  behavior from v2.0.10/v2.0.11.

Version bumped to 2.0.12 (60).
