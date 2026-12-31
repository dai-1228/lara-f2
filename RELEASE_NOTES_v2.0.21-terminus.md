# lara-f2 v2.0.21 (Terminus)

## Fix unnecessary app launch and return race

- If the target app already has a running pid, App Decrypt now decrypts it
  directly instead of forcing it to the foreground again.
- When the app is not running, the launch/return path now retries
  `find_process_pid` for up to ~10 seconds after `didBecomeActive`. On iOS 27
  the scene-active notification fires before the Terminus carrier finishes
  resuming, so `find_process_pid` can transiently return -1 (previously this
  failed the job immediately with "App is not running").
- Keeps the v2.0.20 staged-SINF extension decryption path.

## Build

- Version 2.0.21 (69).
