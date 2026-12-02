#import <Foundation/Foundation.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreMediaIO/CoreMediaIO.h>
#import <AppKit/AppKit.h>
#import <libproc.h>
#include <Block.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/stat.h>
#include <unistd.h>
#include <fcntl.h>
#include <vector>
#include <string>
#include <set>

#define SOCKET_PATH "/tmp/sekaipop_privacy.socket"

@interface PrivacyBridge : NSObject
@property (nonatomic, assign) BOOL micLive;
@property (nonatomic, assign) BOOL cameraLive;
@property (nonatomic, assign) BOOL screenLive;
@property (nonatomic, strong) NSMutableArray<NSString *> *micApps;
@property (nonatomic, strong) NSMutableArray<NSString *> *cameraApps;
@property (nonatomic, strong) NSMutableArray<NSString *> *screenApps;
@property (nonatomic, strong) NSMutableArray<NSString *> *audioApps;
@end

@implementation PrivacyBridge {
    int _listenFd;
    std::vector<int> _clients;
    std::vector<CMIODeviceID> _monitoredCameraDevices;
    void *_systemCameraDevicesListener;
    void *_cameraDeviceListener;
    dispatch_source_t _listenSource;
    dispatch_source_t _timerSource;
    NSString *_lastJson;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _micApps = [NSMutableArray array];
        _cameraApps = [NSMutableArray array];
        _screenApps = [NSMutableArray array];
        _audioApps = [NSMutableArray array];
        _lastJson = @"";

        [self setupSocket];
        [self startCameraMonitoring];
        [self startMicMonitoring];
        [self startScreenMonitoring];
    }
    return self;
}

- (void)setupSocket {
    unlink(SOCKET_PATH);
    _listenFd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (_listenFd < 0) return;

    int flags = fcntl(_listenFd, F_GETFL, 0);
    fcntl(_listenFd, F_SETFL, flags | O_NONBLOCK);

    struct sockaddr_un un;
    un.sun_family = AF_UNIX;
    strncpy(un.sun_path, SOCKET_PATH, sizeof(un.sun_path) - 1);
    un.sun_len = (uint8_t)(2 + strlen(SOCKET_PATH) + 1);

    if (bind(_listenFd, (struct sockaddr *)&un, sizeof(un)) != 0) {
        perror("bind");
        close(_listenFd);
        _listenFd = -1;
        return;
    }

    chmod(SOCKET_PATH, 0666);
    if (listen(_listenFd, 16) != 0) {
        perror("listen");
        close(_listenFd);
        _listenFd = -1;
        return;
    }

    _listenSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, _listenFd, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(_listenSource, ^{
        [self acceptClient];
    });
    dispatch_resume(_listenSource);
}

- (void)acceptClient {
    int client = accept(_listenFd, NULL, NULL);
    if (client < 0) return;

    int flags = fcntl(client, F_GETFL, 0);
    fcntl(client, F_SETFL, flags | O_NONBLOCK);

    _clients.push_back(client);

    // Send current state immediately to the new client
    NSString *json = [self currentJson];
    const char *utf8 = [json UTF8String];
    write(client, utf8, strlen(utf8));
}

