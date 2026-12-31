# lara-f2 v2.0.18 (Terminus)

## App Decrypt fixes

- Disabled `mremap_encrypted` on iOS 18+ (including iOS 27), where it can
  return ENOMEM or stall forever in the kernel. Encrypted app extensions and
  Watch apps now fail fast and are left out of the IPA instead of hanging.
- Hardened process-memory decryption for iOS 27 main binaries/frameworks:
  - Corrected user VM address bounds and `__TEXT.fileoff` addressing.
  - Fixed Mach memory-object port leaks.
  - Reused cached VM map entries instead of re-walking the map per page.
  - Replaced entropy rejection with per-chunk ciphertext/plaintext comparison.
  - Added bounded scan/copy timeouts and retries for lazy-loaded images.
- Added a shared `DecryptRunCoordinator` so recreated views cannot start a
  second decrypt job, cached the app list, disabled all Decrypt buttons while a
  job is active, and added status/error/warning persistence.
- Improved decryption progress logging (bundle walk, extension checks,
  large-file copies, periodic file/byte progress, IPA packing).

## Build

- Version 2.0.18 (66).
