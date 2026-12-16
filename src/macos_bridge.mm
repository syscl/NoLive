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
#include <fcntl.h>
#include <notify.h>
#include <sys/stat.h>
#include <unistd.h>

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

static NSArray<NSDictionary *> *find_menubar_elements(NSString *exactID,
                                                      NSString *prefixID,
                                                      AXError * _Nullable outRootErr = nullptr) {
    if (outRootErr) *outRootErr = kAXErrorSuccess;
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

    if (outRootErr) {
        CFTypeRef probe = nullptr;
        AXError err = AXUIElementCopyAttributeValue(appEl, kAXChildrenAttribute, &probe);
        if (probe) CFRelease(probe);
        *outRootErr = err;
    }

    NSMutableArray<NSDictionary *> *matches = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    walk_menubar_elements(appEl, 0, exactID, prefixID, matches, seen);
    CFRelease(appEl);
    return matches;
}

static NSArray<NSValue *> *menu_bar_clock_frames(AXError * _Nullable outRootErr) {
    NSArray<NSDictionary *> *matches =
        find_menubar_elements(@"com.apple.menuextra.clock", nil, outRootErr);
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

static NSString *const kFocusBookmarkDefaultsKey = @"NoLiveFocusDatabaseBookmark";

enum class NoLiveFocusStatus : int32_t {
    Unavailable = 0,
    Inactive = 1,
    Active = 2,
};

struct NoLiveFocusSnapshot {
    NoLiveFocusStatus status = NoLiveFocusStatus::Unavailable;
    NSString *modeName = nil;
    NSString *symbolName = nil;
};

static NSURL *focus_db_directory_url() {
    NSString *home = NSHomeDirectory();
    return [NSURL fileURLWithPath:[home stringByAppendingPathComponent:@"Library/DoNotDisturb/DB"]
                      isDirectory:YES];
}

static NSURL * _Nullable activate_stored_focus_bookmark() {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults synchronize];
    NSData *bookmarkData = [defaults dataForKey:kFocusBookmarkDefaultsKey];
    if (!bookmarkData) return nil;

    BOOL isStale = NO;
    NSError *err = nil;
    NSURL *url = [NSURL URLByResolvingBookmarkData:bookmarkData
                                           options:NSURLBookmarkResolutionWithSecurityScope
                                     relativeToURL:nil
                               bookmarkDataIsStale:&isStale
                                             error:&err];
    if (!url) {
        url = [NSURL URLByResolvingBookmarkData:bookmarkData
                                        options:0
                                  relativeToURL:nil
                            bookmarkDataIsStale:&isStale
                                          error:&err];
    }
    if (!url) return nil;

    [url startAccessingSecurityScopedResource];
    if (isStale) {
        NSData *refreshed = [url bookmarkDataWithOptions:NSURLBookmarkCreationWithSecurityScope
                          includingResourceValuesForKeys:nil
                                           relativeToURL:nil
                                                   error:nil];
        if (!refreshed) {
            refreshed = [url bookmarkDataWithOptions:0
                      includingResourceValuesForKeys:nil
                                       relativeToURL:nil
                                               error:nil];
        }
        if (refreshed) {
            [defaults setObject:refreshed forKey:kFocusBookmarkDefaultsKey];
            [defaults synchronize];
        }
    }
    return url;
}

static BOOL request_focus_db_folder_via_panel() {
    NSURL *targetDir = focus_db_directory_url();
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = NO;
    panel.canChooseDirectories = YES;
    panel.allowsMultipleSelection = NO;
    panel.canCreateDirectories = NO;
    panel.directoryURL = [targetDir URLByDeletingLastPathComponent];
    panel.title = @"Allow Access to Focus";
    panel.message = @"Select the “DB” folder so NoLive can show your active Focus Mode icon. NoLive receives read-only access to this folder only.";
    panel.prompt = @"Allow Access";

    [NSApp activateIgnoringOtherApps:YES];
    NSModalResponse response = [panel runModal];
    if (response != NSModalResponseOK || !panel.URL) {
        return NO;
    }

    NSURL *picked = panel.URL.URLByStandardizingPath;
    if (![picked.path isEqualToString:targetDir.URLByStandardizingPath.path]) {
        return NO;
    }

    NSData *bookmark = [picked bookmarkDataWithOptions:NSURLBookmarkCreationWithSecurityScope
                        includingResourceValuesForKeys:nil
                                         relativeToURL:nil
                                                 error:nil];
    if (!bookmark) {
        bookmark = [picked bookmarkDataWithOptions:0
                    includingResourceValuesForKeys:nil
                                     relativeToURL:nil
                                             error:nil];
    }
    if (bookmark) {
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        [defaults setObject:bookmark forKey:kFocusBookmarkDefaultsKey];
        [defaults synchronize];
    }

    [picked startAccessingSecurityScopedResource];
    NSString *assertionsPath = [targetDir.path stringByAppendingPathComponent:@"Assertions.json"];
    BOOL readable = [[NSFileManager defaultManager] isReadableFileAtPath:assertionsPath];
    [picked stopAccessingSecurityScopedResource];
    return readable;
}