- (NSString *)currentJson {
    NSMutableDictionary *dict = [NSMutableDictionary dictionary];
    dict[@"mic"] = self.micApps;
    dict[@"camera"] = self.cameraApps;
    dict[@"screen"] = self.screenApps;
    dict[@"audio"] = self.audioApps;

    NSData *data = [NSJSONSerialization dataWithJSONObject:dict options:0 error:nil];
    if (!data) return @"{}\n";
    NSMutableString *s = [[NSMutableString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    [s appendString:@"\n"];
    return s;
}

- (void)broadcastState {
    NSString *json = [self currentJson];
    if ([json isEqualToString:_lastJson]) return;
    _lastJson = json;

    const char *utf8 = [json UTF8String];
    size_t len = strlen(utf8);

    for (auto it = _clients.begin(); it != _clients.end();) {
        ssize_t w = write(*it, utf8, len);
        if (w < 0 && (errno == EPIPE || errno == ECONNRESET)) {
            close(*it);
            it = _clients.erase(it);
        } else {
            ++it;
        }
    }
}

// ===== CAMERA MONITORING =====
static bool isCameraInputDevice(CMIODeviceID dev) {
    CMIOObjectPropertyAddress streamAddr = {
        .mSelector = kCMIODevicePropertyStreams,
        .mScope = kCMIODevicePropertyScopeInput,
        .mElement = kCMIOObjectPropertyElementMain
    };
    UInt32 streamSize = 0;
    return CMIOObjectGetPropertyDataSize(dev, &streamAddr, 0, NULL, &streamSize) == noErr && streamSize > 0;
}

static std::vector<CMIODeviceID> getCameraDevices() {
    CMIOObjectPropertyAddress devsAddr = {
        .mSelector = kCMIOHardwarePropertyDevices,
        .mScope = kCMIOObjectPropertyScopeGlobal,
        .mElement = kCMIOObjectPropertyElementMain
    };
    UInt32 size = 0;
    if (CMIOObjectGetPropertyDataSize(kCMIOObjectSystemObject, &devsAddr, 0, NULL, &size) != noErr || size == 0) {
        return {};
    }
    std::vector<CMIODeviceID> allDevs(size / sizeof(CMIODeviceID));
    UInt32 used = 0;
    if (CMIOObjectGetPropertyData(kCMIOObjectSystemObject, &devsAddr, 0, NULL, size, &used, allDevs.data()) != noErr) {
        return {};
    }
    allDevs.resize(used / sizeof(CMIODeviceID));
    return allDevs;
}

- (void)removeCameraDeviceListeners {
    if (_cameraDeviceListener == nullptr) {
        _monitoredCameraDevices.clear();
        return;
    }
    auto block = (CMIOObjectPropertyListenerBlock)_cameraDeviceListener;
    CMIOObjectPropertyAddress classAddr = {
        .mSelector = kCMIOObjectPropertyClass,
        .mScope = kCMIOObjectPropertyScopeGlobal,
        .mElement = kCMIOObjectPropertyElementMain
    };
    CMIOObjectPropertyAddress runAddr = {
        .mSelector = kCMIODevicePropertyDeviceIsRunningSomewhere,
        .mScope = kCMIOObjectPropertyScopeGlobal,
        .mElement = kCMIOObjectPropertyElementMain
    };
    dispatch_queue_t queue = dispatch_get_main_queue();
    for (CMIODeviceID dev : _monitoredCameraDevices) {
        if (CMIOObjectHasProperty(dev, &classAddr)) {
            CMIOObjectRemovePropertyListenerBlock(dev, &runAddr, queue, block);
        }
    }
    _monitoredCameraDevices.clear();
}

- (void)syncCameraDeviceListeners {
    [self removeCameraDeviceListeners];
    if (_cameraDeviceListener == nullptr) return;

    CMIOObjectPropertyAddress runAddr = {
        .mSelector = kCMIODevicePropertyDeviceIsRunningSomewhere,
        .mScope = kCMIOObjectPropertyScopeGlobal,
        .mElement = kCMIOObjectPropertyElementMain
    };
    auto block = (CMIOObjectPropertyListenerBlock)_cameraDeviceListener;
    dispatch_queue_t queue = dispatch_get_main_queue();

    for (CMIODeviceID dev : getCameraDevices()) {
        if (!isCameraInputDevice(dev)) continue;
        if (CMIOObjectAddPropertyListenerBlock(dev, &runAddr, queue, block) == noErr) {
            _monitoredCameraDevices.push_back(dev);
        }
    }
}

- (void)startCameraMonitoring {
    PrivacyBridge *bridge = self;
    dispatch_queue_t queue = dispatch_get_main_queue();

    auto camDevBlock = ^(UInt32, const CMIOObjectPropertyAddress *) {
        [bridge updateCameraState];
    };
    _cameraDeviceListener = Block_copy(camDevBlock);

    auto camSysBlock = ^(UInt32, const CMIOObjectPropertyAddress *) {
        [bridge syncCameraDeviceListeners];
        [bridge updateCameraState];
    };
    _systemCameraDevicesListener = Block_copy(camSysBlock);

    CMIOObjectPropertyAddress devsAddr = {
        .mSelector = kCMIOHardwarePropertyDevices,
        .mScope = kCMIOObjectPropertyScopeGlobal,
        .mElement = kCMIOObjectPropertyElementMain
    };
    CMIOObjectAddPropertyListenerBlock(
        kCMIOObjectSystemObject,
        &devsAddr,
        queue,
        (CMIOObjectPropertyListenerBlock)_systemCameraDevicesListener
    );
    [self syncCameraDeviceListeners];
    [self updateCameraState];
}

- (void)updateCameraState {
    BOOL anyActive = NO;
    CMIOObjectPropertyAddress runAddr = {
        .mSelector = kCMIODevicePropertyDeviceIsRunningSomewhere,
        .mScope = kCMIOObjectPropertyScopeGlobal,
        .mElement = kCMIOObjectPropertyElementMain
    };
    for (CMIODeviceID dev : getCameraDevices()) {
        if (!isCameraInputDevice(dev)) continue;
        UInt32 isRunning = 0;
        UInt32 used = 0;
        if (CMIOObjectGetPropertyData(dev, &runAddr, 0, NULL, sizeof(isRunning), &used, &isRunning) == noErr && isRunning != 0) {
            anyActive = YES;
            break;
        }
    }

    self.cameraLive = anyActive;
    [self.cameraApps removeAllObjects];
    if (anyActive) {
        // Query active frontmost video app or known camera apps
        NSString *activeApp = [self findActiveAppForCamera];
        [self.cameraApps addObject:activeApp ?: @"Camera"];
    }
    [self broadcastState];
}

// ===== MICROPHONE MONITORING =====
static OSStatus audioInputListener(AudioObjectID inObjectID, UInt32 inNumberAddresses,
                                  const AudioObjectPropertyAddress inAddresses[], void *inClientData) {
    PrivacyBridge *bridge = (__bridge PrivacyBridge *)inClientData;
    dispatch_async(dispatch_get_main_queue(), ^{
        [bridge updateMicState:inObjectID];
    });
    return noErr;
}

- (void)startMicMonitoring {
    AudioObjectPropertyAddress addr = {
        .mSelector = kAudioHardwarePropertyDefaultInputDevice,
        .mScope = kAudioObjectPropertyScopeGlobal,
        .mElement = kAudioObjectPropertyElementMain
    };
    AudioDeviceID dev = 0;
    UInt32 size = sizeof(dev);
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &size, &dev) == noErr && dev != 0) {
        AudioObjectPropertyAddress runAddr = {
            .mSelector = kAudioDevicePropertyDeviceIsRunningSomewhere,
            .mScope = kAudioObjectPropertyScopeGlobal,
            .mElement = kAudioObjectPropertyElementMain
        };
        AudioObjectAddPropertyListener(dev, &runAddr, audioInputListener, (__bridge void *)self);
        [self updateMicState:dev];
    }
}

