# NativeAOD

Apple's own Always-On display on the OLED iPhones X to 13 Pro, iOS 16-27 (XR / 11 skipped: LCD).
Separate from BetterCam. Michael builds with `cd ~/Downloads/NativeAOD && ./build.sh` and installs himself.

## How it works
- MobileGestalt `DeviceSupportsAlwaysOnDisplay` (2OOJf1VhaM7NxfRok3HbWQ) and `DeviceSupportsAlwaysOnTime`
  (j8/Omm6s1lsmTDFsXjsBfA) answered YES in SpringBoard, backboardd and Settings (in memory only).
  Obfuscated key = base64(MD5("MGCopyAnswer" + name))[:22].
- Hooks the cores behind MGCopyAnswer / MGCopyAnswerWithError / MGGetBoolAnswer (thunks followed, never hooked directly).
  On iOS 27 none of the three are thunks; MGCopyAnswerWithError(q, options, int *err): err is cleared for our keys.
- Brightness (SpringBoard): CoreBrightness can't do AOD on these panels, so BacklightServicesHost falls back to
  BKSHIDServicesSetBacklightFactorWithFadeDurationAsync, with factor 1.0 for AlwaysOn. Hook
  -[BLSHOSDisplayInterface transitionToDisplayMode:withDuration:didChangeAlwaysOnBrightnessCurve:] (mode 1/5)
  and lower that factor to (14 Pro AOD curve nits for AggregatedLux) / DisplayNitsKey, both read with
  BrightnessSystemClient at AOD entry (no updates while in AOD). Fallback 0.25; fixed factor via
  `defaults write com.michaelmelita1.nativeaod AODBrightness -float x` (0.02-1). Panel minimum = 2 nits.
  Found in the iOS 27.2 Simulator cache (BacklightServicesHost); CoreBrightness there is a stub.
- Needs a userspace reboot after install (backboardd); postinst asks the package manager for one.
- No flipbook (SpringBoard, all versions): every BacklightServicesHost method named deviceSupportsAlwaysOnFlipbook /
  supportsFlipbookState returns NO. iPhone X iOS 16.1.1 log: OSIP startup "dsao:YES dsfb:YES" (only
  DeviceSupportsAlwaysOnTime is asked there), AOD went AlwaysOnLive (CB did AOTState=1 but pushed no lower nits),
  then setDisplayMode:Flipbook + "set ca flipbook enabled:YES" -> black screen. BLSHOSDisplayInterface doesn't
  exist on 16.1, so the brightness hook doesn't install there yet.
- iOS 16.1.1 code (iPhone X 20B101 arm64 cache, downloaded with ipsw; deleted 2026-12-12): -[BLSHBacklightOSInterfaceProvider
  initWithPlatformProvider:] sets _deviceSupportsAlwaysOn AND _supportsFlipbookState from one
  MGGetBoolAnswer(DeviceSupportsAlwaysOnTime). The mode is picked by -[BLSHBacklightTransitionStateMachine
  lock_displayModeForBacklightState:session:]: Always-On -> AlwaysOnLive if _flipbookDisabled (Apple's
  disableFlipbook switch), else Flipbook (with flipbook support NO that means "set ca blanked:YES" = black).
  lock_displayModeForBacklightState is objc_direct (not hookable by name), so 1.0.3 sets _flipbookDisabled right
  after -initWithPlatformProvider:osInterfaceProvider:inactiveBudgetPolicy: and forces setFlipbookDisabled: to YES.
- iOS 16.1 iPhone X: AggregatedLux / TrustedLux come back null (auto-brightness off there); CurrentLuxValue tried too.
- iOS 16 brightness: no BKS factor fallback in 16.1's BacklightServicesHost; all modes go to CoreBrightness via
  -[BLSHBacklightOSInterfaceProvider transitionToDisplayMode:withDuration:]. Hooked when BLSHOSDisplayInterface is
  missing: after it, AlwaysOn (1/5) -> BKSHIDServicesSetBacklightFactorWithFadeDurationAsync(AODFactor()), others -> 1.0.

## 14 Pro Always-On brightness (from the real iOS 27.2.1 cache; download deleted 2026-12-12)
- CoreBrightness (in backboardd): -[CBAODState initializeAODSupport] = MGGetBoolAnswer(DeviceSupportsAlwaysOnDisplay)
  || AOD live-on. isDCPBasedAODSupported = MGGetBoolAnswer(DeviceSupportsAlwaysOnDisplayFlipbook).
  So our backboardd MG hook should already make CB think AOD is supported.
- CB answers DisplayStateControlSupported = YES unconditionally (BLControl), so SpringBoard's CBDisplayStateClient
  is probably "supported" on the 11 Pro too -> the 1.0.1 fallback hook may never run. Unconfirmed on the phone.