static NoLiveFocusSnapshot parse_focus_db_data(NSData * _Nullable configData,
                                               NSData * _Nullable assertionsData) {
    NoLiveFocusSnapshot result;
    if (!configData || !assertionsData) return result;

    id configRootObj = [NSJSONSerialization JSONObjectWithData:configData options:0 error:nil];
    id assertRootObj = [NSJSONSerialization JSONObjectWithData:assertionsData options:0 error:nil];
    if (![configRootObj isKindOfClass:[NSDictionary class]] ||
        ![assertRootObj isKindOfClass:[NSDictionary class]]) {
        return result;
    }

    NSDictionary *configRoot = (NSDictionary *)configRootObj;
    NSDictionary *assertRoot = (NSDictionary *)assertRootObj;
    id configPartitionsObj = configRoot[@"data"];
    id assertPartitionsObj = assertRoot[@"data"];
    if (![configPartitionsObj isKindOfClass:[NSArray class]] ||
        ![assertPartitionsObj isKindOfClass:[NSArray class]]) {
        return result;
    }

    // Build modeIdentifier -> {name, symbol} lookup from ModeConfigurations.json
    NSMutableDictionary<NSString *, NSDictionary<NSString *, NSString *> *> *modesByID =
        [NSMutableDictionary dictionary];
    for (id partObj in (NSArray *)configPartitionsObj) {
        if (![partObj isKindOfClass:[NSDictionary class]]) continue;
        id modeConfigsObj = ((NSDictionary *)partObj)[@"modeConfigurations"];
        if (![modeConfigsObj isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *modeConfigs = (NSDictionary *)modeConfigsObj;
        for (id keyObj in modeConfigs) {
            id entryObj = modeConfigs[keyObj];
            if (![entryObj isKindOfClass:[NSDictionary class]]) continue;
            id modeObj = ((NSDictionary *)entryObj)[@"mode"];
            if (![modeObj isKindOfClass:[NSDictionary class]]) continue;
            NSDictionary *mode = (NSDictionary *)modeObj;
            id identObj = mode[@"modeIdentifier"];
            id nameObj = mode[@"name"];
            if (![identObj isKindOfClass:[NSString class]] ||
                ![nameObj isKindOfClass:[NSString class]]) {
                continue;
            }
            NSString *ident = (NSString *)identObj;
            NSString *name = [(NSString *)nameObj
                stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (ident.length == 0 || name.length == 0) continue;
            id symObj = mode[@"symbolImageName"];
            NSString *sym = [symObj isKindOfClass:[NSString class]] ? (NSString *)symObj : @"";
            modesByID[ident] = @{@"name": name, @"symbol": sym};
        }
    }

    // Inspect ONLY storeAssertionRecords (never storeInvalidationRecords, which hold ended sessions).
    NSString *activeModeID = nil;
    for (id partObj in (NSArray *)assertPartitionsObj) {
        if (![partObj isKindOfClass:[NSDictionary class]]) continue;
        id recordsObj = ((NSDictionary *)partObj)[@"storeAssertionRecords"];
        if (!recordsObj) continue;
        if (![recordsObj isKindOfClass:[NSArray class]]) {
            return result; // Unrecognized schema
        }
        for (id recObj in (NSArray *)recordsObj) {
            if (![recObj isKindOfClass:[NSDictionary class]]) continue;
            NSDictionary *rec = (NSDictionary *)recObj;
            id assertionObj = rec[@"assertion"] ?: rec;
            if (![assertionObj isKindOfClass:[NSDictionary class]]) continue;
            id detailsObj = ((NSDictionary *)assertionObj)[@"assertionDetails"];
            if (![detailsObj isKindOfClass:[NSDictionary class]]) continue;
            id modeIDObj = ((NSDictionary *)detailsObj)[@"assertionDetailsModeIdentifier"];
            if ([modeIDObj isKindOfClass:[NSString class]] && ((NSString *)modeIDObj).length > 0) {
                activeModeID = (NSString *)modeIDObj;
                break;
            }
        }
        if (activeModeID) break;
    }

    if (!activeModeID) {
        result.status = NoLiveFocusStatus::Inactive;
        return result;
    }

    result.status = NoLiveFocusStatus::Active;
    NSDictionary<NSString *, NSString *> *meta = modesByID[activeModeID];
    result.modeName = (meta && meta[@"name"].length > 0) ? meta[@"name"] : @"Focus";
    result.symbolName = (meta && meta[@"symbol"].length > 0) ? meta[@"symbol"] : @"moon.fill";
    return result;
}

static NoLiveFocusSnapshot read_current_focus_snapshot() {
    NSURL *dir = focus_db_directory_url();
    NSURL *cfgURL = [dir URLByAppendingPathComponent:@"ModeConfigurations.json"];
    NSURL *assertURL = [dir URLByAppendingPathComponent:@"Assertions.json"];
    NSData *cfgData = [NSData dataWithContentsOfURL:cfgURL options:NSDataReadingMappedIfSafe error:nil];
    NSData *assertData = [NSData dataWithContentsOfURL:assertURL options:NSDataReadingMappedIfSafe error:nil];
    return parse_focus_db_data(cfgData, assertData);
}

static NSString * _Nullable copy_ax_string_attr(AXUIElementRef element, CFStringRef attr) {
    CFTypeRef val = nullptr;
    if (AXUIElementCopyAttributeValue(element, attr, &val) == kAXErrorSuccess && val) {
        id obj = CFBridgingRelease(val);
        if ([obj isKindOfClass:[NSString class]]) {
            return (NSString *)obj;
        }
    }
    return nil;
}

static NSArray<NSString *> *copy_ax_action_names(AXUIElementRef element) {
    CFArrayRef names = nullptr;
    if (AXUIElementCopyActionNames(element, &names) == kAXErrorSuccess && names) {
        id obj = CFBridgingRelease(names);
        if ([obj isKindOfClass:[NSArray class]]) {
            return (NSArray<NSString *> *)obj;
        }
    }
    return @[];
}

static BOOL get_ax_element_frame(AXUIElementRef element, CGRect *outFrame) {
    CFTypeRef posVal = nullptr;
    CFTypeRef sizeVal = nullptr;
    AXError posErr = AXUIElementCopyAttributeValue(element, kAXPositionAttribute, &posVal);
    AXError sizeErr = AXUIElementCopyAttributeValue(element, kAXSizeAttribute, &sizeVal);
    BOOL ok = NO;
    if (posErr == kAXErrorSuccess && sizeErr == kAXErrorSuccess && posVal && sizeVal) {
        CGPoint pt = CGPointZero;
        CGSize sz = CGSizeZero;
        if (CFGetTypeID(posVal) == AXValueGetTypeID() &&
            CFGetTypeID(sizeVal) == AXValueGetTypeID() &&
            AXValueGetValue(static_cast<AXValueRef>(posVal), kAXValueTypeCGPoint, &pt) &&
            AXValueGetValue(static_cast<AXValueRef>(sizeVal), kAXValueTypeCGSize, &sz) &&
            sz.width > 0 && sz.height > 0) {
            if (outFrame) {
                *outFrame = CGRectMake(pt.x, pt.y, sz.width, sz.height);
            }
            ok = YES;
        }
    }
    if (posVal) CFRelease(posVal);
    if (sizeVal) CFRelease(sizeVal);
    return ok;
}

static BOOL string_contains_ci(NSString * _Nullable haystack, NSString *needle) {
    if (!haystack || haystack.length == 0) return NO;
    return [haystack rangeOfString:needle options:NSCaseInsensitiveSearch].location != NSNotFound;
}

static void walk_now_playing_candidates(AXUIElementRef element,
                                        int depth,
                                        int *visitedBudget,
                                        NSMutableArray<NSDictionary *> *matches,
                                        NSMutableArray<NSString *> * _Nullable debugDump,
                                        NSMutableSet<NSString *> *seen) {
    if (!element || depth > 12 || !visitedBudget || *visitedBudget <= 0) return;
    *visitedBudget -= 1;

    NSString *role = copy_ax_string_attr(element, kAXRoleAttribute);
    NSString *ident = copy_ax_string_attr(element, CFSTR("AXIdentifier"));
    NSString *subrole = copy_ax_string_attr(element, kAXSubroleAttribute);
    NSString *desc = copy_ax_string_attr(element, kAXDescriptionAttribute);
    NSString *title = copy_ax_string_attr(element, kAXTitleAttribute);

    CGRect rect = CGRectZero;
    BOOL hasFrame = get_ax_element_frame(element, &rect);
    BOOL inMenuBarBand = hasFrame && rect.origin.y <= 64.0 && rect.size.height <= 64.0;

    if (debugDump && inMenuBarBand &&
        (ident.length > 0 || subrole.length > 0 || desc.length > 0 || title.length > 0)) {
        [debugDump addObject:[NSString stringWithFormat:
                              @"d=%d role=%@ sub=%@ id=%@ desc=%@ title=%@ frame=(%.0f,%.0f %.0fx%.0f)",
                              depth, role ?: @"", subrole ?: @"",
                              ident ?: @"", desc ?: @"", title ?: @"",
                              rect.origin.x, rect.origin.y, rect.size.width, rect.size.height]];
    }

    BOOL isExcluded =
        string_contains_ci(ident, @"io.nolive.") ||
        string_contains_ci(ident, @"NoLive") ||
        string_contains_ci(desc, @"NoLive") ||
        string_contains_ci(title, @"NoLive") ||
        string_contains_ci(ident, @"AXVisualSupport") ||
        string_contains_ci(ident, @"DisplayInUse") ||
        string_contains_ci(ident, @"com.apple.menuextra.clock") ||
        string_contains_ci(ident, @"com.apple.menuextra.controlcenter") ||
        string_contains_ci(ident, @"BentoBox") ||
        string_contains_ci(desc, @"Protection Override") ||
        string_contains_ci(desc, @"Accessibility") ||
        string_contains_ci(desc, @"Control Center") ||
        string_contains_ci(title, @"Protection Override");

    if (!isExcluded && inMenuBarBand) {
        NSArray<NSString *> *actions = copy_ax_action_names(element);
        BOOL hasExpandAction = [actions containsObject:@"expandLiveActivity"];
        BOOL isNowPlaying =
            [ident isEqualToString:@"com.apple.menuextra.now-playing"] ||
            [subrole isEqualToString:@"AXLiveActivity"] ||
            hasExpandAction ||
            (ident && [ident hasPrefix:@"live-activity-pill-"]) ||
            string_contains_ci(ident, @"live-activity") ||
            string_contains_ci(ident, @"liveActivity") ||
            string_contains_ci(ident, @"now-playing") ||
            string_contains_ci(ident, @"nowplaying") ||
            string_contains_ci(ident, @"MediaRemote") ||
            string_contains_ci(desc, @"Now Playing") ||
            string_contains_ci(title, @"Now Playing");

        if (isNowPlaying) {
            NSString *key = [NSString stringWithFormat:@"%d_%d_%d",
                             (int)rect.origin.x, (int)rect.origin.y, (int)rect.size.width];
            if (![seen containsObject:key]) {
                [seen addObject:key];
                [matches addObject:@{
                    @"element": (__bridge id)element,
                    @"frame": [NSValue valueWithBytes:&rect objCType:@encode(CGRect)],
                    @"identifier": ident ?: @"",
                    @"subrole": subrole ?: @"",
                    @"actions": actions,
                }];
            }
            return;
        }
    }

    auto visitAttr = ^(CFStringRef attr) {
        CFTypeRef val = nullptr;
        if (AXUIElementCopyAttributeValue(element, attr, &val) != kAXErrorSuccess || !val) return;
        id obj = CFBridgingRelease(val);
        if ([obj isKindOfClass:[NSArray class]]) {
            for (id child in (NSArray *)obj) {
                walk_now_playing_candidates((__bridge AXUIElementRef)child,
                                            depth + 1,
                                            visitedBudget,
                                            matches,
                                            debugDump,
                                            seen);
            }
        } else if (CFGetTypeID((__bridge CFTypeRef)obj) == AXUIElementGetTypeID()) {
            walk_now_playing_candidates((__bridge AXUIElementRef)obj,
                                        depth + 1,
                                        visitedBudget,
                                        matches,
                                        debugDump,
                                        seen);
        }
    };

    if (depth == 0) {
        visitAttr(kAXChildrenAttribute);
        visitAttr(kAXExtrasMenuBarAttribute);
        visitAttr(kAXWindowsAttribute);
    } else {
        visitAttr(kAXChildrenAttribute);
    }
}

static NSArray<NSDictionary *> *find_now_playing_live_activity_candidates(
    NSMutableArray<NSString *> * _Nullable debugDump) {
    NSRunningApplication *agent = nil;
    for (NSRunningApplication *running in [NSWorkspace sharedWorkspace].runningApplications) {
        if ([running.bundleIdentifier isEqualToString:@"com.apple.MenuBarAgent"]) {
            agent = running;
            break;
        }
    }
    if (!agent) return @[];

    AXUIElementRef appEl = AXUIElementCreateApplication(agent.processIdentifier);
    if (!appEl) return @[];
    AXUIElementSetMessagingTimeout(appEl, 0.3f);

    NSMutableArray<NSDictionary *> *matches = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    int budget = 600;
    walk_now_playing_candidates(appEl, 0, &budget, matches, debugDump, seen);
    CFRelease(appEl);
    return matches;
}

static BOOL walk_is_live_activity_expanded(AXUIElementRef element, int depth) {
    if (!element || depth > 8) return NO;

    NSString *ident = copy_ax_string_attr(element, CFSTR("AXIdentifier"));
    if ([ident isEqualToString:@"live-activity-expanded"] ||
        [ident isEqualToString:@"av-module-expanded"]) {
        return YES;
    }

    NSString *role = copy_ax_string_attr(element, kAXRoleAttribute);
    if ([role isEqualToString:@"AXPopover"] || [role isEqualToString:@"AXSheet"]) {
        CGRect rect = CGRectZero;
        if (get_ax_element_frame(element, &rect) &&
            rect.size.width >= 150.0 && rect.size.height >= 75.0) {
            return YES;
        }
    }

    auto visitList = ^BOOL(CFStringRef attr) {
        CFTypeRef val = nullptr;
        if (AXUIElementCopyAttributeValue(element, attr, &val) != kAXErrorSuccess || !val) {
            return NO;
        }
        NSArray *items = CFBridgingRelease(val);
        if ([items isKindOfClass:[NSArray class]]) {
            for (id child in items) {
                if (walk_is_live_activity_expanded((__bridge AXUIElementRef)child, depth + 1)) {
                    return YES;
                }
            }
        }
        return NO;
    };

    if (depth == 0 && visitList(kAXWindowsAttribute)) {
        return YES;
    }
    return visitList(kAXChildrenAttribute);
}

static BOOL is_live_activity_expanded_in_agent() {
    NSRunningApplication *agent = nil;
    for (NSRunningApplication *app in [NSWorkspace sharedWorkspace].runningApplications) {
        if ([app.bundleIdentifier isEqualToString:@"com.apple.MenuBarAgent"]) {
            agent = app;
            break;
        }
    }
    if (!agent) return NO;

    AXUIElementRef appEl = AXUIElementCreateApplication(agent.processIdentifier);
    if (!appEl) return NO;
    AXUIElementSetMessagingTimeout(appEl, 0.2f);
    BOOL expanded = walk_is_live_activity_expanded(appEl, 0);
    CFRelease(appEl);
    return expanded;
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
    int32_t normalLevel = CGWindowLevelForKey(kCGNormalWindowLevelKey);
    for (id obj in windows) {
        if (![obj isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *info = (NSDictionary *)obj;
        NSNumber *pidNum = info[(__bridge NSString *)kCGWindowOwnerPID];
        if (!pidNum || pidNum.intValue != ncApp.processIdentifier) continue;
        // Ignore desktop-level widgets hosted by NotificationCenter (layer <= normal).
        NSNumber *layerNum = info[(__bridge NSString *)kCGWindowLayer];
        if (!layerNum || layerNum.intValue <= normalLevel) continue;
        NSNumber *alpha = info[(__bridge NSString *)kCGWindowAlpha];
        if (alpha && alpha.doubleValue <= 0.01) continue;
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
    bool focus_proxy;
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
@property (nonatomic, assign) BOOL focusProxy;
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
@property (nonatomic, assign) uint64_t clockReplaySessionID;
@property (nonatomic, assign) BOOL loggedClockAXDenied;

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

@property (nonatomic, strong, nullable) NSStatusItem *focusStatusItem;
@property (nonatomic, strong, nullable) NSURL *focusScopedURL;
@property (nonatomic, strong, nullable) dispatch_source_t focusPollTimer;
@property (nonatomic, strong, nullable) dispatch_source_t focusDirVnodeSource;
@property (nonatomic, assign) int32_t lastFocusStatus;
@property (nonatomic, copy, nullable) NSString *lastFocusModeName;
@property (nonatomic, copy, nullable) NSString *lastFocusSymbolName;
@property (nonatomic, assign) uint64_t lastAssertionsMtimeSec;
@property (nonatomic, assign) uint64_t lastAssertionsMtimeNsec;
@property (nonatomic, assign) uint64_t lastAssertionsInode;
@property (nonatomic, assign) uint64_t lastAssertionsSize;
@property (nonatomic, assign) BOOL hasLastAssertionsStat;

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
    _focusProxy = cfg->focus_proxy ? YES : NO;
    _verbose = cfg->verbose ? YES : NO;
    _lastFocusStatus = -1;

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
            if (self.focusProxy) {
                [self installFocusStatusItem];
            }
            [self applyRestrictionForce:YES];
        } else {
            [self logError:@"MenuBarClientCore is unavailable on this macOS version."];
        }
    }

    if (self.verbose) {
        [self logInfo:[NSString stringWithFormat:@"daemon active (live_auto_hide=%d, hide_menubar=%d, clock_passthrough=%d, now_playing=%d, focus=%d, ax_trusted=%d)",
                       self.autoHideLiveActivity,
                       self.hideMenubar,
                       self.clockPassthrough,
                       self.nowPlayingProxy,
                       self.focusProxy,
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
    self.clockReplaySessionID += 1;
    self.liftedForNowPlaying = NO;

    [self removeFocusStatusItem];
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

        AXError rootAXErr = kAXErrorSuccess;
        NSArray<NSValue *> *clocks = menu_bar_clock_frames(&rootAXErr);
        if (clocks.count == 0) {
            self.hasClickedClockFrame = NO;
            if (rootAXErr == kAXErrorAPIDisabled && !self.loggedClockAXDenied) {
                self.loggedClockAXDenied = YES;
                [self logError:@"clock passthrough blocked by macOS TCC (MenuBarAgent AX err=-25211, stale signature after rebuild). Remove and re-add /Applications/NoLive.app in System Settings → Privacy & Security → System & App Protection Override."];
            } else if (rootAXErr != kAXErrorSuccess) {
                [self logInfo:[NSString stringWithFormat:@"clock lookup returned 0 elements (AX err=%d)",
                               (int)rootAXErr]];
            }
            return;
        }
        self.loggedClockAXDenied = NO;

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
            [self logInfo:@"clock click ignored: Notification Center is already open"];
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
    self.clockReplaySessionID += 1;
    uint64_t sid = self.clockReplaySessionID;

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

    [self logInfo:@"clock clicked; lifting restriction to replay click"];

    // Stage 1 (fast path): tight 25ms lift + 20ms settle (~45ms total) to minimize
    // any visual flash of hidden Live Activities while still letting MenuBarAgent take the click.
    __weak NoLiveDaemonController *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(25 * NSEC_PER_MSEC)),
                   dispatch_get_main_queue(), ^{
        NoLiveDaemonController *strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.running || strongSelf.clockReplaySessionID != sid) return;

        if (!is_notification_center_open()) {
            post_synthetic_left_click(targetPoint);
        }

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20 * NSEC_PER_MSEC)),
                       dispatch_get_main_queue(), ^{
            NoLiveDaemonController *innerSelf = weakSelf;
            if (!innerSelf || !innerSelf.running || innerSelf.clockReplaySessionID != sid) return;

            innerSelf.temporarilyLifted = NO;
            if (innerSelf.hideMenubar) {
                [innerSelf applyRestrictionForce:YES];
            }

            // Poll briefly to confirm Notification Center opened; if MenuBarAgent missed
            // the fast lift, retry once holding the lift until the panel appears.
            [innerSelf verifyClockReplayOpenedForSession:sid
                                             targetPoint:targetPoint
                                               remaining:6];
        });
    });
}

- (void)verifyClockReplayOpenedForSession:(uint64_t)sid
                              targetPoint:(CGPoint)targetPoint
                                remaining:(int)remaining {
    if (!self.running || self.clockReplaySessionID != sid) return;

    if (is_notification_center_open()) {
        self.replayingClockClick = NO;
        [self logInfo:@"Notification Center opened via clock passthrough"];
        return;
    }

    if (remaining > 0) {
        __weak NoLiveDaemonController *weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(45 * NSEC_PER_MSEC)),
                       dispatch_get_main_queue(), ^{
            NoLiveDaemonController *strongSelf = weakSelf;
            if (strongSelf) {
                [strongSelf verifyClockReplayOpenedForSession:sid
                                                  targetPoint:targetPoint
                                                    remaining:remaining - 1];
            }
        });
        return;
    }

    // Stage 2 fallback: lift again for 110ms, click, and hold until panel appears (up to 700ms).
    [self logInfo:@"clock fast replay did not open panel; retrying with held lift"];
    self.temporarilyLifted = YES;
    self.generation += 1;
    if (self.activeAssertion) {
        [self invalidateAssertion:self.activeAssertion];
        self.activeAssertion = nil;
    }

    __weak NoLiveDaemonController *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(110 * NSEC_PER_MSEC)),
                   dispatch_get_main_queue(), ^{
        NoLiveDaemonController *strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.running || strongSelf.clockReplaySessionID != sid) return;

        if (!is_notification_center_open()) {
            post_synthetic_left_click(targetPoint);
        }
        [strongSelf finishHeldClockReplayForSession:sid remaining:20];
    });
}

