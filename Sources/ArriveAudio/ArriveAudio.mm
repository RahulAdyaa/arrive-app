#import "ArriveAudio.h"
#import <AppKit/AppKit.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CATapDescription.h>
#import <CoreAudio/CoreAudio.h>
#include <libproc.h>
#include <sys/sysctl.h>
#include <unistd.h>
#include <chrono>
#include <memory>
#include <vector>
#include "WaveBands.hpp"

namespace {
using ID = AudioObjectID;
using Clock = std::chrono::steady_clock;

template<typename T>
bool readValue(ID id, AudioObjectPropertySelector selector, T &result) {
    AudioObjectPropertyAddress address{selector, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    UInt32 bytes = sizeof(result);
    return AudioObjectGetPropertyData(id, &address, 0, nullptr, &bytes, &result) == noErr &&
           bytes == sizeof(result);
}

bool readIDs(ID id, AudioObjectPropertySelector selector, AudioObjectPropertyScope scope,
             std::vector<ID> &result) {
    AudioObjectPropertyAddress address{selector, scope, kAudioObjectPropertyElementMain};
    UInt32 bytes = 0;
    if (AudioObjectGetPropertyDataSize(id, &address, 0, nullptr, &bytes) || bytes % sizeof(ID)) return false;
    result.resize(bytes / sizeof(ID));
    if (bytes && AudioObjectGetPropertyData(id, &address, 0, nullptr, &bytes, result.data())) return false;
    if (bytes % sizeof(ID) || bytes / sizeof(ID) > result.size()) return false;
    result.resize(bytes / sizeof(ID));
    std::sort(result.begin(), result.end());
    return true;
}

// Verify both the host and each audio helper. A process name, a bundle ID
// reported by HAL, or a directory sharing the app's prefix is insufficient.
bool belongsToPlayer(pid_t pid, NSString *contents) {
    struct proc_bsdinfo info{};
    char path[PROC_PIDPATHINFO_MAXSIZE]{};
    if (pid <= 0 || proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != sizeof(info) ||
        info.pbi_uid != geteuid() || info.pbi_ruid != getuid() ||
        proc_pidpath(pid, path, sizeof(path)) <= 0) return false;
    NSString *executable = [NSString stringWithUTF8String:path].stringByResolvingSymlinksInPath;
    return [executable hasPrefix:contents];
}

NSRunningApplication *findPlayer(pid_t pid, const char *expectedBundleID) {
    if (pid <= 0) return nil;
    NSString *bundle = [NSString stringWithUTF8String:expectedBundleID];
    if (![bundle isEqualToString:@"com.apple.Music"] &&
        ![bundle isEqualToString:@"com.spotify.client"] &&
        ![bundle isEqualToString:@"com.google.Chrome"]) return nil;
    NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    return [app.bundleIdentifier isEqualToString:bundle] ? app : nil;
}

struct Source {
    NSArray<NSNumber *> *processes = nil;
    ID defaultDevice = kAudioObjectUnknown;
    std::vector<std::vector<ID>> routes;
    bool routesKnown = true;
    bool defaultKnown = false;

    bool discover(NSRunningApplication *app) {
        if (!app || app.terminated || !app.finishedLaunching) return false;
        NSString *root = app.bundleURL.path.stringByResolvingSymlinksInPath;
        if (!root.length) return false;
        NSString *contents = [root stringByAppendingString:@"/Contents/"];
        if (!belongsToPlayer(app.processIdentifier, contents)) return false;

        std::vector<ID> clients;
        if (!readIDs(kAudioObjectSystemObject, kAudioHardwarePropertyProcessObjectList,
                     kAudioObjectPropertyScopeGlobal, clients)) return false;
        NSMutableArray<NSNumber *> *active = [NSMutableArray array];
        for (ID client : clients) {
            UInt32 running = 0;
            pid_t pid = 0;
            if (!readValue(client, kAudioProcessPropertyIsRunningOutput, running) || !running ||
                !readValue(client, kAudioProcessPropertyPID, pid) || !belongsToPlayer(pid, contents)) continue;
            [active addObject:@(client)];
            // Route metadata is optional on some devices. Track the system
            // default as well for output changes such as switching to AirPods.
            routes.emplace_back();
            if (!readIDs(client, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeOutput, routes.back()))
                routesKnown = false;
        }
        processes = active;
        defaultKnown = readValue(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultOutputDevice, defaultDevice);
        return !app.terminated;
    }

    bool stillCurrent(NSRunningApplication *app, int32_t *failure = nullptr) const {
        Source current;
        if (!current.discover(app)) return false;
        // An unavailable property isn't evidence of a route change.
        const bool changed = ![processes isEqualToArray:current.processes] ||
            (defaultKnown && current.defaultKnown && defaultDevice != current.defaultDevice) ||
            (routesKnown && current.routesKnown && routes != current.routes);
        if (changed && failure) *failure = ArriveTapSourceChanged;
        return !changed;
    }
};

OSStatus observe(AudioDeviceID, const AudioTimeStamp *, const AudioBufferList *data,
                 const AudioTimeStamp *, AudioBufferList *, const AudioTimeStamp *, void *context) {
    static_cast<WaveBands *>(context)->consume(data);
    return noErr;
}

struct API_AVAILABLE(macos(14.2)) Session {
    NSRunningApplication *player = nil;
    Source source;
    ID tap = kAudioObjectUnknown;
    ID device = kAudioObjectUnknown;
    AudioDeviceIOProcID callback = nullptr;
    bool started = false;
    std::unique_ptr<WaveBands> bands;
    Clock::time_point nextCheck;
    double rate = 0;

    ~Session() {
        // Keep the callback's context alive through device teardown, even
        // if setup failed after creating only some of the audio objects.
        if (started) AudioDeviceStop(device, callback);
        if (callback) AudioDeviceDestroyIOProcID(device, callback);
        if (device) AudioHardwareDestroyAggregateDevice(device);
        if (tap) AudioHardwareDestroyProcessTap(tap);
    }

    double sampleRate() const {
        AudioStreamBasicDescription format{};
        if (!readValue(tap, kAudioTapPropertyFormat, format) ||
            format.mFormatID != kAudioFormatLinearPCM || !(format.mFormatFlags & kAudioFormatFlagIsFloat) ||
            format.mBitsPerChannel != 32 || format.mChannelsPerFrame != 2 ||
            !(format.mSampleRate >= 8000 && format.mSampleRate <= 768000)) return 0;
        return format.mSampleRate;
    }

    std::vector<pid_t> owners;

    bool valid(int32_t *failure) const {
        if (player) return source.stillCurrent(player, failure);
        if (owners.empty() || owners.size() != source.processes.count) return false;
        for (size_t i = 0; i < owners.size(); ++i) {
            const auto client = source.processes[i].unsignedIntValue;
            UInt32 running = 0;
            pid_t pid = 0;
            if (!readValue(client, kAudioProcessPropertyIsRunningOutput, running) || !running ||
                !readValue(client, kAudioProcessPropertyPID, pid) || pid != owners[i] ||
                pid <= 0 || pid == getpid()) return false;
            int mib[] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, pid};
            kinfo_proc info{};
            size_t size = sizeof(info);
            if (sysctl(mib, 4, &info, &size, nullptr, 0) || size != sizeof(info) ||
                info.kp_eproc.e_ucred.cr_uid != geteuid() || info.kp_eproc.e_pcred.p_ruid != getuid())
                return false;
        }
        return true;
    }

    bool start(NSRunningApplication *app, int32_t *failure) {
        player = app;
        if (!source.discover(player)) return false;
        if (!source.processes.count) {
            // Active at preflight, idle before setup. No tap was requested.
            *failure = ArriveTapSourceChanged;
            return false;
        }
        return open(failure);
    }

    bool open(int32_t *failure) {
        CATapDescription *description = [[CATapDescription alloc] initStereoMixdownOfProcesses:source.processes];
        description.name = player ? @"Arrive Music Wave" : @"Arrive Sound";
        description.privateTap = YES;
        description.exclusive = NO;
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 260000
        if (@available(macOS 26.0, *)) description.processRestoreEnabled = NO;
#endif
        description.muteBehavior = CATapUnmuted;
        if (!description.isPrivate || description.isExclusive ||
            ![source.processes isEqualToArray:[description.processes sortedArrayUsingSelector:@selector(compare:)]] ||
            !valid(failure)) return false;
        // Only tap creation can report refusal. Later device operations
        // can return the same '!hog' status for exclusive device use.
        const OSStatus tapStatus = AudioHardwareCreateProcessTap(description, &tap);
        if (tapStatus == kAudioDevicePermissionsError) *failure = ArriveTapPermissionDenied;
        if (tapStatus != noErr) return false;
        rate = sampleRate();
        if (!rate) return false;
        NSDictionary *aggregate = @{
            @kAudioAggregateDeviceNameKey: @"Arrive Music Wave",
            @kAudioAggregateDeviceUIDKey: NSUUID.UUID.UUIDString,
            @kAudioAggregateDeviceIsPrivateKey: @YES,
            @kAudioAggregateDeviceTapAutoStartKey: @YES,
            @kAudioAggregateDeviceTapListKey: @[@{ @kAudioSubTapUIDKey: description.UUID.UUIDString,
                                                  @kAudioSubTapDriftCompensationKey: @YES }]
        };
        if (AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)aggregate, &device) != noErr) return false;
        bands = std::make_unique<WaveBands>(rate, player == nil);
        if (AudioDeviceCreateIOProcID(device, observe, bands.get(), &callback) != noErr ||
            !valid(failure) || AudioDeviceStart(device, callback) != noErr) return false;
        started = true;
        // Start may have waited for the user to approve audio access.
        nextCheck = Clock::now() + std::chrono::seconds(1);
        return valid(failure);
    }

    int32_t read(float *five) {
        const auto now = Clock::now();
        if (player && now >= nextCheck) {
            if (!source.stillCurrent(player) || sampleRate() != rate) return -1;
            nextCheck = now + std::chrono::seconds(1);
        }
        return bands->read(five, now);
    }
};
} // namespace

