#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef void (*MRRegisterFn)(dispatch_queue_t);
typedef void (*MRGetInfoFn)(dispatch_queue_t, void (^)(CFDictionaryRef));
typedef void (*MRGetPlayingFn)(dispatch_queue_t, void (^)(Boolean));
typedef void (*MRGetClientFn)(dispatch_queue_t, void (^)(id));
typedef CFStringRef (*MRClientGetStrFn)(id);
typedef Boolean (*MRSendCommandFn)(uint32_t, CFDictionaryRef);
typedef void (*MRSetElapsedFn)(double);

static const uint32_t kMRCmdPlay = 0;
static const uint32_t kMRCmdPause = 1;
static const uint32_t kMRCmdTogglePlayPause = 2;
static const uint32_t kMRCmdNextTrack = 4;
static const uint32_t kMRCmdPreviousTrack = 5;

static MRRegisterFn gRegister = NULL;
static MRGetInfoFn gGetInfo = NULL;
static MRGetPlayingFn gGetPlaying = NULL;
static MRGetClientFn gGetClient = NULL;
static MRClientGetStrFn gClientDisplayName = NULL;
static MRClientGetStrFn gClientBundleID = NULL;
static MRSendCommandFn gSendCommand = NULL;
static MRSetElapsedFn gSetElapsed = NULL;

static dispatch_queue_t gWorkQueue = NULL;
static BOOL gSnapshotScheduled = NO;
static NSString *gLastArtworkHash = nil;

static NSString *safe_string(id obj) {
    return [obj isKindOfClass:[NSString class]] ? (NSString *)obj : @"";
}

static double safe_double(id obj, double fallback) {
    return [obj isKindOfClass:[NSNumber class]] ? ((NSNumber *)obj).doubleValue : fallback;
}

static NSString *artwork_fingerprint(NSData *data, NSString *artID) {
    if (!data || data.length == 0) return @"";
    if (artID.length > 0) {
        return [NSString stringWithFormat:@"%@:%lu", artID, (unsigned long)data.length];
    }
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    uint64_t h = 1469598103934665603ULL;
    size_t step = data.length > 4096 ? (data.length / 1024) : 1;
    for (size_t i = 0; i < data.length; i += step) {
        h ^= bytes[i];
        h *= 1099511628211ULL;
    }
    return [NSString stringWithFormat:@"%016llx:%lu", (unsigned long long)h, (unsigned long)data.length];
}

static void emit_json_dict(NSDictionary *dict) {
    NSData *json = [NSJSONSerialization dataWithJSONObject:dict options:0 error:nil];
    if (!json) return;
    fwrite(json.bytes, 1, json.length, stdout);
    fputc('\n', stdout);
    fflush(stdout);
}