- (void)finishHeldClockReplayForSession:(uint64_t)sid remaining:(int)remaining {
    if (!self.running || self.clockReplaySessionID != sid) return;

    BOOL opened = is_notification_center_open();
    if (opened || remaining <= 0) {
        self.temporarilyLifted = NO;
        self.replayingClockClick = NO;
        if (self.hideMenubar) {
            [self applyRestrictionForce:YES];
        }
        [self logInfo:opened
            ? @"Notification Center opened on held-lift retry"
            : @"clock replay timed out waiting for Notification Center"];
        return;
    }

    __weak NoLiveDaemonController *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(35 * NSEC_PER_MSEC)),
                   dispatch_get_main_queue(), ^{
        NoLiveDaemonController *strongSelf = weakSelf;
        if (strongSelf) {
            [strongSelf finishHeldClockReplayForSession:sid remaining:remaining - 1];
        }
    });
}

// MARK: - Stage 4 Now Playing Menu Bar Proxy

- (void)installNowPlayingStatusItem {
    if (self.nowPlayingStatusItem) return;
    NSStatusItem *item =
        [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    item.autosaveName = @"NoLive.NowPlaying";
    NSStatusBarButton *button = item.button;
    if (button) {
        NSImage *img = [NSImage imageWithSystemSymbolName:@"play.circle"
                                 accessibilityDescription:@"NoLive Audio"];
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
        [button setAccessibilityIdentifier:@"io.nolive.now-playing-proxy"];
        [button setAccessibilityLabel:@"NoLive Audio"];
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

    static const int64_t kAttemptDelaysMs[] = {60, 90, 120, 150};
    int64_t delayMs = (attempt < 4) ? kAttemptDelaysMs[attempt] : 150;
    __weak NoLiveDaemonController *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delayMs * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
        NoLiveDaemonController *strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.running || !strongSelf.liftedForNowPlaying ||
            strongSelf.nowPlayingSessionID != sid) {
            return;
        }

        NSMutableArray<NSString *> *debugDump =
            (strongSelf.verbose && attempt == 3) ? [NSMutableArray array] : nil;
        NSArray<NSDictionary *> *matches = find_now_playing_live_activity_candidates(debugDump);

        if (matches.count == 0 && attempt < 3) {
            [strongSelf attemptOpenNowPlayingForSession:sid
                                              nearPoint:nearPoint
                                                attempt:attempt + 1];
            return;
        }

        NSDictionary *chosen = pick_closest_match(matches, nearPoint);
        if (!chosen) {
            if (debugDump.count > 0) {
                [strongSelf logInfo:@"Now Playing Live Activity not found; MenuBarAgent AX elements:"];
                for (NSString *line in debugDump) {
                    [strongSelf logInfo:[NSString stringWithFormat:@"  %@", line]];
                }
            }
            [strongSelf finishNowPlayingSessionWithReason:@"now-playing-not-found"];
            return;
        }

        CGRect targetFrame = CGRectZero;
        [(NSValue *)chosen[@"frame"] getValue:&targetFrame];
        CGPoint center = CGPointMake(CGRectGetMidX(targetFrame), CGRectGetMidY(targetFrame));
        strongSelf.nowPlayingTargetPoint = center;
        strongSelf.hasNowPlayingTargetPoint = YES;

        AXUIElementRef targetEl = (__bridge AXUIElementRef)chosen[@"element"];
        NSArray<NSString *> *actions = chosen[@"actions"];
        CFStringRef actionToRun =
            [actions containsObject:@"expandLiveActivity"]
                ? CFSTR("expandLiveActivity")
                : kAXPressAction;
        AXError pressErr = AXUIElementPerformAction(targetEl, actionToRun);
        if (pressErr != kAXErrorSuccess) {
            strongSelf.triedNowPlayingFallbackClick = YES;
            post_synthetic_left_click(center);
        }

        [strongSelf logInfo:[NSString stringWithFormat:@"triggered Now Playing Live Activity (id=%@, subrole=%@, action=%@, err=%d)",
                             chosen[@"identifier"],
                             chosen[@"subrole"],
                             (__bridge NSString *)actionToRun,
                             (int)pressErr]];
        [strongSelf startNowPlayingPopoverWatcherForSession:sid];
    });
}

