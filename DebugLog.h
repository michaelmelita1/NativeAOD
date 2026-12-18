// Debug logging (./build.sh debug). In release builds everything here compiles to nothing.
#pragma once

#ifdef NATIVEAOD_LOG
#ifdef __cplusplus
extern "C" {
#endif
// Folder the debug build writes to (0777 so SpringBoard, backboardd and Settings can all write and read it).
#define NA_LOG_DIR "/var/mobile/Media/NativeAOD-logs"
// One line in /var/mobile/Media/NativeAOD-logs/<process>.log, with a millisecond timestamp and the thread.
void NALog(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
// Opens the log, copies the backlight / brightness / lock-screen os_log messages into it and, in SpringBoard and
// backboardd, starts the main-thread hang watchdog. Call once, from the main thread, in %ctor.
void NAInstallLogCapture(void);
// Milliseconds since boot (for timing calls in the hooks).
double NANowMs(void);
#ifdef __cplusplus
}
#endif
#else
#define NALog(...) do {} while (0)
#define NAInstallLogCapture() do {} while (0)
#define NANowMs() 0.0
#endif
