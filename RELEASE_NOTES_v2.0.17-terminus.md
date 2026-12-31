# lara-f2 v2.0.17 (Terminus)

## App Decrypt

- Prevented duplicate concurrent decryption runs when an app is launched and
  the app-return path and launch timer both fire.
- Added decryption progress logging: bundle walk start/end, per-extension
  checks, large-file copies, periodic file/byte progress, and IPA packing steps.
- Removed unnecessary prefix mremap variants that could stall on iOS 27 while
  keeping the 4 KB-in-16 KB page mapping variants.
- App list remains fast (129 apps loaded in ~1.5s on iPhone Air / iOS 27.0.1).

## Build

- Version 2.0.17 (65).
