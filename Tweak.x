// NativeAOD: Apple's own Always-On display on the OLED iPhones X to 13 Pro (iOS 16-27).
//
// iOS decides whether a phone has Always-On from two MobileGestalt answers (the 14 Pro and later say YES):
//   DeviceSupportsAlwaysOnDisplay  (obfuscated key 2OOJf1VhaM7NxfRok3HbWQ)
//   DeviceSupportsAlwaysOnTime     (obfuscated key j8/Omm6s1lsmTDFsXjsBfA)
// (obfuscated key = first 22 base64 characters of MD5("MGCopyAnswer" + name)). We answer YES to both inside
// SpringBoard, backboardd and Settings, in memory only: nothing on disk is changed, uninstalling undoes it.
// The XR and 11 (LCD) are left alone: their backlight would stay fully on.
#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <sys/sysctl.h>
#import <dlfcn.h>
#import <objc/runtime.h>
#import <mach-o/dyld.h>
#import <substrate.h>
#import "DebugLog.h"
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

#pragma mark - Phones

static const char *kOLEDModels[] = {
	"iPhone10,3", "iPhone10,6",                             // X
	"iPhone11,2", "iPhone11,4", "iPhone11,6",               // XS, XS Max
	"iPhone12,3", "iPhone12,5",                             // 11 Pro, 11 Pro Max
	"iPhone13,1", "iPhone13,2", "iPhone13,3", "iPhone13,4", // 12 mini, 12, 12 Pro, 12 Pro Max
	"iPhone14,4", "iPhone14,5", "iPhone14,2", "iPhone14,3", // 13 mini, 13, 13 Pro, 13 Pro Max
};

static BOOL SupportedPhone(void) {
	char buf[64] = {0}; size_t n = sizeof(buf) - 1;
	if (sysctlbyname("hw.machine", buf, &n, NULL, 0) != 0) return NO;
	for (size_t i = 0; i < sizeof(kOLEDModels) / sizeof(kOLEDModels[0]); i++) if (!strcmp(buf, kOLEDModels[i])) return YES;
	return NO;
}

#pragma mark - Which questions we answer

static BOOL IsAODKey(CFTypeRef key) {
	if (!key || CFGetTypeID(key) != CFStringGetTypeID()) return NO;
	CFStringRef k = (CFStringRef)key;
	return CFEqual(k, CFSTR("DeviceSupportsAlwaysOnDisplay")) || CFEqual(k, CFSTR("2OOJf1VhaM7NxfRok3HbWQ"))
	    || CFEqual(k, CFSTR("DeviceSupportsAlwaysOnTime")) || CFEqual(k, CFSTR("j8/Omm6s1lsmTDFsXjsBfA"));
}

#ifdef NATIVEAOD_LOG
// Debug: log every Always-On related question (ours and e.g. ...Flipbook / ...HighLuminance...) with the real answer.
static void LogMG(const char *via, CFTypeRef key, uintptr_t r, BOOL isBool) {
	if (!key || CFGetTypeID(key) != CFStringGetTypeID()) return;
	char k[128];
	if (!CFStringGetCString((CFStringRef)key, k, sizeof(k), kCFStringEncodingUTF8)) return;
	if (!IsAODKey(key) && !strstr(k, "AlwaysOn") && !strstr(k, "aoJSd/MXk7M40NgXTM6x") && !strstr(k, "7brdL5xrEUWnlF9C0kdg5A")) return;
	if (isBool) { NALog("MG %s %s -> real %d%s", via, k, (int)(r & 0xFF), IsAODKey(key) ? ", answering YES" : ""); return; }
	CFTypeRef v = (CFTypeRef)r;
	const char *real = !v ? "NULL" : v == kCFBooleanTrue ? "YES" : v == kCFBooleanFalse ? "NO" : "other";
	NALog("MG %s %s -> real %s%s", via, k, real, IsAODKey(key) ? ", answering YES" : "");
}
#else
#define LogMG(...) do {} while (0)
#endif

#pragma mark - Finding the real functions (thunks)

