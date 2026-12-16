#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <CoreFoundation/CoreFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

#include <cmath>
#include <csignal>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <dlfcn.h>
#include <fcntl.h>
#include <notify.h>
#include <sys/stat.h>
#include <unistd.h>

extern "C" int sandbox_check(pid_t pid, const char *operation, int type, ...);

// ---------------------------------------------------------------------------
// Stage 1: libAccessibility Private API (Live Activity Opt-Out)
// ---------------------------------------------------------------------------

namespace {

static constexpr int kSandboxFilterPath = 1;
static constexpr int kSandboxCheckNoReport = 0x40000000;

using GetHiddenFn = bool (*)(CFStringRef);
using SetHiddenFn = bool (*)(CFStringRef, bool);

static CFStringRef const kUniversalAccessDomain = CFSTR("com.apple.universalaccess");
static CFStringRef const kDisplayInUseStateKey = CFSTR("DisplayInUseState");
static CFStringRef const kHiddenClientsKey = CFSTR("APIUsageLiveActivityHiddenClients");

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

// ---------------------------------------------------------------------------
// Stage 2: Control Center Menu Bar Allowlist (Native, Zero Side Effects, No FDA)
// ---------------------------------------------------------------------------

static NSString *const kUniversalAccessBookmarkDefaultsKey = @"NoLiveUniversalAccessBookmark";
static NSString *const kControlCenterBookmarkDefaultsKey = @"NoLiveControlCenterBookmark";
static CFStringRef const kTrackedApplicationsKey = CFSTR("trackedApplications");
static CFStringRef const kAXVisualSupportBundleID = CFSTR("com.apple.accessibility.AXVisualSupportAgent");
static CFStringRef const kStatusItemVisibleCCKey = CFSTR("NSStatusItem VisibleCC Item-0");

@interface NoLiveTargetPathPanelDelegate : NSObject <NSOpenSavePanelDelegate>
@property (nonatomic, copy) NSString *allowedPath;
@end

@implementation NoLiveTargetPathPanelDelegate
- (BOOL)panel:(id)sender shouldEnableURL:(NSURL *)url {
    (void)sender;
    if (!url || !self.allowedPath) return NO;
    return [url.URLByStandardizingPath.path isEqualToString:self.allowedPath];
}
@end

static NSURL *activate_stored_bookmark_for_key(NSString *defaultsKey) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults synchronize];
    NSData *bookmarkData = [defaults dataForKey:defaultsKey];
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
            [defaults setObject:refreshed forKey:defaultsKey];
            [defaults synchronize];
        }
    }
    return url;
}

static void save_bookmark_for_url(NSURL *url, NSString *defaultsKey) {
    if (!url) return;
    NSData *bookmark = [url bookmarkDataWithOptions:NSURLBookmarkCreationWithSecurityScope
                     includingResourceValuesForKeys:nil
                                      relativeToURL:nil
                                              error:nil];
    if (!bookmark) {
        bookmark = [url bookmarkDataWithOptions:0
                 includingResourceValuesForKeys:nil
                                  relativeToURL:nil
                                          error:nil];
    }
    if (bookmark) {
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        [defaults setObject:bookmark forKey:defaultsKey];
        [defaults synchronize];
    }
}

static NSString *universalaccess_plist_path() {
    return [NSHomeDirectory()
        stringByAppendingPathComponent:@"Library/Preferences/com.apple.universalaccess.plist"];
}

static NSURL * _Nullable activate_stored_universalaccess_bookmark() {
    return activate_stored_bookmark_for_key(kUniversalAccessBookmarkDefaultsKey);
}

static BOOL universalaccess_writable_silent() {
    NSString *plistPath = universalaccess_plist_path();
    pid_t pid = getpid();
    int flags = kSandboxFilterPath | kSandboxCheckNoReport;
    return sandbox_check(pid, "file-write-data", flags, plistPath.fileSystemRepresentation) == 0;
}

static BOOL request_universalaccess_write_via_ui() {
    NSURL *scoped = activate_stored_universalaccess_bookmark();
    if (universalaccess_writable_silent()) {
        if (scoped) [scoped stopAccessingSecurityScopedResource];
        return YES;
    }
    if (scoped) [scoped stopAccessingSecurityScopedResource];

    NSString *plistPath = universalaccess_plist_path();
    [NSApp activateIgnoringOtherApps:YES];
    int fd = open(plistPath.fileSystemRepresentation, O_RDWR);
    if (fd >= 0) {
        close(fd);
        if (universalaccess_writable_silent()) {
            return YES;
        }
    }

    NSURL *plistURL = [NSURL fileURLWithPath:plistPath isDirectory:NO].URLByStandardizingPath;
    NSURL *prefsDir = [plistURL URLByDeletingLastPathComponent];

    NoLiveTargetPathPanelDelegate *delegate = [[NoLiveTargetPathPanelDelegate alloc] init];
    delegate.allowedPath = plistURL.path;

    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.delegate = delegate;
    panel.canChooseFiles = YES;
    panel.canChooseDirectories = NO;
    panel.allowsMultipleSelection = NO;
    panel.canCreateDirectories = NO;
    panel.showsHiddenFiles = YES;
    panel.directoryURL = prefsDir;
    panel.title = @"Allow Hiding Protection Override Live Activities";
    panel.message = @"Select “com.apple.universalaccess.plist” (type its name to jump straight to it) so NoLive can opt apps out of Live Activities without Full Disk Access.";
    panel.prompt = @"Allow Access";

    [NSApp activateIgnoringOtherApps:YES];
    NSModalResponse response = [panel runModal];
    if (response != NSModalResponseOK || !panel.URL) {
        return universalaccess_writable_silent();
    }

    NSURL *picked = panel.URL.URLByStandardizingPath;
    if (![picked.path isEqualToString:plistURL.path]) {
        return universalaccess_writable_silent();
    }

    save_bookmark_for_url(picked, kUniversalAccessBookmarkDefaultsKey);
    [picked startAccessingSecurityScopedResource];
    BOOL granted = universalaccess_writable_silent();
    [picked stopAccessingSecurityScopedResource];
    return granted;
}

static NSURL *controlcenter_prefs_dir_url() {
    NSString *home = NSHomeDirectory();
    return [NSURL fileURLWithPath:
        [home stringByAppendingPathComponent:
            @"Library/Group Containers/group.com.apple.controlcenter/Library/Preferences"]
                      isDirectory:YES];
}

static NSString *controlcenter_domain_path() {
    return [controlcenter_prefs_dir_url().path
        stringByAppendingPathComponent:@"group.com.apple.controlcenter"];
}

static NSString *controlcenter_plist_path() {
    return [controlcenter_prefs_dir_url().path
        stringByAppendingPathComponent:@"group.com.apple.controlcenter.plist"];
}

static NSURL * _Nullable activate_stored_controlcenter_bookmark() {
    return activate_stored_bookmark_for_key(kControlCenterBookmarkDefaultsKey);
}