static bool isOwnTapDevice(AudioDeviceID dev) {
    CFStringRef uid = nullptr;
    UInt32 uidSize = sizeof(uid);
    AudioObjectPropertyAddress uidAddr = {
        .mSelector = kAudioDevicePropertyDeviceUID,
        .mScope = kAudioObjectPropertyScopeGlobal,
        .mElement = kAudioObjectPropertyElementMain
    };
    if (AudioObjectGetPropertyData(dev, &uidAddr, 0, NULL, &uidSize, &uid) != noErr || uid == nullptr) {
        return false;
    }
    bool own = CFStringHasPrefix(uid, CFSTR("org.quickshell."));
    CFRelease(uid);
    return own;
}

- (void)updateMicState:(AudioObjectID)dev {
    UInt32 isRunning = 0;
    UInt32 size = sizeof(isRunning);
    AudioObjectPropertyAddress runAddr = {
        .mSelector = kAudioDevicePropertyDeviceIsRunningSomewhere,
        .mScope = kAudioObjectPropertyScopeGlobal,
        .mElement = kAudioObjectPropertyElementMain
    };
    AudioObjectGetPropertyData(dev, &runAddr, 0, NULL, &size, &isRunning);

    self.micLive = (isRunning != 0);
    [self.micApps removeAllObjects];
    if (self.micLive) {
        NSArray<NSString *> *apps = [self findActiveAppsForMic];
        if (apps.count > 0) {
            [self.micApps addObjectsFromArray:apps];
        } else {
            [self.micApps addObject:@"Microphone"];
        }
    }
    [self broadcastState];
}