// Several MobileGestalt exports are tiny thunks that just set registers and branch to a shared core. Hooking a thunk
// copies its relocated "b" wrongly, so follow them and hook the core.
static uint32_t *CodeOf(void *fn) {
#if __has_feature(ptrauth_calls)
	return (uint32_t *)ptrauth_strip(fn, ptrauth_key_asia);
#else
	return (uint32_t *)fn;
#endif
}
static void *FnFromCode(uint32_t *code) {
#if __has_feature(ptrauth_calls)
	return ptrauth_sign_unauthenticated((void *)code, ptrauth_key_asia, 0);
#else
	return (void *)code;
#endif
}
static uint32_t *BranchTarget(uint32_t *at) {
	uint32_t ins = *at;
	if ((ins & 0xFC000000) != 0x14000000) return NULL;
	int32_t imm = ((int32_t)(ins << 6)) >> 6;
	return at + imm;
}
static BOOL IsThunkPrefix(uint32_t ins) {
	return (ins & 0x7F800000) == 0x52800000   // movz
	    || (ins & 0x7FE0FFE0) == 0x2A0003E0   // mov wN, wM
	    || (ins & 0x7FE0FFE0) == 0xAA0003E0   // mov xN, xM
	    || (ins & 0x7F80001F) == 0x7100001F   // cmp #imm
	    || (ins & 0x7FE00C00) == 0x1A800400;  // cset
}
static uint32_t *FollowThunks(uint32_t *code) {
	for (int hops = 0; hops < 4 && code; hops++) {
		uint32_t *next = NULL;
		for (int k = 0; k < 4; k++) {
			if ((next = BranchTarget(code + k))) break;
			if (!IsThunkPrefix(code[k])) return code;
		}
		if (!next) return code;
		code = next;
	}
	return code;
}

#pragma mark - Hooks

// Every hooked core gets the question in x0; the other argument registers are passed through untouched.
typedef void *(*Fn8)(void *, void *, void *, void *, void *, void *, void *, void *);

static Fn8 orig_copyCore, orig_copyCore2, orig_boolCore;
#define COPY_HOOK(name, orig) \
static void *name(void *a0, void *a1, void *a2, void *a3, void *a4, void *a5, void *a6, void *a7) { \
	void *r = orig(a0, a1, a2, a3, a4, a5, a6, a7); \
	LogMG("copy", (CFTypeRef)a0, (uintptr_t)r, NO); \
	if (!IsAODKey((CFTypeRef)a0)) return r; \
	if (r) CFRelease((CFTypeRef)r); \
	return (void *)CFRetain(kCFBooleanTrue); \
}
COPY_HOOK(hook_copyCore, orig_copyCore)

// MGCopyAnswerWithError(question, options, int *error) writes its error code after looking the answer up. When we
// hook that export itself (not a shared core), x2 is that int *: clear it so callers don't treat our YES as failed.
static BOOL sCopyErrIsExport;
static void *hook_copyCore2(void *a0, void *a1, void *a2, void *a3, void *a4, void *a5, void *a6, void *a7) {
	void *r = orig_copyCore2(a0, a1, a2, a3, a4, a5, a6, a7);
	LogMG("copyErr", (CFTypeRef)a0, (uintptr_t)r, NO);
	if (!IsAODKey((CFTypeRef)a0)) return r;
	if (r) CFRelease((CFTypeRef)r);
	if (sCopyErrIsExport && a2 && !((uintptr_t)a2 & 3)) *(int *)a2 = 0;
	return (void *)CFRetain(kCFBooleanTrue);
}

static void *hook_boolCore(void *a0, void *a1, void *a2, void *a3, void *a4, void *a5, void *a6, void *a7) {
	void *r = orig_boolCore(a0, a1, a2, a3, a4, a5, a6, a7);
	LogMG("bool", (CFTypeRef)a0, (uintptr_t)r, YES);
	if (!IsAODKey((CFTypeRef)a0)) return r;
	return (void *)(((uintptr_t)r & ~(uintptr_t)0xFF) | 1);
}

static void InstallMGHooks(void) {
	void *mg = dlopen("/usr/lib/libMobileGestalt.dylib", RTLD_NOW);
	if (!mg) return;
	void *copy = dlsym(mg, "MGCopyAnswer"), *copyErr = dlsym(mg, "MGCopyAnswerWithError"), *getBool = dlsym(mg, "MGGetBoolAnswer");
	uint32_t *cCopy = copy ? FollowThunks(CodeOf(copy)) : NULL;
	uint32_t *cCopyErr = copyErr ? FollowThunks(CodeOf(copyErr)) : NULL;
	uint32_t *cBool = getBool ? FollowThunks(CodeOf(getBool)) : NULL;
	if (cCopy) MSHookFunction(FnFromCode(cCopy), (void *)hook_copyCore, (void **)&orig_copyCore);
	sCopyErrIsExport = copyErr && cCopyErr == CodeOf(copyErr);
	if (cCopyErr && cCopyErr != cCopy) MSHookFunction(FnFromCode(cCopyErr), (void *)hook_copyCore2, (void **)&orig_copyCore2);
	if (cBool && cBool != cCopy && cBool != cCopyErr) MSHookFunction(FnFromCode(cBool), (void *)hook_boolCore, (void **)&orig_boolCore);
}

