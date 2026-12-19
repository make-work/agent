// Standalone lab helper. Only the two fixture windows are admitted to the stream.
#import <AppKit/AppKit.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <fcntl.h>
#import <libproc.h>
#import <mach/mach_time.h>
#import <sys/stat.h>

static uint64_t now(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
static uint64_t nanos(uint64_t ticks) {
    mach_timebase_info_data_t scale;
    mach_timebase_info(&scale);
    return (uint64_t)((__uint128_t)ticks * scale.numer / scale.denom);
}

// Run before starting AppKit or requesting any shareable content. No permission requests.
static BOOL admitted(void) {
    NSString *cell = NSProcessInfo.processInfo.environment[@"RPCE_RUN_SCALE_TESTS"];
    if (!cell || getenv("CI") || getenv("GITHUB_ACTIONS") || ![cell rangeOfString:
        @"\\Awindow57-(bare-reveal|preflight-(eager|fresh)|(floor|(eager|fresh)(-visited|-reveal)?)(-toolbar|-accessory|-both|-probes-off)?)\\z"
        options:NSRegularExpressionSearch].length) return NO;
    const char *path = "/private/etc/rpce-window-activation-lab";
    struct stat st;
    uuid_t machine;
    struct timespec timeout = {1, 0};
    if (!getuid() || getuid() != geteuid() || lstat(path, &st) || !S_ISREG(st.st_mode) ||
        st.st_uid || (st.st_mode & 022) || st.st_size > 64 || !access(path, W_OK) ||
        gethostuuid(machine, &timeout)) return NO;
    NSString *expected = [NSString stringWithFormat:@"%u %@\n", getuid(),
                          [[NSUUID alloc] initWithUUIDBytes:machine].UUIDString];
    if (![[NSData dataWithContentsOfFile:@"/private/etc/rpce-window-activation-lab"]
          isEqual:[expected dataUsingEncoding:NSUTF8StringEncoding]]) return NO;
    NSDictionary *session = CFBridgingRelease(CGSessionCopyCurrentDictionary());
    return [session[(__bridge NSString *)kCGSessionOnConsoleKey] boolValue] &&
        [session[(__bridge NSString *)kCGSessionLoginDoneKey] boolValue] &&
        [session[(__bridge NSString *)kCGSessionUserIDKey] unsignedIntValue] == getuid() &&
        ![session[@"CGSSessionScreenIsLocked"] boolValue] &&
        CGPreflightScreenCaptureAccess() && CGPreflightPostEventAccess();
}

static BOOL pump(uint64_t deadline, BOOL (^done)(void)) {
    while (!done()) {
        if (now() >= deadline) return NO;
        @autoreleasepool {
            NSEvent *event = [NSApp nextEventMatchingMask:NSEventMaskAny
                untilDate:[NSDate dateWithTimeIntervalSinceNow:0.002] inMode:NSDefaultRunLoopMode dequeue:YES];
            if (event) [NSApp sendEvent:event];
        }
    }
    return YES;
}

static BOOL until(BOOL (^done)(void)) { return pump(now() + 5000000000ULL, done); }

// Compare the actual composited marker and glyph separately. Ignore both possible
// insertion-point columns so a blinking caret cannot qualify as the new glyph.
@interface Capture : NSObject <SCStreamOutput, SCStreamDelegate>
@property SCStream *stream;
@property NSData *marker, *glyph, *pixels;
@property NSUInteger width, height, left, right, offsetX, offsetY;
@property CGWindowID targetWindow;
@property CGRect coverBounds;
@property uint64_t display, start, posted, exposed, visible, typed;
@property BOOL dock, coverOnly, covered, failed;
@end

@implementation Capture
- (NSUInteger)distance:(NSData *)a to:(NSData *)b from:(NSUInteger)x0 to:(NSUInteger)x1 {
    const uint8_t *p = a.bytes, *q = b.bytes;
    NSUInteger sum = 0;
    for (NSUInteger y = 0; y < _height; y++) {
        for (NSUInteger x = x0; x < x1; x++) {
            NSUInteger i = y * _width + x;
            sum += abs(p[i] - q[i]);
        }
    }
    return sum;
}

- (BOOL)matchesMarker {
    return !_covered && _pixels && _marker &&
        [self distance:_pixels to:_marker from:0 to:_left - 3] < (_left - 3) * _height * 3;
}

- (NSUInteger)glyphError:(NSData *)template {
    return [self distance:_pixels to:template from:_left + 3 to:_right - 3];
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error { _failed = YES; }

- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sample ofType:(SCStreamOutputType)type {
    NSArray *attachments = (__bridge NSArray *)CMSampleBufferGetSampleAttachmentsArray(sample, false);
    NSDictionary *info = attachments.firstObject;
    uint64_t time = nanos([info[SCStreamFrameInfoDisplayTime] unsignedLongLongValue]);
    if (![info[SCStreamFrameInfoStatus] isEqual:@(SCFrameStatusComplete)] || time <= _display) return;
    CVPixelBufferRef image = CMSampleBufferGetImageBuffer(sample);
    if (!image || CVPixelBufferGetWidth(image) < _offsetX + _width || CVPixelBufferGetHeight(image) < _offsetY + _height ||
        CVPixelBufferGetPixelFormatType(image) != kCVPixelFormatType_32BGRA ||
        CVPixelBufferLockBaseAddress(image, kCVPixelBufferLock_ReadOnly)) { _failed = YES; return; }
    // Only K and the occluder can contribute bounds. With the Dock control,
    // observe the entire filtered display even while K is outside the text crop.
    if (_dock) {
        id value = info[SCStreamFrameInfoBoundingRect];
        CGRect bounds = CGRectZero;
        if ([value isKindOfClass:NSDictionary.class]) CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)value, &bounds);
        else if ([value isKindOfClass:NSValue.class]) bounds = [value rectValue];
        _coverOnly = !CGRectIsEmpty(bounds) && CGRectContainsRect(_coverBounds, bounds);
        if (_start && time >= _start && !_exposed && !CGRectIsEmpty(bounds) && !_coverOnly) _exposed = time;
    }
    NSMutableData *frame = [NSMutableData dataWithLength:_width * _height];
    uint8_t *dst = frame.mutableBytes;
    NSUInteger magenta = 0;
    for (NSUInteger y = 0; y < _height; y++) {
        const uint8_t *p = (const uint8_t *)CVPixelBufferGetBaseAddress(image) +
            (_offsetY + y) * CVPixelBufferGetBytesPerRow(image) + _offsetX * 4;
        for (NSUInteger x = 0; x < _width; x++, p += 4) {
            magenta += p[0] > 200 && p[1] < 70 && p[2] > 200;
            *dst++ = (p[0] + p[1] * 2 + p[2]) / 4;
        }
    }
    CVPixelBufferUnlockBaseAddress(image, kCVPixelBufferLock_ReadOnly);
    _covered = magenta > _width * _height * 0.95;
    _display = time;
    _pixels = frame;
    if (!_start || time < _start || ![self matchesMarker]) return;
    NSUInteger separation = [self distance:_marker to:_glyph from:_left + 3 to:_right - 3];
    BOOL typed = [self glyphError:_glyph] * 10 < separation;
    if (!_visible && (typed || [self glyphError:_marker] * 10 < separation)) _visible = time;
    if (!_typed && _posted && time >= _posted && typed) _typed = time;
}

