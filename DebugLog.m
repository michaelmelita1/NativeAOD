// Debug build only (./build.sh debug): writes /var/mobile/Media/NativeAOD-logs/<process>.log.
//
//  - The tweak's own NALog lines.
//  - os_log messages from the frameworks that run the backlight and Always-On (CoreBrightness, BacklightServices,
//    BacklightServicesHost, BackBoardServices), debug level forced on, and from the lock screen / passcode / Face ID
//    side (SpringBoard, CoverSheet, SpringBoardUIServices, BiometricKit, MobileKeyBag, backboardd), default level
//    and up. Copied in process by hooking _os_log_*_impl; the message is rebuilt from the format and its arguments.
//  - Hang watchdog (SpringBoard and backboardd): when the main thread doesn't answer for 1 s, its backtrace is
//    written, again every 2 s while it stays stuck, and how long it was stuck once it answers again.
//  - SpringBoard: lock-state notifications, to line the log up with locking / unlocking.
// Each log is capped at 8 MB; the previous 8 MB are kept as <process>.1.log.
#import <Foundation/Foundation.h>
#import <os/log.h>
#import <os/lock.h>
#import <notify.h>
#import <dlfcn.h>
#import <fcntl.h>
#import <unistd.h>
#import <pthread.h>
#import <sys/stat.h>
#import <sys/time.h>
#import <mach/mach.h>
#import <mach/mach_time.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <substrate.h>
#import "DebugLog.h"
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

#ifndef NATIVEAOD_VERSION
#define NATIVEAOD_VERSION "?"
#endif

#define NA_LOG_CAP (8 * 1024 * 1024)

static os_unfair_lock sLock = OS_UNFAIR_LOCK_INIT;
static int sFD = -1;
static off_t sBytes;
static char sPath[256], sOldPath[256];
static __thread int sInLog; // set while we're writing / formatting: os_log calls made meanwhile aren't copied

double NANowMs(void) {
	static mach_timebase_info_data_t tb;
	if (!tb.denom) mach_timebase_info(&tb);
	return (double)mach_continuous_time() * tb.numer / tb.denom / 1e6;
}

static void OpenLog(void) {
	sFD = open(sPath, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0666);
	if (sFD >= 0) {
		fchmod(sFD, 0666);
		struct stat st;
		sBytes = fstat(sFD, &st) == 0 ? st.st_size : 0;
	}
}

static void WriteLine(const char *text, size_t len) {
	if (sFD < 0) return;
	os_unfair_lock_lock(&sLock);
	if (sBytes + (off_t)len > NA_LOG_CAP) {
		struct stat st; // Settings' "Clear logs" truncates the file: check the real size before rotating
		sBytes = fstat(sFD, &st) == 0 ? st.st_size : sBytes;
		if (sBytes + (off_t)len > NA_LOG_CAP) {
			close(sFD);
			rename(sPath, sOldPath);
			OpenLog();
		}
	}
	if (sFD >= 0 && write(sFD, text, len) > 0) sBytes += len;
	os_unfair_lock_unlock(&sLock);
}

static void LogV(const char *tag, const char *fmt, va_list ap) {
	sInLog++;
	char line[4096];
	struct timeval tv; gettimeofday(&tv, NULL);
	struct tm tm; localtime_r(&tv.tv_sec, &tm);
	int n = (int)strftime(line, sizeof(line), "%Y-%m-%d %H:%M:%S", &tm);
	n += snprintf(line + n, sizeof(line) - n, ".%03d %s %s ", (int)(tv.tv_usec / 1000), pthread_main_np() ? "main" : "bg  ", tag);
	if (n < (int)sizeof(line)) n += vsnprintf(line + n, sizeof(line) - n, fmt, ap);
	if (n > (int)sizeof(line) - 2) n = (int)sizeof(line) - 2;
	line[n++] = '\n';
	WriteLine(line, n);
	sInLog--;
}

void NALog(const char *fmt, ...) {
	va_list ap; va_start(ap, fmt);
	LogV("[NativeAOD]", fmt, ap);
	va_end(ap);
}

static void TagLog(const char *tag, const char *fmt, ...) __attribute__((format(printf, 2, 3)));
static void TagLog(const char *tag, const char *fmt, ...) {
	va_list ap; va_start(ap, fmt);
	LogV(tag, fmt, ap);
	va_end(ap);
}

#pragma mark - Which images we copy os_log messages from