#pragma mark - Always-On brightness (SpringBoard)

// On the 14 Pro and later, CoreBrightness does the Always-On dimming itself. On these panels it says it can't
// (CBDisplayStateClient.supported = NO), so BacklightServicesHost falls back to a plain backlight factor:
// -[BLSHOSDisplayInterface transitionToDisplayMode:withDuration:didChangeAlwaysOnBrightnessCurve:] maps the
// CB display mode to a factor and calls BKSHIDServicesSetBacklightFactorWithFadeDurationAsync. Its table gives
// AlwaysOn (1) and HighLuminanceAlwaysOn (5) the factor 1.0, i.e. the screen stays at full brightness.
// We lower that one call. (CB modes: 0 Off, 1 AlwaysOn, 2 Suppressed, 3 ActiveOn, 4 Dimmed, 5 HighLuminanceAlwaysOn.)
//
// Target = the 14 Pro's Always-On curve (CoreBrightness AABC::setupDefaultsForAoT, iOS 27.2.1): ambient lux -> nits
//   0 -> panel minimum, 50 -> 30, 530 -> 98, 3780 -> 500, 20000 -> 500.
// Lux (AggregatedLux) and the current brightness in nits (DisplayNitsKey) come from CoreBrightness's own client;
// the factor is target / current (the backlight can only be scaled down, so at most 1).
// A fixed factor instead: defaults write com.michaelmelita1.nativeaod AODBrightness -float 0.3 (delete it to go back).
static const float kAODFactorFallback = 0.25f;
static const float kPanelMinNits = 2.0f; // 11 Pro device tree: digital-dimming-min-nits
static __thread BOOL sEnteringAOD;

static BOOL FixedFactor(float *out) {
	Boolean ok = false;
	CFPropertyListRef v = CFPreferencesCopyAppValue(CFSTR("AODBrightness"), CFSTR("com.michaelmelita1.nativeaod"));
	if (v) {
		if (CFGetTypeID(v) == CFNumberGetTypeID()) ok = CFNumberGetValue((CFNumberRef)v, kCFNumberFloatType, out);
		CFRelease(v);
	}
	return ok && *out >= 0.02f && *out <= 1.0f;
}

static float AODNitsForLux(float lux) {
	static const float kLux[] = { 0, 50, 530, 3780, 20000 };
	const float nits[] = { kPanelMinNits, 30, 98, 500, 500 };
	if (!(lux > 0)) return nits[0];
	for (int i = 1; i < 5; i++) {
		if (lux <= kLux[i]) return nits[i - 1] + (nits[i] - nits[i - 1]) * (lux - kLux[i - 1]) / (kLux[i] - kLux[i - 1]);
	}
	return nits[4];
}

@interface NSObject (NativeAODBrightnessSystemClient)
- (id)copyPropertyForKey:(NSString *)key;
@end

static BOOL CBFloat(id client, NSString *key, float *out) {
	id v = nil;
	@try { v = [client copyPropertyForKey:key]; } @catch (__unused id e) { return NO; }
	if ([v isKindOfClass:[NSNumber class]]) { *out = [v floatValue]; return YES; }
	if ([v isKindOfClass:[NSDictionary class]]) { // some keys come back as a per-display dictionary
		for (id x in [v allValues]) if ([x isKindOfClass:[NSNumber class]]) { *out = [x floatValue]; return YES; }
	}
	return NO;
}