/// Checks R+W access silently via kernel sandbox_check (zero TCC prompts, zero log noise).
static BOOL controlcenter_access_granted_silent() {
    NSString *plistPath = controlcenter_plist_path();
    NSString *dirPath = controlcenter_prefs_dir_url().path;
    struct stat st;
    const char *checkPath = (stat(plistPath.fileSystemRepresentation, &st) == 0)
        ? plistPath.fileSystemRepresentation
        : dirPath.fileSystemRepresentation;

    pid_t pid = getpid();
    int flags = kSandboxFilterPath | kSandboxCheckNoReport;
    return sandbox_check(pid, "file-read-data", flags, checkPath) == 0 &&
           sandbox_check(pid, "file-write-data", flags, checkPath) == 0;
}

static BOOL request_controlcenter_access_via_ui() {
    NSURL *scoped = activate_stored_controlcenter_bookmark();
    if (controlcenter_access_granted_silent()) {
        if (scoped) [scoped stopAccessingSecurityScopedResource];
        return YES;
    }
    if (scoped) [scoped stopAccessingSecurityScopedResource];

    // 1. Trigger macOS's native 1-click App Data prompt (`kTCCServiceSystemPolicyAppData`)
    //    by opening the Control Center preferences file directly (no Full Disk Access required).
    NSString *plistPath = controlcenter_plist_path();
    NSString *dirPath = controlcenter_prefs_dir_url().path;
    struct stat st;
    const char *probePath = (stat(plistPath.fileSystemRepresentation, &st) == 0)
        ? plistPath.fileSystemRepresentation
        : dirPath.fileSystemRepresentation;

    [NSApp activateIgnoringOtherApps:YES];
    int fd = open(probePath, O_RDONLY);
    if (fd >= 0) {
        close(fd);
        if (controlcenter_access_granted_silent()) {
            return YES;
        }
    }

    // 2. Fallback: offer single-folder NSOpenPanel if App Data prompt was previously denied.
    NSURL *targetDir = controlcenter_prefs_dir_url();
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = NO;
    panel.canChooseDirectories = YES;
    panel.allowsMultipleSelection = NO;
    panel.canCreateDirectories = NO;
    panel.showsHiddenFiles = YES;
    panel.directoryURL = [targetDir URLByDeletingLastPathComponent];
    panel.title = @"Allow Access to Control Center Preferences";
    panel.message = @"Select the “Preferences” folder inside group.com.apple.controlcenter so NoLive can update the Menu Bar allowlist without Full Disk Access.";
    panel.prompt = @"Allow Access";

    [NSApp activateIgnoringOtherApps:YES];
    NSModalResponse response = [panel runModal];
    if (response != NSModalResponseOK || !panel.URL) {
        return controlcenter_access_granted_silent();
    }

    NSURL *picked = panel.URL.URLByStandardizingPath;
    save_bookmark_for_url(picked, kControlCenterBookmarkDefaultsKey);

    [picked startAccessingSecurityScopedResource];
    BOOL granted = controlcenter_access_granted_silent();
    [picked stopAccessingSecurityScopedResource];
    return granted;
}

/// Normalizes a Control Center allowlist target:
/// - `file:///...` or `/...` -> standardized POSIX path (encoded as `.adhocBinary`)
/// - bundle identifier       -> unchanged (encoded as `.bundle`)
static NSString *normalize_tracked_target(NSString *target) {
    if ([target hasPrefix:@"file://"]) {
        NSURL *url = [NSURL URLWithString:target];
        if (url.isFileURL && url.path.length > 0) {
            return url.URLByStandardizingPath.path;
        }
    }
    if ([target hasPrefix:@"/"]) {
        return [NSURL fileURLWithPath:target isDirectory:NO].URLByStandardizingPath.path;
    }
    return target;
}

static NSDictionary *tracked_app_key_dict(NSString *normalizedTarget) {
    if ([normalizedTarget hasPrefix:@"/"]) {
        NSURL *url = [NSURL fileURLWithPath:normalizedTarget isDirectory:NO].URLByStandardizingPath;
        return @{@"adhocBinary": @{@"_0": @{@"relative": url.absoluteString}}};
    }
    return @{@"bundle": @{@"_0": normalizedTarget}};
}

static NSString * _Nullable tracked_app_id_from_key(id keyObj) {
    if (![keyObj isKindOfClass:[NSDictionary class]]) return nil;
    NSDictionary *dict = (NSDictionary *)keyObj;

    id bundleObj = dict[@"bundle"];
    if ([bundleObj isKindOfClass:[NSDictionary class]]) {
        id idObj = ((NSDictionary *)bundleObj)[@"_0"];
        return [idObj isKindOfClass:[NSString class]] ? (NSString *)idObj : nil;
    }

    id adhocObj = dict[@"adhocBinary"];
    if ([adhocObj isKindOfClass:[NSDictionary class]]) {
        id innerObj = ((NSDictionary *)adhocObj)[@"_0"];
        if ([innerObj isKindOfClass:[NSDictionary class]]) {
            id relObj = ((NSDictionary *)innerObj)[@"relative"];
            if ([relObj isKindOfClass:[NSString class]]) {
                NSURL *url = [NSURL URLWithString:(NSString *)relObj];
                if (url.isFileURL && url.path.length > 0) {
                    return url.URLByStandardizingPath.path;
                }
            }
        }
    }
    return nil;
}

enum class TrackedAppsOp : int32_t {
    Disallow = 0,
    Allow = 1,
    Remove = 2,
};

