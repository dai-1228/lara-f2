# v2.0.10-terminus — exact H11ANEInUserClient engine-descriptor walk

Off-main prerelease on `terminus-only`.

## Fixes

- Replaced the UC-only scan with the verified 24A446 object chain:
  `H11ANEInUserClient + 0x38 -> manager/provider`,
  `manager + 0x30 -> list head`,
  `node + 0x18 -> matched client object`,
  `client + 0x5d0 -> engine descriptor`.
- Keeps the bounded vtable-backed BFS as a fallback for other H16 layouts.
- Uses the verified 24A446 `pipe_count` offset `+0x1fb4` (with `+0x1fec`
  fallback for other MTE builds) and verifies the zeroed value.
- Keeps the 42-bit kernel VA band fix from v2.0.9.

Version bumped to 2.0.10 (58).