- (BOOL)isNowPlayingPopoverCurrentlyOpen {
    NSSet<NSNumber *> *current = snapshot_popover_window_numbers();
    for (NSNumber *winNum in current) {
        if (![self.nowPlayingBaselineWindows containsObject:winNum]) {
            return YES;
        }
    }
    return is_live_activity_expanded_in_agent();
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

        BOOL isOpen = [strongSelf isNowPlayingPopoverCurrentlyOpen];
        CFTimeInterval elapsed = CFAbsoluteTimeGetCurrent() - strongSelf.nowPlayingLiftStart;
        if (isOpen) {
            strongSelf.sawNowPlayingPopover = YES;
            if (elapsed > 600.0) {
                [strongSelf finishNowPlayingSessionWithReason:@"max-duration"];
            }
            return;
        }

        if (strongSelf.sawNowPlayingPopover) {
            [strongSelf finishNowPlayingSessionWithReason:@"popover-closed"];
            return;
        }

        // If AX action didn't visibly expand the pill, re-locate its fresh frame and click once.
        if (!strongSelf.triedNowPlayingFallbackClick && elapsed >= 0.30) {
            strongSelf.triedNowPlayingFallbackClick = YES;
            NSArray<NSDictionary *> *freshMatches = find_now_playing_live_activity_candidates(nil);
            NSDictionary *fresh = pick_closest_match(freshMatches, strongSelf.nowPlayingTargetPoint);
            CGPoint pt = strongSelf.nowPlayingTargetPoint;
            if (fresh) {
                CGRect r = CGRectZero;
                [(NSValue *)fresh[@"frame"] getValue:&r];
                pt = CGPointMake(CGRectGetMidX(r), CGRectGetMidY(r));
                strongSelf.nowPlayingTargetPoint = pt;
                strongSelf.hasNowPlayingTargetPoint = YES;
            }
            if (strongSelf.hasNowPlayingTargetPoint) {
                [strongSelf logInfo:@"retrying Now Playing expansion with synthetic click"];
                post_synthetic_left_click(pt);
            }
            return;
        }

        if (elapsed >= 2.5) {
            [strongSelf finishNowPlayingSessionWithReason:@"no-popover-opened"];
        }
    });
    dispatch_resume(timer);
    self.nowPlayingWatchTimer = timer;
}

