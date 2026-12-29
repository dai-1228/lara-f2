# v2.0.7-terminus — MTE port-resolution diagnostics

Off-main prerelease on `terminus-only`.

- Keeps the v2.0.5 aperture lookup fix and the v2.0.6 zero `ie_object` offset fix.
- Adds detailed `[mte_fix] resolve ...` diagnostics at every failure point of the
  MTE IOUserClient kobject resolver so the next device log identifies the exact
  pointer/offset step that fails.

Version bumped to 2.0.7 (55).