static float AODFactor(void) {
	float f;
	if (FixedFactor(&f)) { NALog("AOD factor: fixed %.3f (AODBrightness default)", f); return f; }
	static id client;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_LAZY);
		Class c = objc_getClass("BrightnessSystemClient");
		if (c) client = [[c alloc] init];
	});
	__unused double t0 = NANowMs();
	float lux = 0, nits = 0;
	// AggregatedLux is empty on the iPhone X / iOS 16.1.1 (auto-brightness off there): try the other lux keys too.
	NSString *luxKey = nil;
	for (NSString *k in @[ @"AggregatedLux", @"TrustedLux", @"CurrentLuxValue" ]) {
		if (client && CBFloat(client, k, &lux) && lux >= 0) { luxKey = k; break; }
	}
	BOOL haveNits = client && CBFloat(client, @"DisplayNitsKey", &nits) && nits > 0;
	NALog("AOD factor: lux %s%s%.1f, nits %s%.1f (CoreBrightness queries took %.1f ms)", luxKey ? luxKey.UTF8String : "none", luxKey ? " = " : " ", lux, haveNits ? "= " : "none ", nits, NANowMs() - t0);
	if (!luxKey || !haveNits) {
		NALog("AOD factor: couldn't read lux/nits (client %p) -> fallback %.2f", client, kAODFactorFallback);
		return kAODFactorFallback;
	}
	f = AODNitsForLux(lux) / nits;
	NALog("AOD factor: lux %.1f, current %.1f nits, target %.1f nits -> factor %.3f", lux, nits, AODNitsForLux(lux), f);
	return f < 0.005f ? 0.005f : (f > 1.0f ? 1.0f : f);
}

static void (*orig_setFactor)(float factor, float duration, int flag);
static void hook_setFactor(float factor, float duration, int flag) {
	NALog("BKSHIDServicesSetBacklightFactor(%.3f, fade %.2fs, %d)%s", factor, duration, flag, sEnteringAOD ? " during AOD entry" : "");
	if (sEnteringAOD && factor >= 0.999f) factor = AODFactor();
	orig_setFactor(factor, duration, flag);
}

static void (*orig_transition)(id, SEL, long long, double, id);
static void hook_transition(id self, SEL _cmd, long long mode, double duration, id block) {
	BOOL was = sEnteringAOD;
	sEnteringAOD = (mode == 1 || mode == 5);
	__unused static const char *names[] = { "Off", "AlwaysOn", "Suppressed", "ActiveOn", "Dimmed", "HighLuminanceAlwaysOn" };
	NALog("transitionToDisplayMode %lld (%s), duration %.2f", mode, mode >= 0 && mode <= 5 ? names[mode] : "?", duration);
#ifdef NATIVEAOD_LOG
	{
		// Which path BacklightServicesHost takes: YES = CoreBrightness does the transition, NO = backlight-factor fallback.
		static const char *ivars[] = { "_displayStateClientSupported", "_highLuminanceAODsupportedInCB", "_deviceSupportsAlwaysOn", "_deviceSupportsAlwaysOnFlipbook" };
		char line[256] = "  ivars:";
		for (int i = 0; i < 4; i++) {
			Ivar iv = class_getInstanceVariable(object_getClass(self), ivars[i]);
			char part[80];
			snprintf(part, sizeof(part), " %s=%s", ivars[i] + 1, iv ? (*((uint8_t *)(__bridge void *)self + ivar_getOffset(iv)) ? "YES" : "NO") : "?");
			strlcat(line, part, sizeof(line));
		}
		NALog("%s", line);
	}
#endif
	__unused double t0 = NANowMs();
	orig_transition(self, _cmd, mode, duration, block);
	NALog("transitionToDisplayMode %lld: took %.1f ms", mode, NANowMs() - t0);
	sEnteringAOD = was;
}

#pragma mark - No flipbook (SpringBoard)

// The 14 Pro's Always-On hands the screen to a "flipbook" (pre-rendered frames shown at 1 Hz by the display
// coprocessor). These phones can't show it: on the iPhone X / iOS 16.1.1 BacklightServicesHost started with
// "dsao:YES dsfb:YES", went AlwaysOnLive, then "setDisplayMode:Flipbook ... set ca flipbook enabled:YES" and the
// screen went black. iOS 27 asks a separate key for it (DeviceSupportsAlwaysOnDisplayFlipbook, left NO); iOS 16.1
// doesn't, so answer NO from every BacklightServicesHost method that says whether the flipbook is supported.
static BOOL ReturnNO(id self, SEL _cmd) { return NO; }