- (BOOL)startWindow:(NSInteger)window pid:(pid_t)pid cover:(NSWindow *)cover region:(CGRect)rect {
    __block BOOL ready = NO;
    [SCShareableContent getShareableContentExcludingDesktopWindows:YES onScreenWindowsOnly:NO
        completionHandler:^(SCShareableContent *content, NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                NSMutableArray *windows = [NSMutableArray array];
                for (SCWindow *w in content.windows) {
                    if ((w.windowID == window && w.owningApplication.processID == pid && w.onScreen && w.windowLayer == kCGNormalWindowLevel) ||
                        (w.windowID == cover.windowNumber && w.owningApplication.processID == getpid())) [windows addObject:w];
                }
                if (error || windows.count != 2 || content.displays.count != 1) { self.failed = YES; return; }
                self.targetWindow = (CGWindowID)window;
                SCDisplay *display = content.displays.firstObject;
                if (!CGRectContainsRect(display.frame, rect)) { self.failed = YES; return; }
                SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:display includingWindows:windows];
                SCStreamConfiguration *config = [SCStreamConfiguration new];
                if (self.dock) {
                    config.ignoreShadowsDisplay = YES;
                    config.width = display.frame.size.width * 2;
                    config.height = display.frame.size.height * 2;
                    self.offsetX = rect.origin.x * 2;
                    self.offsetY = rect.origin.y * 2;
                    self.coverBounds = CGRectInset(rect, -18, -18);
                } else {
                    config.sourceRect = rect;
                    config.width = self.width;
                    config.height = self.height;
                }
                config.showsCursor = NO;
                config.capturesAudio = NO;
                config.pixelFormat = kCVPixelFormatType_32BGRA;
                config.minimumFrameInterval = CMTimeMake(1, 120);
                self.stream = [[SCStream alloc] initWithFilter:filter configuration:config delegate:self];
                if (![self.stream addStreamOutput:self type:SCStreamOutputTypeScreen
                    sampleHandlerQueue:dispatch_get_main_queue() error:nil]) { self.failed = YES; return; }
                [self.stream startCaptureWithCompletionHandler:^(NSError *e) {
                    dispatch_async(dispatch_get_main_queue(), ^{ self.failed = e != nil; ready = YES; });
                }];
            });
        }];
    return until(^BOOL{ return self.failed || (ready && self.pixels && !self.covered); }) && !_failed;
}
@end