// MARK: - Stage 5 Focus Mode Stand-In (Folder-Scoped ~/Library/DoNotDisturb/DB)

- (void)installFocusStatusItem {
    if (self.focusStatusItem) return;

    self.focusScopedURL = activate_stored_focus_bookmark();

    NSStatusItem *item =
        [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    item.autosaveName = @"NoLive.Focus";
    if (item.button) {
        item.button.target = self;
        item.button.action = @selector(handleFocusButtonAction:);
        [item.button sendActionOn:(NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp)];
    }
    self.focusStatusItem = item;

    [self refreshFocusStateForce:YES];
    [self installFocusWatchers];
}

- (void)removeFocusStatusItem {
    if (self.focusPollTimer) {
        dispatch_source_cancel(self.focusPollTimer);
        self.focusPollTimer = nil;
    }
    if (self.focusDirVnodeSource) {
        dispatch_source_cancel(self.focusDirVnodeSource);
        self.focusDirVnodeSource = nil;
    }
    if (self.focusStatusItem) {
        [[NSStatusBar systemStatusBar] removeStatusItem:self.focusStatusItem];
        self.focusStatusItem = nil;
    }
    if (self.focusScopedURL) {
        [self.focusScopedURL stopAccessingSecurityScopedResource];
        self.focusScopedURL = nil;
    }
    self.hasLastAssertionsStat = NO;
}

- (void)installFocusDirVnodeWatcher {
    if (self.focusDirVnodeSource) return;
    NSString *dbPath = focus_db_directory_url().path;
    int fd = open(dbPath.fileSystemRepresentation, O_EVTONLY);
    if (fd < 0) return;

    __weak NoLiveDaemonController *weakSelf = self;
    dispatch_source_t src = dispatch_source_create(
        DISPATCH_SOURCE_TYPE_VNODE,
        (uintptr_t)fd,
        DISPATCH_VNODE_WRITE | DISPATCH_VNODE_RENAME | DISPATCH_VNODE_ATTRIB | DISPATCH_VNODE_DELETE,
        dispatch_get_main_queue());
    dispatch_source_set_event_handler(src, ^{
        NoLiveDaemonController *strongSelf = weakSelf;
        if (strongSelf && strongSelf.running) {
            [strongSelf refreshFocusStateForce:NO];
        }
    });
    dispatch_source_set_cancel_handler(src, ^{
        close(fd);
    });
    dispatch_resume(src);
    self.focusDirVnodeSource = src;
}

- (void)installFocusWatchers {
    [self installFocusDirVnodeWatcher];

    if (self.focusPollTimer) return;
    __weak NoLiveDaemonController *weakSelf = self;
    dispatch_source_t timer =
        dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                              2 * NSEC_PER_SEC,
                              500 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(timer, ^{
        NoLiveDaemonController *strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.running) return;
        // If user just granted Focus DB via `nolive grant-focus`, pick up the new bookmark.
        if (strongSelf.lastFocusStatus == static_cast<int32_t>(NoLiveFocusStatus::Unavailable)) {
            if (!strongSelf.focusScopedURL) {
                strongSelf.focusScopedURL = activate_stored_focus_bookmark();
            }
            if (!strongSelf.focusDirVnodeSource) {
                [strongSelf installFocusDirVnodeWatcher];
            }
        }
        [strongSelf refreshFocusStateForce:NO];
    });
    dispatch_resume(timer);
    self.focusPollTimer = timer;
}

