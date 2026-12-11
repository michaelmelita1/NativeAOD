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
#import <substrate.h>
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
	if (!IsAODKey((CFTypeRef)a0)) return r; \
	if (r) CFRelease((CFTypeRef)r); \
	return (void *)CFRetain(kCFBooleanTrue); \
}
COPY_HOOK(hook_copyCore, orig_copyCore)
COPY_HOOK(hook_copyCore2, orig_copyCore2)

static void *hook_boolCore(void *a0, void *a1, void *a2, void *a3, void *a4, void *a5, void *a6, void *a7) {
	void *r = orig_boolCore(a0, a1, a2, a3, a4, a5, a6, a7);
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
	if (cCopyErr && cCopyErr != cCopy) MSHookFunction(FnFromCode(cCopyErr), (void *)hook_copyCore2, (void **)&orig_copyCore2);
	if (cBool && cBool != cCopy && cBool != cCopyErr) MSHookFunction(FnFromCode(cBool), (void *)hook_boolCore, (void **)&orig_boolCore);
}

%ctor {
	@autoreleasepool {
		NSInteger major = [[NSProcessInfo processInfo] operatingSystemVersion].majorVersion;
		if (!SupportedPhone() || major < 16 || major > 27) return;
		InstallMGHooks();
	}
}