// iOS 16.1 also decides "Always-On = flipbook" from the same answer as Always-On itself (dsao = dsfb =
// MGGetBoolAnswer(DeviceSupportsAlwaysOnTime)), so the methods above aren't enough. What picks the mode is
// -[BLSHBacklightTransitionStateMachine lock_displayModeForBacklightState:session:]: for Always-On it returns
// AlwaysOnLive when its _flipbookDisabled flag (Apple's own "disableFlipbook" switch) is set, else Flipbook
// (and with flipbook support NO, "Flipbook" means "set ca blanked:YES": a black screen).
// That method is objc_direct (callers branch straight to it, it isn't in the method list), so it can't be hooked
// by name. Set the flag instead, in memory only: right after the state machine is created, and keep it set
// (setFlipbookDisabled: always gets YES, isFlipbookDisabled answers YES).
static Ivar sFlipbookDisabledIvar;
static void SetFlipbookDisabledIvar(id tsm) {
	if (tsm && sFlipbookDisabledIvar) *((uint8_t *)(__bridge void *)tsm + ivar_getOffset(sFlipbookDisabledIvar)) = 1;
}
static id (*orig_tsmInit)(id, SEL, id, id, id);
static id hook_tsmInit(id self, SEL _cmd, id platform, id osInterface, id budget) {
	id r = orig_tsmInit(self, _cmd, platform, osInterface, budget);
	SetFlipbookDisabledIvar(r);
	NALog("no-flipbook: transition state machine %p created, _flipbookDisabled = YES", (__bridge void *)r);
	return r;
}
static void (*orig_setFlipbookDisabled)(id, SEL, BOOL);
static void hook_setFlipbookDisabled(id self, SEL _cmd, BOOL disabled) {
	if (!disabled) NALog("no-flipbook: setFlipbookDisabled:NO -> YES");
	orig_setFlipbookDisabled(self, _cmd, YES);
}
static BOOL ReturnYES(id self, SEL _cmd) { return YES; }

static void InstallFlipbookDisabledHook(void) {
	Class cls = objc_getClass("BLSHBacklightTransitionStateMachine");
	Ivar iv = cls ? class_getInstanceVariable(cls, "_flipbookDisabled") : NULL;
	const char *t = iv ? ivar_getTypeEncoding(iv) : NULL;
	SEL initSel = sel_registerName("initWithPlatformProvider:osInterfaceProvider:inactiveBudgetPolicy:");
	BOOL ok = cls && iv && t && (t[0] == 'B' || t[0] == 'c') && class_getInstanceMethod(cls, initSel);
	NALog("no-flipbook: transition state machine %s", ok ? "hooked (_flipbookDisabled forced)" : "not available");
	if (!ok) return;
	sFlipbookDisabledIvar = iv;
	MSHookMessageEx(cls, initSel, (IMP)hook_tsmInit, (IMP *)&orig_tsmInit);
	SEL setSel = sel_registerName("setFlipbookDisabled:");
	if (class_getInstanceMethod(cls, setSel)) MSHookMessageEx(cls, setSel, (IMP)hook_setFlipbookDisabled, (IMP *)&orig_setFlipbookDisabled);
	Method m = class_getInstanceMethod(cls, sel_registerName("isFlipbookDisabled"));
	if (m) method_setImplementation(m, (IMP)ReturnYES);
}

static void InstallNoFlipbookHooks(void) {
	const char *image = NULL;
	for (uint32_t i = 0, n = _dyld_image_count(); i < n; i++) {
		const char *name = _dyld_get_image_name(i);
		if (name && strstr(name, "/BacklightServicesHost.framework/")) { image = name; break; }
	}
	if (!image) { NALog("no-flipbook: BacklightServicesHost not loaded"); return; }
	static const char *sels[] = { "deviceSupportsAlwaysOnFlipbook", "supportsFlipbookState" };
	unsigned int count = 0;
	const char **names = objc_copyClassNamesForImage(image, &count);
	__unused int hooked = 0;
	for (unsigned int i = 0; i < count; i++) {
		Class cls = objc_getClass(names[i]);
		if (!cls) continue;
		unsigned int mc = 0;
		Method *methods = class_copyMethodList(cls, &mc); // own methods only, so each implementation is hooked once
		for (unsigned int m = 0; m < mc; m++) {
			const char *sel = sel_getName(method_getName(methods[m]));
			for (size_t s = 0; s < sizeof(sels) / sizeof(sels[0]); s++) {
				if (strcmp(sel, sels[s]) != 0) continue;
				char ret[8] = {0};
				method_getReturnType(methods[m], ret, sizeof(ret));
				if (ret[0] != 'B' && ret[0] != 'c') { NALog("no-flipbook: skip -[%s %s] (returns %s)", names[i], sel, ret); continue; }
				method_setImplementation(methods[m], (IMP)ReturnNO);
				hooked++;
				NALog("no-flipbook: -[%s %s] -> NO", names[i], sel);
			}
		}
		free(methods);
	}
	free(names);
	NALog("no-flipbook: %d method(s) in %s", hooked, image);
	InstallFlipbookDisabledHook();
}

