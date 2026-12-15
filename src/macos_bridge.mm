#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreFoundation/CoreFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

#include <csignal>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <dlfcn.h>
#include <notify.h>

// ---------------------------------------------------------------------------
// Private API Declarations (dynamically loaded via dlopen)
// ---------------------------------------------------------------------------

namespace {

using GetHiddenFn = bool (*)(CFStringRef);
using SetHiddenFn = bool (*)(CFStringRef, bool);

static CFStringRef const kUniversalAccessDomain = CFSTR("com.apple.universalaccess");
static CFStringRef const kDisplayInUseStateKey = CFSTR("DisplayInUseState");
static CFStringRef const kHiddenClientsKey = CFSTR("APIUsageLiveActivityHiddenClients");

static NSString *const kMenuBarClientCorePath =
    @"/System/Library/PrivateFrameworks/MenuBarClientCore.framework/MenuBarClientCore";
static NSString *const kConfigClassName = @"MBAssessmentModeConfiguration";
static NSString *const kAssertionClassName = @"MBAssessmentModeAssertion";

struct LibAccessibilityAPI {
    void *handle = nullptr;
    GetHiddenFn get_hidden = nullptr;
    SetHiddenFn set_hidden = nullptr;
};

static const LibAccessibilityAPI &lib_accessibility_api() {
    static LibAccessibilityAPI api;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        api.handle = dlopen("/usr/lib/libAccessibility.dylib", RTLD_LAZY);
        if (api.handle) {
            api.get_hidden = reinterpret_cast<GetHiddenFn>(
                dlsym(api.handle, "_AXAPIUsageLiveActivityHiddenForClient"));
            api.set_hidden = reinterpret_cast<SetHiddenFn>(
                dlsym(api.handle, "_AXAPIUsageSetLiveActivityHiddenForClient"));
        }
    });
    return api;
}

static NSString *normalize_identity_key(NSString *key) {
    if ([key hasPrefix:@"bundle:"]) {
        return [key substringFromIndex:7];
    }
    if ([key hasPrefix:@"path:"]) {
        return [key substringFromIndex:5];
    }
    return key;
}

static NSString *friendly_name_for_client(NSString *clientID) {
    if ([clientID hasPrefix:@"/"]) {
        return clientID.lastPathComponent ?: clientID;
    }
    NSURL *appURL =
        [[NSWorkspace sharedWorkspace] URLForApplicationWithBundleIdentifier:clientID];
    if (appURL) {
        NSString *name = appURL.URLByDeletingPathExtension.lastPathComponent;
        if (name.length > 0) {
            return name;
        }
    }
    return clientID;
}

static NSDictionary<NSString *, NSString *> *collect_detected_clients() {
    CFPreferencesAppSynchronize(kUniversalAccessDomain);
    NSMutableDictionary<NSString *, NSString *> *clientsByID = [NSMutableDictionary dictionary];

    // 1. Parse DisplayInUseState written by AXVisualSupportAgent.
    id rawState = CFBridgingRelease(CFPreferencesCopyValue(
        kDisplayInUseStateKey,
        kUniversalAccessDomain,
        kCFPreferencesCurrentUser,
        kCFPreferencesAnyHost));
    if ([rawState isKindOfClass:[NSData class]]) {
        id plist = [NSPropertyListSerialization propertyListWithData:(NSData *)rawState
                                                             options:NSPropertyListImmutable
                                                              format:nil
                                                               error:nil];
        if ([plist isKindOfClass:[NSDictionary class]]) {
            id entries = ((NSDictionary *)plist)[@"clients"];
            if ([entries isKindOfClass:[NSArray class]]) {
                for (id entry in (NSArray *)entries) {
                    if (![entry isKindOfClass:[NSDictionary class]]) continue;
                    id clientObj = ((NSDictionary *)entry)[@"client"];
                    if (![clientObj isKindOfClass:[NSDictionary class]]) continue;
                    NSDictionary *clientDict = (NSDictionary *)clientObj;
                    id identityObj = clientDict[@"identityKey"];
                    if (![identityObj isKindOfClass:[NSString class]]) continue;
                    NSString *clientID = normalize_identity_key((NSString *)identityObj);
                    if (clientID.length == 0) continue;
                    id nameObj = clientDict[@"displayName"];
                    NSString *displayName =
                        ([nameObj isKindOfClass:[NSString class]] && ((NSString *)nameObj).length > 0)
                            ? (NSString *)nameObj
                            : friendly_name_for_client(clientID);
                    clientsByID[clientID] = displayName;
                }
            }
        }
    }

    // 2. Include any already-hidden clients from APIUsageLiveActivityHiddenClients.
    id rawHidden = CFBridgingRelease(CFPreferencesCopyValue(
        kHiddenClientsKey,
        kUniversalAccessDomain,
        kCFPreferencesCurrentUser,
        kCFPreferencesAnyHost));
    if ([rawHidden isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)rawHidden) {
            if (![item isKindOfClass:[NSString class]]) continue;
            NSString *hiddenID = (NSString *)item;
            if (hiddenID.length == 0) continue;
            if (!clientsByID[hiddenID]) {
                clientsByID[hiddenID] = friendly_name_for_client(hiddenID);
            }
        }
    }

    return clientsByID;
}

} // namespace

// Informal protocols so ARC manages private MenuBarClientCore object lifetimes cleanly.
@protocol NoLiveMBAssessmentModeConfiguration <NSObject>
- (instancetype)initWithAllowedSystemItems:(NSArray<NSNumber *> *)allowedSystemItems
                  allowedBundleIdentifiers:(NSArray<NSString *> *)allowedBundleIdentifiers;
@end

@protocol NoLiveMBAssessmentModeAssertion <NSObject>
- (void)activateWithConfiguration:(id)configuration
                completionHandler:(void (^)(NSError * _Nullable error))completionHandler;
- (void)invalidate;
@end

static BOOL menubar_framework_available() {
    static BOOL loaded = NO;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        loaded = dlopen(kMenuBarClientCorePath.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL) != nullptr;
    });
    if (!loaded) return NO;

    Class configClass = NSClassFromString(kConfigClassName);
    Class assertionClass = NSClassFromString(kAssertionClassName);
    return configClass != nil && assertionClass != nil &&
           [configClass instancesRespondToSelector:@selector(initWithAllowedSystemItems:allowedBundleIdentifiers:)] &&
           [assertionClass instancesRespondToSelector:@selector(activateWithConfiguration:completionHandler:)] &&
           [assertionClass instancesRespondToSelector:@selector(invalidate)];
}

// ---------------------------------------------------------------------------
// Clock Geometry & Notification Center Detection
// ---------------------------------------------------------------------------

static BOOL point_in_any_menu_bar(CGPoint point) {
    NSArray<NSScreen *> *screens = [NSScreen screens];
    if (screens.count == 0) return NO;
    CGFloat primaryHeight = screens.firstObject.frame.size.height;

    for (NSScreen *screen in screens) {
        NSRect frame = screen.frame;
        NSRect visible = screen.visibleFrame;
        CGFloat minX = NSMinX(frame);
        CGFloat maxX = NSMaxX(frame);
        CGFloat topY = primaryHeight - NSMaxY(frame);
        CGFloat barHeight = MAX(38.0, NSMaxY(frame) - NSMaxY(visible));
        if (point.x >= minX && point.x <= maxX && point.y >= topY && point.y <= topY + barHeight) {
            return YES;
        }
    }
    return NO;
}

static BOOL point_on_clock(CGPoint point, CGRect frame) {
    BOOL isLTR = (NSApp.userInterfaceLayoutDirection != NSUserInterfaceLayoutDirectionRightToLeft);
    CGFloat leftPad = isLTR ? 6.0 : 24.0;
    CGFloat rightPad = isLTR ? 24.0 : 6.0;
    CGFloat verticalPad = 6.0;
    return point.x >= CGRectGetMinX(frame) - leftPad &&
           point.x <= CGRectGetMaxX(frame) + rightPad &&
           point.y >= CGRectGetMinY(frame) - verticalPad &&
           point.y <= CGRectGetMaxY(frame) + verticalPad;
}

