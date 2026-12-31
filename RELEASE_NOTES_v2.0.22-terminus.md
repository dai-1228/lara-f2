# lara-f2 v2.0.22 (Terminus)

## Extension staging fixes from IPSW analysis

- Extracted and analyzed the iOS 27.0.1 rootfs from the IPSW (`fairplayd.H2`,
  `installd`, launchd plists; loaded `fairplayd.H2` in IDA).
- Confirmed FairPlay needs the extension's full `SC_Info` directory (per-binary
  `.supf`/`.supp`/v4/v5 key tables + `.sinf`), not only the replicated `.sinf`.
  Staging now recursively copies the entire extension `SC_Info` and adds the
  main SINF only if the extension SINF is absent.
- Added `/private/var/tmp/.lara_decrypt_stage` and mobile Caches as staging
  roots (fairplayd runs as `mobile`; lara can write these), before the
  non-writable app bundle fallbacks.
- Keeps the v2.0.21 no-relaunch fix and PID retry after carrier resume.

## Build

- Version 2.0.22 (70).
