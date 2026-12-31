# lara-f2 v2.0.20 (Terminus)

## App extension decryption

- Extensions are no longer skipped on iOS 27. Each encrypted extension binary is
  decrypted with the FairPlayed-proven path: stage the binary with a copy of the
  app's main `SC_Info/*.sinf` inside an installed bundle path (lara's own
  `.app`, falling back to the target app bundle or replicating the SINF next to
  the original binary), map the 16 KB page containing `cryptoff` with
  `PROT_READ`, and call `mremap_encrypted(cryptid=2)`.
- Uses `vm_read_overwrite` page verification and full ciphertext/plaintext
  comparison (entropy/code-word checks only as diagnostics) so a failing
  FairPlay page-in cannot SIGBUS the app.
- Main/framework binaries still use process-memory decryption first; staged
  mremap is used as fallback (and for extensions). Removes the old global
  iOS >= 18 mremap disable that was dropping every extension.
- Added detailed per-binary logs: app root, original `SC_Info/<name>.sinf`
  presence, main SINF path, staging paths, per-mode/subtype mremap results, and
  cleanup status.

## App launch / process-memory retry

- Always bring the target app to the foreground and wait for the return flow
  before decrypting, so a prewarmed/minimal process is fully loaded before the
  process-memory fallback runs.
- Added a bounded wait/retry loop while rescanning the target VM map for the
  encrypted binary's LC_UUID.
- If launching an already-running app fails, fall back to decrypting with its
  existing pid instead of aborting.
- Keeps the v2.0.19 ZIP `/var` vs `/private/var` source prefix fix.

## Build

- Version 2.0.20 (68).