/// Mutates Control Center's binary-plist `trackedApplications` payload for one or more
/// targets (bundle IDs or executable paths for `adhocBinary` entries).
/// Preserves all other tracked applications and existing metadata fields on updated entries.
static NSData * _Nullable tracked_apps_mutate_data(NSData * _Nullable inputData,
                                                   NSArray<NSString *> *targets,
                                                   TrackedAppsOp op,
                                                   BOOL *outChanged) {
    if (outChanged) *outChanged = NO;

    NSMutableArray *arr = nil;
    if (inputData && inputData.length > 0) {
        id parsed = [NSPropertyListSerialization
            propertyListWithData:inputData
                         options:NSPropertyListMutableContainers
                          format:nil
                           error:nil];
        if (![parsed isKindOfClass:[NSMutableArray class]] || (((NSArray *)parsed).count % 2) != 0) {
            return nil;
        }
        arr = (NSMutableArray *)parsed;
    } else {
        arr = [NSMutableArray array];
    }

    BOOL changed = NO;
    for (NSString *rawTarget in targets) {
        if (rawTarget.length == 0) continue;
        NSString *target = normalize_tracked_target(rawTarget);

        NSInteger existingIdx = NSNotFound;
        for (NSUInteger i = 0; i + 1 < arr.count; i += 2) {
            NSString *existingID = tracked_app_id_from_key(arr[i]);
            if (existingID && [existingID isEqualToString:target]) {
                existingIdx = static_cast<NSInteger>(i);
                break;
            }
        }

        if (op == TrackedAppsOp::Remove) {
            if (existingIdx != NSNotFound) {
                [arr removeObjectAtIndex:static_cast<NSUInteger>(existingIdx + 1)];
                [arr removeObjectAtIndex:static_cast<NSUInteger>(existingIdx)];
                changed = YES;
            }
            continue;
        }

        BOOL desiredAllowed = (op == TrackedAppsOp::Allow);
        if (existingIdx != NSNotFound) {
            id valObj = arr[static_cast<NSUInteger>(existingIdx + 1)];
            if ([valObj isKindOfClass:[NSDictionary class]]) {
                NSDictionary *valDict = (NSDictionary *)valObj;
                id allowedObj = valDict[@"isAllowed"];
                if ([allowedObj isKindOfClass:[NSNumber class]] &&
                    ((NSNumber *)allowedObj).boolValue == desiredAllowed) {
                    continue;
                }
                NSMutableDictionary *updated = [valDict mutableCopy];
                updated[@"isAllowed"] = @(desiredAllowed);
                arr[static_cast<NSUInteger>(existingIdx + 1)] = updated;
                changed = YES;
            } else {
                NSDictionary *keyDict = tracked_app_key_dict(target);
                arr[static_cast<NSUInteger>(existingIdx + 1)] = @{
                    @"isAllowed": @(desiredAllowed),
                    @"location": keyDict,
                    @"menuItemLocations": @[keyDict],
                };
                changed = YES;
            }
        } else {
            NSDictionary *keyDict = tracked_app_key_dict(target);
            NSDictionary *valDict = @{
                @"isAllowed": @(desiredAllowed),
                @"location": keyDict,
                @"menuItemLocations": @[keyDict],
            };
            [arr insertObject:valDict atIndex:0];
            [arr insertObject:keyDict atIndex:0];
            changed = YES;
        }
    }

    if (outChanged) *outChanged = changed;
    if (!changed && inputData && inputData.length > 0) {
        return inputData;
    }

    return [NSPropertyListSerialization dataWithPropertyList:arr
                                                      format:NSPropertyListBinaryFormat_v1_0
                                                     options:0
                                                       error:nil];
}