static NSDictionary *readCommand(void) {
    char line[1024];
    if (!fgets(line, sizeof(line), stdin) || !strchr(line, '\n')) return nil;
    NSData *data = [NSData dataWithBytes:line length:strlen(line)];
    id value = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [value isKindOfClass:NSDictionary.class] ? value : nil;
}

static void reply(NSString *nonce, NSString *phase, NSDictionary *values) {
    NSMutableDictionary *row = [values mutableCopy];
    row[@"nonce"] = nonce;
    row[@"phase"] = phase;
    NSData *json = [NSJSONSerialization dataWithJSONObject:row options:0 error:nil];
    fwrite(json.bytes, 1, json.length, stdout);
    putchar('\n');
    fflush(stdout);
}

static id observed(uint64_t time) { return time ? @(time) : NSNull.null; }

static BOOL front(pid_t pid) {
    return NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier == pid;
}

// WindowServer reports front to back. W1 can be active while K is still in the Dock.
// Never skip over a different frontmost normal window belonging to the test process.
static BOOL targetFront(pid_t pid, CGWindowID target) {
    if (!front(pid)) return NO;
    @autoreleasepool {
        NSArray *windows = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID));
        for (NSDictionary *w in windows) {
            if ([w[(__bridge NSString *)kCGWindowOwnerPID] intValue] == pid &&
                [w[(__bridge NSString *)kCGWindowLayer] isEqual:@(kCGNormalWindowLevel)]) {
                return [w[(__bridge NSString *)kCGWindowNumber] unsignedIntValue] == target;
            }
        }
    }
    return NO;
}

