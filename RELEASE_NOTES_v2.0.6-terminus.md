# v2.0.6-terminus — MTE IOUserClient kobject resolution fix

Off-main prerelease on `terminus-only`.

## Root cause

After the v2.0.5 aperture fix, iPhone18,4 / 24A446 reached the MTE ANE
engine pipe-count mitigation and failed with:

```
[mte_fix] could not resolve IOUserClient kobject for gConn=0x8e13
[mte_fix] MTE ANE engine mitigation unavailable; refusing socket setup (fail closed)
```

`krw_mte_resolve_port_kobject()` rejected the profile because
`off_ipc_entry_ie_object == 0`. On this XNU layout `ie_object` is the first
field of `struct ipc_entry`, so offset 0 is valid, not a missing offset.

## Fix

- Do not treat `off_ipc_entry_ie_object == 0` as missing in the MTE port
  kobject resolver.
- Keeps the v2.0.5 42-bit aperture lookup fix (untagged and MTE-tagged
  `0xfffffd...` / `0xfXfffd...` page-table aperture aliases).

Version bumped to 2.0.6 (54).