static NSData * _Nullable read_tracked_apps_pref_data() {
    CFStringRef cfDomain = (__bridge CFStringRef)controlcenter_domain_path();
    CFPreferencesSynchronize(cfDomain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    id raw = CFBridgingRelease(CFPreferencesCopyValue(
        kTrackedApplicationsKey,
        cfDomain,
        kCFPreferencesCurrentUser,
        kCFPreferencesAnyHost));
    return [raw isKindOfClass:[NSData class]] ? (NSData *)raw : nil;
}

static BOOL write_tracked_apps_pref_data(NSData *data) {
    if (!data) return NO;
    CFStringRef cfDomain = (__bridge CFStringRef)controlcenter_domain_path();
    CFPreferencesSetValue(
        kTrackedApplicationsKey,
        (__bridge CFPropertyListRef)data,
        cfDomain,
        kCFPreferencesCurrentUser,
        kCFPreferencesAnyHost);
    return CFPreferencesSynchronize(cfDomain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        ? YES
        : NO;
}

static void set_ax_visual_support_visible_cc_pref(BOOL deleteKey) {
    CFPreferencesSetValue(
        kStatusItemVisibleCCKey,
        deleteKey ? nullptr : kCFBooleanFalse,
        kAXVisualSupportBundleID,
        kCFPreferencesCurrentUser,
        kCFPreferencesCurrentHost);
    CFPreferencesSynchronize(
        kAXVisualSupportBundleID,
        kCFPreferencesCurrentUser,
        kCFPreferencesCurrentHost);
}

static int32_t query_tracked_app_disallowed(NSString *rawTarget) {
    if (!controlcenter_access_granted_silent()) return -1;
    NSData *raw = read_tracked_apps_pref_data();
    if (!raw || raw.length == 0) return 0;
    id parsed = [NSPropertyListSerialization
        propertyListWithData:raw
                     options:NSPropertyListImmutable
                      format:nil
                       error:nil];
    if (![parsed isKindOfClass:[NSArray class]]) return -1;
    NSString *target = normalize_tracked_target(rawTarget);
    NSArray *arr = (NSArray *)parsed;
    for (NSUInteger i = 0; i + 1 < arr.count; i += 2) {
        NSString *existingID = tracked_app_id_from_key(arr[i]);
        if (existingID && [existingID isEqualToString:target]) {
            id valObj = arr[i + 1];
            if ([valObj isKindOfClass:[NSDictionary class]]) {
                id allowedObj = ((NSDictionary *)valObj)[@"isAllowed"];
                if ([allowedObj isKindOfClass:[NSNumber class]] && !((NSNumber *)allowedObj).boolValue) {
                    return 1;
                }
            }
            return 0;
        }
    }
    return 0;
}

/// Optional check used silently only when the user already granted Protection Override.
static BOOL is_ax_visual_support_icon_visible() {
    if (!AXIsProcessTrusted()) return NO;
    NSRunningApplication *axApp = nil;
    for (NSRunningApplication *app in [NSWorkspace sharedWorkspace].runningApplications) {
        if ([app.bundleIdentifier isEqualToString:(__bridge NSString *)kAXVisualSupportBundleID]) {
            axApp = app;
            break;
        }
    }
    if (!axApp) return NO;

    pid_t axPID = axApp.processIdentifier;
    AXUIElementRef appEl = AXUIElementCreateApplication(axPID);
    if (!appEl) return NO;
    AXUIElementSetMessagingTimeout(appEl, 0.2f);

    CFTypeRef extrasVal = nullptr;
    if (AXUIElementCopyAttributeValue(appEl, CFSTR("AXExtrasMenuBar"), &extrasVal) != kAXErrorSuccess ||
        !extrasVal || CFGetTypeID(extrasVal) != AXUIElementGetTypeID()) {
        if (extrasVal) CFRelease(extrasVal);
        CFRelease(appEl);
        return NO;
    }

    CFTypeRef childrenVal = nullptr;
    AXError err = AXUIElementCopyAttributeValue(
        static_cast<AXUIElementRef>(extrasVal), kAXChildrenAttribute, &childrenVal);
    CFRelease(extrasVal);
    CFRelease(appEl);
    if (err != kAXErrorSuccess || !childrenVal) {
        if (childrenVal) CFRelease(childrenVal);
        return NO;
    }

    NSArray *children = CFBridgingRelease(childrenVal);
    if (![children isKindOfClass:[NSArray class]] || children.count == 0) return NO;

    AXUIElementRef systemWide = AXUIElementCreateSystemWide();
    AXUIElementSetMessagingTimeout(systemWide, 0.2f);

    BOOL visible = NO;
    for (id child in children) {
        AXUIElementRef childEl = (__bridge AXUIElementRef)child;
        CFTypeRef posVal = nullptr;
        CFTypeRef sizeVal = nullptr;
        if (AXUIElementCopyAttributeValue(childEl, kAXPositionAttribute, &posVal) == kAXErrorSuccess &&
            AXUIElementCopyAttributeValue(childEl, kAXSizeAttribute, &sizeVal) == kAXErrorSuccess &&
            posVal && sizeVal &&
            CFGetTypeID(posVal) == AXValueGetTypeID() &&
            CFGetTypeID(sizeVal) == AXValueGetTypeID()) {
            CGPoint pt = CGPointZero;
            CGSize sz = CGSizeZero;
            if (AXValueGetValue(static_cast<AXValueRef>(posVal), kAXValueTypeCGPoint, &pt) &&
                AXValueGetValue(static_cast<AXValueRef>(sizeVal), kAXValueTypeCGSize, &sz) &&
                sz.width > 4.0 && sz.height > 4.0) {
                AXUIElementRef hitEl = nullptr;
                if (AXUIElementCopyElementAtPosition(
                        systemWide,
                        static_cast<float>(pt.x + sz.width * 0.5),
                        static_cast<float>(pt.y + sz.height * 0.5),
                        &hitEl) == kAXErrorSuccess && hitEl) {
                    pid_t hitPID = 0;
                    if (AXUIElementGetPid(hitEl, &hitPID) == kAXErrorSuccess && hitPID == axPID) {
                        visible = YES;
                    }
                    CFRelease(hitEl);
                }
            }
        }
        if (posVal) CFRelease(posVal);
        if (sizeVal) CFRelease(sizeVal);
        if (visible) break;
    }

    CFRelease(systemWide);
    return visible;
}

static BOOL is_screen_currently_locked() {
    NSDictionary *session = CFBridgingRelease(CGSessionCopyCurrentDictionary());
    if (![session isKindOfClass:[NSDictionary class]]) return NO;
    id locked = session[@"CGSSessionScreenIsLocked"];
    return [locked isKindOfClass:[NSNumber class]] && ((NSNumber *)locked).boolValue;
}

static void restart_menubar_agent_async() {
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/killall"];
    task.arguments = @[@"MenuBarAgent"];
    task.standardOutput = [NSFileHandle fileHandleWithNullDevice];
    task.standardError = [NSFileHandle fileHandleWithNullDevice];
    [task launchAndReturnError:nil];
}

// ---------------------------------------------------------------------------
// Daemon Controller
// ---------------------------------------------------------------------------

struct NoLiveDaemonConfig {
    bool verbose;
    const char *const *excluded_bundles;
    size_t excluded_bundles_len;
};

@interface NoLiveDaemonController : NSObject <NSApplicationDelegate>
@property (nonatomic, assign) BOOL verbose;
@property (nonatomic, copy) NSSet<NSString *> *excludedBundles;
@property (nonatomic, assign) BOOL running;

@property (nonatomic, strong, nullable) NSURL *universalAccessScopedURL;
@property (nonatomic, assign) BOOL loggedUniversalAccessDenied;

@property (nonatomic, strong, nullable) NSURL *controlCenterScopedURL;
@property (nonatomic, strong, nullable) dispatch_source_t allowlistDirVnodeSource;
@property (nonatomic, strong, nullable) dispatch_source_t allowlistCheckTimer;
@property (nonatomic, assign) BOOL allowlistFlipping;
@property (nonatomic, assign) BOOL allowlistFlipPendingAfterCurrent;
@property (nonatomic, assign) BOOL allowlistArmedForUnlock;
@property (nonatomic, assign) BOOL allowlistSelfWrite;
@property (nonatomic, assign) BOOL loggedAllowlistDenied;
@property (nonatomic, assign) uint64_t allowlistSessionID;
@property (nonatomic, assign) uint64_t allowlistFlipScheduleGen;
@property (nonatomic, assign) int allowlistRestartEscalations;
@property (nonatomic, assign) double lastAllowlistRestartTime;
@property (nonatomic, assign) double lastAllowlistFlipTime;
@property (nonatomic, assign) uint64_t lastControlCenterMtimeSec;
@property (nonatomic, assign) uint64_t lastControlCenterMtimeNsec;
@property (nonatomic, assign) uint64_t lastControlCenterInode;
@property (nonatomic, assign) uint64_t lastControlCenterSize;
@property (nonatomic, assign) BOOL hasLastControlCenterStat;

@property (nonatomic, strong) NSMutableArray<id> *workspaceObservers;
@property (nonatomic, strong) NSMutableArray<id> *distributedObservers;
@property (nonatomic, assign) int eventTapNotifyToken;
@property (nonatomic, assign) int screenLockNotifyToken;
@property (nonatomic, assign) int screenUnlockNotifyToken;
@property (nonatomic, strong, nullable) dispatch_source_t liveSweepTimer;
@property (nonatomic, strong, nullable) dispatch_source_t sigintSource;
@property (nonatomic, strong, nullable) dispatch_source_t sigtermSource;
@end

@implementation NoLiveDaemonController

- (instancetype)initWithConfig:(const NoLiveDaemonConfig *)cfg {
    self = [super init];
    if (!self) return nil;

    _verbose = cfg->verbose ? YES : NO;

    NSMutableSet<NSString *> *excluded = [NSMutableSet set];
    for (size_t i = 0; i < cfg->excluded_bundles_len; ++i) {
        if (cfg->excluded_bundles[i]) {
            NSString *s = [NSString stringWithUTF8String:cfg->excluded_bundles[i]];
            if (s.length > 0) [excluded addObject:normalize_tracked_target(s)];
        }
    }
    _excludedBundles = [excluded copy];
    _workspaceObservers = [NSMutableArray array];
    _distributedObservers = [NSMutableArray array];
    _eventTapNotifyToken = NOTIFY_TOKEN_INVALID;
    _screenLockNotifyToken = NOTIFY_TOKEN_INVALID;
    _screenUnlockNotifyToken = NOTIFY_TOKEN_INVALID;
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
    [self installWorkspaceObservers];

    if (lib_accessibility_api().get_hidden && lib_accessibility_api().set_hidden) {
        self.universalAccessScopedURL = activate_stored_universalaccess_bookmark();
        [self sweepLiveActivitiesWithReason:@"startup"];
        [self installLiveActivityWatchers];
    } else {
        [self logError:@"libAccessibility private Live Activity API is unavailable on this macOS version."];
    }

    [self startAllowlistMode];

    if (self.verbose) {
        [self logInfo:[NSString stringWithFormat:@"daemon active (ua_write=%d, cc_access=%d)",
                       universalaccess_writable_silent(),
                       controlcenter_access_granted_silent()]];
    }
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    (void)notification;
    [self stop];
}

- (void)stop {
    if (!self.running) return;
    self.running = NO;

    [self stopAllowlistMode];

    if (self.universalAccessScopedURL) {
        [self.universalAccessScopedURL stopAccessingSecurityScopedResource];
        self.universalAccessScopedURL = nil;
    }

    if (self.liveSweepTimer) {
        dispatch_source_cancel(self.liveSweepTimer);
        self.liveSweepTimer = nil;
    }
    if (self.eventTapNotifyToken != NOTIFY_TOKEN_INVALID) {
        notify_cancel(self.eventTapNotifyToken);
        self.eventTapNotifyToken = NOTIFY_TOKEN_INVALID;
    }
    if (self.screenLockNotifyToken != NOTIFY_TOKEN_INVALID) {
        notify_cancel(self.screenLockNotifyToken);
        self.screenLockNotifyToken = NOTIFY_TOKEN_INVALID;
    }
    if (self.screenUnlockNotifyToken != NOTIFY_TOKEN_INVALID) {
        notify_cancel(self.screenUnlockNotifyToken);
        self.screenUnlockNotifyToken = NOTIFY_TOKEN_INVALID;
    }

    NSNotificationCenter *ws = [NSWorkspace sharedWorkspace].notificationCenter;
    for (id obs in self.workspaceObservers) {
        [ws removeObserver:obs];
    }
    [self.workspaceObservers removeAllObjects];

    NSDistributedNotificationCenter *dnc = [NSDistributedNotificationCenter defaultCenter];
    for (id obs in self.distributedObservers) {
        [dnc removeObserver:obs];
    }
    [self.distributedObservers removeAllObjects];
    [self logInfo:@"daemon stopped cleanly."];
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

// MARK: - Stage 1 Live Activity Auto-Hide Watchers

- (void)sweepLiveActivitiesWithReason:(NSString *)reason {
    const auto &api = lib_accessibility_api();
    if (!api.get_hidden || !api.set_hidden) return;

    if (!universalaccess_writable_silent()) {
        if (!self.universalAccessScopedURL) {
            self.universalAccessScopedURL = activate_stored_universalaccess_bookmark();
        }
        if (!universalaccess_writable_silent()) {
            if (!self.loggedUniversalAccessDenied) {
                self.loggedUniversalAccessDenied = YES;
                [self logError:@"Universal Access preferences write not granted. Run `nolive grant` (no Full Disk Access required)."];
            }
            return;
        }
    }
    self.loggedUniversalAccessDenied = NO;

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

    if (hiddenNow > 0) {
        // AXVisualSupportAgent creates its fallback menu bar icon right after
        // Live Activities are dismissed; wait 2s for it to register, then flip live.
        [self scheduleAllowlistCheckAfter:2.0 reason:@"liveHidden" allowLiveFlip:YES];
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
                                         [strongSelf scheduleAllowlistCheckAfter:2.0 reason:@"eventTapAdded" allowLiveFlip:NO];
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

// MARK: - Stage 2 Control Center Allowlist Watchers

- (void)startAllowlistMode {
    self.controlCenterScopedURL = activate_stored_controlcenter_bookmark();
    [self installAllowlistWatchers];
    // Write isAllowed=false immediately, then trigger the fast 300ms live flip
    // 0.6s later so cold restarts/logins clear the fallback icon quickly.
    [self ensureAllowlistAppliedWithReason:@"startup" allowLiveFlip:NO];
    [self scheduleAllowlistCheckAfter:0.6 reason:@"startup" allowLiveFlip:YES];
}

- (void)stopAllowlistMode {
    self.allowlistSessionID += 1;
    self.allowlistFlipScheduleGen += 1;
    self.allowlistFlipping = NO;
    self.allowlistFlipPendingAfterCurrent = NO;
    if (self.allowlistArmedForUnlock) {
        self.allowlistArmedForUnlock = NO;
        if (controlcenter_access_granted_silent()) {
            NSArray<NSString *> *targets = [self.excludedBundles.allObjects sortedArrayUsingSelector:@selector(compare:)];
            NSData *cur = read_tracked_apps_pref_data();
            BOOL changed = NO;
            NSData *disallowData = tracked_apps_mutate_data(cur, targets, TrackedAppsOp::Disallow, &changed);
            if (disallowData && changed) {
                write_tracked_apps_pref_data(disallowData);
            }
        }
    }
    if (self.allowlistCheckTimer) {
        dispatch_source_cancel(self.allowlistCheckTimer);
        self.allowlistCheckTimer = nil;
    }
    if (self.allowlistDirVnodeSource) {
        dispatch_source_cancel(self.allowlistDirVnodeSource);
        self.allowlistDirVnodeSource = nil;
    }
    if (self.controlCenterScopedURL) {
        [self.controlCenterScopedURL stopAccessingSecurityScopedResource];
        self.controlCenterScopedURL = nil;
    }
    self.hasLastControlCenterStat = NO;
}

- (void)recordControlCenterPlistStat {
    struct stat st;
    if (stat(controlcenter_plist_path().fileSystemRepresentation, &st) == 0) {
        self.lastControlCenterMtimeSec = static_cast<uint64_t>(st.st_mtimespec.tv_sec);
        self.lastControlCenterMtimeNsec = static_cast<uint64_t>(st.st_mtimespec.tv_nsec);
        self.lastControlCenterInode = static_cast<uint64_t>(st.st_ino);
        self.lastControlCenterSize = static_cast<uint64_t>(st.st_size);
        self.hasLastControlCenterStat = YES;
    } else {
        self.hasLastControlCenterStat = NO;
    }
}

- (BOOL)controlCenterPlistStatChanged {
    struct stat st;
    if (stat(controlcenter_plist_path().fileSystemRepresentation, &st) != 0) {
        return YES;
    }
    if (!self.hasLastControlCenterStat) return YES;
    return static_cast<uint64_t>(st.st_mtimespec.tv_sec) != self.lastControlCenterMtimeSec ||
           static_cast<uint64_t>(st.st_mtimespec.tv_nsec) != self.lastControlCenterMtimeNsec ||
           static_cast<uint64_t>(st.st_ino) != self.lastControlCenterInode ||
           static_cast<uint64_t>(st.st_size) != self.lastControlCenterSize;
}

- (void)installAllowlistDirVnodeWatcher {
    if (self.allowlistDirVnodeSource) return;
    if (!controlcenter_access_granted_silent()) return;

    int fd = open(controlcenter_prefs_dir_url().path.fileSystemRepresentation, O_EVTONLY);
    if (fd < 0) return;

    __weak NoLiveDaemonController *weakSelf = self;
    dispatch_source_t src = dispatch_source_create(
        DISPATCH_SOURCE_TYPE_VNODE,
        (uintptr_t)fd,
        DISPATCH_VNODE_WRITE | DISPATCH_VNODE_RENAME | DISPATCH_VNODE_ATTRIB | DISPATCH_VNODE_DELETE,
        dispatch_get_main_queue());
    dispatch_source_set_event_handler(src, ^{
        NoLiveDaemonController *strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.running || strongSelf.allowlistSelfWrite ||
            strongSelf.allowlistFlipping || strongSelf.allowlistArmedForUnlock) {
            return;
        }
        if ([strongSelf controlCenterPlistStatChanged]) {
            [strongSelf ensureAllowlistAppliedWithReason:@"vnode" allowLiveFlip:NO];
        }
    });
    dispatch_source_set_cancel_handler(src, ^{
        close(fd);
    });
    dispatch_resume(src);
    self.allowlistDirVnodeSource = src;
}

- (void)installAllowlistWatchers {
    [self installAllowlistDirVnodeWatcher];

    if (self.allowlistCheckTimer) return;
    __weak NoLiveDaemonController *weakSelf = self;
    dispatch_source_t timer =
        dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(30 * NSEC_PER_SEC)),
                              30 * NSEC_PER_SEC,
                              5 * NSEC_PER_SEC);
    dispatch_source_set_event_handler(timer, ^{
        NoLiveDaemonController *strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.running || strongSelf.allowlistArmedForUnlock) return;
        if (!strongSelf.controlCenterScopedURL && !controlcenter_access_granted_silent()) {
            strongSelf.controlCenterScopedURL = activate_stored_controlcenter_bookmark();
        }
        if (!strongSelf.allowlistDirVnodeSource && controlcenter_access_granted_silent()) {
            [strongSelf installAllowlistDirVnodeWatcher];
        }
        BOOL wasDenied = strongSelf.loggedAllowlistDenied;
        BOOL plistChanged = [strongSelf controlCenterPlistStatChanged];
        BOOL iconVisible = is_ax_visual_support_icon_visible();
        if (wasDenied || plistChanged || iconVisible) {
            [strongSelf ensureAllowlistAppliedWithReason:wasDenied ? @"startup" : @"periodic"
                                           allowLiveFlip:(wasDenied || iconVisible)];
        }
    });
    dispatch_resume(timer);
    self.allowlistCheckTimer = timer;
}

- (void)scheduleAllowlistCheckAfter:(double)seconds
                             reason:(NSString *)reason
                      allowLiveFlip:(BOOL)allowLiveFlip {
    uint64_t scheduledGen = 0;
    if (allowLiveFlip) {
        self.allowlistFlipScheduleGen += 1;
        scheduledGen = self.allowlistFlipScheduleGen;
    }
    __weak NoLiveDaemonController *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        NoLiveDaemonController *strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.running) return;
        if (allowLiveFlip && strongSelf.allowlistFlipScheduleGen != scheduledGen) {
            return;
        }
        if (is_screen_currently_locked()) {
            return;
        }
        BOOL iconVisible = is_ax_visual_support_icon_visible();
        [strongSelf ensureAllowlistAppliedWithReason:reason
                                       allowLiveFlip:(allowLiveFlip || iconVisible)];
    });
}