static BOOL trial(Capture *capture, NSRunningApplication *target, uint64_t token) {
    pid_t pid = target.processIdentifier;
    if (!token || !front(getpid()) || !capture.covered || target.terminated || pid != getppid() ||
        !CGPreflightPostEventAccess()) return NO;
    CGEventRef down = CGEventCreateKeyboardEvent(NULL, 46, true);
    CGEventRef up = CGEventCreateKeyboardEvent(NULL, 46, false);
    if (!down || !up) { if (down) CFRelease(down); if (up) CFRelease(up); return NO; }
    const UniChar glyph = 'm';
    CGEventKeyboardSetUnicodeString(down, 1, &glyph);
    CGEventSetIntegerValueField(down, kCGEventSourceUserData, token);
    CGEventSetFlags(down, 0);
    CGEventSetFlags(up, 0);
    [NSApp yieldActivationToApplication:target];
    capture.start = now();
    BOOL activated = [target activateWithOptions:0] && until(^BOOL{ return targetFront(pid, capture.targetWindow); });
    if (activated && pid == getppid() && !target.terminated && front(pid)) {
        capture.posted = now();
        CGEventPostToPid(pid, down);
        CGEventPostToPid(pid, up);
    }
    CFRelease(down);
    CFRelease(up);
    return capture.posted && until(^BOOL{ return capture.typed || capture.failed || !front(pid); }) &&
        !capture.failed && capture.visible && capture.typed && targetFront(pid, capture.targetWindow) &&
        (!capture.dock || (capture.exposed && capture.exposed <= capture.visible));
}

enum { bareTrials = 30 };