typedef struct { const char *match, *tag; BOOL forceDebug; } Source;
static const Source kSources[] = {
	{ "/CoreBrightness.framework/", "[CoreBrightness]", YES },
	{ "/BacklightServices.framework/", "[BacklightServices]", YES },
	{ "/BacklightServicesHost.framework/", "[BacklightServicesHost]", YES },
	{ "/BackBoardServices.framework/", "[BackBoardServices]", YES },
	{ "/SpringBoard.app/SpringBoard", "[SpringBoard]", NO },
	{ "/CoverSheet.framework/", "[CoverSheet]", NO },
	{ "/SpringBoardUIServices.framework/", "[SpringBoardUIServices]", NO },
	{ "/BiometricKit.framework/", "[BiometricKit]", NO },
	{ "/MobileKeyBag.framework/", "[MobileKeyBag]", NO },
	{ "/usr/libexec/backboardd", "[backboardd]", NO },
};
#define NSOURCES (sizeof(kSources) / sizeof(kSources[0]))

typedef struct { uintptr_t start, end; const Source *src; } Image;
static Image sImages[32];
static volatile int sImageCount;

static void AddImage(const struct mach_header *mh, intptr_t slide) {
	Dl_info info;
	if (!dladdr(mh, &info) || !info.dli_fname) return;
	const Source *src = NULL;
	for (size_t i = 0; i < NSOURCES && !src; i++) if (strstr(info.dli_fname, kSources[i].match)) src = &kSources[i];
	if (!src || sImageCount >= (int)(sizeof(sImages) / sizeof(sImages[0]))) return;
	// The image's __TEXT segment: the caller addresses we compare against.
	uintptr_t size = 0;
	const struct load_command *lc = (const struct load_command *)((const struct mach_header_64 *)mh + 1);
	for (uint32_t i = 0; i < mh->ncmds; i++, lc = (const struct load_command *)((const char *)lc + lc->cmdsize)) {
		if (lc->cmd != LC_SEGMENT_64) continue;
		const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
		if (!strcmp(seg->segname, "__TEXT")) { size = (uintptr_t)seg->vmsize; break; }
	}
	if (!size) return;
	sImages[sImageCount] = (Image){ (uintptr_t)mh, (uintptr_t)mh + size, src };
	__atomic_fetch_add(&sImageCount, 1, __ATOMIC_RELEASE);
	NALog("os_log capture: %s%s", info.dli_fname, src->forceDebug ? " (debug level on)" : "");
}

static const Source *SourceFor(uintptr_t addr) {
	int n = __atomic_load_n(&sImageCount, __ATOMIC_ACQUIRE);
	for (int i = 0; i < n; i++) if (addr >= sImages[i].start && addr < sImages[i].end) return sImages[i].src;
	return NULL;
}

static uintptr_t Strip(uintptr_t p) {
#if __has_feature(ptrauth_calls)
	return (uintptr_t)ptrauth_strip((void *)p, ptrauth_key_return_address);
#else
	return p;
#endif
}

#pragma mark - Rebuilding the message

// os_log's argument buffer: [summary][count] then per argument [descriptor][size][size bytes of data].
// Descriptor: high nibble = type (0 scalar, 1 count, 2 string, 3 pointer+length, 4 object, 6 errno), low nibble = flags.
typedef struct { uint8_t type, size; const uint8_t *data; } Arg;

static int ReadArgs(const uint8_t *buf, uint32_t size, Arg *out, int max) {
	if (!buf || size < 2) return 0;
	int count = buf[1], n = 0;
	uint32_t off = 2;
	for (int i = 0; i < count && n < max && off + 2 <= size; i++) {
		uint8_t desc = buf[off], len = buf[off + 1];
		off += 2;
		if (off + len > size) break;
		out[n++] = (Arg){ (uint8_t)(desc >> 4), len, buf + off };
		off += len;
	}
	return n;
}

static uint64_t ArgU(const Arg *a) {
	switch (a->size) {
	case 1: return *(const uint8_t *)a->data;
	case 2: { uint16_t v; memcpy(&v, a->data, 2); return v; }
	case 4: { uint32_t v; memcpy(&v, a->data, 4); return v; }
	case 8: { uint64_t v; memcpy(&v, a->data, 8); return v; }
	}
	return 0;
}
static int64_t ArgS(const Arg *a) {
	switch (a->size) {
	case 1: return *(const int8_t *)a->data;
	case 2: { int16_t v; memcpy(&v, a->data, 2); return v; }
	case 4: { int32_t v; memcpy(&v, a->data, 4); return v; }
	case 8: { int64_t v; memcpy(&v, a->data, 8); return v; }
	}
	return 0;
}