- (void)armAllowlistForUnlockWithReason:(NSString *)reason {
    if (!self.running) return;

    // Cancel any pending unlock/flip timers or mid-flight flip from a prior rapid unlock
    // so nothing can disarm or write isAllowed=false while the screen is locked.
    self.allowlistFlipScheduleGen += 1;
    self.allowlistSessionID += 1;
    self.allowlistFlipping = NO;
    self.allowlistFlipPendingAfterCurrent = NO;

    if (self.allowlistArmedForUnlock) {
        return;
    }
    if (!controlcenter_access_granted_silent()) return;

    NSArray<NSString *> *targets = [self.excludedBundles.allObjects sortedArrayUsingSelector:@selector(compare:)];
    if (targets.count == 0) return;

    // Pre-arm isAllowed=true while the screen is locked so on unlock we only need
    // a single isAllowed=false write (eliminating the true->false dwell delay).
    NSData *cur = read_tracked_apps_pref_data();
    BOOL changed = NO;
    NSData *allowData = tracked_apps_mutate_data(cur, targets, TrackedAppsOp::Allow, &changed);
    if (!allowData) return;

    self.allowlistSelfWrite = YES;
    BOOL ok = changed ? write_tracked_apps_pref_data(allowData) : YES;
    [self recordControlCenterPlistStat];
    self.allowlistSelfWrite = NO;

    if (ok) {
        self.allowlistArmedForUnlock = YES;
        [self logInfo:[NSString stringWithFormat:@"pre-armed allowlist (isAllowed=true) for fast transition [%@]", reason]];
    }
}