static void walk_menubar_elements(AXUIElementRef element,
                                  int depth,
                                  NSString *exactID,
                                  NSString *prefixID,
                                  NSMutableArray<NSDictionary *> *matches,
                                  NSMutableSet<NSString *> *seen) {
    if (!element || depth > 5) return;

    CFTypeRef idVal = nullptr;
    if (AXUIElementCopyAttributeValue(element, CFSTR("AXIdentifier"), &idVal) == kAXErrorSuccess && idVal) {
        id idObj = CFBridgingRelease(idVal);
        if ([idObj isKindOfClass:[NSString class]]) {
            NSString *idStr = (NSString *)idObj;
            BOOL matched = (exactID && [idStr isEqualToString:exactID]) ||
                           (prefixID && [idStr hasPrefix:prefixID]);
            if (matched) {
                CFTypeRef posVal = nullptr;
                CFTypeRef sizeVal = nullptr;
                AXError posErr = AXUIElementCopyAttributeValue(element, kAXPositionAttribute, &posVal);
                AXError sizeErr = AXUIElementCopyAttributeValue(element, kAXSizeAttribute, &sizeVal);
                if (posErr == kAXErrorSuccess && sizeErr == kAXErrorSuccess && posVal && sizeVal) {
                    CGPoint pt = CGPointZero;
                    CGSize sz = CGSizeZero;
                    if (CFGetTypeID(posVal) == AXValueGetTypeID() &&
                        CFGetTypeID(sizeVal) == AXValueGetTypeID() &&
                        AXValueGetValue(static_cast<AXValueRef>(posVal), kAXValueTypeCGPoint, &pt) &&
                        AXValueGetValue(static_cast<AXValueRef>(sizeVal), kAXValueTypeCGSize, &sz) &&
                        sz.width > 0 && sz.height > 0) {
                        NSString *key = [NSString stringWithFormat:@"%d_%d_%d",
                                         (int)pt.x, (int)pt.y, (int)sz.width];
                        if (![seen containsObject:key]) {
                            [seen addObject:key];
                            CGRect rect = CGRectMake(pt.x, pt.y, sz.width, sz.height);
                            [matches addObject:@{
                                @"element": (__bridge id)element,
                                @"frame": [NSValue valueWithBytes:&rect objCType:@encode(CGRect)],
                            }];
                        }
                    }
                }
                if (posVal) CFRelease(posVal);
                if (sizeVal) CFRelease(sizeVal);
                return;
            }
        }
    }

    CFTypeRef childrenVal = nullptr;
    if (AXUIElementCopyAttributeValue(element, kAXChildrenAttribute, &childrenVal) == kAXErrorSuccess &&
        childrenVal) {
        NSArray *children = CFBridgingRelease(childrenVal);
        if ([children isKindOfClass:[NSArray class]]) {
            for (id child in children) {
                walk_menubar_elements((__bridge AXUIElementRef)child,
                                      depth + 1,
                                      exactID,
                                      prefixID,
                                      matches,
                                      seen);
            }
        }
    }
}

static NSArray<NSDictionary *> *find_menubar_elements(NSString *exactID, NSString *prefixID) {
    NSRunningApplication *agent = nil;
    for (NSRunningApplication *app in [NSWorkspace sharedWorkspace].runningApplications) {
        if ([app.bundleIdentifier isEqualToString:@"com.apple.MenuBarAgent"]) {
            agent = app;
            break;
        }
    }
    if (!agent) return @[];

    AXUIElementRef appEl = AXUIElementCreateApplication(agent.processIdentifier);
    if (!appEl) return @[];
    AXUIElementSetMessagingTimeout(appEl, 0.3f);

    NSMutableArray<NSDictionary *> *matches = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    walk_menubar_elements(appEl, 0, exactID, prefixID, matches, seen);
    CFRelease(appEl);
    return matches;
}

static NSArray<NSValue *> *menu_bar_clock_frames() {
    NSArray<NSDictionary *> *matches = find_menubar_elements(@"com.apple.menuextra.clock", nil);
    NSMutableArray<NSValue *> *frames = [NSMutableArray arrayWithCapacity:matches.count];
    for (NSDictionary *m in matches) {
        NSValue *val = m[@"frame"];
        if (val) [frames addObject:val];
    }
    return frames;
}

static NSSet<NSNumber *> *snapshot_popover_window_numbers() {
    NSMutableSet<NSNumber *> *pids = [NSMutableSet set];
    for (NSRunningApplication *app in [NSWorkspace sharedWorkspace].runningApplications) {
        NSString *bid = app.bundleIdentifier;
        if ([bid isEqualToString:@"com.apple.controlcenter"] ||
            [bid isEqualToString:@"com.apple.MediaRemoteUIService"] ||
            [bid isEqualToString:@"com.apple.MenuBarAgent"]) {
            [pids addObject:@(app.processIdentifier)];
        }
    }
    if (pids.count == 0) return [NSSet set];

    NSArray *windows = CFBridgingRelease(
        CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID));
    if (![windows isKindOfClass:[NSArray class]]) return [NSSet set];

    NSMutableSet<NSNumber *> *ids = [NSMutableSet set];
    for (id obj in windows) {
        if (![obj isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *info = (NSDictionary *)obj;
        NSNumber *pidNum = info[(__bridge NSString *)kCGWindowOwnerPID];
        if (!pidNum || ![pids containsObject:pidNum]) continue;
        NSNumber *alpha = info[(__bridge NSString *)kCGWindowAlpha];
        if (alpha && alpha.doubleValue <= 0.01) continue;
        NSDictionary *bounds = info[(__bridge NSString *)kCGWindowBounds];
        NSNumber *width = bounds[@"Width"];
        NSNumber *height = bounds[@"Height"];
        if (!width || !height) continue;
        if (width.doubleValue >= 120.0 && height.doubleValue >= 80.0) {
            NSNumber *winNum = info[(__bridge NSString *)kCGWindowNumber];
            if (winNum) [ids addObject:winNum];
        }
    }
    return ids;
}

static NSArray<NSNumber *> *enumerate_audio_output_devices() {
    AudioObjectPropertyAddress devicesAddr = {
        kAudioHardwarePropertyDevices,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain,
    };
    UInt32 dataSize = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &devicesAddr, 0, nullptr, &dataSize) != noErr ||
        dataSize < sizeof(AudioDeviceID)) {
        return @[];
    }

    UInt32 count = dataSize / sizeof(AudioDeviceID);
    NSMutableData *buf = [NSMutableData dataWithLength:dataSize];
    AudioDeviceID *devs = static_cast<AudioDeviceID *>(buf.mutableBytes);
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &devicesAddr, 0, nullptr, &dataSize, devs) != noErr) {
        return @[];
    }

    AudioObjectPropertyAddress streamsAddr = {
        kAudioDevicePropertyStreams,
        kAudioObjectPropertyScopeOutput,
        kAudioObjectPropertyElementMain,
    };
    NSMutableArray<NSNumber *> *outDevices = [NSMutableArray array];
    for (UInt32 i = 0; i < count; ++i) {
        UInt32 streamSize = 0;
        if (AudioObjectGetPropertyDataSize(devs[i], &streamsAddr, 0, nullptr, &streamSize) == noErr &&
            streamSize > 0) {
            [outDevices addObject:@(devs[i])];
        }
    }
    return outDevices;
}

static BOOL is_any_audio_output_running() {
    AudioObjectPropertyAddress runningAddr = {
        kAudioDevicePropertyDeviceIsRunningSomewhere,
        kAudioObjectPropertyScopeOutput,
        kAudioObjectPropertyElementMain,
    };
    for (NSNumber *devNum in enumerate_audio_output_devices()) {
        AudioDeviceID devID = static_cast<AudioDeviceID>(devNum.unsignedIntValue);
        UInt32 running = 0;
        UInt32 sz = sizeof(running);
        if (AudioObjectGetPropertyData(devID, &runningAddr, 0, nullptr, &sz, &running) == noErr &&
            running != 0) {
            return YES;
        }
    }
    return NO;
}

