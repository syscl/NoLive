// Plain Objective-C macOS bridge (compiled with -fobjc-arc -fno-exceptions,
// zero C++ / libc++.1.dylib). All Apple SDK C/ObjC APIs are type-checked
// directly against Apple's SDK headers, while state machines live in pure
// Sans-I/O Rust (`src/allowlist_fsm.rs`, `src/live_sweep_fsm.rs`).

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <CoreFoundation/CoreFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

#include <dlfcn.h>
#include <fcntl.h>
#include <notify.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include "fsm_ffi.h"

extern int sandbox_check(pid_t pid, const char *operation, int type, ...);

static const int kSandboxFilterPath = 1;
static const int kSandboxCheckNoReport = 0x40000000;

static const uint64_t kAllowlistPeriodicMs = 30000;
static const uint64_t kAllowlistPeriodicLeewayMs = 5000;
static const uint64_t kLivePeriodicMs = 20000;
static const uint64_t kLivePeriodicLeewayMs = 5000;
static const uint64_t kOneshotLeewayMs = 15;
static const uint64_t kSelfWriteGraceMs = 250;

// KVO context for observing cross-process DisplayInUseState updates via cfprefsd.
static char kDisplayInUseKVOContext;

static CFStringRef const kUniversalAccessDomain = CFSTR("com.apple.universalaccess");
static CFStringRef const kDisplayInUseStateKey = CFSTR("DisplayInUseState");
static CFStringRef const kHiddenClientsKey = CFSTR("APIUsageLiveActivityHiddenClients");
static CFStringRef const kTrackedApplicationsKey = CFSTR("trackedApplications");
static CFStringRef const kAXVisualSupportBundleID =
    CFSTR("com.apple.accessibility.AXVisualSupportAgent");
static CFStringRef const kStatusItemVisibleCCKey = CFSTR("NSStatusItem VisibleCC Item-0");

static NSString *const kUniversalAccessBookmarkDefaultsKey = @"NoLiveUniversalAccessBookmark";
static NSString *const kControlCenterBookmarkDefaultsKey = @"NoLiveControlCenterBookmark";

typedef bool (*AXGetHiddenFn)(CFStringRef);
typedef bool (*AXSetHiddenFn)(CFStringRef, bool);

typedef struct {
    void *handle;
    AXGetHiddenFn get_hidden;
    AXSetHiddenFn set_hidden;
} LibAccessibilityAPI;

typedef struct {
    bool verbose;
    const char *const *excluded_bundles;
    size_t excluded_bundles_len;
} NoLiveDaemonConfig;

typedef void (*NoLiveClientCallback)(const char *client_id,
                                     const char *display_name,
                                     bool hidden,
                                     void *ctx);

typedef NS_ENUM(int32_t, TrackedAppsOp) {
    TrackedAppsOpDisallow = 0,
    TrackedAppsOpAllow = 1,
    TrackedAppsOpRemove = 2,
    TrackedAppsOpRemoveIfDisallowed = 3,
};

// ---------------------------------------------------------------------------
// Monotonic Clock & Cached Immutable Paths
// ---------------------------------------------------------------------------

static uint64_t monotonic_now_ms(void) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / NSEC_PER_MSEC;
}

static NSString *universalaccess_plist_path(void) {
    static NSString *cached = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cached = [NSHomeDirectory()
            stringByAppendingPathComponent:@"Library/Preferences/com.apple.universalaccess.plist"];
    });
    return cached;
}

static NSURL *controlcenter_prefs_dir_url(void) {
    static NSURL *cached = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *dir = [NSHomeDirectory()
            stringByAppendingPathComponent:
                @"Library/Group Containers/group.com.apple.controlcenter/Library/Preferences"];
        cached = [NSURL fileURLWithPath:dir isDirectory:YES];
    });
    return cached;
}

static NSString *controlcenter_domain_path(void) {
    static NSString *cached = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cached = [controlcenter_prefs_dir_url().path
            stringByAppendingPathComponent:@"group.com.apple.controlcenter"];
    });
    return cached;
}

static NSString *controlcenter_plist_path(void) {
    static NSString *cached = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cached = [controlcenter_prefs_dir_url().path
            stringByAppendingPathComponent:@"group.com.apple.controlcenter.plist"];
    });
    return cached;
}

static NSString *ax_visual_support_anyhost_plist_path(void) {
    static NSString *cached = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cached = [NSHomeDirectory()
            stringByAppendingPathComponent:
                @"Library/Preferences/com.apple.accessibility.AXVisualSupportAgent.plist"];
    });
    return cached;
}

// ---------------------------------------------------------------------------
// Stage 1: libAccessibility Private API (Live Activity Opt-Out)
// ---------------------------------------------------------------------------

static const LibAccessibilityAPI *lib_accessibility_api(void) {
    static LibAccessibilityAPI api = {NULL, NULL, NULL};
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        api.handle = dlopen("/usr/lib/libAccessibility.dylib", RTLD_LAZY);
        if (api.handle) {
            api.get_hidden = (AXGetHiddenFn)dlsym(
                api.handle, "_AXAPIUsageLiveActivityHiddenForClient");
            api.set_hidden = (AXSetHiddenFn)dlsym(
                api.handle, "_AXAPIUsageSetLiveActivityHiddenForClient");
        }
    });
    return &api;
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

static NSDictionary<NSString *, NSString *> *collect_detected_clients(BOOL resolveMissingNames) {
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
                            : (resolveMissingNames ? friendly_name_for_client(clientID) : @"");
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
                clientsByID[hiddenID] =
                    resolveMissingNames ? friendly_name_for_client(hiddenID) : @"";
            }
        }
    }

    return clientsByID;
}

// ---------------------------------------------------------------------------
// Security-Scoped Bookmarks, Sandbox Probes & Grant UI
// ---------------------------------------------------------------------------

@interface NoLiveTargetPathPanelDelegate : NSObject <NSOpenSavePanelDelegate>
@property (nonatomic, copy) NSString *allowedPath;
@end

@implementation NoLiveTargetPathPanelDelegate
- (void)copyPath:(id)sender {
    (void)sender;
    NSPasteboard *pasteboard = NSPasteboard.generalPasteboard;
    [pasteboard clearContents];
    [pasteboard setString:self.allowedPath.stringByAbbreviatingWithTildeInPath forType:NSPasteboardTypeString];
}

- (BOOL)panel:(id)sender shouldEnableURL:(NSURL *)url {
    (void)sender;
    if (!url || !self.allowedPath) return NO;
    return [url.URLByStandardizingPath.path isEqualToString:self.allowedPath];
}
@end