static void fetch_and_emit_snapshot(BOOL forceArtwork) {
    if (!gGetInfo || !gGetPlaying) return;

    __block BOOL playingVal = NO;
    __block NSDictionary *infoDict = nil;
    __block NSString *appName = @"";
    __block NSString *bundleID = @"";

    dispatch_group_t group = dispatch_group_create();

    dispatch_group_enter(group);
    gGetPlaying(gWorkQueue, ^(Boolean playing) {
        playingVal = playing ? YES : NO;
        dispatch_group_leave(group);
    });

    dispatch_group_enter(group);
    gGetInfo(gWorkQueue, ^(CFDictionaryRef info) {
        if (info) {
            infoDict = [(__bridge NSDictionary *)info copy];
        }
        dispatch_group_leave(group);
    });

    if (gGetClient) {
        dispatch_group_enter(group);
        gGetClient(gWorkQueue, ^(id client) {
            if (client) {
                if (gClientDisplayName) {
                    CFStringRef nm = gClientDisplayName(client);
                    if (nm) appName = [(__bridge NSString *)nm copy];
                }
                if (gClientBundleID) {
                    CFStringRef bid = gClientBundleID(client);
                    if (bid) bundleID = [(__bridge NSString *)bid copy];
                }
            }
            dispatch_group_leave(group);
        });
    }

    dispatch_group_notify(group, gWorkQueue, ^{
        @autoreleasepool {
            NSString *title = safe_string(infoDict[@"kMRMediaRemoteNowPlayingInfoTitle"]);
            NSString *artist = safe_string(infoDict[@"kMRMediaRemoteNowPlayingInfoArtist"]);
            NSString *album = safe_string(infoDict[@"kMRMediaRemoteNowPlayingInfoAlbum"]);
            double duration = safe_double(infoDict[@"kMRMediaRemoteNowPlayingInfoDuration"], 0.0);
            double elapsed = safe_double(infoDict[@"kMRMediaRemoteNowPlayingInfoElapsedTime"], 0.0);
            double rate = safe_double(infoDict[@"kMRMediaRemoteNowPlayingInfoPlaybackRate"],
                                      playingVal ? 1.0 : 0.0);
            if (!isfinite(duration) || duration < 0.0) duration = 0.0;
            if (!isfinite(elapsed) || elapsed < 0.0) elapsed = 0.0;
            if (!isfinite(rate) || rate < 0.0) rate = 0.0;

            double timestamp = [[NSDate date] timeIntervalSince1970];
            id tsObj = infoDict[@"kMRMediaRemoteNowPlayingInfoTimestamp"];
            if ([tsObj isKindOfClass:[NSDate class]]) {
                timestamp = [(NSDate *)tsObj timeIntervalSince1970];
            }

            BOOL hasTrack = (title.length > 0 || artist.length > 0 || duration > 0.0 || playingVal);

            NSMutableDictionary *out = [NSMutableDictionary dictionaryWithDictionary:@{
                @"has_track": @(hasTrack),
                @"playing": @(playingVal),
                @"title": title,
                @"artist": artist,
                @"album": album,
                @"app": appName ?: @"",
                @"bundle_id": bundleID ?: @"",
                @"duration": @(duration),
                @"elapsed": @(elapsed),
                @"rate": @(rate),
                @"timestamp": @(timestamp),
            }];

            id artObj = infoDict[@"kMRMediaRemoteNowPlayingInfoArtworkData"];
            NSString *artID = safe_string(infoDict[@"kMRMediaRemoteNowPlayingInfoArtworkIdentifier"]);
            if ([artObj isKindOfClass:[NSData class]] && ((NSData *)artObj).length > 0) {
                NSData *artData = (NSData *)artObj;
                NSString *fp = artwork_fingerprint(artData, artID);
                if (forceArtwork || !gLastArtworkHash || ![gLastArtworkHash isEqualToString:fp]) {
                    gLastArtworkHash = fp;
                    // Guard against unexpectedly gigantic artwork blobs (> 2 MB).
                    if (artData.length <= 2 * 1024 * 1024) {
                        out[@"artwork_b64"] = [artData base64EncodedStringWithOptions:0];
                    }
                }
            } else if (!hasTrack || (gLastArtworkHash.length > 0)) {
                gLastArtworkHash = @"";
                out[@"artwork_clear"] = @YES;
            }

            emit_json_dict(out);
        }
    });
}

static void schedule_snapshot(BOOL forceArtwork) {
    dispatch_async(gWorkQueue, ^{
        if (forceArtwork) {
            fetch_and_emit_snapshot(YES);
            return;
        }
        if (gSnapshotScheduled) return;
        gSnapshotScheduled = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(40 * NSEC_PER_MSEC)),
                       gWorkQueue, ^{
            gSnapshotScheduled = NO;
            fetch_and_emit_snapshot(NO);
        });
    });
}

