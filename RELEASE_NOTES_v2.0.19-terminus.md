# lara-f2 v2.0.19 (Terminus)

## App Decrypt ZIP fix

- Fixed the IPA ZIP writer rejecting valid staged `Payload` paths when the
  source root was reported as `/var/...` while FileManager enumerated entries
  as `/private/var/...` (or vice versa). The source prefix check now accepts
  both canonical spellings and logs all candidate prefixes if a mismatch occurs.
- Confirmed on device with v2.0.18: OpenCode main binary decrypted from process
  memory, 3 undecryptable app extensions left out, verification clean
  (`decrypted=1 plain=1 failed=0 dropped=3 remaining=0`).

## Build

- Version 2.0.19 (67).