// ===== SCREEN RECORDING MONITORING =====
- (void)startScreenMonitoring {
    _timerSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(_timerSource, dispatch_time(DISPATCH_TIME_NOW, 0), 500 * NSEC_PER_MSEC, 100 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(_timerSource, ^{
        [self checkScreenAndAudioState];
    });
    dispatch_resume(_timerSource);
}

- (void)checkScreenAndAudioState {
    // Check if replayd or ScreenCapture processes are recording
    BOOL screenActive = NO;
    NSMutableArray *screenNames = [NSMutableArray array];

    for (NSRunningApplication *app in [[NSWorkspace sharedWorkspace] runningApplications]) {
        NSString *name = [app localizedName];
        NSString *bid = [app bundleIdentifier];
        if ([bid isEqualToString:@"com.apple.screencapture"] ||
            [bid isEqualToString:@"com.apple.QuickTimePlayerX"] ||
            [bid isEqualToString:@"com.obsproject.obs-studio"] ||
            [name containsString:@"Screen Recorder"] ||
            [bid containsString:@"screencast"]) {
            // Check if active
            screenActive = YES;
            if (name && ![screenNames containsObject:name]) [screenNames addObject:name];
        }
    }

    if (screenActive != self.screenLive || ![screenNames isEqualToArray:self.screenApps]) {
        self.screenLive = screenActive;
        self.screenApps = screenNames;
        [self broadcastState];
    }
}

// Helper: resolve active app
- (NSString *)findActiveAppForCamera {
    auto isKnownCameraApp = [](NSRunningApplication *app) {
        NSString *bid = [app bundleIdentifier];
        return [bid isEqualToString:@"com.apple.FaceTime"] ||
               [bid isEqualToString:@"com.apple.PhotoBooth"] ||
               [bid isEqualToString:@"us.zoom.xos"] ||
               [bid isEqualToString:@"com.microsoft.teams2"] ||
               [bid isEqualToString:@"com.google.Chrome"] ||
               [bid isEqualToString:@"org.mozilla.firefox"] ||
               [bid isEqualToString:@"com.obsproject.obs-studio"];
    };
    NSArray<NSRunningApplication *> *apps = [[NSWorkspace sharedWorkspace] runningApplications];
    for (NSRunningApplication *app in apps) {
        if ([app isActive] && isKnownCameraApp(app)) {
            return [app localizedName];
        }
    }
    for (NSRunningApplication *app in apps) {
        if (![app isHidden] && isKnownCameraApp(app)) {
            return [app localizedName];
        }
    }
    NSRunningApplication *front = [[NSWorkspace sharedWorkspace] frontmostApplication];
    return [front localizedName] ?: @"Camera";
}

- (NSArray<NSString *> *)findActiveAppsForMic {
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    AudioObjectPropertyAddress procsAddr = {
        .mSelector = kAudioHardwarePropertyProcessObjectList,
        .mScope = kAudioObjectPropertyScopeGlobal,
        .mElement = kAudioObjectPropertyElementMain
    };
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &procsAddr, 0, NULL, &size) != noErr || size == 0) {
        return names;
    }

    std::vector<AudioObjectID> procs(size / sizeof(AudioObjectID));
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &procsAddr, 0, NULL, &size, procs.data()) != noErr) {
        return names;
    }

    for (AudioObjectID procObj : procs) {
        UInt32 isRunningInput = 0;
        UInt32 runSize = sizeof(isRunningInput);
        AudioObjectPropertyAddress runAddr = {
            .mSelector = kAudioProcessPropertyIsRunningInput,
            .mScope = kAudioObjectPropertyScopeGlobal,
            .mElement = kAudioObjectPropertyElementMain
        };
        if (AudioObjectGetPropertyData(procObj, &runAddr, 0, NULL, &runSize, &isRunningInput) != noErr || isRunningInput == 0) {
            continue;
        }

        AudioObjectPropertyAddress devsAddr = {
            .mSelector = kAudioProcessPropertyDevices,
            .mScope = kAudioObjectPropertyScopeInput,
            .mElement = kAudioObjectPropertyElementMain
        };
        UInt32 devsSize = 0;
        if (AudioObjectGetPropertyDataSize(procObj, &devsAddr, 0, NULL, &devsSize) != noErr || devsSize == 0) {
            continue;
        }
        std::vector<AudioDeviceID> devs(devsSize / sizeof(AudioDeviceID));
        if (AudioObjectGetPropertyData(procObj, &devsAddr, 0, NULL, &devsSize, devs.data()) != noErr) {
            continue;
        }
        bool hasNonTapInputDevice = false;
        for (AudioDeviceID dev : devs) {
            if (!isOwnTapDevice(dev)) {
                hasNonTapInputDevice = true;
                break;
            }
        }
        if (!hasNonTapInputDevice) continue;

        pid_t p = 0;
        UInt32 pidSize = sizeof(p);
        AudioObjectPropertyAddress pidAddr = {
            .mSelector = kAudioProcessPropertyPID,
            .mScope = kAudioObjectPropertyScopeGlobal,
            .mElement = kAudioObjectPropertyElementMain
        };
        if (AudioObjectGetPropertyData(procObj, &pidAddr, 0, NULL, &pidSize, &p) != noErr || p <= 0 || p == getpid()) {
            continue;
        }

        char path[PROC_PIDPATHINFO_MAXSIZE] = {0};
        char name[256] = {0};
        proc_pidpath(p, path, sizeof(path));
        proc_name(p, name, sizeof(name));

        if (strstr(path, "quickshell") || strstr(path, "Quickshell")) continue;
        if (strstr(path, "ContinuityCaptureAgent")) continue;

        NSString *resolved = nil;
        if (strstr(path, "com.apple.WebKit.GPU")) {
            resolved = @"Safari";
        } else {
            NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:p];
            if (app && app.localizedName) {
                resolved = app.localizedName;
            } else if (name[0]) {
                resolved = [NSString stringWithUTF8String:name];
            }
        }
        if (resolved && ![names containsObject:resolved]) {
            [names addObject:resolved];
        }
    }
    return names;
}