static NSDictionary * _Nullable pick_closest_match(NSArray<NSDictionary *> *matches, CGPoint nearPoint) {
    if (matches.count == 0) return nil;
    NSDictionary *best = matches.firstObject;
    double bestDist = 1e18;
    for (NSDictionary *m in matches) {
        CGRect r = CGRectZero;
        [(NSValue *)m[@"frame"] getValue:&r];
        double dx = CGRectGetMidX(r) - nearPoint.x;
        double dy = CGRectGetMidY(r) - nearPoint.y;
        double d = dx * dx + dy * dy;
        if (d < bestDist) {
            bestDist = d;
            best = m;
        }
    }
    return best;
}

static BOOL contains_widget_editor_button(AXUIElementRef element, int depth) {
    if (!element || depth > 5) return NO;

    CFTypeRef idVal = nullptr;
    if (AXUIElementCopyAttributeValue(element, CFSTR("AXIdentifier"), &idVal) == kAXErrorSuccess && idVal) {
        id idObj = CFBridgingRelease(idVal);
        if ([idObj isKindOfClass:[NSString class]] &&
            [(NSString *)idObj isEqualToString:@"widget-editor-button"]) {
            return YES;
        }
    }

    CFTypeRef childrenVal = nullptr;
    if (AXUIElementCopyAttributeValue(element, kAXChildrenAttribute, &childrenVal) == kAXErrorSuccess &&
        childrenVal) {
        NSArray *children = CFBridgingRelease(childrenVal);
        if ([children isKindOfClass:[NSArray class]]) {
            for (id child in children) {
                if (contains_widget_editor_button((__bridge AXUIElementRef)child, depth + 1)) {
                    return YES;
                }
            }
        }
    }
    return NO;
}

static BOOL is_notification_center_open() {
    NSRunningApplication *ncApp = nil;
    for (NSRunningApplication *app in [NSWorkspace sharedWorkspace].runningApplications) {
        if ([app.bundleIdentifier isEqualToString:@"com.apple.notificationcenterui"]) {
            ncApp = app;
            break;
        }
    }
    if (!ncApp) return NO;

    CGFloat minScreenHeight = 800.0;
    NSArray<NSScreen *> *screens = [NSScreen screens];
    if (screens.count > 0) {
        minScreenHeight = screens.firstObject.frame.size.height;
        for (NSScreen *s in screens) {
            if (s.frame.size.height < minScreenHeight) {
                minScreenHeight = s.frame.size.height;
            }
        }
    }
    CGFloat minHeight = minScreenHeight / 2.0;

    NSArray *windows = CFBridgingRelease(
        CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID));
    if (![windows isKindOfClass:[NSArray class]]) return NO;

    BOOL hasTallWindow = NO;
    for (id obj in windows) {
        if (![obj isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *info = (NSDictionary *)obj;
        NSNumber *pidNum = info[(__bridge NSString *)kCGWindowOwnerPID];
        if (!pidNum || pidNum.intValue != ncApp.processIdentifier) continue;
        NSDictionary *bounds = info[(__bridge NSString *)kCGWindowBounds];
        NSNumber *height = bounds[@"Height"];
        if (height && height.doubleValue >= minHeight) {
            hasTallWindow = YES;
            break;
        }
    }
    if (!hasTallWindow) return NO;

    AXUIElementRef axApp = AXUIElementCreateApplication(ncApp.processIdentifier);
    if (!axApp) return YES;
    AXUIElementSetMessagingTimeout(axApp, 0.2f);

    CFTypeRef windowsVal = nullptr;
    if (AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute, &windowsVal) != kAXErrorSuccess ||
        !windowsVal) {
        CFRelease(axApp);
        return YES;
    }

    NSArray *axWindows = CFBridgingRelease(windowsVal);
    BOOL found = NO;
    if ([axWindows isKindOfClass:[NSArray class]]) {
        for (id win in axWindows) {
            if (contains_widget_editor_button((__bridge AXUIElementRef)win, 0)) {
                found = YES;
                break;
            }
        }
    }
    CFRelease(axApp);
    return found;
}

static void post_synthetic_left_click(CGPoint point) {
    CGEventSourceRef source = CGEventSourceCreate(kCGEventSourceStatePrivate);
    if (!source) return;

    CGEventRef down =
        CGEventCreateMouseEvent(source, kCGEventLeftMouseDown, point, kCGMouseButtonLeft);
    CGEventRef up =
        CGEventCreateMouseEvent(source, kCGEventLeftMouseUp, point, kCGMouseButtonLeft);
    if (down && up) {
        CGEventSetFlags(down, 0);
        CGEventSetFlags(up, 0);
        CGEventSetIntegerValueField(down, kCGMouseEventClickState, 1);
        CGEventSetIntegerValueField(up, kCGMouseEventClickState, 1);
        CGEventPost(kCGHIDEventTap, down);
        CGEventPost(kCGHIDEventTap, up);
    }
    if (down) CFRelease(down);
    if (up) CFRelease(up);
    CFRelease(source);
}

// ---------------------------------------------------------------------------
// Daemon Controller
// ---------------------------------------------------------------------------

struct NoLiveDaemonConfig {
    bool hide_menubar;
    bool auto_hide_live_activity;
    bool clock_passthrough;
    bool now_playing_proxy;
    bool verbose;
    const char *const *excluded_bundles;
    size_t excluded_bundles_len;
    const char *const *allowed_bundles;
    size_t allowed_bundles_len;
};

@interface NoLiveDaemonController : NSObject <NSApplicationDelegate>
@property (nonatomic, assign) BOOL hideMenubar;
@property (nonatomic, assign) BOOL autoHideLiveActivity;
@property (nonatomic, assign) BOOL clockPassthrough;
@property (nonatomic, assign) BOOL nowPlayingProxy;
@property (nonatomic, assign) BOOL verbose;
@property (nonatomic, copy) NSSet<NSString *> *excludedBundles;
@property (nonatomic, copy) NSSet<NSString *> *extraAllowedBundles;
@property (nonatomic, strong) NSArray<NSNumber *> *systemItemsToKeep;

@property (nonatomic, strong, nullable) id<NoLiveMBAssessmentModeAssertion> activeAssertion;
@property (nonatomic, copy) NSArray<NSString *> *currentBundles;
@property (nonatomic, assign) uint64_t generation;
@property (nonatomic, assign) BOOL running;
@property (nonatomic, assign) BOOL temporarilyLifted;
@property (nonatomic, assign) BOOL replayingClockClick;
@property (nonatomic, assign) BOOL hasClickedClockFrame;
@property (nonatomic, assign) CGRect clickedClockFrame;

@property (nonatomic, strong, nullable) NSStatusItem *nowPlayingStatusItem;
@property (nonatomic, assign) BOOL liftedForNowPlaying;
@property (nonatomic, assign) BOOL sawNowPlayingPopover;
@property (nonatomic, assign) BOOL triedNowPlayingFallbackClick;
@property (nonatomic, assign) BOOL hasNowPlayingTargetPoint;
@property (nonatomic, assign) CGPoint nowPlayingTargetPoint;
@property (nonatomic, assign) uint64_t nowPlayingSessionID;
@property (nonatomic, assign) CFAbsoluteTime nowPlayingLiftStart;
@property (nonatomic, copy) NSSet<NSNumber *> *nowPlayingBaselineWindows;
@property (nonatomic, strong, nullable) dispatch_source_t nowPlayingWatchTimer;
@property (nonatomic, strong, nullable) dispatch_source_t nowPlayingShowDebounceTimer;
@property (nonatomic, strong, nullable) dispatch_source_t nowPlayingHideDelayTimer;
@property (nonatomic, copy) NSArray<NSNumber *> *watchedAudioDevices;
@property (nonatomic, copy, nullable) AudioObjectPropertyListenerBlock audioSystemListenerBlock;
@property (nonatomic, copy, nullable) AudioObjectPropertyListenerBlock audioDeviceListenerBlock;

