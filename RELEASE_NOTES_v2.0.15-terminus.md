# v2.0.15-terminus — fix App Decrypt for app extensions and nested binaries

Off-main prerelease on `terminus-only`.

## Fixes

- Reworked App Decrypt to decrypt every encrypted arm64 Mach-O in the
  installed app bundle recursively, not just the main executable and top-level
  `Frameworks/*.framework` binaries. This covers `PlugIns/*.appex`,
  `Extensions/*.appex`, nested frameworks/dylibs, helpers, and nested app
  bundles, fixing the `BroadcastUpload.appex requires a decrypted arm64
  executable` and `OpenCodeWidgets.appex requires a decrypted arm64
  executable` installation failures.
- Added FairPlay file decryption via `mremap_encrypted` (syscall 489 with
  `dlsym` fallback) using the installed bundle path as the source so
  `fairplayd` can resolve the adjacent `SC_Info` license data. The staged copy
  is written separately and the installed bundle is never modified.
- Added a bounds-checked thin/fat32/fat64 Mach-O slice parser that supports
  multiple arm64 slices, arm64e capability bits, and `LC_CODE_SIGNATURE`
  handling, and rejects malformed headers instead of reading out of bounds.
- Added per-slice decryption attempts in the proven FairPlayed order
  (`R/cryptid2`, `R/cryptid2` + file signature, `RX/cryptid1`,
  `RX/cryptid1` + file signature), page-by-page `vm_read_overwrite`
  verification, changed-byte verification, and entropy/return-word sanity
  checks before writing decrypted bytes and clearing `cryptid`.
- Staged output is written atomically via a temp file, preserves executable
  permissions, and aborts the IPA if any binary fails or any encrypted arm64
  Mach-O remains instead of silently producing a broken IPA.
- The bundle walker now copies non-Mach-O files and recreates symlinks itself,
  preserves executable/file permissions, normalizes staged directories to
  `0755`, and skips `SC_Info` and `_CodeSignature` so stale FairPlay license
  data and signatures are not packaged into the decrypted IPA.
- App list status now scans the whole bundle when the main executable is
  already clear, so partially decrypted apps with encrypted extensions are
  still detected and remain decryptable.
- App Decrypt no longer requires the target app to be running or kernel R/W
  to be ready; it only needs sandbox-escaped read access to the installed
  bundle. The legacy process-memory decrypt path remains as a fallback for
  the main binary.
- Fixed the custom IPA ZIP writer:
  - preserves Unix executable/permission bits in external attributes and
    writes a Unix "version made by" field;
  - streams file data instead of buffering every file in RAM and fails on
    unreadable files instead of silently writing empty entries;
  - includes hidden files;
  - preserves symlinks as symlink entries;
  - writes atomically to a temporary file before replacing the IPA.

Version bumped to 2.0.15 (63).