#define APPEND(...) do { if (o < cap) o += snprintf(out + o, cap - o, __VA_ARGS__); } while (0)

static void Render(const char *fmt, const uint8_t *buf, uint32_t size, char *out, size_t cap) {
	Arg args[48];
	int nargs = ReadArgs(buf, size, args, 48), ai = 0;
	size_t o = 0;
	for (const char *p = fmt; *p && o < cap - 1; p++) {
		if (*p != '%') { out[o++] = *p; continue; }
		if (p[1] == '%') { out[o++] = '%'; p++; continue; }
		p++;
		char annot[32] = {0};
		if (*p == '{') {
			const char *e = strchr(p, '}');
			if (!e) break;
			size_t l = (size_t)(e - p - 1) < sizeof(annot) - 1 ? (size_t)(e - p - 1) : sizeof(annot) - 1;
			memcpy(annot, p + 1, l);
			p = e + 1;
		}
		char spec[16] = "%"; int sl = 1;
		while (*p && strchr("-+ #0123456789.*", *p)) { if (*p != '*' && sl < 10) spec[sl++] = *p; p++; }
		while (*p && strchr("hljztLq", *p)) p++;
		char conv = *p;
		if (!conv) break;
		while (ai < nargs && args[ai].type == 1) ai++; // precision / width counts
		if (ai >= nargs) { APPEND("<?>"); continue; }
		const Arg *a = &args[ai++];
		if (strstr(annot, "bool") || strstr(annot, "BOOL")) { APPEND("%s", ArgU(a) ? "YES" : "NO"); continue; }
		switch (conv) {
		case 'd': case 'i': spec[sl++] = 'l'; spec[sl++] = 'l'; spec[sl++] = 'd'; spec[sl] = 0; APPEND(spec, (long long)ArgS(a)); break;
		case 'u': case 'x': case 'X': case 'o':
			spec[sl++] = 'l'; spec[sl++] = 'l'; spec[sl++] = conv; spec[sl] = 0; APPEND(spec, (unsigned long long)ArgU(a)); break;
		case 'c': APPEND("%c", (char)ArgU(a)); break;
		case 'f': case 'F': case 'e': case 'E': case 'g': case 'G': case 'a': case 'A': {
			double d = 0;
			if (a->size == 8) memcpy(&d, a->data, 8); else if (a->size == 4) { float f; memcpy(&f, a->data, 4); d = f; }
			spec[sl++] = conv; spec[sl] = 0; APPEND(spec, d); break;
		}
		case 's': {
			const char *s = a->size == 8 ? (const char *)(uintptr_t)ArgU(a) : NULL;
			APPEND("%s", a->type == 2 && s ? s : a->size ? "(null)" : "<private>"); break;
		}
		case '@': {
			void *ptr = a->size == 8 ? (void *)(uintptr_t)ArgU(a) : NULL;
			if (!ptr) { APPEND("%s", a->size ? "(null)" : "<private>"); break; }
			const char *d = "<?>";
			NSString *desc = nil;
			@try { desc = [(__bridge id)ptr description]; } @catch (__unused id e) {}
			if (desc) d = desc.UTF8String ?: "<?>";
			APPEND("%.600s", d); break;
		}
		case 'p': APPEND("0x%llx", (unsigned long long)ArgU(a)); break;
		case 'P': APPEND("<%u bytes>", a->size); break;
		case 'm': APPEND("%s", strerror((int)ArgS(a))); break;
		default: APPEND("<%%%c>", conv); break;
		}
	}
	out[o < cap ? o : cap - 1] = 0;
}

static void Capture(void *dso, os_log_type_t type, const char *fmt, uint8_t *buf, uint32_t size) {
	if (sInLog || !fmt) return;
	const Source *src = SourceFor((uintptr_t)dso);
	if (!src) return;
	if (!src->forceDebug && (type == OS_LOG_TYPE_INFO || type == OS_LOG_TYPE_DEBUG)) return;
	sInLog++;
	@autoreleasepool {
		char msg[3000];
		Render(fmt, buf, size, msg, sizeof(msg));
		const char *lvl = type == OS_LOG_TYPE_DEBUG ? "<dbg> " : type == OS_LOG_TYPE_INFO ? "<info> " :
		                  type == OS_LOG_TYPE_ERROR ? "<ERROR> " : type == OS_LOG_TYPE_FAULT ? "<FAULT> " : "";
		TagLog(src->tag, "%s%s", lvl, msg);
	}
	sInLog--;
}