@property (nonatomic, strong) NSMutableArray<id> *workspaceObservers;
@property (nonatomic, strong, nullable) id clockMonitor;
@property (nonatomic, assign) int eventTapNotifyToken;
@property (nonatomic, strong, nullable) dispatch_source_t liveSweepTimer;
@property (nonatomic, strong, nullable) dispatch_source_t sigintSource;
@property (nonatomic, strong, nullable) dispatch_source_t sigtermSource;
@end

@implementation NoLiveDaemonController

- (instancetype)initWithConfig:(const NoLiveDaemonConfig *)cfg {
    self = [super init];
    if (!self) return nil;

    _hideMenubar = cfg->hide_menubar ? YES : NO;
    _autoHideLiveActivity = cfg->auto_hide_live_activity ? YES : NO;
    _clockPassthrough = cfg->clock_passthrough ? YES : NO;
    _nowPlayingProxy = cfg->now_playing_proxy ? YES : NO;
    _verbose = cfg->verbose ? YES : NO;

    NSMutableSet<NSString *> *excluded = [NSMutableSet set];
    for (size_t i = 0; i < cfg->excluded_bundles_len; ++i) {
        if (cfg->excluded_bundles[i]) {
            NSString *s = [NSString stringWithUTF8String:cfg->excluded_bundles[i]];
            if (s.length > 0) [excluded addObject:s];
        }
    }
    _excludedBundles = [excluded copy];

    NSMutableSet<NSString *> *allowed = [NSMutableSet set];
    for (size_t i = 0; i < cfg->allowed_bundles_len; ++i) {
        if (cfg->allowed_bundles[i]) {
            NSString *s = [NSString stringWithUTF8String:cfg->allowed_bundles[i]];
            if (s.length > 0) [allowed addObject:s];
        }
    }
    _extraAllowedBundles = [allowed copy];

    NSMutableArray<NSNumber *> *sysItems = [NSMutableArray arrayWithCapacity:64];
    for (NSInteger i = 0; i < 64; ++i) {
        [sysItems addObject:@(i)];
    }
    _systemItemsToKeep = [sysItems copy];
    _currentBundles = @[];
    _watchedAudioDevices = @[];
    _workspaceObservers = [NSMutableArray array];
    _eventTapNotifyToken = NOTIFY_TOKEN_INVALID;
    return self;
}

- (void)logInfo:(NSString *)msg {
    if (self.verbose) {
        fprintf(stderr, "[nolive] %s\n", msg.UTF8String);
        fflush(stderr);
    }
}

- (void)logError:(NSString *)msg {
    fprintf(stderr, "[nolive] error: %s\n", msg.UTF8String);
    fflush(stderr);
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    (void)notification;
    self.running = YES;
    [self installSignalHandlers];

    if (self.hideMenubar || self.autoHideLiveActivity) {
        [self installWorkspaceObservers];
    }

    if (self.autoHideLiveActivity) {
        if (lib_accessibility_api().get_hidden && lib_accessibility_api().set_hidden) {
            [self sweepLiveActivitiesWithReason:@"startup"];
            [self installLiveActivityWatchers];
        } else {
            [self logError:@"libAccessibility private Live Activity API is unavailable on this macOS version."];
        }
    }

    if (self.hideMenubar) {
        if (menubar_framework_available()) {
            if (self.clockPassthrough) {
                [self installClockClickMonitor];
            }
            if (self.nowPlayingProxy) {
                [self installNowPlayingStatusItem];
            }
            [self applyRestrictionForce:YES];
        } else {
            [self logError:@"MenuBarClientCore is unavailable on this macOS version."];
        }
    }

    if (self.verbose) {
        [self logInfo:[NSString stringWithFormat:@"daemon active (live_auto_hide=%d, hide_menubar=%d, clock_passthrough=%d, now_playing=%d, ax_trusted=%d)",
                       self.autoHideLiveActivity,
                       self.hideMenubar,
                       self.clockPassthrough,
                       self.nowPlayingProxy,
                       AXIsProcessTrusted()]];
    }
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    (void)notification;
    [self stop];
}

- (void)stop {
    if (!self.running) return;
    self.running = NO;
    self.generation += 1;
    self.temporarilyLifted = NO;
    self.replayingClockClick = NO;
    self.hasClickedClockFrame = NO;
    self.liftedForNowPlaying = NO;

    [self cancelNowPlayingAudioTimers];
    [self removeAudioOutputListeners];

    if (self.nowPlayingWatchTimer) {
        dispatch_source_cancel(self.nowPlayingWatchTimer);
        self.nowPlayingWatchTimer = nil;
    }
    if (self.nowPlayingStatusItem) {
        [[NSStatusBar systemStatusBar] removeStatusItem:self.nowPlayingStatusItem];
        self.nowPlayingStatusItem = nil;
    }

    if (self.liveSweepTimer) {
        dispatch_source_cancel(self.liveSweepTimer);
        self.liveSweepTimer = nil;
    }
    if (self.eventTapNotifyToken != NOTIFY_TOKEN_INVALID) {
        notify_cancel(self.eventTapNotifyToken);
        self.eventTapNotifyToken = NOTIFY_TOKEN_INVALID;
    }
    if (self.clockMonitor) {
        [NSEvent removeMonitor:self.clockMonitor];
        self.clockMonitor = nil;
    }

    NSNotificationCenter *ws = [NSWorkspace sharedWorkspace].notificationCenter;
    for (id obs in self.workspaceObservers) {
        [ws removeObserver:obs];
    }
    [self.workspaceObservers removeAllObjects];

    if (self.activeAssertion) {
        [self invalidateAssertion:self.activeAssertion];
        self.activeAssertion = nil;
    }
    self.currentBundles = @[];
    [self logInfo:@"daemon stopped cleanly; menu bar restriction released."];
}

- (void)installSignalHandlers {
    signal(SIGINT, SIG_IGN);
    signal(SIGTERM, SIG_IGN);

    __weak NoLiveDaemonController *weakSelf = self;
    auto makeHandler = ^dispatch_source_t(int sig) {
        dispatch_source_t src =
            dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, (uintptr_t)sig, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(src, ^{
            NoLiveDaemonController *strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf logInfo:[NSString stringWithFormat:@"received signal %d, shutting down...", sig]];
            [strongSelf stop];
            [NSApp terminate:nil];
        });
        dispatch_resume(src);
        return src;
    };

    self.sigintSource = makeHandler(SIGINT);
    self.sigtermSource = makeHandler(SIGTERM);
}

// MARK: - Stage 1 Auto-Hide Watchers

- (void)sweepLiveActivitiesWithReason:(NSString *)reason {
    const auto &api = lib_accessibility_api();
    if (!api.get_hidden || !api.set_hidden) return;

    NSDictionary<NSString *, NSString *> *clients = collect_detected_clients();
    NSUInteger hiddenNow = 0;

    for (NSString *clientID in clients) {
        CFStringRef cfID = (__bridge CFStringRef)clientID;
        if (!api.get_hidden(cfID)) {
            if (api.set_hidden(cfID, true)) {
                hiddenNow += 1;
                [self logInfo:[NSString stringWithFormat:@"auto-hid Live Activity for %@ (%@) [%@]",
                               clients[clientID], clientID, reason]];
            }
        }
    }

    NSString *selfID = NSBundle.mainBundle.bundleIdentifier;
    if (selfID.length > 0) {
        CFStringRef cfSelf = (__bridge CFStringRef)selfID;
        if (!api.get_hidden(cfSelf)) {
            if (api.set_hidden(cfSelf, true)) {
                hiddenNow += 1;
                [self logInfo:[NSString stringWithFormat:@"auto-hid Live Activity for self (%@)", selfID]];
            }
        }
    }

    if (hiddenNow == 0 && [reason isEqualToString:@"startup"]) {
        [self logInfo:[NSString stringWithFormat:@"all %lu detected Live Activity client(s) already hidden",
                       (unsigned long)clients.count]];
    }
}

- (void)scheduleDebouncedLiveSweep:(NSString *)reason {
    __weak NoLiveDaemonController *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        NoLiveDaemonController *strongSelf = weakSelf;
        if (strongSelf && strongSelf.running) {
            [strongSelf sweepLiveActivitiesWithReason:reason];
        }
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        NoLiveDaemonController *strongSelf = weakSelf;
        if (strongSelf && strongSelf.running) {
            [strongSelf sweepLiveActivitiesWithReason:reason];
        }
    });
}

