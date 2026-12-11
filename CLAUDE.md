# NativeAOD

Apple's own Always-On display on the OLED iPhones X to 13 Pro, iOS 16-27 (XR / 11 skipped: LCD).
Separate from BetterCam. Michael builds with `cd ~/Downloads/NativeAOD && ./build.sh` and installs himself.

## How it works
- MobileGestalt `DeviceSupportsAlwaysOnDisplay` (2OOJf1VhaM7NxfRok3HbWQ) and `DeviceSupportsAlwaysOnTime`
  (j8/Omm6s1lsmTDFsXjsBfA) answered YES in SpringBoard, backboardd and Settings (in memory only).
  Obfuscated key = base64(MD5("MGCopyAnswer" + name))[:22].
- Hooks the cores behind MGCopyAnswer / MGCopyAnswerWithError / MGGetBoolAnswer (thunks followed, never hooked directly).

## Builds
- `./build.sh` = release (rootless), `./build.sh rootful`. No settings, no logging since 1.0.0.
  The debug version (MG question logging, Settings > NativeAOD Collect/Clear logs) is in git history / the cloud copy only.
- postinst removes the test-build log folders.

## Expectations
- Non-LTPO panels can't drop to 1 Hz: AOD will cost much more battery than on a 14 Pro, and OLED burn-in risk.
  The 13 Pro / Pro Max (LTPO, 10 Hz minimum) is the best case.

## Log
- 10 Dec 2026, debug 1: first build (MG hooks + diagnostics). Not tested yet.
- 10 Dec 2026: debug debs for the X built in the cloud (arm64 only; rootless 0.1.0-1, rootful 0.1.0-2). arm64e builds come from the Mac.
- 11 Dec 2026, debug 2: Settings > NativeAOD (prefs/): Collect logs (share sheet / AirDrop, copies to /var/mobile/Media/NativeAOD-logs) and Clear logs. Log folder made 0777. First Mac arm64e build "doesnt work" on the 11 Pro 27 (no logs seen yet).
- 11 Dec 2026: works on the 11 Pro, iOS 27. Stripped the Settings page and all logging for the 1.0.0 release.
