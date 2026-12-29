# v2.0.9-terminus — 42-bit kernel band + 24A446 ANE pipe-count fix

Off-main prerelease on `terminus-only`.

## v2.0.8 device log findings

The v2.0.8 iPhone18,4 / 24A446 log reached the IPC resolver and failed with:

```
[mte_fix] resolve entry read failed kr=-2 rawTable=0x5de4be9a299c0004
table=0xfdfffe9a299c0000 fallback=0xfdfffe9a299c0004
entry=0xfdfffe9a299c0d98
```

The decoded IPC table/entry is a valid 42-bit kernel address
(`0xfffffe9a299c0000`), but the signed profile's kernel band ends at
`0xfffffe8000000000`. XNU `ARM_LARGE_MEMORY` maps kernel memory up to
`0xfffffecfffffffff` (confirmed by the constant in the 24A446 kernelcache),
so `lara_profile_is_kernel_va()` and `KRWProfileBandContains()` rejected the
entry before reading it.

The same log confirmed the v2.0.8 lifecycle fix worked: the Terminus runtime
was cleaned up cleanly (`runtime stopped clean` / `runtime cleanup after MTE
mitigation failure complete`) with no `sbflush` panic.

## Fixes

- Accept the full XNU 42-bit kernel VA band
  `0xfffffe0000000000..0xfffffecfffffffff` in profile/terminus address checks
  while still rejecting the legacy 39-bit band on 42-bit targets.
- Fix the 24A446 ANE engine pipe-count offset: `AppleH16ANEInterface 10.19.6`
  guards the crash block with `[x25, #0x1fb4]` (not `+0x1fec`). The patcher
  now validates/tries both `+0x1fb4` and `+0x1fec`, requires the expected
  count/array fields, and verifies the zeroed value.
- Walk from the resolved `H11ANEInUserClient` kobject through its child
  objects (client/interface/provider/manager objects) to find the engine
  descriptor instead of scanning only the first `0x1a0` bytes of the UC.
- Validate engine candidates more strongly: vtable in the kernel image,
  `+0xa0/+0xb0` pipe objects readable at `+0x70`, and sane pipe counts.

Version bumped to 2.0.9 (57).