- (void)installLiveActivityWatchers {
    __weak NoLiveDaemonController *weakSelf = self;
    int token = NOTIFY_TOKEN_INVALID;
    if (notify_register_dispatch("com.apple.coregraphics.eventTapAdded",
                                 &token,
                                 dispatch_get_main_queue(),
                                 ^(int t) {
                                     (void)t;
                                     NoLiveDaemonController *strongSelf = weakSelf;
                                     if (strongSelf && strongSelf.running) {
                                         [strongSelf scheduleDebouncedLiveSweep:@"eventTapAdded"];
                                     }
                                 }) == NOTIFY_STATUS_OK) {
        self.eventTapNotifyToken = token;
    }

    // Low-power coalesced fallback timer for apps using AX APIs without event taps.
    dispatch_source_t timer =
        dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)),
                              10 * NSEC_PER_SEC,
                              2 * NSEC_PER_SEC);
    dispatch_source_set_event_handler(timer, ^{
        NoLiveDaemonController *strongSelf = weakSelf;
        if (strongSelf && strongSelf.running) {
            [strongSelf sweepLiveActivitiesWithReason:@"periodic"];
        }
    });
    dispatch_resume(timer);
    self.liveSweepTimer = timer;
}

// MARK: - Stage 2 MenuBarClientCore Restriction

- (NSArray<NSString *> *)buildAllowedBundleIdentifiers {
    NSMutableSet<NSString *> *ids = [NSMutableSet set];
    for (NSRunningApplication *app in [NSWorkspace sharedWorkspace].runningApplications) {
        NSString *bid = app.bundleIdentifier;
        if (bid.length > 0 && ![self.excludedBundles containsObject:bid]) {
            [ids addObject:bid];
        }
    }
    for (NSString *extra in self.extraAllowedBundles) {
        if (![self.excludedBundles containsObject:extra]) {
            [ids addObject:extra];
        }
    }
    NSString *selfID = NSBundle.mainBundle.bundleIdentifier;
    if (selfID.length > 0 && ![self.excludedBundles containsObject:selfID]) {
        [ids addObject:selfID];
    }
    return [ids.allObjects sortedArrayUsingSelector:@selector(compare:)];
}

- (void)invalidateAssertion:(id<NoLiveMBAssessmentModeAssertion>)assertion {
    if (!assertion) return;
    @try {
        [assertion invalidate];
    } @catch (NSException *ex) {
        [self logError:[NSString stringWithFormat:@"invalidate raised %@: %@", ex.name, ex.reason]];
    }
}

- (void)applyRestrictionForce:(BOOL)force {
    if (!self.running || !self.hideMenubar || self.temporarilyLifted) return;

    NSArray<NSString *> *bundles = [self buildAllowedBundleIdentifiers];
    if (!force && self.activeAssertion != nil && [bundles isEqualToArray:self.currentBundles]) {
        return;
    }

    self.generation += 1;
    uint64_t expectedGen = self.generation;
    id<NoLiveMBAssessmentModeAssertion> previousAssertion = self.activeAssertion;

    Class configClass = NSClassFromString(kConfigClassName);
    Class assertionClass = NSClassFromString(kAssertionClassName);
    if (!configClass || !assertionClass) {
        [self logError:@"MenuBarClientCore classes not found."];
        return;
    }

    @try {
        id<NoLiveMBAssessmentModeConfiguration> config =
            [(id<NoLiveMBAssessmentModeConfiguration>)[configClass alloc]
                initWithAllowedSystemItems:[self.systemItemsToKeep copy]
                  allowedBundleIdentifiers:[bundles copy]];
        id<NoLiveMBAssessmentModeAssertion> assertion = [[assertionClass alloc] init];
        if (!config || !assertion) {
            [self logError:@"failed to allocate MenuBarClientCore assertion objects."];
            return;
        }

        __weak NoLiveDaemonController *weakSelf = self;
        [assertion activateWithConfiguration:config
                           completionHandler:^(NSError * _Nullable error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                NoLiveDaemonController *strongSelf = weakSelf;
                if (!strongSelf || !strongSelf.running || strongSelf.temporarilyLifted ||
                    strongSelf.generation != expectedGen) {
                    if (!error) {
                        @try {
                            [assertion invalidate];
                        } @catch (NSException *) {
                        }
                    }
                    return;
                }

                if (error) {
                    [strongSelf logError:[NSString stringWithFormat:@"MenuBarClientCore activation failed: %@",
                                          error.localizedDescription]];
                    return;
                }

                strongSelf.activeAssertion = assertion;
                strongSelf.currentBundles = bundles;
                if (previousAssertion && previousAssertion != assertion) {
                    [strongSelf invalidateAssertion:previousAssertion];
                }
                [strongSelf logInfo:[NSString stringWithFormat:@"menu bar restriction updated (%lu allowed bundles, %lu excluded)",
                                     (unsigned long)bundles.count,
                                     (unsigned long)strongSelf.excludedBundles.count]];
            });
        }];
    } @catch (NSException *ex) {
        [self logError:[NSString stringWithFormat:@"MenuBarClientCore exception %@: %@", ex.name, ex.reason]];
    }
}

- (void)installWorkspaceObservers {
    NSNotificationCenter *ws = [NSWorkspace sharedWorkspace].notificationCenter;
    __weak NoLiveDaemonController *weakSelf = self;

    NSArray<NSNotificationName> *names = @[
        NSWorkspaceDidLaunchApplicationNotification,
        NSWorkspaceDidTerminateApplicationNotification,
        NSWorkspaceDidWakeNotification
    ];

    for (NSNotificationName name in names) {
        id obs = [ws addObserverForName:name
                                 object:nil
                                  queue:[NSOperationQueue mainQueue]
                             usingBlock:^(NSNotification *note) {
            NoLiveDaemonController *strongSelf = weakSelf;
            if (!strongSelf || !strongSelf.running) return;
            if (strongSelf.hideMenubar) {
                [strongSelf applyRestrictionForce:NO];
            }
            if (strongSelf.autoHideLiveActivity &&
                [note.name isEqualToString:NSWorkspaceDidLaunchApplicationNotification]) {
                [strongSelf scheduleDebouncedLiveSweep:@"appLaunch"];
            }
        }];
        [self.workspaceObservers addObject:obs];
    }
}

// MARK: - Stage 3 Clock Click → Notification Center Passthrough

- (void)installClockClickMonitor {
    if (self.clockMonitor) return;
    __weak NoLiveDaemonController *weakSelf = self;
    NSEventMask mask = NSEventMaskLeftMouseDown | NSEventMaskLeftMouseUp;
    self.clockMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:mask
                                                               handler:^(NSEvent *event) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NoLiveDaemonController *strongSelf = weakSelf;
            if (strongSelf) {
                [strongSelf handleGlobalMouseEvent:event];
            }
        });
    }];
}

- (void)handleGlobalMouseEvent:(NSEvent *)event {
    if (!self.running || !self.hideMenubar || !self.activeAssertion || self.replayingClockClick) {
        return;
    }
    if (!AXIsProcessTrusted()) return;
    CGEventRef cgEvent = event.CGEvent;
    if (!cgEvent) return;
    CGPoint location = CGEventGetLocation(cgEvent);

    if (event.type == NSEventTypeLeftMouseDown) {
        NSEventModifierFlags blocked = NSEventModifierFlagCommand | NSEventModifierFlagControl;
        if ((event.modifierFlags & blocked) != 0) {
            self.hasClickedClockFrame = NO;
            return;
        }
        if (!point_in_any_menu_bar(location)) {
            self.hasClickedClockFrame = NO;
            return;
        }

        NSArray<NSValue *> *clocks = menu_bar_clock_frames();
        CGRect matched = CGRectZero;
        BOOL found = NO;
        for (NSValue *val in clocks) {
            CGRect r = CGRectZero;
            [val getValue:&r];
            if (point_on_clock(location, r)) {
                matched = r;
                found = YES;
                break;
            }
        }
        if (!found) {
            self.hasClickedClockFrame = NO;
            return;
        }

        if (is_notification_center_open()) {
            self.hasClickedClockFrame = NO;
            return;
        }

        self.clickedClockFrame = matched;
        self.hasClickedClockFrame = YES;
    } else if (event.type == NSEventTypeLeftMouseUp) {
        if (!self.hasClickedClockFrame) return;
        CGRect frame = self.clickedClockFrame;
        self.hasClickedClockFrame = NO;
        if (!point_on_clock(location, frame)) return;
        [self replayClockClickWithFrame:frame];
    }
}