- (void)dealloc {
    dispatch_queue_t queue = dispatch_get_main_queue();
    if (_systemCameraDevicesListener != nullptr) {
        CMIOObjectPropertyAddress devsAddr = {
            .mSelector = kCMIOHardwarePropertyDevices,
            .mScope = kCMIOObjectPropertyScopeGlobal,
            .mElement = kCMIOObjectPropertyElementMain
        };
        auto block = (CMIOObjectPropertyListenerBlock)_systemCameraDevicesListener;
        CMIOObjectRemovePropertyListenerBlock(kCMIOObjectSystemObject, &devsAddr, queue, block);
        Block_release(block);
        _systemCameraDevicesListener = nullptr;
    }
    [self removeCameraDeviceListeners];
    if (_cameraDeviceListener != nullptr) {
        Block_release((CMIOObjectPropertyListenerBlock)_cameraDeviceListener);
        _cameraDeviceListener = nullptr;
    }
    if (_listenFd >= 0) close(_listenFd);
    for (int fd : _clients) close(fd);
    unlink(SOCKET_PATH);
    [super dealloc];
}

@end

int main(int argc, const char * argv[]) {
    @autoreleasepool {
        signal(SIGPIPE, SIG_IGN);
        PrivacyBridge *bridge = [[PrivacyBridge alloc] init];
        NSLog(@"[sekaipop-privacy] Listening on %s", SOCKET_PATH);
        [[NSRunLoop currentRunLoop] run];
    }
    return 0;
}