- (void)setFocusStatusImageNamed:(NSString *)symbolName tooltip:(NSString *)tooltip {
    NSStatusBarButton *button = self.focusStatusItem.button;
    if (!button) return;

    NSImage *img = symbolName.length > 0
        ? [NSImage imageWithSystemSymbolName:symbolName accessibilityDescription:tooltip]
        : nil;
    if (!img) {
        img = [NSImage imageWithSystemSymbolName:@"moon.fill" accessibilityDescription:tooltip];
    }
    if (img) {
        NSImageSymbolConfiguration *cfg =
            [NSImageSymbolConfiguration configurationWithPointSize:14.0
                                                            weight:NSFontWeightRegular];
        img = [img imageWithSymbolConfiguration:cfg] ?: img;
        [img setTemplate:YES];
        button.image = img;
        button.title = @"";
    } else {
        button.title = @"☾";
    }
    button.toolTip = tooltip;
}

- (void)refreshFocusStateForce:(BOOL)force {
    if (!self.focusStatusItem) return;

    NSString *assertPath =
        [focus_db_directory_url().path stringByAppendingPathComponent:@"Assertions.json"];
    struct stat st;
    if (stat(assertPath.fileSystemRepresentation, &st) == 0) {
        uint64_t mSec = static_cast<uint64_t>(st.st_mtimespec.tv_sec);
        uint64_t mNsec = static_cast<uint64_t>(st.st_mtimespec.tv_nsec);
        uint64_t ino = static_cast<uint64_t>(st.st_ino);
        uint64_t sz = static_cast<uint64_t>(st.st_size);
        if (!force && self.hasLastAssertionsStat &&
            self.lastFocusStatus != static_cast<int32_t>(NoLiveFocusStatus::Unavailable) &&
            mSec == self.lastAssertionsMtimeSec &&
            mNsec == self.lastAssertionsMtimeNsec &&
            ino == self.lastAssertionsInode &&
            sz == self.lastAssertionsSize) {
            return;
        }
        self.lastAssertionsMtimeSec = mSec;
        self.lastAssertionsMtimeNsec = mNsec;
        self.lastAssertionsInode = ino;
        self.lastAssertionsSize = sz;
        self.hasLastAssertionsStat = YES;
    } else {
        self.hasLastAssertionsStat = NO;
    }

    NoLiveFocusSnapshot snap = read_current_focus_snapshot();
    int32_t newStatus = static_cast<int32_t>(snap.status);
    BOOL changed = (newStatus != self.lastFocusStatus) ||
                   (snap.modeName != self.lastFocusModeName &&
                    ![snap.modeName isEqualToString:self.lastFocusModeName]) ||
                   (snap.symbolName != self.lastFocusSymbolName &&
                    ![snap.symbolName isEqualToString:self.lastFocusSymbolName]);
    if (!force && !changed) return;

    self.lastFocusStatus = newStatus;
    self.lastFocusModeName = snap.modeName;
    self.lastFocusSymbolName = snap.symbolName;

    switch (snap.status) {
        case NoLiveFocusStatus::Unavailable:
            [self setFocusStatusImageNamed:@"moon"
                                   tooltip:@"Focus — click to allow access (NoLive)"];
            self.focusStatusItem.visible = YES;
            [self logInfo:@"Focus DB unavailable; showing grant prompt icon"];
            break;
        case NoLiveFocusStatus::Inactive:
            self.focusStatusItem.visible = NO;
            [self logInfo:@"Focus inactive; hiding Focus icon"];
            break;
        case NoLiveFocusStatus::Active: {
            NSString *name = snap.modeName.length > 0 ? snap.modeName : @"Focus";
            NSString *sym = snap.symbolName.length > 0 ? snap.symbolName : @"moon.fill";
            [self setFocusStatusImageNamed:sym
                                   tooltip:[NSString stringWithFormat:@"%@ (NoLive)", name]];
            self.focusStatusItem.visible = YES;
            [self logInfo:[NSString stringWithFormat:@"Focus active: %@ (%@)", name, sym]];
            break;
        }
    }
}