- (void)replayClockClickWithFrame:(CGRect)clockFrame {
    if (self.replayingClockClick) return;
    self.replayingClockClick = YES;
    self.temporarilyLifted = YES;
    self.generation += 1;

    if (self.activeAssertion) {
        [self invalidateAssertion:self.activeAssertion];
        self.activeAssertion = nil;
    }

    CGPoint targetPoint = CGPointMake(CGRectGetMidX(clockFrame), CGRectGetMidY(clockFrame));
    CGEventRef probe = CGEventCreate(nullptr);
    if (probe) {
        CGPoint current = CGEventGetLocation(probe);
        CFRelease(probe);
        if (point_on_clock(current, clockFrame)) {
            targetPoint = current;
        }
    }

    __weak NoLiveDaemonController *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(35 * NSEC_PER_MSEC)),
                   dispatch_get_main_queue(), ^{
        NoLiveDaemonController *strongSelf = weakSelf;
        if (!strongSelf) return;

        if (!is_notification_center_open()) {
            post_synthetic_left_click(targetPoint);
        }

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(45 * NSEC_PER_MSEC)),
                       dispatch_get_main_queue(), ^{
            NoLiveDaemonController *innerSelf = weakSelf;
            if (!innerSelf) return;
            innerSelf.temporarilyLifted = NO;
            innerSelf.replayingClockClick = NO;
            if (innerSelf.running && innerSelf.hideMenubar) {
                [innerSelf applyRestrictionForce:YES];
            }
        });
    });
}

// MARK: - Stage 4 Now Playing Menu Bar Proxy

- (void)installNowPlayingStatusItem {
    if (self.nowPlayingStatusItem) return;
    NSStatusItem *item =
        [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    NSStatusBarButton *button = item.button;
    if (button) {
        NSImage *img = [NSImage imageWithSystemSymbolName:@"play.circle"
                                 accessibilityDescription:@"Now Playing"];
        if (img) {
            NSImageSymbolConfiguration *cfg =
                [NSImageSymbolConfiguration configurationWithPointSize:14.0
                                                                weight:NSFontWeightRegular];
            img = [img imageWithSymbolConfiguration:cfg] ?: img;
            [img setTemplate:YES];
            button.image = img;
        } else {
            button.title = @"▶";
        }
        button.toolTip = @"Now Playing (NoLive)";
        button.target = self;
        button.action = @selector(handleNowPlayingButtonAction:);
        [button sendActionOn:(NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp)];
    }
    item.visible = is_any_audio_output_running();
    self.nowPlayingStatusItem = item;
    [self installAudioOutputListeners];
}

- (void)cancelNowPlayingShowTimer {
    if (self.nowPlayingShowDebounceTimer) {
        dispatch_source_cancel(self.nowPlayingShowDebounceTimer);
        self.nowPlayingShowDebounceTimer = nil;
    }
}

- (void)cancelNowPlayingHideTimer {
    if (self.nowPlayingHideDelayTimer) {
        dispatch_source_cancel(self.nowPlayingHideDelayTimer);
        self.nowPlayingHideDelayTimer = nil;
    }
}

- (void)cancelNowPlayingAudioTimers {
    [self cancelNowPlayingShowTimer];
    [self cancelNowPlayingHideTimer];
}

- (void)installAudioOutputListeners {
    if (self.audioSystemListenerBlock) return;
    __weak NoLiveDaemonController *weakSelf = self;

    self.audioDeviceListenerBlock = ^(UInt32 inNumberAddresses, const AudioObjectPropertyAddress *inAddresses) {
        (void)inNumberAddresses;
        (void)inAddresses;
        NoLiveDaemonController *strongSelf = weakSelf;
        if (strongSelf && strongSelf.running) {
            [strongSelf handleAudioOutputStateChanged];
        }
    };

    self.audioSystemListenerBlock = ^(UInt32 inNumberAddresses, const AudioObjectPropertyAddress *inAddresses) {
        (void)inNumberAddresses;
        (void)inAddresses;
        NoLiveDaemonController *strongSelf = weakSelf;
        if (strongSelf && strongSelf.running) {
            [strongSelf refreshAudioDeviceListeners];
            [strongSelf handleAudioOutputStateChanged];
        }
    };

    AudioObjectPropertyAddress devicesAddr = {
        kAudioHardwarePropertyDevices,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain,
    };
    AudioObjectPropertyAddress defaultOutAddr = {
        kAudioHardwarePropertyDefaultOutputDevice,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain,
    };
    AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject,
                                        &devicesAddr,
                                        dispatch_get_main_queue(),
                                        self.audioSystemListenerBlock);
    AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject,
                                        &defaultOutAddr,
                                        dispatch_get_main_queue(),
                                        self.audioSystemListenerBlock);

    [self refreshAudioDeviceListeners];
}

- (void)refreshAudioDeviceListeners {
    if (!self.audioDeviceListenerBlock) return;
    AudioObjectPropertyAddress runningAddr = {
        kAudioDevicePropertyDeviceIsRunningSomewhere,
        kAudioObjectPropertyScopeWildcard,
        kAudioObjectPropertyElementMain,
    };
    for (NSNumber *oldDev in self.watchedAudioDevices) {
        AudioObjectRemovePropertyListenerBlock(static_cast<AudioDeviceID>(oldDev.unsignedIntValue),
                                               &runningAddr,
                                               dispatch_get_main_queue(),
                                               self.audioDeviceListenerBlock);
    }

    NSArray<NSNumber *> *currentDevices = enumerate_audio_output_devices();
    for (NSNumber *dev in currentDevices) {
        AudioObjectAddPropertyListenerBlock(static_cast<AudioDeviceID>(dev.unsignedIntValue),
                                            &runningAddr,
                                            dispatch_get_main_queue(),
                                            self.audioDeviceListenerBlock);
    }
    self.watchedAudioDevices = currentDevices;
}

- (void)removeAudioOutputListeners {
    if (self.audioDeviceListenerBlock) {
        AudioObjectPropertyAddress runningAddr = {
            kAudioDevicePropertyDeviceIsRunningSomewhere,
            kAudioObjectPropertyScopeWildcard,
            kAudioObjectPropertyElementMain,
        };
        for (NSNumber *dev in self.watchedAudioDevices) {
            AudioObjectRemovePropertyListenerBlock(static_cast<AudioDeviceID>(dev.unsignedIntValue),
                                                   &runningAddr,
                                                   dispatch_get_main_queue(),
                                                   self.audioDeviceListenerBlock);
        }
        self.watchedAudioDevices = @[];
        self.audioDeviceListenerBlock = nil;
    }

    if (self.audioSystemListenerBlock) {
        AudioObjectPropertyAddress devicesAddr = {
            kAudioHardwarePropertyDevices,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain,
        };
        AudioObjectPropertyAddress defaultOutAddr = {
            kAudioHardwarePropertyDefaultOutputDevice,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain,
        };
        AudioObjectRemovePropertyListenerBlock(kAudioObjectSystemObject,
                                               &devicesAddr,
                                               dispatch_get_main_queue(),
                                               self.audioSystemListenerBlock);
        AudioObjectRemovePropertyListenerBlock(kAudioObjectSystemObject,
                                               &defaultOutAddr,
                                               dispatch_get_main_queue(),
                                               self.audioSystemListenerBlock);
        self.audioSystemListenerBlock = nil;
    }
}

