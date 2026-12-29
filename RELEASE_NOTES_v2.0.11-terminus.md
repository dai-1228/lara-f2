# v2.0.11-terminus — plain ANEScheduler path to engine descriptor

Off-main prerelease on `terminus-only`.

## Fixes

- Stopped dereferencing the PAC-signed `ipc_port.ip_kobject` value as an
  MTE-tagged pointer. On 24A446 the `pacda` signature bits at 59:56 were being
  interpreted as an MTE tag (tag 1 vs actual tag 4), causing the
  `Kernel tag check fault` at `UC+0x38` in v2.0.10.
- Replaced the incorrect `H11ANEInUserClient+0x38` chain with the verified
  plain-pointer 24A446 graph:
  `ANEScheduler global (0xfffffe000b9237b8) -> scheduler+0x10 ANEDriver`,
  `ANEDriver+0x798 client map -> node+0x18 ANEClientContext`,
  `context+0xe8 pid, context+0x18 process map -> node+0x18 ANEProcess`,
  `ANEProcess+0x5d0 -> ANEProgramResource (engine descriptor)`.
- Validates every pointer as a plain tagged kernel heap pointer and walks both
  hash maps with bounded, loop-checked traversal. Prefers the current process
  pid context and falls back to other open client contexts only if needed.
- No longer dereferences the DMA-corrupted engine descriptor `+0xa0`/`+0xb0`
  pointers during candidate validation. Those fields are logged raw only.
- Validates the ANEProgramResource vtable and the 24A446 `+0x1fb4` pipe count
  plus `+0x1fb8` pipe array pointer, then zeroes `+0x1fb4` and verifies it.
- Keeps the diagnostic `gConn -> ipc_port -> ip_kobject` resolution for logs
  without ever using the PAC-signed value as an access pointer.
- Keeps the 42-bit kernel VA band fix from v2.0.9.

Version bumped to 2.0.11 (59).