typedef void (*LogImpl)(void *, os_log_t, os_log_type_t, const char *, uint8_t *, uint32_t);
static LogImpl orig_impl, orig_debug, orig_error, orig_fault;
static void hook_impl(void *dso, os_log_t log, os_log_type_t t, const char *f, uint8_t *b, uint32_t s) { Capture(dso, t, f, b, s); orig_impl(dso, log, t, f, b, s); }
static void hook_debug(void *dso, os_log_t log, os_log_type_t t, const char *f, uint8_t *b, uint32_t s) { Capture(dso, t, f, b, s); orig_debug(dso, log, t, f, b, s); }
static void hook_error(void *dso, os_log_t log, os_log_type_t t, const char *f, uint8_t *b, uint32_t s) { Capture(dso, t, f, b, s); orig_error(dso, log, t, f, b, s); }
static void hook_fault(void *dso, os_log_t log, os_log_type_t t, const char *f, uint8_t *b, uint32_t s) { Capture(dso, t, f, b, s); orig_fault(dso, log, t, f, b, s); }

// os_log_debug(...) only calls in when os_log_type_enabled(log, DEBUG) says yes: say yes to the backlight frameworks.
static bool (*orig_enabled)(os_log_t, os_log_type_t);
static bool hook_enabled(os_log_t log, os_log_type_t type) {
	if (type == OS_LOG_TYPE_DEBUG || type == OS_LOG_TYPE_INFO) {
		const Source *src = SourceFor(Strip((uintptr_t)__builtin_return_address(0)));
		if (src && src->forceDebug) return true;
	}
	return orig_enabled(log, type);
}

// A function that's only "b elsewhere" can't be hooked safely (see the thunk notes in Tweak.x): skip it.
static void Hook(const char *name, void *repl, void **orig) {
	void *fn = dlsym(RTLD_DEFAULT, name);
	if (!fn) { NALog("os_log capture: %s not found", name); return; }
#if __has_feature(ptrauth_calls)
	uint32_t ins = *(uint32_t *)ptrauth_strip(fn, ptrauth_key_asia);
#else
	uint32_t ins = *(uint32_t *)fn;
#endif
	if ((ins & 0xFC000000) == 0x14000000) { NALog("os_log capture: %s is a thunk, not hooked", name); return; }
	MSHookFunction(fn, repl, orig);
}

#pragma mark - Hang watchdog

static mach_port_t sMainThread;
static uintptr_t sStackLo, sStackHi;
static volatile double sPingSent; // 0 = main thread answered the last ping
static volatile BOOL sEverAnswered;

static int SampleMain(uintptr_t *pcs, int max) {
	int n = 0;
	if (thread_suspend(sMainThread) != KERN_SUCCESS) return 0;
	arm_thread_state64_t st;
	mach_msg_type_number_t cnt = ARM_THREAD_STATE64_COUNT;
	if (thread_get_state(sMainThread, ARM_THREAD_STATE64, (thread_state_t)&st, &cnt) == KERN_SUCCESS) {
		pcs[n++] = Strip((uintptr_t)arm_thread_state64_get_pc(st));
		pcs[n++] = Strip((uintptr_t)arm_thread_state64_get_lr(st));
		uintptr_t fp = (uintptr_t)arm_thread_state64_get_fp(st);
		while (n < max && fp >= sStackLo && fp + 16 <= sStackHi && !(fp & 7)) {
			uintptr_t next = ((uintptr_t *)fp)[0], lr = Strip(((uintptr_t *)fp)[1]);
			if (!lr) break;
			pcs[n++] = lr;
			if (next <= fp) break;
			fp = next;
		}
	}
	thread_resume(sMainThread); // nothing above allocates or takes a lock, so the main thread can't be holding one we need
	return n;
}

