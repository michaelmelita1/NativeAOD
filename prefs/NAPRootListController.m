// Settings > NativeAOD (debug builds only).
//   Export logs: joins every log in /var/mobile/Media/NativeAOD-logs (plus a short device summary) into one text
//                file and opens the share sheet (AirDrop, Files, Mail, Messages...).
//   Clear logs:  empties the logs (truncates the live ones, the tweak keeps writing to them).
#import <UIKit/UIKit.h>
#import <sys/sysctl.h>
#import <sys/stat.h>
#import <unistd.h>

#ifndef NATIVEAOD_VERSION
#define NATIVEAOD_VERSION "?"
#endif

static NSString *const kLogDir = @"/var/mobile/Media/NativeAOD-logs";

@interface PSSpecifier : NSObject
- (id)propertyForKey:(NSString *)key;
- (void)setProperty:(id)value forKey:(NSString *)key;
@end

@interface PSListController : UIViewController {
	NSArray *_specifiers;
}
- (NSArray *)loadSpecifiersFromPlistName:(NSString *)name target:(id)target;
- (void)reloadSpecifiers;
@end

@interface NAPRootListController : PSListController
@end

// Oldest first: SpringBoard.1.log before SpringBoard.log.
static NSArray<NSString *> *LogFiles(void) {
	NSArray *names = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:kLogDir error:nil] ?: @[];
	NSMutableArray *logs = [NSMutableArray array];
	for (NSString *n in names) if ([n hasSuffix:@".log"]) [logs addObject:n];
	[logs sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
		NSString *pa = [a componentsSeparatedByString:@"."].firstObject, *pb = [b componentsSeparatedByString:@"."].firstObject;
		NSComparisonResult r = [pa compare:pb];
		if (r != NSOrderedSame) return r;
		return [a hasSuffix:@".1.log"] ? NSOrderedAscending : [b hasSuffix:@".1.log"] ? NSOrderedDescending : NSOrderedSame;
	}];
	return logs;
}

static unsigned long long LogBytes(void) {
	unsigned long long total = 0;
	for (NSString *n in LogFiles()) {
		struct stat st;
		if (stat([kLogDir stringByAppendingPathComponent:n].fileSystemRepresentation, &st) == 0) total += st.st_size;
	}
	return total;
}

static NSString *Machine(void) {
	char buf[64] = {0}; size_t n = sizeof(buf) - 1;
	sysctlbyname("hw.machine", buf, &n, NULL, 0);
	return @(buf);
}

@implementation NAPRootListController

- (NSArray *)specifiers {
	if (!_specifiers) {
		_specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
		for (PSSpecifier *s in _specifiers) {
			if (![[s propertyForKey:@"id"] isEqual:@"logs"]) continue;
			NSString *size = [NSByteCountFormatter stringFromByteCount:(long long)LogBytes() countStyle:NSByteCountFormatterCountStyleFile];
			[s setProperty:[NSString stringWithFormat:
				@"NativeAOD %s debug build. SpringBoard and backboardd write to %@ (now %@). "
				@"If the phone hangs, note the time, wait until it responds again, then come here and Export logs.",
				NATIVEAOD_VERSION, kLogDir, size] forKey:@"footerText"];
		}
	}
	return _specifiers;
}

- (void)viewWillAppear:(BOOL)animated {
	[super viewWillAppear:animated];
	[self reloadSpecifiers]; // refresh the size in the footer
}

- (void)alert:(NSString *)title message:(NSString *)message {
	UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
	[a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
	[self presentViewController:a animated:YES completion:nil];
}

- (void)exportLogs:(PSSpecifier *)spec {
	NSArray *logs = LogFiles();
	if (!logs.count) { [self alert:@"No logs yet" message:[NSString stringWithFormat:@"Nothing in %@. Do a userspace reboot after installing so SpringBoard and backboardd load the debug build.", kLogDir]]; return; }

	NSDateFormatter *df = [NSDateFormatter new];
	df.dateFormat = @"yyyy-MM-dd_HH-mm-ss";
	NSString *stamp = [df stringFromDate:[NSDate date]];
	NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:@"NativeAOD-export"];
	[[NSFileManager defaultManager] removeItemAtPath:dir error:nil];
	[[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
	NSString *out = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"NativeAOD-logs_%@.txt", stamp]];
	[[NSFileManager defaultManager] createFileAtPath:out contents:nil attributes:nil];
	NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:out];
	if (!fh) { [self alert:@"Export failed" message:[NSString stringWithFormat:@"Couldn't create %@", out]]; return; }

	NSProcessInfo *pi = [NSProcessInfo processInfo];
	NSString *head = [NSString stringWithFormat:@"NativeAOD %s debug log export\nExported: %@\nPhone: %@\niOS: %@\nUptime: %.0f s\nFiles: %@\n",
		NATIVEAOD_VERSION, [NSDate date], Machine(), pi.operatingSystemVersionString, pi.systemUptime, [logs componentsJoinedByString:@", "]];
	[fh writeData:[head dataUsingEncoding:NSUTF8StringEncoding]];
	for (NSString *n in logs) {
		[fh writeData:[[NSString stringWithFormat:@"\n\n==================== %@ ====================\n", n] dataUsingEncoding:NSUTF8StringEncoding]];
		NSData *d = [NSData dataWithContentsOfFile:[kLogDir stringByAppendingPathComponent:n] options:NSDataReadingMappedIfSafe error:nil];
		if (d) [fh writeData:d];
		else [fh writeData:[@"(couldn't read this file)\n" dataUsingEncoding:NSUTF8StringEncoding]];
	}
	[fh closeFile];

	UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[ [NSURL fileURLWithPath:out] ] applicationActivities:nil];
	UIPopoverPresentationController *pop = share.popoverPresentationController; // iPad
	if (pop) { pop.sourceView = self.view; pop.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1); }
	[self presentViewController:share animated:YES completion:nil];
}

- (void)clearLogs:(PSSpecifier *)spec {
	UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Clear logs?" message:@"Empties all NativeAOD debug logs." preferredStyle:UIAlertControllerStyleAlert];
	[a addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
	[a addAction:[UIAlertAction actionWithTitle:@"Clear" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *x) {
		for (NSString *n in LogFiles()) {
			NSString *p = [kLogDir stringByAppendingPathComponent:n];
			// The live logs are open in SpringBoard / backboardd: truncate them (deleting would lose everything after).
			if ([n hasSuffix:@".1.log"]) unlink(p.fileSystemRepresentation);
			else truncate(p.fileSystemRepresentation, 0);
		}
		[self reloadSpecifiers];
	}]];
	[self presentViewController:a animated:YES completion:nil];
}

@end