int32_t ArriveWaveHasOutput(int32_t playerPID, const char *expectedBundleID) {
    if (@available(macOS 14.2, *)) {
        @autoreleasepool {
            Source source;
            if (source.discover(findPlayer(playerPID, expectedBundleID)))
                return source.processes.count ? 1 : 0;
        }
    }
    return -1;
}

void *ArriveWaveStart(int32_t playerPID, const char *expectedBundleID, int32_t *failure) {
    *failure = 0;
    if (@available(macOS 14.2, *)) {
        @autoreleasepool {
            auto session = std::make_unique<Session>();
            if (session->start(findPlayer(playerPID, expectedBundleID), failure)) return session.release();
        }
    }
    return nullptr;
}

int32_t ArriveWaveRead(void *session, float *five) {
    if (@available(macOS 14.2, *)) {
        @autoreleasepool {
            if (session) return static_cast<Session *>(session)->read(five);
        }
    }
    return -1;
}

void *ArriveSoundStart(const uint32_t *objects, const int32_t *pids, int32_t count, double *rate,
                       int32_t *failure) {
    *failure = 0;
    if (@available(macOS 14.2, *)) {
        @autoreleasepool {
            if (count <= 0) return nullptr;
            auto session = std::make_unique<Session>();
            NSMutableArray<NSNumber *> *clients = [NSMutableArray arrayWithCapacity:count];
            for (int32_t i = 0; i < count; ++i) {
                if (i && objects[i] <= objects[i - 1]) return nullptr;
                [clients addObject:@(objects[i])];
            }
            session->source.processes = clients;
            session->owners.assign(pids, pids + count);
            if (session->open(failure)) {
                *rate = session->rate;
                return session.release();
            }
        }
    }
    return nullptr;
}

double ArriveSoundSampleRate(void *session) {
    if (@available(macOS 14.2, *)) return static_cast<Session *>(session)->sampleRate();
    return 0;
}

int32_t ArriveSoundRead(void *session, float *five, uint32_t *windows) {
    *windows = 1;
    if (@available(macOS 14.2, *)) {
        auto *tap = static_cast<Session *>(session);
        const auto result = tap->read(five);
        *windows = tap->bands->takeWindows();
        return result;
    }
    return -1;
}

void ArriveWaveStop(void *session) {
    if (@available(macOS 14.2, *)) {
        @autoreleasepool {
            delete static_cast<Session *>(session);
        }
    }
}