static void LogMainBacktrace(double stuckMs) {
	uintptr_t pcs[64];
	int n = SampleMain(pcs, 64);
	NALog("HANG: main thread not answering for %.0f ms. Backtrace (%d frames):", stuckMs, n);
	for (int i = 0; i < n; i++) {
		Dl_info info;
		const char *img = "?", *sym = "?";
		uintptr_t off = 0;
		if (dladdr((void *)pcs[i], &info)) {
			if (info.dli_fname) { img = strrchr(info.dli_fname, '/'); img = img ? img + 1 : info.dli_fname; }
			if (info.dli_sname) { sym = info.dli_sname; off = pcs[i] - (uintptr_t)info.dli_saddr; }
			else if (info.dli_fbase) off = pcs[i] - (uintptr_t)info.dli_fbase;
		}
		NALog("HANG:   %2d %-28s %s + %lu", i, img, sym, (unsigned long)off);
	}
}

static void *Watchdog(__unused void *arg) {
	pthread_setname_np("NativeAOD watchdog");
	double start = NANowMs(), nextReport = 0;
	for (;;) {
		usleep(250 * 1000);
		double now = NANowMs(), sent = sPingSent;
		if (!sEverAnswered && now - start > 15000) { NALog("watchdog: main queue never answered, watchdog off"); return NULL; }
		if (sent == 0) {
			sPingSent = now;
			dispatch_async(dispatch_get_main_queue(), ^{
				double waited = NANowMs() - sPingSent;
				if (sEverAnswered && waited >= 1000) NALog("HANG over: main thread answered again after %.0f ms", waited);
				sEverAnswered = YES;
				sPingSent = 0;
			});
			nextReport = 1000;
			continue;
		}
		if (sEverAnswered && now - sent >= nextReport) {
			LogMainBacktrace(now - sent);
			nextReport += 2000;
			if (nextReport > 60000) nextReport = 1e12; // at most ~30 samples for one hang
		}
	}
}

static void StartWatchdog(void) {
	sMainThread = mach_thread_self(); // %ctor runs on the main thread
	pthread_t m = pthread_self();
	sStackHi = (uintptr_t)pthread_get_stackaddr_np(m);
	sStackLo = sStackHi - pthread_get_stacksize_np(m);
	pthread_t t;
	if (pthread_create(&t, NULL, Watchdog, NULL) == 0) pthread_detach(t);
	NALog("watchdog: on (reports when the main thread is stuck >= 1 s)");
}

#pragma mark - Lock state (SpringBoard)

static void WatchLockState(void) {
	dispatch_queue_t q = dispatch_queue_create("NativeAOD.lockstate", DISPATCH_QUEUE_SERIAL);
	static const char *names[] = { "com.apple.springboard.lockstate", "com.apple.springboard.lockcomplete",
	                               "com.apple.springboard.hasBlankedScreen", "com.apple.mobile.keybagd.lock_status" };
	for (size_t i = 0; i < sizeof(names) / sizeof(names[0]); i++) {
		const char *name = names[i];
		int token;
		notify_register_dispatch(name, &token, q, ^(int tok) {
			uint64_t state = 0;
			notify_get_state(tok, &state);
			NALog("notify %s (state %llu)", name, state);
		});
	}
}

#pragma mark - Setup

void NAInstallLogCapture(void) {
	const char *proc = getprogname();
	mkdir(NA_LOG_DIR, 0777);
	chmod(NA_LOG_DIR, 0777);
	snprintf(sPath, sizeof(sPath), NA_LOG_DIR "/%s.log", proc);
	snprintf(sOldPath, sizeof(sOldPath), NA_LOG_DIR "/%s.1.log", proc);
	OpenLog();
	NALog("==== NativeAOD " NATIVEAOD_VERSION " debug log, %s pid %d ====", proc, getpid());
	BOOL springboard = !strcmp(proc, "SpringBoard"), backboardd = !strcmp(proc, "backboardd");
	if (!springboard && !backboardd) return; // Settings: just the tweak's own lines
	_dyld_register_func_for_add_image(AddImage); // also runs for every image already loaded
	Hook("_os_log_impl", (void *)hook_impl, (void **)&orig_impl);
	Hook("_os_log_debug_impl", (void *)hook_debug, (void **)&orig_debug);
	Hook("_os_log_error_impl", (void *)hook_error, (void **)&orig_error);
	Hook("_os_log_fault_impl", (void *)hook_fault, (void **)&orig_fault);
	Hook("os_log_type_enabled", (void *)hook_enabled, (void **)&orig_enabled);
	StartWatchdog();
	if (springboard) WatchLockState();
}
