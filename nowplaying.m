// nowplaying — pauses/resumes any app that macOS lists as a media player,
// which includes browser tabs (YouTube etc.) that AppleScript can't reach.
//
// macOS 15.4+ only answers MediaRemote for Apple-signed processes, so this is
// built as a dylib and loaded into /usr/bin/perl (see `perlLoader` in
// main.swift). The technique is from github.com/ungive/mediaremote-adapter.
// It is a private framework: if a macOS update closes this off, the daemon
// logs a warning and keeps working for Spotify and Apple Music.
//
// Apps are looked up individually rather than through the single system-wide
// "Now Playing" slot: a paused Spotify can hold that slot while a browser is
// the one actually playing.
//
// Protocol, one line each way on stdin/stdout:
//   playing       -> "[<pid> ...]"   every app that is playing right now
//   pause <pid>   -> "ok" | "fail"
//   play <pid>    -> "ok" | "fail"
// Always explicit pause/play, never a toggle.

#import <Foundation/Foundation.h>
#include <dlfcn.h>

// Private MediaRemote classes, declared only as far as they are used.
@interface MRPlayerPath : NSObject
- (instancetype)initWithOrigin:(id)origin client:(id)client player:(id)player;
@end
@interface MRNowPlayingRequest : NSObject
- (instancetype)initWithPlayerPath:(MRPlayerPath *)path;
- (void)requestIsPlayingOnQueue:(dispatch_queue_t)q completion:(void (^)(BOOL, NSError *))done;
@end

static void (*getClients)(dispatch_queue_t, void (^)(NSArray *));
static int (*getPID)(id);
static NSString *(*getBundleID)(id);
static void (*getSlotPID)(dispatch_queue_t, void (^)(int));
static BOOL (*sendCommand)(int, NSDictionary *);
static void (*setOverride)(NSString *);
static void (*enableOverride)(BOOL);
static Class pathClass, requestClass;
static dispatch_queue_t queue;

static NSArray *clients(void) {
    __block NSArray *result = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    getClients(queue, ^(NSArray *c) { result = c; dispatch_semaphore_signal(done); });
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);  // the daemon times out
    return result;
}

static MRNowPlayingRequest *request(id client) {
    return [[requestClass alloc] initWithPlayerPath:
        [[pathClass alloc] initWithOrigin:nil client:client player:nil]];
}

static NSString *playing(void) {
    NSMutableArray *pids = [NSMutableArray array];  // only touched on `queue`
    dispatch_group_t g = dispatch_group_create();
    for (id c in clients()) {
        int pid = getPID(c);
        if (pid <= 0) continue;
        MRNowPlayingRequest *r = request(c);
        dispatch_group_enter(g);
        [r requestIsPlayingOnQueue:queue completion:^(BOOL yes, NSError *e) {
            if (yes && !e) [pids addObject:@(pid).stringValue];
            (void)r;  // keep the request alive until it answers
            dispatch_group_leave(g);
        }];
    }
    dispatch_group_wait(g, DISPATCH_TIME_FOREVER);
    return [pids componentsJoinedByString:@" "];
}

static int slotPID(void) {
    __block int pid = 0;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    getSlotPID(queue, ^(int p) { pid = p; dispatch_semaphore_signal(done); });
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    return pid;
}

static void clearOverride(void) {
    setOverride(nil);
    enableOverride(NO);
}

// Commands always go to the app in the "Now Playing" slot, even through the
// calls that take a target (tested on macOS 26.6), so put the app there
// first. Never send without confirming it: the command would reach another
// app and could start music the user had stopped.
//
// The command is delivered after sendCommand returns, and goes to whoever has
// the slot by then. So the override stays until the app has reacted, in the
// background to keep the reply fast; `settling` makes the next command wait.
static dispatch_group_t settling;

static BOOL isPlaying(int pid) {
    return [[playing() componentsSeparatedByString:@" "] containsObject:@(pid).stringValue];
}

static BOOL send(int pid, int command) {
    dispatch_group_wait(settling, DISPATCH_TIME_FOREVER);
    if (slotPID() == pid) return sendCommand(command, nil);
    NSString *bundleID = nil;
    for (id c in clients()) if (getPID(c) == pid) bundleID = getBundleID(c);
    if (!bundleID) return NO;
    enableOverride(YES);
    setOverride(bundleID);
    BOOL ok = NO;
    for (int i = 0; i < 100 && !ok; i++) {  // up to 200 ms, normally under 10
        if (slotPID() == pid) ok = YES; else usleep(2000);
    }
    if (ok) ok = sendCommand(command, nil);
    if (!ok) {
        clearOverride();
        return NO;
    }
    dispatch_group_async(settling, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL want = command == 0;  // 0 is play, 1 is pause
        for (int i = 0; i < 50 && isPlaying(pid) != want; i++) usleep(10000);
        clearOverride();
    });
    return YES;
}

__attribute__((visibility("default"))) void nowplaying_main(void) {
    void *h = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_NOW);
    if (!h) return;
    getClients = dlsym(h, "MRMediaRemoteGetNowPlayingClients");
    getPID = dlsym(h, "MRNowPlayingClientGetProcessIdentifier");
    getBundleID = dlsym(h, "MRNowPlayingClientGetBundleIdentifier");
    getSlotPID = dlsym(h, "MRMediaRemoteGetNowPlayingApplicationPID");
    sendCommand = dlsym(h, "MRMediaRemoteSendCommand");
    setOverride = dlsym(h, "MRMediaRemoteSetOverriddenNowPlayingApplication");
    enableOverride = dlsym(h, "MRMediaRemoteSetNowPlayingApplicationOverrideEnabled");
    pathClass = NSClassFromString(@"MRPlayerPath");
    requestClass = NSClassFromString(@"MRNowPlayingRequest");
    if (!getClients || !getPID || !getBundleID || !getSlotPID || !sendCommand || !setOverride || !enableOverride ||
        ![pathClass instancesRespondToSelector:@selector(initWithOrigin:client:player:)] ||
        ![requestClass instancesRespondToSelector:@selector(initWithPlayerPath:)] ||
        ![requestClass instancesRespondToSelector:@selector(requestIsPlayingOnQueue:completion:)]) return;
    queue = dispatch_queue_create("nowplaying", DISPATCH_QUEUE_SERIAL);
    settling = dispatch_group_create();

    clearOverride();  // in case a previous helper was killed mid-send

    char line[32];
    int pid;
    // EOF means the daemon is gone: return, and perl exits.
    while (fgets(line, sizeof line, stdin)) @autoreleasepool {
        if (!strcmp(line, "playing\n")) puts(playing().UTF8String);
        else if (sscanf(line, "pause %d", &pid) == 1) puts(send(pid, 1) ? "ok" : "fail");
        else if (sscanf(line, "play %d", &pid) == 1) puts(send(pid, 0) ? "ok" : "fail");
        else puts("fail");
        fflush(stdout);
    }
    dispatch_group_wait(settling, DISPATCH_TIME_FOREVER);
}
