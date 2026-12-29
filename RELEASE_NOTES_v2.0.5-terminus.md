# v2.0.5-terminus — 42-bit aperture lookup fix

Off-main prerelease on `terminus-only` (main/release untouched).

## Root cause

v2.0.4 introduced `KRWIsApertureAddress()` to accept the 42-bit pmap
physical-aperture aliases (`0xfffffd...`), but compared `low56 >> 40` (only
16 bits) against the 24-bit constant `0xfffffd`. The check could never be
true, so `KRWIsCanonicalKernelAddress()` rejected every page-table aperture
address during socket setup:

```
[terminus] KBULK FREEZE_POINTER observed=0xfffffe0041bf52cc expected=0xfffffe0041bf52cc
[terminus] KRW inspecting socket carrier state
[terminus] KRW error -4: app page-table entry read failed: bulk read received an invalid kernel range
```

The failing call is the page-table walk in
`terminus_core_socket.m` (`readWord(table + tableIndex * 8, ...)`) dispatching
to `bulkReadAtAddress()`.

## Fix

- `terminus_core_util.m`: normalize only the MTE tag nibble
  (`address | 0x0f00000000000000`) and compare the full top 24 bits against
  `0xfffffd`. This accepts both untagged `0xfffffd...` and MTE-tagged
  `0xfXfffd...` aperture pointers while still rejecting the 39-bit
  `0xffffff...` band on 42-bit profiles.
- `terminus_core_socket.m`: apply the same tag-normalized aperture predicate
  in `IsSocketAperturePointer()` so `SocketMappingPointer()` preserves tagged
  aperture pointers instead of mis-normalizing them.
- Build script: create `build/xcodebuild.log` and fall back cleanly when
  `xcpretty` is unavailable.

Version bumped to 2.0.5 (53).