- (void)handleFocusButtonAction:(id)sender {
    (void)sender;
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Focus"];
    NoLiveFocusStatus st = static_cast<NoLiveFocusStatus>(self.lastFocusStatus);

    NSString *statusTitle = @"Focus status unavailable";
    if (st == NoLiveFocusStatus::Inactive) {
        statusTitle = @"Focus is Off";
    } else if (st == NoLiveFocusStatus::Active) {
        NSString *name = self.lastFocusModeName.length > 0 ? self.lastFocusModeName : @"Focus";
        statusTitle = [NSString stringWithFormat:@"%@ is On", name];
    }
    NSMenuItem *header = [[NSMenuItem alloc] initWithTitle:statusTitle action:nil keyEquivalent:@""];
    header.enabled = NO;
    [menu addItem:header];

    if (st == NoLiveFocusStatus::Unavailable) {
        NSMenuItem *grantItem =
            [[NSMenuItem alloc] initWithTitle:@"Allow Access to Focus…"
                                       action:@selector(menuGrantFocusAccess:)
                                keyEquivalent:@""];
        grantItem.target = self;
        [menu addItem:grantItem];
    }

    [menu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *settingsItem =
        [[NSMenuItem alloc] initWithTitle:@"Focus Settings…"
                                   action:@selector(menuOpenFocusSettings:)
                            keyEquivalent:@""];
    settingsItem.target = self;
    [menu addItem:settingsItem];

    if (self.focusStatusItem) {
        self.focusStatusItem.menu = menu;
        [self.focusStatusItem.button performClick:nil];
        self.focusStatusItem.menu = nil;
    }
}

- (void)menuGrantFocusAccess:(id)sender {
    (void)sender;
    if (request_focus_db_folder_via_panel()) {
        if (self.focusScopedURL) {
            [self.focusScopedURL stopAccessingSecurityScopedResource];
        }
        self.focusScopedURL = activate_stored_focus_bookmark();
        [self installFocusDirVnodeWatcher];
        [self refreshFocusStateForce:YES];
    }
}

- (void)menuOpenFocusSettings:(id)sender {
    (void)sender;
    NSURL *url = [NSURL URLWithString:
        @"x-apple.systempreferences:com.apple.Focus-Settings.extension"];
    if (url) {
        [[NSWorkspace sharedWorkspace] openURL:url];
    }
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

bool nolive_focus_db_readable(void) {
    @autoreleasepool {
        NSURL *scoped = activate_stored_focus_bookmark();
        NSString *assertionsPath =
            [focus_db_directory_url().path stringByAppendingPathComponent:@"Assertions.json"];
        BOOL readable = [[NSFileManager defaultManager] isReadableFileAtPath:assertionsPath];
        if (scoped) {
            [scoped stopAccessingSecurityScopedResource];
        }
        return readable ? true : false;
    }
}

bool nolive_request_focus_db_access(void) {
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        return request_focus_db_folder_via_panel() ? true : false;
    }
}

int32_t nolive_parse_focus_json_for_test(const char *config_json,
                                         size_t config_len,
                                         const char *assertions_json,
                                         size_t assertions_len,
                                         char *name_buf,
                                         size_t name_cap,
                                         char *symbol_buf,
                                         size_t symbol_cap) {
    @autoreleasepool {
        NSData *cfgData = (config_json && config_len > 0)
            ? [NSData dataWithBytes:config_json length:config_len]
            : nil;
        NSData *assertData = (assertions_json && assertions_len > 0)
            ? [NSData dataWithBytes:assertions_json length:assertions_len]
            : nil;
        NoLiveFocusSnapshot snap = parse_focus_db_data(cfgData, assertData);
        if (name_buf && name_cap > 0) {
            strlcpy(name_buf, snap.modeName ? snap.modeName.UTF8String : "", name_cap);
        }
        if (symbol_buf && symbol_cap > 0) {
            strlcpy(symbol_buf, snap.symbolName ? snap.symbolName.UTF8String : "", symbol_cap);
        }
        return static_cast<int32_t>(snap.status);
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