static NSURL * _Nullable activate_stored_bookmark_for_key(NSString *defaultsKey) {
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

static BOOL universalaccess_writable_silent(void) {
    NSString *plistPath = universalaccess_plist_path();
    int flags = kSandboxFilterPath | kSandboxCheckNoReport;
    return sandbox_check(getpid(), "file-write-data", flags, plistPath.fileSystemRepresentation) == 0;
}

static BOOL controlcenter_access_granted_silent(void) {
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

static BOOL request_universalaccess_write_via_ui(void) {
    NSURL *scoped = activate_stored_bookmark_for_key(kUniversalAccessBookmarkDefaultsKey);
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

    // Both the panel delegate and the button target are weak references.
    NS_VALID_UNTIL_END_OF_SCOPE NoLiveTargetPathPanelDelegate *delegate = [[NoLiveTargetPathPanelDelegate alloc] init];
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
    panel.message = @"Select “com.apple.universalaccess.plist”. Other files are intentionally dimmed.\n"
                     "To jump to it, click Copy Path, then press ⇧⌘G, ⌘V and Return.";
    panel.prompt = @"Allow Access";
    NSButton *copyPath = [NSButton buttonWithTitle:@"Copy Path" target:delegate action:@selector(copyPath:)];
    [copyPath sizeToFit];
    panel.accessoryView = copyPath;
    panel.accessoryViewDisclosed = YES;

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

static BOOL request_controlcenter_access_via_ui(void) {
    NSURL *scoped = activate_stored_bookmark_for_key(kControlCenterBookmarkDefaultsKey);
    if (controlcenter_access_granted_silent()) {
        if (scoped) [scoped stopAccessingSecurityScopedResource];
        return YES;
    }
    if (scoped) [scoped stopAccessingSecurityScopedResource];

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

// ---------------------------------------------------------------------------
// Stage 2: Control Center `trackedApplications` Binary Plist & Preferences
// ---------------------------------------------------------------------------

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

/// Mutates Control Center's binary-plist `trackedApplications` payload.
/// Preserves all unrelated apps and existing metadata fields on updated entries.
static NSData * _Nullable tracked_apps_mutate_data(NSData * _Nullable inputData,
                                                   NSArray<NSString *> *targets,
                                                   TrackedAppsOp op,
                                                   NSUInteger * _Nullable outChangedCount) {
    if (outChangedCount) *outChangedCount = 0;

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

    NSUInteger changedCount = 0;
    for (NSString *rawTarget in targets) {
        if (rawTarget.length == 0) continue;
        NSString *target = normalize_tracked_target(rawTarget);

        NSInteger existingIdx = NSNotFound;
        for (NSUInteger i = 0; i + 1 < arr.count; i += 2) {
            NSString *existingID = tracked_app_id_from_key(arr[i]);
            if (existingID && [existingID isEqualToString:target]) {
                existingIdx = (NSInteger)i;
                break;
            }
        }

        if (op == TrackedAppsOpRemove || op == TrackedAppsOpRemoveIfDisallowed) {
            if (existingIdx != NSNotFound) {
                BOOL shouldRemove = (op == TrackedAppsOpRemove);
                if (!shouldRemove) {
                    id valObj = arr[(NSUInteger)(existingIdx + 1)];
                    if ([valObj isKindOfClass:[NSDictionary class]]) {
                        id allowedObj = ((NSDictionary *)valObj)[@"isAllowed"];
                        if ([allowedObj isKindOfClass:[NSNumber class]] &&
                            !((NSNumber *)allowedObj).boolValue) {
                            shouldRemove = YES;
                        }
                    }
                }
                if (shouldRemove) {
                    [arr removeObjectAtIndex:(NSUInteger)(existingIdx + 1)];
                    [arr removeObjectAtIndex:(NSUInteger)existingIdx];
                    changedCount += 1;
                }
            }
            continue;
        }

        BOOL desiredAllowed = (op == TrackedAppsOpAllow);
        if (existingIdx != NSNotFound) {
            id valObj = arr[(NSUInteger)(existingIdx + 1)];
            if ([valObj isKindOfClass:[NSDictionary class]]) {
                NSDictionary *valDict = (NSDictionary *)valObj;
                id allowedObj = valDict[@"isAllowed"];
                if ([allowedObj isKindOfClass:[NSNumber class]] &&
                    ((NSNumber *)allowedObj).boolValue == desiredAllowed) {
                    continue;
                }
                NSMutableDictionary *updated = [valDict mutableCopy];
                updated[@"isAllowed"] = @(desiredAllowed);
                arr[(NSUInteger)(existingIdx + 1)] = updated;
                changedCount += 1;
            } else {
                NSDictionary *keyDict = tracked_app_key_dict(target);
                arr[(NSUInteger)(existingIdx + 1)] = @{
                    @"isAllowed": @(desiredAllowed),
                    @"location": keyDict,
                    @"menuItemLocations": @[keyDict],
                };
                changedCount += 1;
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
            changedCount += 1;
        }
    }

    if (outChangedCount) *outChangedCount = changedCount;
    if (changedCount == 0 && inputData && inputData.length > 0) {
        return inputData;
    }

    return [NSPropertyListSerialization dataWithPropertyList:arr
                                                      format:NSPropertyListBinaryFormat_v1_0
                                                     options:0
                                                       error:nil];
}

static NSData * _Nullable read_tracked_apps_pref_data(void) {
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

static BOOL has_ax_visual_support_visible_cc_pref(void) {
    CFStringRef hosts[2] = {kCFPreferencesCurrentHost, kCFPreferencesAnyHost};
    for (size_t i = 0; i < 2; ++i) {
        CFPreferencesSynchronize(kAXVisualSupportBundleID, kCFPreferencesCurrentUser, hosts[i]);
        CFPropertyListRef val = CFPreferencesCopyValue(
            kStatusItemVisibleCCKey,
            kAXVisualSupportBundleID,
            kCFPreferencesCurrentUser,
            hosts[i]);
        if (val) {
            CFRelease(val);
            return YES;
        }
    }
    return NO;
}

/// Returns YES if AXVisualSupportAgent wrote `NSStatusItem VisibleCC Item-0 = true`
/// in AnyHost, which AppKit/AXVisualSupportAgent does every time it recreates its
/// fallback menu extra after reading our `false` ByHost default.
static BOOL ax_visual_support_anyhost_is_visible(void) {
    CFPreferencesSynchronize(
        kAXVisualSupportBundleID, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    CFPropertyListRef val = CFPreferencesCopyValue(
        kStatusItemVisibleCCKey,
        kAXVisualSupportBundleID,
        kCFPreferencesCurrentUser,
        kCFPreferencesAnyHost);
    if (!val) return NO;
    BOOL isTrue = (CFGetTypeID(val) == CFBooleanGetTypeID()) && CFBooleanGetValue((CFBooleanRef)val);
    CFRelease(val);
    return isTrue;
}

static BOOL ax_visual_support_anyhost_writable_silent(void) {
    NSString *plistPath = ax_visual_support_anyhost_plist_path();
    int flags = kSandboxFilterPath | kSandboxCheckNoReport;
    return sandbox_check(getpid(), "file-write-data", flags, plistPath.fileSystemRepresentation) == 0;
}

/// Sets (or deletes on uninstall) `NSStatusItem VisibleCC Item-0` in both ByHost
/// (CurrentHost, forcing AXVisualSupportAgent to log & re-write AnyHost on recreate)
/// and AnyHost (arming our universal zero-permission recreate detector).
/// Returns YES if the AnyHost write is kernel-permitted and synchronized.
static BOOL set_ax_visual_support_visible_cc_pref(BOOL deleteKey) {
    CFPropertyListRef val = deleteKey ? NULL : kCFBooleanFalse;
    CFPreferencesSetValue(
        kStatusItemVisibleCCKey,
        val,
        kAXVisualSupportBundleID,
        kCFPreferencesCurrentUser,
        kCFPreferencesCurrentHost);
    CFPreferencesSynchronize(
        kAXVisualSupportBundleID,
        kCFPreferencesCurrentUser,
        kCFPreferencesCurrentHost);

    if (!ax_visual_support_anyhost_writable_silent()) {
        return NO;
    }

    CFPreferencesSetValue(
        kStatusItemVisibleCCKey,
        val,
        kAXVisualSupportBundleID,
        kCFPreferencesCurrentUser,
        kCFPreferencesAnyHost);
    return CFPreferencesSynchronize(
               kAXVisualSupportBundleID,
               kCFPreferencesCurrentUser,
               kCFPreferencesAnyHost)
        ? YES
        : NO;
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
                if ([allowedObj isKindOfClass:[NSNumber class]] &&
                    !((NSNumber *)allowedObj).boolValue) {
                    return 1;
                }
            }
            return 0;
        }
    }
    return 0;
}

// ---------------------------------------------------------------------------
// WindowServer, Session-Scoped Process Control & Optional AX Visibility Check
// ---------------------------------------------------------------------------

static BOOL is_screen_currently_locked(void) {
    NSDictionary *session = CFBridgingRelease(CGSessionCopyCurrentDictionary());
    if (![session isKindOfClass:[NSDictionary class]]) return NO;
    id locked = session[@"CGSSessionScreenIsLocked"];
    return [locked isKindOfClass:[NSNumber class]] && ((NSNumber *)locked).boolValue;
}

/// Session-scoped in-process MenuBarAgent restart (zero `/usr/bin/killall` subprocesses,
/// safe under Fast User Switching).
static void restart_menubar_agent_in_process(void) {
    NSArray<NSRunningApplication *> *apps =
        [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.MenuBarAgent"];
    for (NSRunningApplication *app in apps) {
        pid_t pid = app.processIdentifier;
        if (pid > 0) {
            kill(pid, SIGTERM);
        }
    }
}

/// Optional check used silently only when the user already granted Protection Override.
static BOOL is_ax_visual_support_icon_visible(void) {
    if (!AXIsProcessTrusted()) return NO;
    NSRunningApplication *axApp =
        [NSRunningApplication
            runningApplicationsWithBundleIdentifier:(__bridge NSString *)kAXVisualSupportBundleID]
            .firstObject;
    if (!axApp) return NO;

    pid_t axPID = axApp.processIdentifier;
    AXUIElementRef appEl = AXUIElementCreateApplication(axPID);
    if (!appEl) return NO;
    AXUIElementSetMessagingTimeout(appEl, 0.2f);

    CFTypeRef extrasVal = NULL;
    if (AXUIElementCopyAttributeValue(appEl, CFSTR("AXExtrasMenuBar"), &extrasVal) != kAXErrorSuccess ||
        !extrasVal || CFGetTypeID(extrasVal) != AXUIElementGetTypeID()) {
        if (extrasVal) CFRelease(extrasVal);
        CFRelease(appEl);
        return NO;
    }

    CFTypeRef childrenVal = NULL;
    AXError err = AXUIElementCopyAttributeValue(
        (AXUIElementRef)extrasVal, kAXChildrenAttribute, &childrenVal);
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
        CFTypeRef posVal = NULL;
        CFTypeRef sizeVal = NULL;
        if (AXUIElementCopyAttributeValue(childEl, kAXPositionAttribute, &posVal) == kAXErrorSuccess &&
            AXUIElementCopyAttributeValue(childEl, kAXSizeAttribute, &sizeVal) == kAXErrorSuccess &&
            posVal && sizeVal &&
            CFGetTypeID(posVal) == AXValueGetTypeID() &&
            CFGetTypeID(sizeVal) == AXValueGetTypeID()) {
            CGPoint pt = CGPointZero;
            CGSize sz = CGSizeZero;
            if (AXValueGetValue((AXValueRef)posVal, kAXValueTypeCGPoint, &pt) &&
                AXValueGetValue((AXValueRef)sizeVal, kAXValueTypeCGSize, &sz) &&
                sz.width > 4.0 && sz.height > 4.0) {
                AXUIElementRef hitEl = NULL;
                if (AXUIElementCopyElementAtPosition(
                        systemWide,
                        (float)(pt.x + sz.width * 0.5),
                        (float)(pt.y + sz.height * 0.5),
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

// ---------------------------------------------------------------------------
// Reusable Cancellable GCD Timer Helpers
// ---------------------------------------------------------------------------

static dispatch_source_t make_reusable_timer(dispatch_block_t handler) {
    dispatch_source_t t =
        dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(t, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
    dispatch_source_set_event_handler(t, handler);
    dispatch_resume(t);
    return t;
}

static void timer_arm_oneshot(dispatch_source_t timer, uint64_t delayMs, uint64_t leewayMs) {
    if (!timer) return;
    dispatch_source_set_timer(
        timer,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delayMs * NSEC_PER_MSEC)),
        DISPATCH_TIME_FOREVER,
        leewayMs * NSEC_PER_MSEC);
}

static void timer_arm_repeating(dispatch_source_t timer, uint64_t intervalMs, uint64_t leewayMs) {
    if (!timer) return;
    uint64_t intervalNs = intervalMs * NSEC_PER_MSEC;
    dispatch_source_set_timer(
        timer,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)intervalNs),
        intervalNs,
        leewayMs * NSEC_PER_MSEC);
}

static void timer_disarm(dispatch_source_t timer) {
    if (!timer) return;
    dispatch_source_set_timer(timer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
}

// ---------------------------------------------------------------------------
// Daemon Controller (Thin Adapter Driven by Rust AllowlistFsm & LiveSweepFsm)
// ---------------------------------------------------------------------------

@interface NoLiveDaemonController : NSObject <NSApplicationDelegate>
@property (nonatomic, assign) BOOL verbose;
@property (nonatomic, assign) BOOL running;
@property (nonatomic, copy) NSArray<NSString *> *excludedTargets;
@property (nonatomic, copy) NSSet<NSString *> *excludedSet;
@property (nonatomic, assign) BOOL excludesAXVisualSupport;

// Stage 1: Live Activity debounced sweeps
@property (nonatomic, assign) NoLiveSweepFsm *sweepFsm;
@property (nonatomic, strong, nullable) NSURL *universalAccessScopedURL;
@property (nonatomic, strong, nullable) NSUserDefaults *universalAccessDefaults;
@property (nonatomic, assign) BOOL loggedUniversalAccessDenied;
@property (nonatomic, strong, nullable) dispatch_source_t liveSweepTimer;
@property (nonatomic, strong, nullable) dispatch_source_t livePeriodicTimer;
@property (nonatomic, assign) BOOL livePeriodicPaused;
@property (nonatomic, assign) uint64_t liveSelfWriteUntilMs;

// Stage 2: Control Center Allowlist FSM adapter
@property (nonatomic, assign) NoLiveAllowlistFsm *allowlistFsm;
@property (nonatomic, strong, nullable) NSURL *controlCenterScopedURL;
@property (nonatomic, strong, nullable) dispatch_source_t allowlistDirVnodeSource;
@property (nonatomic, strong, nullable) dispatch_source_t allowlistCheckTimer;
@property (nonatomic, strong, nullable) dispatch_source_t allowlistDwellTimer;
@property (nonatomic, strong, nullable) dispatch_source_t allowlistVerifyTimer;
@property (nonatomic, strong, nullable) dispatch_source_t allowlistPeriodicTimer;
@property (nonatomic, assign) BOOL allowlistPeriodicPaused;
@property (nonatomic, assign) uint64_t allowlistSelfWriteUntilMs;

@property (nonatomic, assign) BOOL hasArmedCheck;
@property (nonatomic, assign) uint64_t armedCheckGen;
@property (nonatomic, assign) uint8_t armedCheckReason;
@property (nonatomic, assign) BOOL armedCheckAllowFlip;
@property (nonatomic, assign) BOOL hasArmedDwell;
@property (nonatomic, assign) uint64_t armedDwellSessionID;
@property (nonatomic, assign) BOOL hasArmedVerify;
@property (nonatomic, assign) uint64_t armedVerifySessionID;

@property (nonatomic, assign) uint64_t lastControlCenterMtimeSec;
@property (nonatomic, assign) uint64_t lastControlCenterMtimeNsec;
@property (nonatomic, assign) uint64_t lastControlCenterInode;
@property (nonatomic, assign) uint64_t lastControlCenterSize;
@property (nonatomic, assign) BOOL hasLastControlCenterStat;

// Universal zero-permission detector for AXVisualSupportAgent menu-extra recreation
@property (nonatomic, assign) BOOL axAnyHostResetVerified;
@property (nonatomic, assign) uint64_t lastAXAnyHostMtimeSec;
@property (nonatomic, assign) uint64_t lastAXAnyHostMtimeNsec;
@property (nonatomic, assign) uint64_t lastAXAnyHostInode;
@property (nonatomic, assign) uint64_t lastAXAnyHostSize;
@property (nonatomic, assign) BOOL hasLastAXAnyHostStat;

// Observers & signals
@property (nonatomic, strong) NSMutableArray<id> *workspaceObservers;
@property (nonatomic, strong) NSMutableArray<id> *distributedObservers;
@property (nonatomic, assign) int eventTapNotifyToken;
@property (nonatomic, assign) int hiddenClientsNotifyToken;
@property (nonatomic, assign) int screenLockNotifyToken;
@property (nonatomic, assign) int screenUnlockNotifyToken;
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
    _excludedSet = [excluded copy];
    _excludedTargets =
        [excluded.allObjects sortedArrayUsingSelector:@selector(compare:)];
    _excludesAXVisualSupport =
        [_excludedSet containsObject:(__bridge NSString *)kAXVisualSupportBundleID];

    _sweepFsm = nolive_sweep_fsm_new();
    _allowlistFsm = nolive_allowlist_fsm_new();
    // Both periodic timers start disarmed (DISPATCH_TIME_FOREVER), so mark paused = YES
    // so Startup's Resume action reliably arms them immediately.
    _livePeriodicPaused = YES;
    _allowlistPeriodicPaused = YES;

    _workspaceObservers = [NSMutableArray array];
    _distributedObservers = [NSMutableArray array];
    _eventTapNotifyToken = NOTIFY_TOKEN_INVALID;
    _hiddenClientsNotifyToken = NOTIFY_TOKEN_INVALID;
    _screenLockNotifyToken = NOTIFY_TOKEN_INVALID;
    _screenUnlockNotifyToken = NOTIFY_TOKEN_INVALID;
    return self;
}

- (void)dealloc {
    if (_universalAccessDefaults) {
        [_universalAccessDefaults removeObserver:self
                                      forKeyPath:(__bridge NSString *)kDisplayInUseStateKey
                                         context:&kDisplayInUseKVOContext];
        _universalAccessDefaults = nil;
    }
    if (_sweepFsm) {
        nolive_sweep_fsm_free(_sweepFsm);
        _sweepFsm = NULL;
    }
    if (_allowlistFsm) {
        nolive_allowlist_fsm_free(_allowlistFsm);
        _allowlistFsm = NULL;
    }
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
    [self installReusableTimers];
    [self installWorkspaceObservers];

    BOOL locked = is_screen_currently_locked();

    // Stage 1: Live Activities
    const LibAccessibilityAPI *api = lib_accessibility_api();
    if (api->get_hidden && api->set_hidden) {
        self.universalAccessScopedURL =
            activate_stored_bookmark_for_key(kUniversalAccessBookmarkDefaultsKey);
        [self installLiveActivityNotifyWatcher];
        if (locked) {
            [self applySweepAction:nolive_sweep_fsm_screen_locked(self.sweepFsm)];
        } else {
            [self sweepLiveActivitiesWithReason:kSweepReasonStartup];
            self.livePeriodicPaused = NO;
            timer_arm_repeating(self.livePeriodicTimer, kLivePeriodicMs, kLivePeriodicLeewayMs);
            [self setDisplayInUseObserverActive:YES];
        }
    } else {
        [self logError:@"libAccessibility private Live Activity API is unavailable on this macOS version."];
    }

    // Stage 2: Control Center Allowlist
    self.controlCenterScopedURL =
        activate_stored_bookmark_for_key(kControlCenterBookmarkDefaultsKey);
    BOOL ccGranted = controlcenter_access_granted_silent();
    if (ccGranted) {
        [self installAllowlistDirVnodeWatcher];
    }

    uint8_t flags = (ccGranted ? kFsmEvFlagCcGranted : 0) |
                    (locked ? kFsmEvFlagScreenLocked : 0);
    [self stepAllowlistEventKind:kFsmEvStartup reason:0 flags:flags failedOp:0 token:0];

    if (self.verbose) {
        [self logInfo:[NSString stringWithFormat:@"daemon active (ua_write=%d, cc_access=%d)",
                       universalaccess_writable_silent(),
                       ccGranted]];
    }
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    (void)notification;
    [self stop];
}

- (void)stop {
    if (!self.running) return;
    self.running = NO;

    uint8_t flags = controlcenter_access_granted_silent() ? kFsmEvFlagCcGranted : 0;
    [self stepAllowlistEventKind:kFsmEvStop reason:0 flags:flags failedOp:0 token:0];

    self.hasArmedCheck = NO;
    self.hasArmedDwell = NO;
    self.hasArmedVerify = NO;

    dispatch_source_t sources[] = {
        self.allowlistCheckTimer,
        self.allowlistDwellTimer,
        self.allowlistVerifyTimer,
        self.allowlistPeriodicTimer,
        self.allowlistDirVnodeSource,
        self.liveSweepTimer,
        self.livePeriodicTimer,
    };
    for (size_t i = 0; i < sizeof(sources) / sizeof(sources[0]); ++i) {
        if (sources[i]) {
            dispatch_source_cancel(sources[i]);
        }
    }
    self.allowlistCheckTimer = nil;
    self.allowlistDwellTimer = nil;
    self.allowlistVerifyTimer = nil;
    self.allowlistPeriodicTimer = nil;
    self.allowlistDirVnodeSource = nil;
    self.liveSweepTimer = nil;
    self.livePeriodicTimer = nil;
    [self setDisplayInUseObserverActive:NO];

    if (self.controlCenterScopedURL) {
        [self.controlCenterScopedURL stopAccessingSecurityScopedResource];
        self.controlCenterScopedURL = nil;
    }
    if (self.universalAccessScopedURL) {
        [self.universalAccessScopedURL stopAccessingSecurityScopedResource];
        self.universalAccessScopedURL = nil;
    }
    self.hasLastControlCenterStat = NO;
    self.axAnyHostResetVerified = NO;
    self.hasLastAXAnyHostStat = NO;

    if (self.eventTapNotifyToken != NOTIFY_TOKEN_INVALID) {
        notify_cancel(self.eventTapNotifyToken);
        self.eventTapNotifyToken = NOTIFY_TOKEN_INVALID;
    }
    if (self.hiddenClientsNotifyToken != NOTIFY_TOKEN_INVALID) {
        notify_cancel(self.hiddenClientsNotifyToken);
        self.hiddenClientsNotifyToken = NOTIFY_TOKEN_INVALID;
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
    dispatch_source_t (^makeSig)(int) = ^dispatch_source_t(int sig) {
        dispatch_source_t src = dispatch_source_create(
            DISPATCH_SOURCE_TYPE_SIGNAL, (uintptr_t)sig, 0, dispatch_get_main_queue());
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

    self.sigintSource = makeSig(SIGINT);
    self.sigtermSource = makeSig(SIGTERM);
}

- (void)installReusableTimers {
    __weak NoLiveDaemonController *weakSelf = self;

    self.allowlistCheckTimer = make_reusable_timer(^{
        NoLiveDaemonController *s = weakSelf;
        if (s && s.running) [s onAllowlistCheckTimerFired];
    });
    self.allowlistDwellTimer = make_reusable_timer(^{
        NoLiveDaemonController *s = weakSelf;
        if (s && s.running) [s onAllowlistDwellTimerFired];
    });
    self.allowlistVerifyTimer = make_reusable_timer(^{
        NoLiveDaemonController *s = weakSelf;
        if (s && s.running) [s onAllowlistVerifyTimerFired];
    });
    self.allowlistPeriodicTimer = make_reusable_timer(^{
        NoLiveDaemonController *s = weakSelf;
        if (s && s.running) [s onAllowlistPeriodicTick];
    });
    self.liveSweepTimer = make_reusable_timer(^{
        NoLiveDaemonController *s = weakSelf;
        if (s && s.running) [s onLiveSweepTimerFired];
    });
    self.livePeriodicTimer = make_reusable_timer(^{
        NoLiveDaemonController *s = weakSelf;
        if (s && s.running && !nolive_sweep_fsm_is_locked(s.sweepFsm)) {
            [s sweepLiveActivitiesWithReason:kSweepReasonPeriodic];
        }
    });
}

// MARK: - Stage 1 Live Activity Adapter (Driven by Rust LiveSweepFsm)

- (void)applySweepAction:(NoLiveSweepAction)act {
    if (act.timer_op == kFsmTimerCancel) {
        timer_disarm(self.liveSweepTimer);
    } else if (act.timer_op == kFsmTimerSchedule) {
        timer_arm_oneshot(self.liveSweepTimer, act.schedule_delay_ms, kOneshotLeewayMs);
    }

    if (act.periodic_op != kFsmPeriodicKeep) {
        BOOL wantPaused = (act.periodic_op == kFsmPeriodicPause);
        if (wantPaused != self.livePeriodicPaused) {
            self.livePeriodicPaused = wantPaused;
            if (wantPaused) {
                timer_disarm(self.livePeriodicTimer);
                [self setDisplayInUseObserverActive:NO];
            } else {
                timer_arm_repeating(self.livePeriodicTimer, kLivePeriodicMs, kLivePeriodicLeewayMs);
                [self setDisplayInUseObserverActive:YES];
            }
        }
    }

    if (act.run_now) {
        [self sweepLiveActivitiesWithReason:act.run_reason];
    }
}

- (void)triggerDebouncedLiveSweep:(NoLiveSweepReason)reason {
    const LibAccessibilityAPI *api = lib_accessibility_api();
    if (!self.running || !api->get_hidden || !api->set_hidden) return;
    [self applySweepAction:nolive_sweep_fsm_trigger(
        self.sweepFsm, (uint8_t)reason, monotonic_now_ms())];
}

- (void)onLiveSweepTimerFired {
    timer_disarm(self.liveSweepTimer);
    [self applySweepAction:nolive_sweep_fsm_timer_fired(self.sweepFsm, monotonic_now_ms())];
}

- (void)setDisplayInUseObserverActive:(BOOL)active {
    if (active) {
        if (self.universalAccessDefaults || !self.running) return;
        const LibAccessibilityAPI *api = lib_accessibility_api();
        if (!api->get_hidden || !api->set_hidden) return;
        NSUserDefaults *defaults = [[NSUserDefaults alloc]
            initWithSuiteName:(__bridge NSString *)kUniversalAccessDomain];
        if (!defaults) return;
        [defaults addObserver:self
                   forKeyPath:(__bridge NSString *)kDisplayInUseStateKey
                      options:0
                      context:&kDisplayInUseKVOContext];
        self.universalAccessDefaults = defaults;
    } else {
        if (!self.universalAccessDefaults) return;
        [self.universalAccessDefaults removeObserver:self
                                          forKeyPath:(__bridge NSString *)kDisplayInUseStateKey
                                             context:&kDisplayInUseKVOContext];
        self.universalAccessDefaults = nil;
    }
}

// Key-specific cross-process KVO on DisplayInUseState via cfprefsd: fires
// immediately when AXVisualSupportAgent flushes its 10s debounced client list,
// ignores NoLive's own writes to APIUsageLiveActivityHiddenClients, and detaches
// while locked to preserve zero-wakeup lock mode.
- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey, id> *)change
                       context:(void *)context {
    if (context != &kDisplayInUseKVOContext) {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.running && object == self.universalAccessDefaults) {
            [self triggerDebouncedLiveSweep:kSweepReasonClientState];
        }
    });
}

- (BOOL)ensureUniversalAccessWritableSilent {
    if (universalaccess_writable_silent()) {
        return YES;
    }
    if (self.universalAccessScopedURL) {
        [self.universalAccessScopedURL stopAccessingSecurityScopedResource];
        self.universalAccessScopedURL = nil;
    }
    self.universalAccessScopedURL =
        activate_stored_bookmark_for_key(kUniversalAccessBookmarkDefaultsKey);
    return universalaccess_writable_silent();
}

// Fast path on eventTapAdded: AXVisualSupportAgent presents the Live Activity
// immediately while debouncing DisplayInUseState writes by 10s. Inspect active
// modifying tap owners via CGGetEventTapList (mirroring XVSEventTapMonitor's
// self-tap and zero-mask filters) to opt out newly launched third-party apps
// without installing a tap or reading input events.
- (void)checkActiveTapOwners {
    if (!self.running || nolive_sweep_fsm_is_locked(self.sweepFsm)) return;
    const LibAccessibilityAPI *api = lib_accessibility_api();
    if (!api->get_hidden || !api->set_hidden) return;
    if (![self ensureUniversalAccessWritableSilent]) return;

    uint32_t tapCount = 0;
    if (CGGetEventTapList(0, NULL, &tapCount) != kCGErrorSuccess || tapCount == 0) {
        return;
    }
    enum {
        kStackTapCap = 128,
        kMaxTapCap = 16384,
    };
    if (tapCount > kMaxTapCap) return;

    uint32_t cap = tapCount + 16;
    if (cap > kMaxTapCap) cap = kMaxTapCap;

    CGEventTapInformation stackTaps[kStackTapCap];
    CGEventTapInformation *taps = stackTaps;
    CGEventTapInformation *heapTaps = NULL;
    if (cap > kStackTapCap) {
        heapTaps = (CGEventTapInformation *)calloc(cap, sizeof(CGEventTapInformation));
        if (!heapTaps) return;
        taps = heapTaps;
    }

    uint32_t actualCount = 0;
    if (CGGetEventTapList(cap, taps, &actualCount) != kCGErrorSuccess) {
        free(heapTaps);
        return;
    }
    if (actualCount > cap) actualCount = cap;

    pid_t selfPid = getpid();
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSUInteger hiddenNow = 0;

    for (uint32_t i = 0; i < actualCount; ++i) {
        const CGEventTapInformation *tap = &taps[i];
        if (!tap->enabled ||
            tap->options != kCGEventTapOptionDefault ||
            tap->tappingProcess <= 0 ||
            tap->tappingProcess == selfPid ||
            tap->tappingProcess == tap->processBeingTapped ||
            tap->eventsOfInterest == 0) {
            continue;
        }

        NSRunningApplication *app = [NSRunningApplication
            runningApplicationWithProcessIdentifier:tap->tappingProcess];
        NSString *bid = app.bundleIdentifier;
        if (bid.length == 0 || [bid hasPrefix:@"com.apple."] || [seen containsObject:bid]) {
            continue;
        }
        [seen addObject:bid];

        CFStringRef cfID = (__bridge CFStringRef)bid;
        if (api->get_hidden(cfID)) continue;

        self.liveSelfWriteUntilMs = monotonic_now_ms() + kSelfWriteGraceMs;
        if (api->set_hidden(cfID, true)) {
            hiddenNow += 1;
            if (self.verbose) {
                NSString *display = app.localizedName;
                if (display.length == 0) display = friendly_name_for_client(bid);
                [self logInfo:[NSString stringWithFormat:@"auto-hid Live Activity for %@ (%@) [activeTap]",
                               display, bid]];
            }
        }
    }

    free(heapTaps);

    if (hiddenNow > 0) {
        uint8_t flags = is_screen_currently_locked() ? kFsmEvFlagScreenLocked : 0;
        [self stepAllowlistEventKind:kFsmEvLiveActivitiesHidden
                              reason:0
                               flags:flags
                            failedOp:0
                               token:0];
    }
}

- (void)sweepLiveActivitiesWithReason:(uint8_t)reason {
    const LibAccessibilityAPI *api = lib_accessibility_api();
    if (!api->get_hidden || !api->set_hidden) return;

    if (![self ensureUniversalAccessWritableSilent]) {
        if (!self.loggedUniversalAccessDenied) {
            self.loggedUniversalAccessDenied = YES;
            [self logError:@"Universal Access preferences write not granted. Run `nolive grant` (no Full Disk Access required)."];
        }
        return;
    }
    self.loggedUniversalAccessDenied = NO;

    // Skip LaunchServices friendly-name lookups unless actually hiding & logging.
    NSDictionary<NSString *, NSString *> *clients = collect_detected_clients(NO);
    NSUInteger hiddenNow = 0;

    for (NSString *clientID in clients) {
        CFStringRef cfID = (__bridge CFStringRef)clientID;
        if (!api->get_hidden(cfID)) {
            self.liveSelfWriteUntilMs = monotonic_now_ms() + kSelfWriteGraceMs;
            if (api->set_hidden(cfID, true)) {
                hiddenNow += 1;
                if (self.verbose) {
                    NSString *display = clients[clientID];
                    if (display.length == 0) display = friendly_name_for_client(clientID);
                    [self logInfo:[NSString stringWithFormat:@"auto-hid Live Activity for %@ (%@) [%s]",
                                   display, clientID, nolive_sweep_reason_name(reason)]];
                }
            }
        }
    }

    NSString *selfID = NSBundle.mainBundle.bundleIdentifier;
    if (selfID.length > 0) {
        CFStringRef cfSelf = (__bridge CFStringRef)selfID;
        if (!api->get_hidden(cfSelf)) {
            self.liveSelfWriteUntilMs = monotonic_now_ms() + kSelfWriteGraceMs;
            if (api->set_hidden(cfSelf, true)) {
                hiddenNow += 1;
                [self logInfo:[NSString stringWithFormat:@"auto-hid Live Activity for self (%@)", selfID]];
            }
        }
    }

    if (hiddenNow > 0) {
        uint8_t flags = is_screen_currently_locked() ? kFsmEvFlagScreenLocked : 0;
        [self stepAllowlistEventKind:kFsmEvLiveActivitiesHidden
                              reason:0
                               flags:flags
                            failedOp:0
                               token:0];
    }

    if (hiddenNow == 0 && reason == kSweepReasonStartup) {
        [self logInfo:[NSString stringWithFormat:@"all %lu detected Live Activity client(s) already hidden",
                       (unsigned long)clients.count]];
    }
}

- (void)installLiveActivityNotifyWatcher {
    __weak NoLiveDaemonController *weakSelf = self;
    int token = NOTIFY_TOKEN_INVALID;
    if (notify_register_dispatch("com.apple.coregraphics.eventTapAdded",
                                 &token,
                                 dispatch_get_main_queue(),
                                 ^(int t) {
                                     (void)t;
                                     NoLiveDaemonController *s = weakSelf;
                                     if (!s || !s.running) return;
                                     [s checkActiveTapOwners];
                                     [s triggerDebouncedLiveSweep:kSweepReasonEventTapAdded];
                                     if (nolive_allowlist_fsm_wants_vnode_io(s.allowlistFsm)) {
                                         uint8_t flags = is_screen_currently_locked()
                                             ? kFsmEvFlagScreenLocked : 0;
                                         [s stepAllowlistEventKind:kFsmEvEventTapAdded
                                                            reason:0
                                                             flags:flags
                                                          failedOp:0
                                                             token:0];
                                     }
                                 }) == NOTIFY_STATUS_OK) {
        self.eventTapNotifyToken = token;
    }

    int hiddenToken = NOTIFY_TOKEN_INVALID;
    if (notify_register_dispatch(
            "com.apple.accessibility.api-usage.live-activity-hidden-clients.changed",
            &hiddenToken,
            dispatch_get_main_queue(),
            ^(int t) {
                (void)t;
                NoLiveDaemonController *s = weakSelf;
                if (!s || !s.running) return;
                if (monotonic_now_ms() < s.liveSelfWriteUntilMs) {
                    return;
                }
                [s triggerDebouncedLiveSweep:kSweepReasonHiddenClientsChanged];
                if (nolive_allowlist_fsm_wants_vnode_io(s.allowlistFsm)) {
                    uint8_t flags = is_screen_currently_locked()
                        ? kFsmEvFlagScreenLocked : 0;
                    [s stepAllowlistEventKind:kFsmEvHiddenClientsChanged
                                       reason:0
                                        flags:flags
                                     failedOp:0
                                        token:0];
                }
            }) == NOTIFY_STATUS_OK) {
        self.hiddenClientsNotifyToken = hiddenToken;
    }
}

// MARK: - Stage 2 Control Center Allowlist Adapter (Driven by Rust AllowlistFsm)

- (BOOL)writeAllowlistOp:(TrackedAppsOp)op didChange:(BOOL * _Nullable)outDidChange {
    if (outDidChange) *outDidChange = NO;
    if (self.excludedTargets.count == 0) return NO;

    NSData *existing = read_tracked_apps_pref_data();
    NSUInteger changedCount = 0;
    NSData *updated = tracked_apps_mutate_data(existing, self.excludedTargets, op, &changedCount);
    if (!updated) {
        self.hasLastControlCenterStat = NO;
        [self logError:@"failed to parse/update Control Center trackedApplications plist"];
        return NO;
    }

    if (changedCount == 0) {
        [self recordControlCenterPlistStat];
        return YES;
    }

    self.allowlistSelfWriteUntilMs = monotonic_now_ms() + kSelfWriteGraceMs;
    BOOL ok = write_tracked_apps_pref_data(updated);
    if (ok) {
        if (op == TrackedAppsOpDisallow && self.excludesAXVisualSupport) {
            BOOL anyHostOK = set_ax_visual_support_visible_cc_pref(NO);
            self.axAnyHostResetVerified = anyHostOK;
            if (!anyHostOK) {
                [self recordAXAnyHostPlistStat];
            }
        }
        [self recordControlCenterPlistStat];
        if (outDidChange) *outDidChange = YES;
    } else {
        self.allowlistSelfWriteUntilMs = 0;
        self.hasLastControlCenterStat = NO;
        [self logError:@"cfprefsd rejected writing Control Center trackedApplications"];
    }
    return ok;
}

- (void)stepAllowlistEventKind:(NoLiveFsmEventKind)kind
                        reason:(uint8_t)reason
                         flags:(uint8_t)flags
                      failedOp:(uint8_t)failedOp
                         token:(uint64_t)token {
    if (!self.allowlistFsm) return;
    if (!self.running && kind != kFsmEvStop) return;

    NoLiveFsmEvent ev = {
        .now_ms = monotonic_now_ms(),
        .token = token,
        .kind = (uint8_t)kind,
        .reason = reason,
        .flags = flags,
        .failed_op = failedOp,
        ._pad = 0,
    };

    NoLiveFsmActions a = nolive_allowlist_fsm_step(self.allowlistFsm, ev);
    [self applyAllowlistActions:a];
}

- (void)applyAllowlistActions:(NoLiveFsmActions)a {
    switch (a.log_note) {
        case kFsmLogAccessDenied:
            [self logError:@"Control Center preferences access not granted. Run `nolive grant` (App Data only, no Full Disk Access)."];
            break;
        case kFsmLogVerifiedHidden:
            [self logInfo:@"verified AXVisualSupportAgent menu bar icon is hidden"];
            break;
        case kFsmLogRestartingMenuBarAgent:
            [self logInfo:@"icon still visible after live flip; restarting MenuBarAgent to apply allowlist"];
            break;
        case kFsmLogCooldownSkipped:
            [self logInfo:[NSString stringWithFormat:@"live flip skipped by cooldown [%s]; ensured isAllowed=false",
                           nolive_fsm_reason_name(a.log_reason)]];
            break;
        default:
            break;
    }

    // Update timers before write execution so closed-loop WriteFailed rollback overrides cleanly.
    if (a.check_timer_op == kFsmTimerCancel) {
        self.hasArmedCheck = NO;
        timer_disarm(self.allowlistCheckTimer);
    } else if (a.check_timer_op == kFsmTimerSchedule) {
        self.hasArmedCheck = YES;
        self.armedCheckGen = a.check_gen;
        self.armedCheckReason = a.check_reason;
        self.armedCheckAllowFlip = (a.flags & kFsmActFlagCheckAllowLiveFlip) != 0;
        timer_arm_oneshot(self.allowlistCheckTimer, a.check_delay_ms, kOneshotLeewayMs);
    }

    if (a.dwell_timer_op == kFsmTimerCancel) {
        self.hasArmedDwell = NO;
        timer_disarm(self.allowlistDwellTimer);
    } else if (a.dwell_timer_op == kFsmTimerSchedule) {
        self.hasArmedDwell = YES;
        self.armedDwellSessionID = a.session_id;
        timer_arm_oneshot(self.allowlistDwellTimer, a.dwell_delay_ms, kOneshotLeewayMs);
    }

    if (a.verify_timer_op == kFsmTimerCancel) {
        self.hasArmedVerify = NO;
        timer_disarm(self.allowlistVerifyTimer);
    } else if (a.verify_timer_op == kFsmTimerSchedule) {
        if (AXIsProcessTrusted()) {
            self.hasArmedVerify = YES;
            self.armedVerifySessionID = a.session_id;
            timer_arm_oneshot(self.allowlistVerifyTimer, a.verify_delay_ms, kOneshotLeewayMs);
        }
    }

    if (a.periodic_op != kFsmPeriodicKeep) {
        BOOL wantPaused = (a.periodic_op == kFsmPeriodicPause);
        if (wantPaused != self.allowlistPeriodicPaused) {
            self.allowlistPeriodicPaused = wantPaused;
            if (wantPaused) {
                timer_disarm(self.allowlistPeriodicTimer);
            } else {
                timer_arm_repeating(
                    self.allowlistPeriodicTimer, kAllowlistPeriodicMs, kAllowlistPeriodicLeewayMs);
            }
        }
    }

    if (a.write_op != kFsmWriteNone) {
        BOOL ok = NO;
        BOOL didChange = NO;
        BOOL preArmed = (a.flags & kFsmActFlagWritePreArmed) != 0;
        if (a.write_op == kFsmWritePreArmAllow) {
            ok = [self writeAllowlistOp:TrackedAppsOpAllow didChange:&didChange];
            if (ok && didChange) {
                [self logInfo:@"pre-armed allowlist (isAllowed=true) for fast unlock"];
            }
        } else if (a.write_op == kFsmWriteLiveFlipAllow) {
            ok = [self writeAllowlistOp:TrackedAppsOpAllow didChange:&didChange];
            if (ok) {
                [self logInfo:[NSString stringWithFormat:@"performing live allowlist transition (true -> false) [%s]",
                               nolive_fsm_reason_name(a.write_reason)]];
            }
        } else if (a.write_op == kFsmWriteDisallow) {
            ok = [self writeAllowlistOp:TrackedAppsOpDisallow didChange:&didChange];
            if (ok && (didChange || preArmed)) {
                [self logInfo:[NSString stringWithFormat:
                               preArmed ? @"completed pre-armed unlock transition (isAllowed=false) [%s]"
                                        : @"applied Control Center allowlist (isAllowed=false) [%s]",
                               nolive_fsm_reason_name(a.write_reason)]];
            }
        }

        if (!ok) {
            uint8_t failFlags = preArmed ? kFsmEvFlagFailedPreArmed : 0;
            [self stepAllowlistEventKind:kFsmEvWriteFailed
                                  reason:a.write_reason
                                   flags:failFlags
                                failedOp:a.write_op
                                   token:0];
        }
    }

    if (a.flags & kFsmActFlagRestartMenuBarAgent) {
        restart_menubar_agent_in_process();
    }
}

- (void)onAllowlistCheckTimerFired {
    timer_disarm(self.allowlistCheckTimer);
    if (!self.hasArmedCheck) return;
    self.hasArmedCheck = NO;

    uint64_t generation = self.armedCheckGen;
    uint8_t reason = self.armedCheckReason;
    BOOL allowFlip = self.armedCheckAllowFlip;

    // Lazy pre-I/O check: skip all syscalls/IPCs if stale.
    if (!nolive_allowlist_fsm_is_check_gen_live(self.allowlistFsm, generation)) {
        return;
    }

    BOOL ccGranted = controlcenter_access_granted_silent();
    BOOL locked = is_screen_currently_locked();
    BOOL axVisible = NO;
    if (ccGranted && !locked) {
        if (nolive_allowlist_fsm_is_unlock_probing(self.allowlistFsm)) {
            axVisible = [self isAXVisualSupportMenuExtraRecreated];
        } else if (nolive_allowlist_fsm_needs_ax_for_check(self.allowlistFsm, allowFlip)) {
            axVisible = [self isAXVisualSupportMenuExtraRecreated] || is_ax_visual_support_icon_visible();
        }
    }

    uint8_t flags = (allowFlip ? kFsmEvFlagAllowLiveFlip : 0) |
                    (ccGranted ? kFsmEvFlagCcGranted : 0) |
                    (locked ? kFsmEvFlagScreenLocked : 0) |
                    (axVisible ? kFsmEvFlagAxIconVisible : 0);
    [self stepAllowlistEventKind:kFsmEvScheduledCheckFired
                          reason:reason
                           flags:flags
                        failedOp:0
                           token:generation];
}

- (void)onAllowlistDwellTimerFired {
    timer_disarm(self.allowlistDwellTimer);
    if (!self.hasArmedDwell) return;
    self.hasArmedDwell = NO;

    uint64_t sid = self.armedDwellSessionID;
    if (!nolive_allowlist_fsm_is_session_live(self.allowlistFsm, sid)) {
        return;
    }

    uint8_t flags = is_screen_currently_locked() ? kFsmEvFlagScreenLocked : 0;
    [self stepAllowlistEventKind:kFsmEvFlipDwellCompleted
                          reason:0
                           flags:flags
                        failedOp:0
                           token:sid];
}

- (void)onAllowlistVerifyTimerFired {
    timer_disarm(self.allowlistVerifyTimer);
    if (!self.hasArmedVerify) return;
    self.hasArmedVerify = NO;

    uint64_t sid = self.armedVerifySessionID;
    if (!nolive_allowlist_fsm_is_session_live(self.allowlistFsm, sid)) {
        return;
    }

    BOOL locked = is_screen_currently_locked();
    BOOL axVisible = locked ? NO : is_ax_visual_support_icon_visible();
    uint8_t flags = (locked ? kFsmEvFlagScreenLocked : 0) |
                    (axVisible ? kFsmEvFlagAxIconVisible : 0);
    [self stepAllowlistEventKind:kFsmEvVerifyAfterFlipFired
                          reason:0
                           flags:flags
                        failedOp:0
                           token:sid];
}

- (void)onAllowlistPeriodicTick {
    if (!nolive_allowlist_fsm_wants_periodic_io(self.allowlistFsm)) {
        return;
    }
    BOOL ccGranted = controlcenter_access_granted_silent();
    if (!ccGranted) {
        if (self.controlCenterScopedURL) {
            [self.controlCenterScopedURL stopAccessingSecurityScopedResource];
            self.controlCenterScopedURL = nil;
        }
        self.controlCenterScopedURL =
            activate_stored_bookmark_for_key(kControlCenterBookmarkDefaultsKey);
        ccGranted = controlcenter_access_granted_silent();
    }
    if (ccGranted && !self.allowlistDirVnodeSource) {
        [self installAllowlistDirVnodeWatcher];
    }
    BOOL locked = is_screen_currently_locked();
    if (locked) {
        return;
    }
    BOOL plistChanged = [self controlCenterPlistStatChanged];
    BOOL axVisible = ccGranted
        ? ([self isAXVisualSupportMenuExtraRecreated] || is_ax_visual_support_icon_visible())
        : NO;

    uint8_t flags = (ccGranted ? kFsmEvFlagCcGranted : 0) |
                    (plistChanged ? kFsmEvFlagPlistChanged : 0) |
                    (axVisible ? kFsmEvFlagAxIconVisible : 0);
    [self stepAllowlistEventKind:kFsmEvPeriodicTick
                          reason:0
                           flags:flags
                        failedOp:0
                           token:0];
}

- (void)recordControlCenterPlistStat {
    struct stat st;
    if (stat(controlcenter_plist_path().fileSystemRepresentation, &st) == 0) {
        self.lastControlCenterMtimeSec = (uint64_t)st.st_mtimespec.tv_sec;
        self.lastControlCenterMtimeNsec = (uint64_t)st.st_mtimespec.tv_nsec;
        self.lastControlCenterInode = (uint64_t)st.st_ino;
        self.lastControlCenterSize = (uint64_t)st.st_size;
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
    return (uint64_t)st.st_mtimespec.tv_sec != self.lastControlCenterMtimeSec ||
           (uint64_t)st.st_mtimespec.tv_nsec != self.lastControlCenterMtimeNsec ||
           (uint64_t)st.st_ino != self.lastControlCenterInode ||
           (uint64_t)st.st_size != self.lastControlCenterSize;
}

- (void)recordAXAnyHostPlistStat {
    struct stat st;
    if (stat(ax_visual_support_anyhost_plist_path().fileSystemRepresentation, &st) == 0) {
        self.lastAXAnyHostMtimeSec = (uint64_t)st.st_mtimespec.tv_sec;
        self.lastAXAnyHostMtimeNsec = (uint64_t)st.st_mtimespec.tv_nsec;
        self.lastAXAnyHostInode = (uint64_t)st.st_ino;
        self.lastAXAnyHostSize = (uint64_t)st.st_size;
        self.hasLastAXAnyHostStat = YES;
    } else {
        self.hasLastAXAnyHostStat = NO;
    }
}

- (BOOL)axAnyHostPlistStatChanged {
    struct stat st;
    if (stat(ax_visual_support_anyhost_plist_path().fileSystemRepresentation, &st) != 0) {
        return NO;
    }
    if (!self.hasLastAXAnyHostStat) return NO;
    return (uint64_t)st.st_mtimespec.tv_sec != self.lastAXAnyHostMtimeSec ||
           (uint64_t)st.st_mtimespec.tv_nsec != self.lastAXAnyHostMtimeNsec ||
           (uint64_t)st.st_ino != self.lastAXAnyHostInode ||
           (uint64_t)st.st_size != self.lastAXAnyHostSize;
}

- (BOOL)isAXVisualSupportMenuExtraRecreated {
    if (!self.excludesAXVisualSupport) return NO;
    if (self.axAnyHostResetVerified) {
        return ax_visual_support_anyhost_is_visible();
    }
    return self.hasLastAXAnyHostStat && [self axAnyHostPlistStatChanged];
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
        NoLiveDaemonController *s = weakSelf;
        if (!s || !s.running) return;
        if (monotonic_now_ms() < s.allowlistSelfWriteUntilMs) {
            [s recordControlCenterPlistStat];
            return;
        }
        if (!nolive_allowlist_fsm_wants_vnode_io(s.allowlistFsm)) {
            return;
        }
        if (![s controlCenterPlistStatChanged]) {
            return;
        }
        BOOL ccGranted = controlcenter_access_granted_silent();
        BOOL locked = is_screen_currently_locked();
        uint8_t flags = (ccGranted ? kFsmEvFlagCcGranted : 0) |
                        (locked ? kFsmEvFlagScreenLocked : 0) |
                        kFsmEvFlagPlistChanged;
        [s stepAllowlistEventKind:kFsmEvVnodeChanged reason:0 flags:flags failedOp:0 token:0];
    });
    dispatch_source_set_cancel_handler(src, ^{
        close(fd);
    });
    dispatch_resume(src);
    self.allowlistDirVnodeSource = src;
}

// MARK: - System Observers

- (void)handleScreenLocked {
    if (!self.running) return;
    [self applySweepAction:nolive_sweep_fsm_screen_locked(self.sweepFsm)];
    uint8_t flags = controlcenter_access_granted_silent() ? kFsmEvFlagCcGranted : 0;
    [self stepAllowlistEventKind:kFsmEvScreenLocked reason:0 flags:flags failedOp:0 token:0];
}

- (void)handleScreenUnlocked {
    if (!self.running) return;
    [self stepAllowlistEventKind:kFsmEvScreenUnlocked reason:0 flags:0 failedOp:0 token:0];
    [self applySweepAction:nolive_sweep_fsm_screen_unlocked(self.sweepFsm, monotonic_now_ms())];
}

- (void)handleScreenSaverStarted {
    if (!self.running) return;
    [self applySweepAction:nolive_sweep_fsm_screen_locked(self.sweepFsm)];
    uint8_t flags = controlcenter_access_granted_silent() ? kFsmEvFlagCcGranted : 0;
    [self stepAllowlistEventKind:kFsmEvScreenSaverStarted reason:0 flags:flags failedOp:0 token:0];
}

- (void)handleScreenSaverStopped {
    if (!self.running) return;
    BOOL locked = is_screen_currently_locked();
    uint8_t flags = locked ? kFsmEvFlagScreenLocked : 0;
    [self stepAllowlistEventKind:kFsmEvScreenSaverStopped reason:0 flags:flags failedOp:0 token:0];
    if (!locked) {
        [self applySweepAction:nolive_sweep_fsm_screen_unlocked(self.sweepFsm, monotonic_now_ms())];
    }
}

- (void)handleSleepEvent:(NoLiveFsmEventKind)evKind {
    if (!self.running) return;
    [self applySweepAction:nolive_sweep_fsm_screen_locked(self.sweepFsm)];
    uint8_t flags = controlcenter_access_granted_silent() ? kFsmEvFlagCcGranted : 0;
    [self stepAllowlistEventKind:evKind reason:0 flags:flags failedOp:0 token:0];
}

- (void)handleResumeEvent:(NoLiveFsmEventKind)evKind sweepReason:(NoLiveSweepReason)sweepReason {
    if (!self.running) return;
    BOOL locked = is_screen_currently_locked();
    uint8_t flags = locked ? kFsmEvFlagScreenLocked : 0;
    [self stepAllowlistEventKind:evKind reason:0 flags:flags failedOp:0 token:0];
    if (!locked) {
        if (nolive_sweep_fsm_is_locked(self.sweepFsm)) {
            [self applySweepAction:nolive_sweep_fsm_screen_unlocked(self.sweepFsm, monotonic_now_ms())];
        } else {
            [self triggerDebouncedLiveSweep:sweepReason];
        }
    }
}

- (void)installWorkspaceObservers {
    NSNotificationCenter *ws = [NSWorkspace sharedWorkspace].notificationCenter;
    __weak NoLiveDaemonController *weakSelf = self;

    NSArray<NSNotificationName> *names = @[
        NSWorkspaceDidLaunchApplicationNotification,
        NSWorkspaceWillSleepNotification,
        NSWorkspaceScreensDidSleepNotification,
        NSWorkspaceDidWakeNotification,
        NSWorkspaceScreensDidWakeNotification,
        NSWorkspaceSessionDidBecomeActiveNotification
    ];

    for (NSNotificationName name in names) {
        id obs = [ws addObserverForName:name
                                 object:nil
                                  queue:[NSOperationQueue mainQueue]
                             usingBlock:^(NSNotification *note) {
            NoLiveDaemonController *s = weakSelf;
            if (!s || !s.running) return;
            if ([note.name isEqualToString:NSWorkspaceWillSleepNotification]) {
                [s handleSleepEvent:kFsmEvWillSleep];
            } else if ([note.name isEqualToString:NSWorkspaceScreensDidSleepNotification]) {
                [s handleSleepEvent:kFsmEvScreensDidSleep];
            } else if ([note.name isEqualToString:NSWorkspaceDidWakeNotification]) {
                [s handleResumeEvent:kFsmEvWake sweepReason:kSweepReasonWake];
            } else if ([note.name isEqualToString:NSWorkspaceScreensDidWakeNotification]) {
                [s handleResumeEvent:kFsmEvScreensWake sweepReason:kSweepReasonScreensWake];
            } else if ([note.name isEqualToString:NSWorkspaceSessionDidBecomeActiveNotification]) {
                [s handleResumeEvent:kFsmEvSessionActive sweepReason:kSweepReasonSessionActive];
            } else if ([note.name isEqualToString:NSWorkspaceDidLaunchApplicationNotification]) {
                NSRunningApplication *launched = note.userInfo[NSWorkspaceApplicationKey];
                NSString *bid = launched.bundleIdentifier;
                NSString *exePath = launched.executableURL.URLByStandardizingPath.path;
                if ([bid isEqualToString:@"com.apple.MenuBarAgent"] ||
                    (bid && [s.excludedSet containsObject:bid]) ||
                    (exePath && [s.excludedSet containsObject:exePath])) {
                    uint8_t flags = is_screen_currently_locked() ? kFsmEvFlagScreenLocked : 0;
                    [s stepAllowlistEventKind:kFsmEvAppLaunched reason:0 flags:flags failedOp:0 token:0];
                }
                [s triggerDebouncedLiveSweep:kSweepReasonAppLaunch];
            }
        }];
        [self.workspaceObservers addObject:obs];
    }

    NSDistributedNotificationCenter *dnc = [NSDistributedNotificationCenter defaultCenter];
    id lockObs = [dnc addObserverForName:@"com.apple.screenIsLocked"
                                  object:nil
                                   queue:[NSOperationQueue mainQueue]
                              usingBlock:^(NSNotification *note) {
        (void)note;
        NoLiveDaemonController *s = weakSelf;
        if (s && s.running) [s handleScreenLocked];
    }];
    [self.distributedObservers addObject:lockObs];

    int lockToken = NOTIFY_TOKEN_INVALID;
    if (notify_register_dispatch("com.apple.sessionagent.screenIsLocked",
                                 &lockToken,
                                 dispatch_get_main_queue(),
                                 ^(int t) {
                                     (void)t;
                                     NoLiveDaemonController *s = weakSelf;
                                     if (s && s.running) [s handleScreenLocked];
                                 }) == NOTIFY_STATUS_OK) {
        self.screenLockNotifyToken = lockToken;
    }

    id unlockObs = [dnc addObserverForName:@"com.apple.screenIsUnlocked"
                                    object:nil
                                     queue:[NSOperationQueue mainQueue]
                                usingBlock:^(NSNotification *note) {
        (void)note;
        NoLiveDaemonController *s = weakSelf;
        if (s && s.running) [s handleScreenUnlocked];
    }];
    [self.distributedObservers addObject:unlockObs];

    id ssStartObs = [dnc addObserverForName:@"com.apple.screensaver.didstart"
                                     object:nil
                                      queue:[NSOperationQueue mainQueue]
                                 usingBlock:^(NSNotification *note) {
        (void)note;
        NoLiveDaemonController *s = weakSelf;
        if (s && s.running) [s handleScreenSaverStarted];
    }];
    [self.distributedObservers addObject:ssStartObs];

    id ssStopObs = [dnc addObserverForName:@"com.apple.screensaver.didstop"
                                    object:nil
                                     queue:[NSOperationQueue mainQueue]
                                usingBlock:^(NSNotification *note) {
        (void)note;
        NoLiveDaemonController *s = weakSelf;
        if (s && s.running) [s handleScreenSaverStopped];
    }];
    [self.distributedObservers addObject:ssStopObs];

    int unlockToken = NOTIFY_TOKEN_INVALID;
    if (notify_register_dispatch("com.apple.sessionagent.screenIsUnlocked",
                                 &unlockToken,
                                 dispatch_get_main_queue(),
                                 ^(int t) {
                                     (void)t;
                                     NoLiveDaemonController *s = weakSelf;
                                     if (s && s.running) [s handleScreenUnlocked];
                                 }) == NOTIFY_STATUS_OK) {
        self.screenUnlockNotifyToken = unlockToken;
    }
}

@end

// ---------------------------------------------------------------------------
// C ABI Exports for Rust (`src/bridge.rs`)
// ---------------------------------------------------------------------------

bool nolive_live_activity_api_available(void) {
    @autoreleasepool {
        const LibAccessibilityAPI *api = lib_accessibility_api();
        return api->get_hidden != NULL && api->set_hidden != NULL;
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
        const LibAccessibilityAPI *api = lib_accessibility_api();
        if (!api->get_hidden) return false;
        NSString *s = [NSString stringWithUTF8String:client_id];
        if (!s) return false;
        return api->get_hidden((__bridge CFStringRef)s);
    }
}

void *nolive_universalaccess_scope_enter(void) {
    @autoreleasepool {
        NSURL *url = activate_stored_bookmark_for_key(kUniversalAccessBookmarkDefaultsKey);
        return url ? (__bridge_retained void *)url : NULL;
    }
}

void nolive_universalaccess_scope_leave(void *handle) {
    if (!handle) return;
    @autoreleasepool {
        NSURL *url = CFBridgingRelease(handle);
        [url stopAccessingSecurityScopedResource];
    }
}

bool nolive_live_activity_set_hidden_in_scope(const char *client_id, bool hidden) {
    if (!client_id || client_id[0] == '\0') return false;
    @autoreleasepool {
        const LibAccessibilityAPI *api = lib_accessibility_api();
        if (!api->set_hidden) return false;
        NSString *s = [NSString stringWithUTF8String:client_id];
        if (!s) return false;
        return api->set_hidden((__bridge CFStringRef)s, hidden);
    }
}

void nolive_enumerate_clients(NoLiveClientCallback cb, void *ctx) {
    if (!cb) return;
    @autoreleasepool {
        const LibAccessibilityAPI *api = lib_accessibility_api();
        NSDictionary<NSString *, NSString *> *clients = collect_detected_clients(YES);
        NSArray<NSString *> *sortedIDs = [clients.allKeys
            sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
                NSComparisonResult cmp = [clients[a] localizedCaseInsensitiveCompare:clients[b]];
                if (cmp != NSOrderedSame) return cmp;
                return [a compare:b];
            }];

        for (NSString *clientID in sortedIDs) {
            NSString *name = clients[clientID];
            if (name.length == 0) name = clientID;
            bool hidden = api->get_hidden ? api->get_hidden((__bridge CFStringRef)clientID) : false;
            cb(clientID.UTF8String, name.UTF8String, hidden, ctx);
        }
    }
}

bool nolive_universalaccess_writable(void) {
    @autoreleasepool {
        NSURL *scoped = activate_stored_bookmark_for_key(kUniversalAccessBookmarkDefaultsKey);
        BOOL writable = universalaccess_writable_silent();
        if (scoped) [scoped stopAccessingSecurityScopedResource];
        return writable ? true : false;
    }
}

bool nolive_controlcenter_access_granted(void) {
    @autoreleasepool {
        NSURL *scoped = activate_stored_bookmark_for_key(kControlCenterBookmarkDefaultsKey);
        BOOL granted = controlcenter_access_granted_silent();
        if (scoped) [scoped stopAccessingSecurityScopedResource];
        return granted ? true : false;
    }
}

bool nolive_request_required_access(void) {
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        // The grant helper has no MainMenu.nib. Give Go to Folder its editing shortcuts.
        if (!app.mainMenu) {
            NSMenu *main = [NSMenu new];
            [main addItemWithTitle:@"" action:NULL keyEquivalent:@""].submenu = [NSMenu new];
            NSMenu *edit = [[NSMenu alloc] initWithTitle:@"Edit"];
            [edit addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
            [edit addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
            [edit addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
            [edit addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
            [main addItemWithTitle:@"Edit" action:NULL keyEquivalent:@""].submenu = edit;
            app.mainMenu = main;
        }
        BOOL uaOK = request_universalaccess_write_via_ui();
        BOOL ccOK = request_controlcenter_access_via_ui();
        return (uaOK && ccOK) ? true : false;
    }
}

int32_t nolive_allowlist_is_disallowed(const char *bundle_id) {
    if (!bundle_id || bundle_id[0] == '\0') return -1;
    @autoreleasepool {
        NSURL *scoped = activate_stored_bookmark_for_key(kControlCenterBookmarkDefaultsKey);
        NSString *bid = [NSString stringWithUTF8String:bundle_id];
        int32_t res = bid ? query_tracked_app_disallowed(bid) : -1;
        if (scoped) [scoped stopAccessingSecurityScopedResource];
        return res;
    }
}

/// Restores only entries currently marked `isAllowed == false` in a single bookmark
/// activation and single plist read/write, cleans up leftover `NSStatusItem VisibleCC Item-0`,
/// and restarts `MenuBarAgent` in-process if anything changed.
size_t nolive_allowlist_restore(const char *const *bundle_ids, size_t bundle_ids_len) {
    if (!bundle_ids || bundle_ids_len == 0) return 0;
    @autoreleasepool {
        NSURL *scoped = activate_stored_bookmark_for_key(kControlCenterBookmarkDefaultsKey);
        if (!controlcenter_access_granted_silent()) {
            if (scoped) [scoped stopAccessingSecurityScopedResource];
            return 0;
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
            return 0;
        }

        NSData *existing = read_tracked_apps_pref_data();
        NSUInteger changedCount = 0;
        NSData *updated = tracked_apps_mutate_data(
            existing, bids, TrackedAppsOpRemoveIfDisallowed, &changedCount);

        size_t restored = 0;
        BOOL needsRestart = NO;
        if (updated && changedCount > 0 && write_tracked_apps_pref_data(updated)) {
            restored = (size_t)changedCount;
            needsRestart = YES;
        }

        if ([bids containsObject:(__bridge NSString *)kAXVisualSupportBundleID] &&
            has_ax_visual_support_visible_cc_pref()) {
            set_ax_visual_support_visible_cc_pref(YES);
            needsRestart = YES;
        }

        if (needsRestart) {
            restart_menubar_agent_in_process();
        }
        if (scoped) [scoped stopAccessingSecurityScopedResource];
        return restored;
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
        NSData *inData =
            (input && input_len > 0) ? [NSData dataWithBytes:input length:input_len] : nil;
        NSString *bid = [NSString stringWithUTF8String:bundle_id];
        if (!bid) return -3;
        NSUInteger changedCount = 0;
        NSData *res = tracked_apps_mutate_data(
            inData, @[bid], (TrackedAppsOp)op, &changedCount);
        if (!res) return -1;
        if (res.length > out_cap) return -4;
        memcpy(out_buf, res.bytes, res.length);
        *out_len = res.length;
        *out_changed = changedCount > 0;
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
        app.delegate = nil;
        return 0;
    }
}