- (void)handleAudioOutputStateChanged {
    if (!self.running || !self.nowPlayingStatusItem) return;

    BOOL running = is_any_audio_output_running();
    __weak NoLiveDaemonController *weakSelf = self;

    if (running) {
        [self cancelNowPlayingHideTimer];
        if (!self.nowPlayingStatusItem.visible && !self.nowPlayingShowDebounceTimer) {
            // Brief 600ms debounce avoids flashing the icon on short system notification sounds.
            dispatch_source_t timer =
                dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
            dispatch_source_set_timer(timer,
                                      dispatch_time(DISPATCH_TIME_NOW, 600 * NSEC_PER_MSEC),
                                      DISPATCH_TIME_FOREVER,
                                      50 * NSEC_PER_MSEC);
            dispatch_source_set_event_handler(timer, ^{
                NoLiveDaemonController *strongSelf = weakSelf;
                if (!strongSelf) return;
                [strongSelf cancelNowPlayingShowTimer];
                if (strongSelf.running && strongSelf.nowPlayingStatusItem &&
                    is_any_audio_output_running()) {
                    strongSelf.nowPlayingStatusItem.visible = YES;
                    [strongSelf logInfo:@"audio output active; showing Now Playing icon"];
                }
            });
            dispatch_resume(timer);
            self.nowPlayingShowDebounceTimer = timer;
        }
    } else {
        [self cancelNowPlayingShowTimer];
        if (self.nowPlayingStatusItem.visible && !self.liftedForNowPlaying &&
            !self.nowPlayingHideDelayTimer) {
            // Linger 10s after pause/stop so users can still scrub or resume, then hide cleanly.
            dispatch_source_t timer =
                dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
            dispatch_source_set_timer(timer,
                                      dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)),
                                      DISPATCH_TIME_FOREVER,
                                      500 * NSEC_PER_MSEC);
            dispatch_source_set_event_handler(timer, ^{
                NoLiveDaemonController *strongSelf = weakSelf;
                if (!strongSelf) return;
                [strongSelf cancelNowPlayingHideTimer];
                if (strongSelf.running && strongSelf.nowPlayingStatusItem &&
                    !strongSelf.liftedForNowPlaying && !is_any_audio_output_running()) {
                    strongSelf.nowPlayingStatusItem.visible = NO;
                    [strongSelf logInfo:@"audio output idle; hiding Now Playing icon"];
                }
            });
            dispatch_resume(timer);
            self.nowPlayingHideDelayTimer = timer;
        }
    }
}

- (void)handleNowPlayingButtonAction:(id)sender {
    (void)sender;
    NSEvent *event = NSApp.currentEvent;
    BOOL isRightClick = event && (event.type == NSEventTypeRightMouseUp ||
                                  (event.modifierFlags & NSEventModifierFlagControl) != 0);
    if (isRightClick || !AXIsProcessTrusted()) {
        [self showNowPlayingFallbackMenu];
        return;
    }

    if (self.liftedForNowPlaying) {
        [self finishNowPlayingSessionWithReason:@"toggled"];
        return;
    }

    CGPoint clickPt = CGPointZero;
    CGEventRef probe = CGEventCreate(nullptr);
    if (probe) {
        clickPt = CGEventGetLocation(probe);
        CFRelease(probe);
    }
    [self beginNowPlayingPassthroughNearPoint:clickPt];
}

- (void)showNowPlayingFallbackMenu {
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"NoLive Now Playing"];
    if (AXIsProcessTrusted()) {
        NSMenuItem *openItem =
            [[NSMenuItem alloc] initWithTitle:@"Open Now Playing"
                                       action:@selector(menuOpenNowPlaying:)
                                keyEquivalent:@""];
        openItem.target = self;
        [menu addItem:openItem];
    } else {
        NSMenuItem *grantItem =
            [[NSMenuItem alloc] initWithTitle:@"Grant Access for 1-Click Now Playing…"
                                       action:@selector(menuGrantAccess:)
                                keyEquivalent:@""];
        grantItem.target = self;
        [menu addItem:grantItem];
    }

    NSMenuItem *revealItem =
        [[NSMenuItem alloc] initWithTitle:@"Reveal Native Menu Bar (10s)"
                                   action:@selector(menuRevealNativeBarTemporarily:)
                            keyEquivalent:@""];
    revealItem.target = self;
    [menu addItem:revealItem];

    if (self.nowPlayingStatusItem) {
        self.nowPlayingStatusItem.menu = menu;
        [self.nowPlayingStatusItem.button performClick:nil];
        self.nowPlayingStatusItem.menu = nil;
    }
}

- (void)menuOpenNowPlaying:(id)sender {
    (void)sender;
    CGPoint clickPt = CGPointZero;
    CGEventRef probe = CGEventCreate(nullptr);
    if (probe) {
        clickPt = CGEventGetLocation(probe);
        CFRelease(probe);
    }
    [self beginNowPlayingPassthroughNearPoint:clickPt];
}

- (void)menuGrantAccess:(id)sender {
    (void)sender;
    NSDictionary *opts = @{(__bridge id)kAXTrustedCheckOptionPrompt : @YES};
    AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts);
    NSURL *url = [NSURL URLWithString:
        @"x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility"];
    if (url) {
        [[NSWorkspace sharedWorkspace] openURL:url];
    }
}

- (void)menuRevealNativeBarTemporarily:(id)sender {
    (void)sender;
    if (!self.running || !self.hideMenubar) return;
    [self cancelNowPlayingWatchTimer];
    self.nowPlayingSessionID += 1;
    uint64_t sid = self.nowPlayingSessionID;
    self.liftedForNowPlaying = YES;
    self.temporarilyLifted = YES;
    self.generation += 1;

    if (self.activeAssertion) {
        [self invalidateAssertion:self.activeAssertion];
        self.activeAssertion = nil;
    }
    [self logInfo:@"temporarily revealed native menu bar for 10s"];

    __weak NoLiveDaemonController *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        NoLiveDaemonController *strongSelf = weakSelf;
        if (strongSelf && strongSelf.nowPlayingSessionID == sid) {
            [strongSelf finishNowPlayingSessionWithReason:@"reveal-timeout"];
        }
    });
}

- (void)cancelNowPlayingWatchTimer {
    if (self.nowPlayingWatchTimer) {
        dispatch_source_cancel(self.nowPlayingWatchTimer);
        self.nowPlayingWatchTimer = nil;
    }
}

- (void)finishNowPlayingSessionWithReason:(NSString *)reason {
    [self cancelNowPlayingWatchTimer];
    if (!self.liftedForNowPlaying) return;
    self.liftedForNowPlaying = NO;
    self.sawNowPlayingPopover = NO;
    self.triedNowPlayingFallbackClick = NO;
    self.hasNowPlayingTargetPoint = NO;
    self.temporarilyLifted = NO;
    [self logInfo:[NSString stringWithFormat:@"restoring menu bar hiding after Now Playing (%@)", reason]];
    if (self.running && self.hideMenubar) {
        [self applyRestrictionForce:YES];
    }
    [self handleAudioOutputStateChanged];
}

- (void)beginNowPlayingPassthroughNearPoint:(CGPoint)nearPoint {
    if (!self.running || !self.hideMenubar) return;
    [self cancelNowPlayingWatchTimer];

    self.nowPlayingSessionID += 1;
    uint64_t sid = self.nowPlayingSessionID;
    self.nowPlayingBaselineWindows = snapshot_popover_window_numbers();
    self.nowPlayingLiftStart = CFAbsoluteTimeGetCurrent();
    self.liftedForNowPlaying = YES;
    self.sawNowPlayingPopover = NO;
    self.triedNowPlayingFallbackClick = NO;
    self.hasNowPlayingTargetPoint = NO;
    self.temporarilyLifted = YES;
    self.generation += 1;

    if (self.activeAssertion) {
        [self invalidateAssertion:self.activeAssertion];
        self.activeAssertion = nil;
    }

    [self attemptOpenNowPlayingForSession:sid nearPoint:nearPoint attempt:0];
}

