# v2.0.13-terminus — accept the verified ANEDriverRoot subclass vtable

Off-main prerelease on `terminus-only`.

## Fixes

- Fixed the v2.0.12 fail-closed abort at the new owner-root vtable check.
  The v2.0.12 log showed the `gANEScheduler+0x10` object on iPhone18,4 /
  24A446 uses vtable `0xfffffe00080558c0` (the `ANEDriverRoot` subclass),
  not the base `ANEDriverRoot` vtable `0xfffffe00080552d0`.
- Accepts both verified `ANEDriverRoot`-family vtables
  (`0xfffffe00080558c0` and `0xfffffe00080552d0`). Both initialize the
  `+0x760` program cache map and inherit the verified driver-root layout.
- Keeps the exact `ANEProgramResource` vtable checks, `ANEScheduler` vtable
  check (`0xfffffe00080574d0`), program-cache/handle validation, and all
  v2.0.12 MTE quiesce/socket-only safeguards.
- No kernel panic occurred in the v2.0.12 test; the exploit failed closed at
  the incorrect vtable expectation before any ANE map mutation.

Version bumped to 2.0.13 (61).