- (void)ensureAllowlistAppliedWithReason:(NSString *)reason allowLiveFlip:(BOOL)allowLiveFlip {
    if (!self.running) {
        return;
    }

    // Never disarm a pre-armed lock state or write isAllowed=false while the screen
    // is locked (e.g. from lock-screen eventTapAdded/appLaunch/vnode events).
    BOOL isUnlockEvent = [reason isEqualToString:@"screenUnlocked"];
    if (is_screen_currently_locked()) {
        return;
    }
    if (self.allowlistArmedForUnlock && !isUnlockEvent) {
        return;
    }

    if (self.allowlistFlipping) {
        if (allowLiveFlip) {
            self.allowlistFlipPendingAfterCurrent = YES;
        }
        return;
    }

    if (!controlcenter_access_granted_silent()) {
        if (!self.loggedAllowlistDenied) {
            self.loggedAllowlistDenied = YES;
            [self logError:@"Control Center preferences access not granted. Run `nolive grant` (App Data only, no Full Disk Access)."];
        }
        return;
    }
    self.loggedAllowlistDenied = NO;

    if (!self.allowlistDirVnodeSource) {
        [self installAllowlistDirVnodeWatcher];
    }

    NSArray<NSString *> *targets = [self.excludedBundles.allObjects sortedArrayUsingSelector:@selector(compare:)];
    if (targets.count == 0) return;

    BOOL wasPreArmed = self.allowlistArmedForUnlock;
    self.allowlistArmedForUnlock = NO;

    NSData *existing = read_tracked_apps_pref_data();
    BOOL changed = NO;
    NSData *updated = tracked_apps_mutate_data(existing, targets, TrackedAppsOp::Disallow, &changed);
    if (!updated) {
        [self logError:@"failed to parse/update Control Center trackedApplications plist"];
        return;
    }

    if (changed) {
        self.allowlistSelfWrite = YES;
        BOOL ok = write_tracked_apps_pref_data(updated);
        if ([self.excludedBundles containsObject:(__bridge NSString *)kAXVisualSupportBundleID]) {
            set_ax_visual_support_visible_cc_pref(NO);
        }
        [self recordControlCenterPlistStat];
        self.allowlistSelfWrite = NO;

        if (!ok) {
            [self logError:@"cfprefsd rejected writing Control Center trackedApplications"];
            return;
        }
        [self logInfo:[NSString stringWithFormat:@"updated Control Center allowlist (%lu bundle(s) disallowed) [%@]",
                       (unsigned long)targets.count, reason]];

        // If we pre-armed isAllowed=true (on lock or startup), writing isAllowed=false
        // right now IS the live true->false transition—no extra dwell needed!
        if (wasPreArmed) {
            self.lastAllowlistFlipTime = [[NSDate date] timeIntervalSinceReferenceDate];
            return;
        }
    } else {
        [self recordControlCenterPlistStat];
    }

    // Trigger live `isAllowed: true -> false` transition when requested or when AX sees
    // the fallback icon on screen, so MenuBarAgent unregisters the scene without killall.
    BOOL axIconVisible = is_ax_visual_support_icon_visible();
    BOOL shouldFlip = axIconVisible || allowLiveFlip;
    if (!shouldFlip) {
        self.allowlistRestartEscalations = 0;
        return;
    }

    // Explicit screenUnlocked events are already coalesced by allowlistFlipScheduleGen,
    // so never skip a genuine rapid lock->unlock->lock->unlock cycle via cooldown.
    if (![reason isEqualToString:@"screenUnlocked"]) {
        double now = [[NSDate date] timeIntervalSinceReferenceDate];
        double cooldown = allowLiveFlip ? 2.0 : 8.0;
        if (now - self.lastAllowlistFlipTime < cooldown) {
            return;
        }
    }
    [self performLiveAllowlistFlipForTargets:targets reason:reason];
}

