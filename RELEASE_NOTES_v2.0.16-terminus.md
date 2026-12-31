# lara-f2 v2.0.16 (Terminus)

## App Decrypt fixes

- App list now loads immediately: the listing check only scans bundle containers
  that can contain Mach-O code instead of recursively reading every resource file
  in every installed app.
- Fixed decryption errors on iOS 26/27:
  - Mach-O parsing now handles 4 KB encrypted ranges inside 16 KB pages and tries
    all valid mremap mapping variants (including whole-page and prefix mappings).
  - Non-binary/empty files are no longer misclassified as Mach-O files.
  - Encrypted main binaries and loaded frameworks are decrypted from the running
    app's memory when the kernel refuses `mremap_encrypted` on iOS 27.
  - App extensions (`PlugIns/*.appex`) and Watch apps that iOS blocks from being
    decrypted are left out of the IPA instead of failing the whole export, and
    the UI shows a note when that happens.
- Restored the automatic app launch/resume flow needed to read a running app's
  decrypted pages on iOS 27.

## Build

- Target: iPhone Air (`iPhone18,4`), iOS 27.0.1 (`24A446`).
- Version 2.0.16 (64).