static void start_stdin_command_reader(void) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        char line[512];
        while (fgets(line, sizeof(line), stdin) != NULL) {
            @autoreleasepool {
                size_t len = strlen(line);
                while (len > 0 && (line[len - 1] == '\n' || line[len - 1] == '\r')) {
                    line[--len] = '\0';
                }
                if (len == 0) continue;

                if (strcmp(line, "toggle") == 0) {
                    if (gSendCommand) gSendCommand(kMRCmdTogglePlayPause, NULL);
                } else if (strcmp(line, "play") == 0) {
                    if (gSendCommand) gSendCommand(kMRCmdPlay, NULL);
                } else if (strcmp(line, "pause") == 0) {
                    if (gSendCommand) gSendCommand(kMRCmdPause, NULL);
                } else if (strcmp(line, "next") == 0) {
                    if (gSendCommand) gSendCommand(kMRCmdNextTrack, NULL);
                } else if (strcmp(line, "prev") == 0) {
                    if (gSendCommand) gSendCommand(kMRCmdPreviousTrack, NULL);
                } else if (strncmp(line, "seek ", 5) == 0) {
                    double target = strtod(line + 5, NULL);
                    if (isfinite(target) && target >= 0.0 && gSetElapsed) {
                        gSetElapsed(target);
                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(120 * NSEC_PER_MSEC)),
                                       gWorkQueue, ^{
                            fetch_and_emit_snapshot(NO);
                        });
                    }
                } else if (strcmp(line, "refresh") == 0) {
                    schedule_snapshot(YES);
                } else if (strcmp(line, "quit") == 0) {
                    _exit(0);
                }
            }
        }
        // Parent closed stdin — exit cleanly with zero orphans.
        _exit(0);
    });
}

__attribute__((visibility("default")))
void nolive_mr_helper_main(void) {
    @autoreleasepool {
        void *mr = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_NOW);
        if (!mr) {
            _exit(1);
        }

        gRegister = (MRRegisterFn)dlsym(mr, "MRMediaRemoteRegisterForNowPlayingNotifications");
        gGetInfo = (MRGetInfoFn)dlsym(mr, "MRMediaRemoteGetNowPlayingInfo");
        gGetPlaying = (MRGetPlayingFn)dlsym(mr, "MRMediaRemoteGetNowPlayingApplicationIsPlaying");
        gGetClient = (MRGetClientFn)dlsym(mr, "MRMediaRemoteGetNowPlayingClient");
        gClientDisplayName = (MRClientGetStrFn)dlsym(mr, "MRNowPlayingClientGetDisplayName");
        gClientBundleID = (MRClientGetStrFn)dlsym(mr, "MRNowPlayingClientGetBundleIdentifier");
        gSendCommand = (MRSendCommandFn)dlsym(mr, "MRMediaRemoteSendCommand");
        gSetElapsed = (MRSetElapsedFn)dlsym(mr, "MRMediaRemoteSetElapsedTime");

        if (!gGetInfo || !gGetPlaying) {
            _exit(2);
        }

        gWorkQueue = dispatch_queue_create("io.nolive.mr.helper", DISPATCH_QUEUE_SERIAL);

        if (gRegister) {
            gRegister(dispatch_get_main_queue());
        }

        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        NSArray<NSString *> *notifNames = @[
            @"kMRMediaRemoteNowPlayingInfoDidChangeNotification",
            @"kMRMediaRemoteNowPlayingApplicationIsPlayingDidChangeNotification",
            @"kMRMediaRemoteNowPlayingApplicationDidChangeNotification",
            @"kMRMediaRemoteNowPlayingApplicationClientStateDidChange",
            @"kMRMediaRemoteNowPlayingPlaybackQueueChangedNotification",
        ];
        for (NSString *name in notifNames) {
            [nc addObserverForName:name
                            object:nil
                             queue:[NSOperationQueue mainQueue]
                        usingBlock:^(NSNotification *note) {
                (void)note;
                schedule_snapshot(NO);
            }];
        }

        start_stdin_command_reader();
        schedule_snapshot(YES);
        // Second refresh once CFRunLoopRun has completed MediaRemote registration so artwork bytes populate.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(250 * NSEC_PER_MSEC)),
                       gWorkQueue, ^{
            fetch_and_emit_snapshot(YES);
        });

        // Gentle 15s fallback sync in case a player updates elapsed time without notifying.
        dispatch_source_t timer =
            dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gWorkQueue);
        dispatch_source_set_timer(timer,
                                  dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15 * NSEC_PER_SEC)),
                                  15 * NSEC_PER_SEC,
                                  2 * NSEC_PER_SEC);
        dispatch_source_set_event_handler(timer, ^{
            fetch_and_emit_snapshot(NO);
        });
        dispatch_resume(timer);

        CFRunLoopRun();
    }
}