- (void)performLiveAllowlistFlipForTargets:(NSArray<NSString *> *)targets reason:(NSString *)reason {
    if (self.allowlistFlipping || !self.running) return;
    self.allowlistFlipping = YES;
    self.lastAllowlistFlipTime = [[NSDate date] timeIntervalSinceReferenceDate];
    self.allowlistSessionID += 1;
    uint64_t sid = self.allowlistSessionID;

    NSData *cur = read_tracked_apps_pref_data();
    BOOL allowChanged = NO;
    NSData *allowData = tracked_apps_mutate_data(cur, targets, TrackedAppsOp::Allow, &allowChanged);
    if (!allowData) {
        self.allowlistFlipping = NO;
        return;
    }

    self.allowlistSelfWrite = YES;
    BOOL okAllow = write_tracked_apps_pref_data(allowData);
    [self recordControlCenterPlistStat];
    self.allowlistSelfWrite = NO;

    if (!okAllow) {
        self.allowlistFlipping = NO;
        return;
    }
    [self logInfo:[NSString stringWithFormat:@"performing live allowlist transition (true -> false) [%@]", reason]];

    __weak NoLiveDaemonController *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(300 * NSEC_PER_MSEC)),
                   dispatch_get_main_queue(), ^{
        NoLiveDaemonController *strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.running || strongSelf.allowlistSessionID != sid) return;

        NSData *latest = read_tracked_apps_pref_data();
        BOOL disallowChanged = NO;
        NSData *disallowData = tracked_apps_mutate_data(latest, targets, TrackedAppsOp::Disallow, &disallowChanged);
        if (disallowData) {
            strongSelf.allowlistSelfWrite = YES;
            write_tracked_apps_pref_data(disallowData);
            if ([strongSelf.excludedBundles containsObject:(__bridge NSString *)kAXVisualSupportBundleID]) {
                set_ax_visual_support_visible_cc_pref(NO);
            }
            [strongSelf recordControlCenterPlistStat];
            strongSelf.allowlistSelfWrite = NO;
        }
        strongSelf.allowlistFlipping = NO;

        if (strongSelf.allowlistFlipPendingAfterCurrent) {
            strongSelf.allowlistFlipPendingAfterCurrent = NO;
            [strongSelf scheduleAllowlistCheckAfter:1.0 reason:@"pendingUnlock" allowLiveFlip:YES];
            return;
        }

        // If Protection Override happens to be granted, verify after 2.5s and only
        // escalate to a backoff-throttled MenuBarAgent restart if the icon persisted.
        if (AXIsProcessTrusted()) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2500 * NSEC_PER_MSEC)),
                           dispatch_get_main_queue(), ^{
                NoLiveDaemonController *inner = weakSelf;
                if (!inner || !inner.running || inner.allowlistSessionID != sid) return;
                if (!is_ax_visual_support_icon_visible()) {
                    inner.allowlistRestartEscalations = 0;
                    [inner logInfo:@"verified AXVisualSupportAgent menu bar icon is hidden"];
                    return;
                }
                double nowT = [[NSDate date] timeIntervalSinceReferenceDate];
                double backoff = MIN(30.0 * pow(2.0, inner.allowlistRestartEscalations), 900.0);
                if (nowT - inner.lastAllowlistRestartTime >= backoff) {
                    inner.lastAllowlistRestartTime = nowT;
                    inner.allowlistRestartEscalations += 1;
                    [inner logInfo:@"icon still visible after live flip; restarting MenuBarAgent to apply allowlist"];
                    restart_menubar_agent_async();
                }
            });
        }
    });
}

- (void)handleSessionResumeWithReason:(NSString *)reason delay:(double)delay {
    if (!self.running) return;
    [self scheduleAllowlistCheckAfter:delay reason:reason allowLiveFlip:YES];
    [self scheduleDebouncedLiveSweep:reason];
}