// iOS 16 (BacklightServicesHost without BLSHOSDisplayInterface): there's no backlight-factor fallback at all. Every
// display mode goes to CoreBrightness through -[BLSHBacklightOSInterfaceProvider transitionToDisplayMode:withDuration:],
// and on the iPhone X (16.1.1) CoreBrightness takes AlwaysOn (AOTState 1) without lowering the nits. So after that
// call we set the backlight factor ourselves: the AOD factor for AlwaysOn, back to 1.0 for anything else.
static void (*sSetFactor16)(float, float, int);
static BOOL sAODFactorSet;
static void *(*orig_transition16)(id, SEL, long long, double);
static void *hook_transition16(id self, SEL _cmd, long long mode, double duration) {
	__unused double t0 = NANowMs();
	void *r = orig_transition16(self, _cmd, mode, duration);
	__unused double t1 = NANowMs();
	NALog("iOS16 transitionToDisplayMode %lld: original took %.1f ms", mode, t1 - t0);
	if (mode == 1 || mode == 5) {
		float f = AODFactor();
		NALog("iOS16 transitionToDisplayMode %lld (AlwaysOn), duration %.2f -> backlight factor %.3f", mode, duration, f);
		sSetFactor16(f, (float)duration, 1);
		sAODFactorSet = YES;
	} else {
		NALog("iOS16 transitionToDisplayMode %lld, duration %.2f%s", mode, duration, sAODFactorSet ? " -> backlight factor 1.0" : "");
		if (sAODFactorSet) { sSetFactor16(1.0f, (float)duration, 1); sAODFactorSet = NO; }
	}
	NALog("iOS16 transitionToDisplayMode %lld: NativeAOD part took %.1f ms", mode, NANowMs() - t1);
	return r;
}

static void InstallBrightnessHooks16(void *bks) {
	Class cls = objc_getClass("BLSHBacklightOSInterfaceProvider");
	SEL sel = sel_registerName("transitionToDisplayMode:withDuration:");
	BOOL ok = cls && class_getInstanceMethod(cls, sel) && bks;
	NALog("iOS16 brightness hook: %s", ok ? "installed" : "not available");
	if (!ok) return;
	sSetFactor16 = (void (*)(float, float, int))bks;
	MSHookMessageEx(cls, sel, (IMP)hook_transition16, (IMP *)&orig_transition16);
}

static void InstallBrightnessHooks(void) {
	Class cls = objc_getClass("BLSHOSDisplayInterface");
	SEL sel = sel_registerName("transitionToDisplayMode:withDuration:didChangeAlwaysOnBrightnessCurve:");
	void *bks = dlsym(RTLD_DEFAULT, "BKSHIDServicesSetBacklightFactorWithFadeDurationAsync");
	NALog("brightness hooks: BLSHOSDisplayInterface %s, method %s, BKS factor fn %s", cls ? "found" : "MISSING",
	      cls && class_getInstanceMethod(cls, sel) ? "found" : "MISSING", bks ? "found" : "MISSING");
	if (cls && class_getInstanceMethod(cls, sel) && bks) {
		MSHookFunction(bks, (void *)hook_setFactor, (void **)&orig_setFactor);
		MSHookMessageEx(cls, sel, (IMP)hook_transition, (IMP *)&orig_transition);
		return;
	}
	InstallBrightnessHooks16(bks);
}

%ctor {
	@autoreleasepool {
		NSInteger major = [[NSProcessInfo processInfo] operatingSystemVersion].majorVersion;
		if (!SupportedPhone() || major < 16 || major > 27) return;
		NAInstallLogCapture();
		NALog("loaded in %s (iOS %ld)", getprogname(), (long)major);
		InstallMGHooks();
		if ([[[NSBundle mainBundle] bundleIdentifier] isEqualToString:@"com.apple.springboard"]) {
			InstallNoFlipbookHooks();
			InstallBrightnessHooks();
		}
	}
}