- AOD curve, AABC::setupDefaultsForAoT (iPhone path): lux 0 / 50 / 530 / 3780 / 20000 ->
  nits min / 30 / 98 / 500 / 500 (min = the display's minimum, published as BrightnessCapabilitiesAODmin).
- Device trees have no AOD brightness values; 11 Pro panel: user max 850 nits, digital-dimming-min 2 nits
  (14 Pro: 1060 nits). The aod2/aod3 nodes are debug ports, not Always-On.

## Builds
- `./build.sh` = release (rootless), `./build.sh rootful`. No settings, no logging in release.
- `./build.sh debug [N]` = 1.0.2~debugN with DebugLog.m: copies CoreBrightness / BacklightServices(Host) / BackBoardServices
  os_log messages (debug level forced on) plus the tweak's own lines (MG answers, display-mode transitions, the
  _displayStateClientSupported ivar, backlight factors, lux/nits) to /var/mobile/Media/NativeAOD-logs/<process>.log (8 MB cap).
  Debug builds also ship prefs/ (Settings > NativeAOD: Collect logs = share sheet, Clear logs = truncate), built
  with theos's iPhoneOS16.5.sdk (linkable Preferences.framework); control gets ', preferenceloader' in debug only.
  Since 1.0.3~debug4 the debug code (DebugLog.h/.m, prefs/) is in the repo. Tweak.x needs DebugLog.h even for release.
  debug4+: os_log copied by hooking _os_log_impl/_os_log_{debug,error,fault}_impl (filtered by the caller image, dso),
  debug level forced by hooking os_log_type_enabled; also SpringBoard / CoverSheet / SpringBoardUIServices / BiometricKit /
  MobileKeyBag / backboardd at default level and up. Hang watchdog in SpringBoard + backboardd: main thread backtrace
  (suspend + fp walk) when it doesn't answer for 1 s, then every 2 s. Logs rotate at 8 MB (<process>.1.log).
  Settings > NativeAOD: Export logs = one combined .txt via share sheet, Clear logs.
- Cloud (Linux) builds: theos + L1ghtmann iOSToolchain + theos/sdks iPhoneOS16.5.sdk, needs rsync. arm64 only
  (`./build.sh debug N arm64`): the Linux clang's arm64e uses an old ABI ("incompatible arm64e ABI compiler").
- postinst removes the test-build log folders.

## Expectations
- Non-LTPO panels can't drop to 1 Hz: AOD will cost much more battery than on a 14 Pro, and OLED burn-in risk.
  The 13 Pro / Pro Max (LTPO, 10 Hz minimum) is the best case.

## Log
- 10 Dec 2026, debug 1: first build (MG hooks + diagnostics). Not tested yet.
- 10 Dec 2026: debug debs for the X built in the cloud (arm64 only; rootless 0.1.0-1, rootful 0.1.0-2). arm64e builds come from the Mac.
- 11 Dec 2026, debug 2: Settings > NativeAOD (prefs/): Collect logs (share sheet / AirDrop, copies to /var/mobile/Media/NativeAOD-logs) and Clear logs. Log folder made 0777. First Mac arm64e build "doesnt work" on the 11 Pro 27 (no logs seen yet).
- 11 Dec 2026: works on the 11 Pro, iOS 27. Stripped the Settings page and all logging for the 1.0.0 release.
- 11 Dec 2026, 1.0.1: AOD brightness lowered (screen stayed at full brightness), MGCopyAnswerWithError error cleared,
  postinst asks for a userspace reboot, theos install restarts backboardd.
- 12 Dec 2026, 1.0.2: Always-On brightness follows the 14 Pro curve (lux -> nits) instead of a fixed 25%.
- 12 Dec 2026, 1.0.2~debug1: log build to see why CoreBrightness doesn't dim Always-On on the 11 Pro.
- 12 Dec 2026: Michael confirms the screen brightness now dims in Always-On on the 11 Pro (1.0.2 / debug1).
- 12 Dec 2026, 1.0.2~debug2: Settings page with Collect / Clear logs back, for a test phone on iOS 16.2 whose screen turns off when Always-On starts.
- 12 Dec 2026, 1.0.3~debug1: flipbook turned off in SpringBoard (iPhone X 16.1.1 screen went black in Always-On).
- 12 Dec 2026, 1.0.3~debug2: debug1 still went Flipbook on the X (dsfb from the same MG key); now _flipbookDisabled forced, plus iOS 16 dimming via the backlight factor.
- 12 Dec 2026, 1.0.3~debug3: debug2 dimmed but still blanked (Flipbook chosen by a direct method); flag now set at creation; more lux keys.
- 12 Dec 2026: 1.0.3~debug3 works on the iPhone X (iOS 16.1.1): Always-On stays on and dims, no more black screen.
- 12 Dec 2026, 1.0.3 release built. debug3 log on the X: _flipbookDisabled set at creation, locks go AlwaysOnLive -> Live (no Flipbook / blank), factor 0.25 on lock, 1.0 on wake. No lux key works there (lux none, 155 nits), so the 0.25 fallback is used. Not rechecked on the 11 Pro with the flipbook change.
- 18 Dec 2026, 1.0.3~debug4 (cloud, arm64 only, rootless + rootful): for the iPhone X getting stuck on the passcode screen
  and locking up for a while. Hang watchdog with backtraces, lock-state notifications, timings of the tweak's hooks and
  CoreBrightness queries (AODFactor does up to 4 blocking CB calls on SpringBoard's main thread at every AOD entry), Settings page back.