- (void)attemptOpenNowPlayingForSession:(uint64_t)sid
                              nearPoint:(CGPoint)nearPoint
                                attempt:(int)attempt {
    if (!self.running || !self.liftedForNowPlaying || self.nowPlayingSessionID != sid) return;

    int64_t delayMs = (attempt == 0) ? 55 : ((attempt == 1) ? 75 : 100);
    __weak NoLiveDaemonController *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delayMs * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
        NoLiveDaemonController *strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.running || !strongSelf.liftedForNowPlaying ||
            strongSelf.nowPlayingSessionID != sid) {
            return;
        }

        NSArray<NSDictionary *> *matches =
            find_menubar_elements(@"com.apple.menuextra.now-playing", nil);
        BOOL usedFallback = NO;

        if (matches.count == 0 && attempt < 2) {
            [strongSelf attemptOpenNowPlayingForSession:sid
                                              nearPoint:nearPoint
                                                attempt:attempt + 1];
            return;
        }

        if (matches.count == 0) {
            // No standalone Now Playing item active right now — fall back to Control Center.
            matches = find_menubar_elements(@"com.apple.menuextra.controlcenter",
                                            @"com.apple.menuextra.controlcenter-");
            usedFallback = YES;
        }

        NSDictionary *chosen = pick_closest_match(matches, nearPoint);
        if (!chosen) {
            [strongSelf finishNowPlayingSessionWithReason:@"item-not-found"];
            return;
        }

        CGRect targetFrame = CGRectZero;
        [(NSValue *)chosen[@"frame"] getValue:&targetFrame];
        CGPoint center = CGPointMake(CGRectGetMidX(targetFrame), CGRectGetMidY(targetFrame));
        strongSelf.nowPlayingTargetPoint = center;
        strongSelf.hasNowPlayingTargetPoint = YES;

        AXUIElementRef targetEl = (__bridge AXUIElementRef)chosen[@"element"];
        AXError pressErr = AXUIElementPerformAction(targetEl, kAXPressAction);
        if (pressErr != kAXErrorSuccess) {
            strongSelf.triedNowPlayingFallbackClick = YES;
            post_synthetic_left_click(center);
        }

        [strongSelf logInfo:[NSString stringWithFormat:@"triggered %@ (AXPress=%d)",
                             usedFallback ? @"Control Center (fallback)" : @"Now Playing",
                             (int)pressErr]];
        [strongSelf startNowPlayingPopoverWatcherForSession:sid];
    });
}

- (void)startNowPlayingPopoverWatcherForSession:(uint64_t)sid {
    [self cancelNowPlayingWatchTimer];
    __weak NoLiveDaemonController *weakSelf = self;
    dispatch_source_t timer =
        dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer,
                              dispatch_time(DISPATCH_TIME_NOW, 120 * NSEC_PER_MSEC),
                              120 * NSEC_PER_MSEC,
                              25 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(timer, ^{
        NoLiveDaemonController *strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.running || !strongSelf.liftedForNowPlaying ||
            strongSelf.nowPlayingSessionID != sid) {
            if (strongSelf) [strongSelf cancelNowPlayingWatchTimer];
            return;
        }

        NSSet<NSNumber *> *current = snapshot_popover_window_numbers();
        BOOL hasNewPopover = NO;
        for (NSNumber *winNum in current) {
            if (![strongSelf.nowPlayingBaselineWindows containsObject:winNum]) {
                hasNewPopover = YES;
                break;
            }
        }

        CFTimeInterval elapsed = CFAbsoluteTimeGetCurrent() - strongSelf.nowPlayingLiftStart;
        if (hasNewPopover) {
            strongSelf.sawNowPlayingPopover = YES;
            if (elapsed > 600.0) {
                [strongSelf finishNowPlayingSessionWithReason:@"max-duration"];
            }
            return;
        }

        if (strongSelf.sawNowPlayingPopover) {
            // Popover was open and has now been dismissed.
            [strongSelf finishNowPlayingSessionWithReason:@"popover-closed"];
            return;
        }

        // If AXPress returned success without actually opening a popover, fall back once to synthetic click.
        if (!strongSelf.triedNowPlayingFallbackClick &&
            strongSelf.hasNowPlayingTargetPoint &&
            elapsed >= 0.35) {
            strongSelf.triedNowPlayingFallbackClick = YES;
            post_synthetic_left_click(strongSelf.nowPlayingTargetPoint);
            return;
        }

        if (elapsed >= 2.2) {
            [strongSelf finishNowPlayingSessionWithReason:@"no-popover-opened"];
        }
    });
    dispatch_resume(timer);
    self.nowPlayingWatchTimer = timer;
}

@end

// ---------------------------------------------------------------------------
// C ABI Exports for Rust
// ---------------------------------------------------------------------------

typedef void (*NoLiveClientCallback)(const char *client_id,
                                     const char *display_name,
                                     bool hidden,
                                     void *ctx);

extern "C" {

bool nolive_live_activity_api_available(void) {
    @autoreleasepool {
        const auto &api = lib_accessibility_api();
        return api.get_hidden != nullptr && api.set_hidden != nullptr;
    }
}

bool nolive_menubar_api_available(void) {
    @autoreleasepool {
        return menubar_framework_available() ? true : false;
    }
}

bool nolive_is_ax_trusted(void) {
    @autoreleasepool {
        return AXIsProcessTrusted() ? true : false;
    }
}

bool nolive_request_ax_access(void) {
    @autoreleasepool {
        NSDictionary *opts = @{(__bridge id)kAXTrustedCheckOptionPrompt : @YES};
        BOOL trusted = AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts);
        NSURL *url = [NSURL URLWithString:
            @"x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility"];
        if (url) {
            [[NSWorkspace sharedWorkspace] openURL:url];
        }
        return trusted ? true : false;
    }
}

void nolive_macos_version(char *buf, size_t cap) {
    if (!buf || cap == 0) return;
    @autoreleasepool {
        NSString *ver = [NSProcessInfo processInfo].operatingSystemVersionString ?: @"unknown";
        strlcpy(buf, ver.UTF8String, cap);
    }
}

void nolive_bundle_identifier(char *buf, size_t cap) {
    if (!buf || cap == 0) return;
    @autoreleasepool {
        NSString *bid = NSBundle.mainBundle.bundleIdentifier ?: @"";
        strlcpy(buf, bid.UTF8String, cap);
    }
}

bool nolive_live_activity_is_hidden(const char *client_id) {
    if (!client_id || client_id[0] == '\0') return false;
    @autoreleasepool {
        const auto &api = lib_accessibility_api();
        if (!api.get_hidden) return false;
        NSString *s = [NSString stringWithUTF8String:client_id];
        if (!s) return false;
        return api.get_hidden((__bridge CFStringRef)s);
    }
}

bool nolive_live_activity_set_hidden(const char *client_id, bool hidden) {
    if (!client_id || client_id[0] == '\0') return false;
    @autoreleasepool {
        const auto &api = lib_accessibility_api();
        if (!api.set_hidden) return false;
        NSString *s = [NSString stringWithUTF8String:client_id];
        if (!s) return false;
        return api.set_hidden((__bridge CFStringRef)s, hidden);
    }
}

void nolive_enumerate_clients(NoLiveClientCallback cb, void *ctx) {
    if (!cb) return;
    @autoreleasepool {
        const auto &api = lib_accessibility_api();
        NSDictionary<NSString *, NSString *> *clients = collect_detected_clients();
        NSArray<NSString *> *sortedIDs = [clients.allKeys
            sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
                NSComparisonResult cmp = [clients[a] localizedCaseInsensitiveCompare:clients[b]];
                if (cmp != NSOrderedSame) return cmp;
                return [a compare:b];
            }];

        for (NSString *clientID in sortedIDs) {
            NSString *name = clients[clientID] ?: clientID;
            bool hidden = api.get_hidden ? api.get_hidden((__bridge CFStringRef)clientID) : false;
            cb(clientID.UTF8String, name.UTF8String, hidden, ctx);
        }
    }
}

int32_t nolive_daemon_run(const NoLiveDaemonConfig *cfg) {
    if (!cfg) return 1;
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        NoLiveDaemonController *controller = [[NoLiveDaemonController alloc] initWithConfig:cfg];
        app.delegate = controller;
        [app run];
        return 0;
    }
}

} // extern "C"