- (void)installWorkspaceObservers {
    NSNotificationCenter *ws = [NSWorkspace sharedWorkspace].notificationCenter;
    __weak NoLiveDaemonController *weakSelf = self;

    NSArray<NSNotificationName> *names = @[
        NSWorkspaceDidLaunchApplicationNotification,
        NSWorkspaceDidWakeNotification,
        NSWorkspaceScreensDidWakeNotification,
        NSWorkspaceSessionDidBecomeActiveNotification
    ];

    for (NSNotificationName name in names) {
        id obs = [ws addObserverForName:name
                                 object:nil
                                  queue:[NSOperationQueue mainQueue]
                             usingBlock:^(NSNotification *note) {
            NoLiveDaemonController *strongSelf = weakSelf;
            if (!strongSelf || !strongSelf.running) return;
            if ([note.name isEqualToString:NSWorkspaceDidWakeNotification]) {
                if (!is_screen_currently_locked()) {
                    [strongSelf handleSessionResumeWithReason:@"wake" delay:1.0];
                }
            } else if ([note.name isEqualToString:NSWorkspaceScreensDidWakeNotification]) {
                if (!is_screen_currently_locked()) {
                    [strongSelf handleSessionResumeWithReason:@"screensWake" delay:0.6];
                }
            } else if ([note.name isEqualToString:NSWorkspaceSessionDidBecomeActiveNotification]) {
                if (!is_screen_currently_locked()) {
                    [strongSelf handleSessionResumeWithReason:@"sessionActive" delay:0.6];
                }
            } else if ([note.name isEqualToString:NSWorkspaceDidLaunchApplicationNotification]) {
                NSRunningApplication *launched = note.userInfo[NSWorkspaceApplicationKey];
                NSString *bid = launched.bundleIdentifier;
                NSString *exePath = launched.executableURL.URLByStandardizingPath.path;
                if ([bid isEqualToString:@"com.apple.MenuBarAgent"] ||
                    (bid && [strongSelf.excludedBundles containsObject:bid]) ||
                    (exePath && [strongSelf.excludedBundles containsObject:exePath])) {
                    [strongSelf scheduleAllowlistCheckAfter:2.0 reason:@"appLaunch" allowLiveFlip:YES];
                }
                [strongSelf scheduleDebouncedLiveSweep:@"appLaunch"];
            }
        }];
        [self.workspaceObservers addObject:obs];
    }

    // Screen lock/unlock does not post NSWorkspaceDidWakeNotification; pre-arm
    // isAllowed=true on lock so unlock only needs a single fast isAllowed=false write.
    NSDistributedNotificationCenter *dnc = [NSDistributedNotificationCenter defaultCenter];
    id lockObs = [dnc addObserverForName:@"com.apple.screenIsLocked"
                                  object:nil
                                   queue:[NSOperationQueue mainQueue]
                              usingBlock:^(NSNotification *note) {
        (void)note;
        NoLiveDaemonController *strongSelf = weakSelf;
        if (strongSelf && strongSelf.running) {
            [strongSelf armAllowlistForUnlockWithReason:@"screenLocked"];
        }
    }];
    [self.distributedObservers addObject:lockObs];

    int lockToken = NOTIFY_TOKEN_INVALID;
    if (notify_register_dispatch("com.apple.sessionagent.screenIsLocked",
                                 &lockToken,
                                 dispatch_get_main_queue(),
                                 ^(int t) {
                                     (void)t;
                                     NoLiveDaemonController *strongSelf = weakSelf;
                                     if (strongSelf && strongSelf.running) {
                                         [strongSelf armAllowlistForUnlockWithReason:@"screenLocked"];
                                     }
                                 }) == NOTIFY_STATUS_OK) {
        self.screenLockNotifyToken = lockToken;
    }

    id unlockObs = [dnc addObserverForName:@"com.apple.screenIsUnlocked"
                                    object:nil
                                     queue:[NSOperationQueue mainQueue]
                                usingBlock:^(NSNotification *note) {
        (void)note;
        NoLiveDaemonController *strongSelf = weakSelf;
        if (strongSelf && strongSelf.running) {
            [strongSelf handleSessionResumeWithReason:@"screenUnlocked" delay:0.4];
        }
    }];
    [self.distributedObservers addObject:unlockObs];

    int unlockToken = NOTIFY_TOKEN_INVALID;
    if (notify_register_dispatch("com.apple.sessionagent.screenIsUnlocked",
                                 &unlockToken,
                                 dispatch_get_main_queue(),
                                 ^(int t) {
                                     (void)t;
                                     NoLiveDaemonController *strongSelf = weakSelf;
                                     if (strongSelf && strongSelf.running) {
                                         [strongSelf handleSessionResumeWithReason:@"screenUnlocked" delay:0.4];
                                     }
                                 }) == NOTIFY_STATUS_OK) {
        self.screenUnlockNotifyToken = unlockToken;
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
        NSURL *scoped = activate_stored_universalaccess_bookmark();
        bool ok = api.set_hidden((__bridge CFStringRef)s, hidden);
        if (scoped) {
            [scoped stopAccessingSecurityScopedResource];
        }
        return ok;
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

bool nolive_universalaccess_writable(void) {
    @autoreleasepool {
        NSURL *scoped = activate_stored_universalaccess_bookmark();
        BOOL writable = universalaccess_writable_silent();
        if (scoped) {
            [scoped stopAccessingSecurityScopedResource];
        }
        return writable ? true : false;
    }
}

bool nolive_controlcenter_access_granted(void) {
    @autoreleasepool {
        NSURL *scoped = activate_stored_controlcenter_bookmark();
        BOOL granted = controlcenter_access_granted_silent();
        if (scoped) {
            [scoped stopAccessingSecurityScopedResource];
        }
        return granted ? true : false;
    }
}

bool nolive_request_required_access(void) {
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        BOOL uaOK = request_universalaccess_write_via_ui();
        BOOL ccOK = request_controlcenter_access_via_ui();
        return (uaOK && ccOK) ? true : false;
    }
}

int32_t nolive_allowlist_is_disallowed(const char *bundle_id) {
    if (!bundle_id || bundle_id[0] == '\0') return -1;
    @autoreleasepool {
        NSURL *scoped = activate_stored_controlcenter_bookmark();
        NSString *bid = [NSString stringWithUTF8String:bundle_id];
        int32_t res = bid ? query_tracked_app_disallowed(bid) : -1;
        if (scoped) {
            [scoped stopAccessingSecurityScopedResource];
        }
        return res;
    }
}

bool nolive_allowlist_restore(const char *const *bundle_ids, size_t bundle_ids_len) {
    if (!bundle_ids || bundle_ids_len == 0) return false;
    @autoreleasepool {
        NSURL *scoped = activate_stored_controlcenter_bookmark();
        if (!controlcenter_access_granted_silent()) {
            if (scoped) [scoped stopAccessingSecurityScopedResource];
            return false;
        }
        NSMutableArray<NSString *> *bids = [NSMutableArray arrayWithCapacity:bundle_ids_len];
        for (size_t i = 0; i < bundle_ids_len; ++i) {
            if (bundle_ids[i] && bundle_ids[i][0] != '\0') {
                NSString *s = [NSString stringWithUTF8String:bundle_ids[i]];
                if (s.length > 0) [bids addObject:s];
            }
        }
        if (bids.count == 0) {
            if (scoped) [scoped stopAccessingSecurityScopedResource];
            return false;
        }
        NSData *existing = read_tracked_apps_pref_data();
        BOOL changed = NO;
        NSData *updated = tracked_apps_mutate_data(existing, bids, TrackedAppsOp::Remove, &changed);
        BOOL ok = NO;
        if (updated && changed) {
            ok = write_tracked_apps_pref_data(updated);
            if ([bids containsObject:(__bridge NSString *)kAXVisualSupportBundleID]) {
                set_ax_visual_support_visible_cc_pref(YES);
            }
            if (ok) {
                restart_menubar_agent_async();
            }
        }
        if (scoped) [scoped stopAccessingSecurityScopedResource];
        return ok ? true : false;
    }
}

int32_t nolive_tracked_apps_mutate_for_test(const uint8_t *input,
                                            size_t input_len,
                                            const char *bundle_id,
                                            int32_t op,
                                            uint8_t *out_buf,
                                            size_t out_cap,
                                            size_t *out_len,
                                            bool *out_changed) {
    if (!bundle_id || !out_buf || !out_len || !out_changed) return -2;
    @autoreleasepool {
        NSData *inData = (input && input_len > 0) ? [NSData dataWithBytes:input length:input_len] : nil;
        NSString *bid = [NSString stringWithUTF8String:bundle_id];
        if (!bid) return -3;
        BOOL changed = NO;
        NSData *res = tracked_apps_mutate_data(
            inData, @[bid], static_cast<TrackedAppsOp>(op), &changed);
        if (!res) return -1;
        if (res.length > out_cap) return -4;
        memcpy(out_buf, res.bytes, res.length);
        *out_len = res.length;
        *out_changed = changed ? true : false;
        return 0;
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