static int run(BOOL bare) {
    struct stat in, out;
    char parent[PROC_PIDPATHINFO_MAXSIZE], own[PROC_PIDPATHINFO_MAXSIZE];
    pid_t pid = getppid();
    BOOL expected = bare ? (proc_pidpath(pid, parent, sizeof(parent)) > 0 && proc_pidpath(getpid(), own, sizeof(own)) > 0 && !strcmp(parent, own))
                         : (proc_name(pid, parent, sizeof(parent)) > 0 && !strcmp(parent, "xctest"));
    if (pid <= 1 || !expected ||
        fstat(0, &in) || !S_ISFIFO(in.st_mode) || fstat(1, &out) || !S_ISFIFO(out.st_mode)) return 1;
    NSDictionary *init = readCommand();
    NSString *nonce = init[@"nonce"];
    uint64_t sent = [init[@"time"] unsignedLongLongValue];
    if (![init[@"phase"] isEqual:@"start"] || ![[NSUUID alloc] initWithUUIDString:nonce] ||
        [init[@"pid"] intValue] != pid || now() - sent > 5000000000ULL) return 1;
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    [NSApp finishLaunching];
    NSRunningApplication *target = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    NSRect roi = NSMakeRect([init[@"x"] intValue], [init[@"y"] intValue], [init[@"width"] intValue], [init[@"height"] intValue]);
    Capture *capture = [Capture new];
    capture.dock = [NSProcessInfo.processInfo.environment[@"RPCE_RUN_SCALE_TESTS"] containsString:@"-reveal"];
    capture.width = roi.size.width * 2;
    capture.height = roi.size.height * 2;
    capture.left = [init[@"left"] unsignedIntegerValue];
    capture.right = [init[@"right"] unsignedIntegerValue];
    if (!target || !front(pid) || NSScreen.screens.count != 1 || capture.width > 512 || capture.height > 160 ||
        capture.left < 20 || capture.right > capture.width || capture.right <= capture.left + 6) return 1;
    NSWindow *cover = [[NSWindow alloc] initWithContentRect:NSInsetRect(roi, -16, -16)
        styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    cover.backgroundColor = NSColor.magentaColor;
    cover.opaque = YES;
    cover.hasShadow = NO;
    [cover orderBack:nil];
    roi.origin.y = NSScreen.screens.firstObject.frame.size.height - NSMaxY(roi);
    if (![capture startWindow:[init[@"window"] integerValue] pid:pid cover:cover region:roi]) return 1;
    // A blank or uniform crop is not a reference image of the seeded composer text.
    const uint8_t *pixels = capture.pixels.bytes;
    int low = 255, high = 0;
    for (NSUInteger y = 0; y < capture.height; y++) {
        for (NSUInteger x = 0; x < capture.left - 3; x++) {
            int value = pixels[y * capture.width + x];
            low = MIN(low, value);
            high = MAX(high, value);
        }
    }
    if (high - low < 60) return 1;
    capture.marker = capture.pixels;
    reply(nonce, @"start", @{});
    for (int i = 0; i < (bare ? bareTrials : 10); i++) {
        for (NSString *phase in (i ? @[@"cover", @"go"] : @[@"glyph", @"cover", @"go"])) {
            if (capture.dock && [phase isEqual:@"go"] && !until(^BOOL{ return capture.coverOnly && capture.covered; })) return 1;
            NSDictionary *cmd = readCommand();
            uint64_t time = [cmd[@"time"] unsignedLongLongValue];
            if (![cmd[@"phase"] isEqual:phase] || ![cmd[@"nonce"] isEqual:nonce] || pid != getppid() ||
                now() - time > 5000000000ULL || capture.failed) return 1;
            if ([phase isEqual:@"glyph"]) {
                if (!until(^BOOL{ return capture.display >= time && capture.matchesMarker &&
                    [capture glyphError:capture.marker] > 1500; })) return 1;
                capture.glyph = capture.pixels;
            } else if ([phase isEqual:@"cover"]) {
                capture.start = capture.posted = capture.exposed = capture.visible = capture.typed = 0;
                if (!until(^BOOL{ return capture.display >= time && capture.matchesMarker &&
                    [capture glyphError:capture.marker] * 10 < [capture glyphError:capture.glyph]; })) return 1;
                [cover orderFront:nil];
                [NSApp activate];
                if (!until(^BOOL{ return front(getpid()) && capture.covered; })) return 1;
            } else {
                BOOL ok = trial(capture, target, [cmd[@"token"] unsignedLongLongValue]);
                reply(nonce, phase, @{@"start": observed(capture.start), @"posted": observed(capture.posted),
                    @"expose": observed(capture.exposed), @"visible": observed(capture.visible), @"glyph": observed(capture.typed), @"ok": @(ok)});
                if (!ok) return 1;
                continue;
            }
            reply(nonce, phase, @{});
        }
    }
    [capture.stream stopCaptureWithCompletionHandler:nil];
    [cover orderOut:nil];
    return 0;
}

// Bare control is the target, never a substitute for the external driver. The same
// executable runs as its child with the same pipe protocol and capture classifier.
static int bareTarget(void) {
    [NSApplication sharedApplication];
    if (![NSApp setActivationPolicy:NSApplicationActivationPolicyRegular]) return 1;
    [NSApp finishLaunching];
    NSWindow.allowsAutomaticWindowTabbing = NO;
    NSWindow *(^makeWindow)(void) = ^{
        NSWindow *w = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 1100, 760)
            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
            backing:NSBackingStoreBuffered defer:NO];
        w.releasedWhenClosed = NO;
        w.restorable = NO;
        w.tabbingMode = NSWindowTabbingModeDisallowed;
        [w center];
        [w makeKeyAndOrderFront:nil];
        return w;
    };
    NSWindow *w1 = makeWindow(), *k = makeWindow();
    NSTextView *field = [[NSTextView alloc] initWithFrame:NSMakeRect(320, 50, 700, 60)];
    field.richText = NO;
    field.editable = YES;
    field.font = [NSFont systemFontOfSize:14];
    field.string = @"WWWW m";
    [k.contentView addSubview:field];
    [NSApp activate];
    CGWindowID window = (CGWindowID)k.windowNumber;
    if (![k makeFirstResponder:field] || !until(^BOOL{ return k.keyWindow && targetFront(getpid(), window); })) return 1;
    NSRect (^caret)(NSUInteger) = ^(NSUInteger i) { return [field firstRectForCharacterRange:NSMakeRange(i, 0) actualRange:NULL]; };
    NSRect first = caret(0), left = caret(5), right = caret(6);
    NSRect crop = NSIntegralRect(NSInsetRect(CGRectUnion(first, right), -4, -4));
    if (!NSContainsRect(k.screen.visibleFrame, crop) || left.origin.x <= first.origin.x || right.origin.x <= left.origin.x) return 1;
    [field insertText:@"" replacementRange:NSMakeRange(5, 1)];

    NSTask *task = [NSTask new];
    NSPipe *input = [NSPipe pipe], *output = [NSPipe pipe];
    task.executableURL = NSBundle.mainBundle.executableURL;
    task.standardInput = input;
    task.standardOutput = output;
    int writer = input.fileHandleForWriting.fileDescriptor, reader = output.fileHandleForReading.fileDescriptor;
    if (fcntl(writer, F_SETNOSIGPIPE, 1) || fcntl(reader, F_SETFL, O_NONBLOCK) || ![task launchAndReturnError:nil]) return 1;
    NSString *nonce = NSUUID.UUID.UUIDString;
    NSDictionary *(^exchange)(NSString *, uint64_t, NSDictionary *) = ^NSDictionary *(NSString *phase, uint64_t time, NSDictionary *args) {
        NSMutableDictionary *msg = [args mutableCopy];
        [msg addEntriesFromDictionary:@{@"phase":phase, @"nonce":nonce, @"pid":@(getpid()), @"time":@(time)}];
        NSMutableData *line = [[NSJSONSerialization dataWithJSONObject:msg options:0 error:nil] mutableCopy];
        [line appendBytes:"\n" length:1];
        if (write(writer, line.bytes, line.length) != (ssize_t)line.length) return nil;
        [line setLength:0];
        if (!pump(now() + 12000000000ULL, ^BOOL{
            char buf[1024];
            ssize_t n = read(reader, buf, sizeof(buf));
            if (n <= 0) return n == 0 || (errno != EAGAIN && errno != EINTR);
            [line appendBytes:buf length:n];
            return buf[n-1] == '\n' || line.length >= sizeof(buf);
        })) return nil;
        NSDictionary *r = [NSJSONSerialization JSONObjectWithData:line options:0 error:nil];
        return [r[@"nonce"] isEqual:nonce] && [r[@"phase"] isEqual:phase] ? r : nil;
    };

    __block uint64_t token = 0, did = 0, waiting = 0, dispatch = 0, accepted = 0;
    __block BOOL invalid = NO;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    id will = [center addObserverForName:NSApplicationWillBecomeActiveNotification object:NSApp queue:nil usingBlock:^(__unused NSNotification *note) {
        if (token) { [k deminiaturize:nil]; [k makeKeyAndOrderFront:nil]; }
    }];
    id active = [center addObserverForName:NSApplicationDidBecomeActiveNotification object:NSApp queue:nil usingBlock:^(__unused NSNotification *note) {
        if (token) { invalid |= did != 0; did = now(); }
    }];
    CFRunLoopObserverRef observer = CFRunLoopObserverCreateWithHandler(NULL, kCFRunLoopBeforeWaiting, true, LONG_MAX,
        ^(__unused CFRunLoopObserverRef o, __unused CFRunLoopActivity activity) { if (token && did && !waiting) waiting = now(); });
    CFRunLoopAddObserver(CFRunLoopGetMain(), observer, kCFRunLoopCommonModes);
    id monitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent *(NSEvent *event) {
        if (token) {
            invalid |= dispatch || event.window != k || !k.keyWindow || k.firstResponder != field || !event.CGEvent ||
                CGEventGetIntegerValueField(event.CGEvent, kCGEventSourceUserData) != (int64_t)token;
            dispatch = now();
        }
        return event;
    }];
    id change = [center addObserverForName:NSTextDidChangeNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        if (token) {
            invalid |= accepted || !dispatch || note.object != field || ![field.string isEqual:@"WWWW m"];
            accepted = now();
        }
    }];
    @try {
        if (!monitor || !exchange(@"start", now(), @{@"window":@(window), @"x":@(crop.origin.x), @"y":@(crop.origin.y),
            @"width":@(crop.size.width), @"height":@(crop.size.height), @"left":@((left.origin.x-crop.origin.x)*2),
            @"right":@((right.origin.x-crop.origin.x)*2)})) return 1;
        uint64_t calibration = now();
        [field insertText:@"m" replacementRange:NSMakeRange(5, 0)];
        if (!exchange(@"glyph", calibration, @{})) return 1;
        mach_timebase_info_data_t scale;
        mach_timebase_info(&scale);
        for (int i = 0; i < bareTrials; i++) {
            uint64_t reset = now();
            [field insertText:@"" replacementRange:NSMakeRange(5, 1)];
            [NSApp yieldActivationToApplication:[NSRunningApplication runningApplicationWithProcessIdentifier:task.processIdentifier]];
            if (![field.string isEqual:@"WWWW "] || !exchange(@"cover", reset, @{}) || !until(^BOOL{ return !NSApp.active; })) return 1;
            [k miniaturize:nil];
            if (!until(^BOOL{ return k.miniaturized && !k.visible && w1.visible; })) return 1;
            did = waiting = dispatch = accepted = 0;
            token = arc4random_uniform(INT_MAX) + 1;
            uint64_t start = now(), absolute = mach_absolute_time(), continuous = mach_continuous_time();
            NSDictionary *r = exchange(@"go", start, @{@"token":@(token)});
            NSArray *clock = @[@(scale.numer), @(scale.denom), @(start), @(absolute), @(continuous), @(now()), @(mach_absolute_time()), @(mach_continuous_time())];
            token = 0;
            if (!r) return 1;
            invalid |= ![r[@"ok"] boolValue] || !did || !waiting || !dispatch || !accepted || !k.keyWindow ||
                k.firstResponder != field || ![field.string isEqual:@"WWWW m"] || !w1.visible || w1.miniaturized;
            NSDictionary *row = @{@"pid":@(getpid()), @"trial":@(i), @"clock":clock, @"failure":@(invalid ? 8 : 0), @"layouts":NSNull.null,
                @"t0":r[@"start"], @"tk":r[@"posted"], @"td":observed(did), @"tw":observed(waiting), @"dispatch":observed(dispatch),
                @"accepted":observed(accepted), @"expose":r[@"expose"], @"visible":r[@"visible"], @"glyph":r[@"glyph"]};
            NSData *data = [NSJSONSerialization dataWithJSONObject:row options:0 error:nil];
            printf("RPCE_WINDOW57 %.*s\n", (int)data.length, (const char *)data.bytes);
            if (invalid) return 1;
        }
        return until(^BOOL{ return !task.running; }) && task.terminationStatus == 0 ? 0 : 1;
    } @finally {
        [NSEvent removeMonitor:monitor];
        for (id item in @[will, active, change]) [center removeObserver:item];
        CFRunLoopObserverInvalidate(observer);
        CFRelease(observer);
        [input.fileHandleForWriting closeFile];
        if (task.running) {
            [task terminate];
            until(^BOOL{ return !task.running; });
        }
        [k close];
        [w1 close];
    }
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (!admitted()) return 78;
        NSString *cell = NSProcessInfo.processInfo.environment[@"RPCE_RUN_SCALE_TESTS"];
        if (argc == 2 && !strcmp(argv[1], "--preflight")) return 0;
        if (argc == 2 && !strcmp(argv[1], "--dock") && [cell containsString:@"-reveal"]) {
            NSArray<NSRunningApplication *> *dock = [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.dock"];
            NSDate *start = dock.firstObject.launchDate;
            if (dock.count != 1 || !start || NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion) return 78;
            printf("%llu\n", (uint64_t)(start.timeIntervalSince1970 * 1000));
            return 0;
        }
        BOOL bare = [cell isEqual:@"window57-bare-reveal"];
        if (bare && argc == 2 && !strcmp(argv[1], "--bare")) return bareTarget();
        if ([cell hasPrefix:@"window57-preflight-"]) return 78;
        return argc == 1 ? run(bare) : 1;
    }
}
