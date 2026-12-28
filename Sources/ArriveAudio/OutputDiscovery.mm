#import "ArriveAudio.h"
#import <AppKit/AppKit.h>
#import <CoreAudio/CoreAudio.h>
#import <Security/Security.h>
#include <sys/sysctl.h>
#include <unistd.h>
#include <algorithm>
#include <set>
#include <vector>
#include "OutputAncestry.hpp"

// All Core Audio list work runs on one queue, separate from tap startup
// (which can wait for system consent). No audio input or timer here.
namespace {
using ID = AudioObjectID;
using Key = AudioObjectPropertyAddress;
constexpr auto systemID = kAudioObjectSystemObject;
constexpr Key list = {kAudioHardwarePropertyProcessObjectList, kAudioObjectPropertyScopeGlobal, 0};
constexpr Key device = {kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, 0};
constexpr Key output = {kAudioProcessPropertyIsRunningOutput, kAudioObjectPropertyScopeGlobal, 0};
constexpr Key pidKey = {kAudioProcessPropertyPID, kAudioObjectPropertyScopeGlobal, 0};
constexpr Key running = {kAudioProcessPropertyIsRunning, kAudioObjectPropertyScopeGlobal, 0};
constexpr Key routes = {kAudioProcessPropertyDevices, kAudioObjectPropertyScopeOutput, 0};

template<class T> bool readOne(ID id, const Key &key, T &value) {
    UInt32 bytes = sizeof(T);
    return !AudioObjectGetPropertyData(id, &key, 0, nullptr, &bytes, &value) && bytes == sizeof(T);
}

bool readList(ID id, const Key &key, std::vector<ID> &ids) {
    UInt32 bytes = 0;
    if (AudioObjectGetPropertyDataSize(id, &key, 0, nullptr, &bytes) || bytes % sizeof(ID)) return false;
    ids.resize(bytes / sizeof(ID));
    if (bytes && AudioObjectGetPropertyData(id, &key, 0, nullptr, &bytes, ids.data())) return false;
    if (bytes % sizeof(ID) || bytes / sizeof(ID) > ids.size()) return false;
    ids.resize(bytes / sizeof(ID));
    std::sort(ids.begin(), ids.end());
    return true;
}

OutputProcess readProcess(pid_t pid) {
    if (pid <= 1) return {};
    int request[] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, pid};
    kinfo_proc info{};
    size_t size = sizeof(info);
    if (sysctl(request, 4, &info, &size, nullptr, 0) || size != sizeof(info)) return {};
    return {info.kp_eproc.e_ppid,
            info.kp_eproc.e_ucred.cr_uid == geteuid() && info.kp_eproc.e_pcred.p_ruid == getuid()};
}

// Non-GUI children often have no NSRunningApplication. Resolve their code
// location through Security.framework without examining command arguments.
NSString *codePath(pid_t pid) {
    NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    NSString *path = app.executableURL.path.stringByResolvingSymlinksInPath;
    if (path.length) return path;
    SecCodeRef code = nullptr;
    NSDictionary *attrs = @{(__bridge NSString *)kSecGuestAttributePid: @(pid)};
    if (SecCodeCopyGuestWithAttributes(nullptr, (__bridge CFDictionaryRef)attrs,
                                       kSecCSDefaultFlags, &code)) return nil;
    CFURLRef location = nullptr;
    SecCodeCopyPath(code, kSecCSDefaultFlags, &location);
    CFRelease(code);
    NSURL *url = CFBridgingRelease(location);
    return url.path.stringByResolvingSymlinksInPath;
}

bool visible(NSRunningApplication *app) {
    return app && !app.terminated && app.finishedLaunching &&
        app.activationPolicy == NSApplicationActivationPolicyRegular && app.bundleURL.isFileURL;
}

NSRunningApplication *outer(NSString *path, NSArray<NSRunningApplication *> *apps) {
    NSRunningApplication *winner = nil;
    NSUInteger best = NSUIntegerMax;
    for (NSRunningApplication *app in apps) {
        // Menu-bar apps can own output too. Only accept a non-regular
        // owner when its executable is inside a non-system app bundle.
        if (app.terminated || !app.bundleURL.isFileURL ||
            ![app.bundleURL.pathExtension isEqual:@"app"]) continue;
        NSString *root = app.bundleURL.path.stringByResolvingSymlinksInPath;
        if (!visible(app) && ([root hasPrefix:@"/System/"] ||
            app.activationPolicy != NSApplicationActivationPolicyAccessory)) continue;
        if (!root.length || root.length >= best ||
            (![path hasPrefix:[root stringByAppendingString:@"/Contents/"]] && ![path isEqual:root])) continue;
        if (!readProcess(app.processIdentifier).sameUser) continue;
        winner = app;
        best = root.length;
    }
    return winner;
}

// These are value snapshots, with strings retained only until delivery.
struct Owner {
    NSString *key = nil, *name = nil, *path = @"";
    pid_t pid = 0;

    bool assign(NSRunningApplication *app) {
        if (app.processIdentifier == getpid() ||
            [app.bundleIdentifier isEqual:NSBundle.mainBundle.bundleIdentifier] ||
            [app.bundleIdentifier isEqual:@"local.rahuladyaa.Arrive"]) return false;
        path = app.bundleURL.path;
        name = app.localizedName ?: path.lastPathComponent.stringByDeletingPathExtension;
        key = app.bundleIdentifier ?: path;
        pid = app.processIdentifier;
        return name.length && key.length;
    }

    bool resolve(pid_t client, NSArray<NSRunningApplication *> *apps) {
        if (client == getpid()) return false;
        auto process = readProcess(client);
        if (!process.sameUser) return false;
        NSString *bin = codePath(client);
        if (!bin.length) return false;
        NSString *own = NSBundle.mainBundle.bundlePath.stringByResolvingSymlinksInPath;
        if ([own.pathExtension isEqual:@"app"] &&
            ([bin isEqual:own] || [bin hasPrefix:[own stringByAppendingString:@"/"]])) return false;
        if (auto host = outer(bin, apps)) return assign(host);

        pid = client;
        if (([bin hasPrefix:@"/System/Library/"] || [bin hasPrefix:@"/System/Volumes/Preboot/Cryptexes/"]) &&
            ([bin containsString:@"/WebKit.framework/"] || [bin containsString:@"/com.apple.WebKit."])) {
            key = @"web";
            name = @"Web audio";
            return true;
        }
        // A system service, unlike a command in /usr/bin, must not become
        // a card just because a user-owned session runs it.
        if ([bin hasPrefix:@"/System/"] || [bin hasPrefix:@"/usr/libexec/"] ||
            [bin hasPrefix:@"/usr/sbin/"]) return false;
        NSRunningApplication *host = nil;
        auto ancestor = findOutputAncestor(process.parent, getpid(), readProcess, [&](pid_t parent) {
            host = [NSRunningApplication runningApplicationWithProcessIdentifier:parent];
            return visible(host);
        });
        if (ancestor == OutputAncestor::arrive) return false;
        if (ancestor == OutputAncestor::app) return assign(host);
        key = [NSString stringWithFormat:@"other:%d", client];
        name = @"Another app";
        return true;
    }
};
} // namespace

@interface ArriveOutputObserver : NSObject {
    dispatch_queue_t queue;
    AudioObjectPropertyListenerBlock listener;
    ArriveOutputChange deliver;
    std::set<ID> watched;
    bool pending;
}
- (void)start:(ArriveOutputChange)change;
- (void)stop;
@end

@implementation ArriveOutputObserver
- (void)remove:(ID)client {
    for (auto key : {output, running, routes})
        AudioObjectRemovePropertyListenerBlock(client, &key, queue, listener);
}

- (void)refresh {
    if (!deliver) return;
    std::vector<ID> ids;
    if (!readList(systemID, list, ids)) {
        deliver(nullptr, 0);
        return;
    }
    std::set<ID> next;
    for (auto old : watched)
        if (!std::binary_search(ids.begin(), ids.end(), old)) [self remove:old];

    std::vector<ArriveOutputClient> clients;
    std::vector<Owner> owners;
    owners.reserve(ids.size());
    ID route = 0;
    readOne(systemID, device, route);
    NSArray<NSRunningApplication *> *apps = nil;
    for (auto client : ids) {
        if (!watched.count(client)) {
            if (AudioObjectAddPropertyListenerBlock(client, &output, queue, listener)) continue;
            AudioObjectAddPropertyListenerBlock(client, &running, queue, listener);
            AudioObjectAddPropertyListenerBlock(client, &routes, queue, listener);
        }
        next.insert(client);
        UInt32 active = 0;
        pid_t pid = 0;
        if (!readOne(client, output, active) || !active || !readOne(client, pidKey, pid)) continue;
        if (!apps) apps = NSWorkspace.sharedWorkspace.runningApplications;
        auto &owner = owners.emplace_back();
        if (!owner.resolve(pid, apps)) continue;
        std::vector<ID> devices;
        uint64_t fingerprint = route;
        if (readList(client, routes, devices))
            for (ID d : devices) fingerprint = 31 * fingerprint + d;
        clients.push_back({client, pid, owner.pid, owner.key.UTF8String, owner.name.UTF8String,
                           owner.path.UTF8String, fingerprint});
    }
    watched = std::move(next);
    // A failed client read is an omission in this complete replacement,
    // never a reason to retain stale state from the last notification.
    deliver(clients.data(), static_cast<int32_t>(clients.size()));
}

// One change often sends several notices, each worth a full look.
- (void)refreshSoon {
    if (pending) return;
    pending = true;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_MSEC), queue, ^{
        self->pending = false;
        @autoreleasepool { [self refresh]; }
    });
}

- (void)start:(ArriveOutputChange)change {
    queue = dispatch_queue_create("Arrive.sound.discovery", DISPATCH_QUEUE_SERIAL);
    deliver = [change copy];
    __weak ArriveOutputObserver *weakSelf = self;
    listener = ^(UInt32, const Key *) {
        [weakSelf refreshSoon];
    };
    dispatch_async(queue, ^{
        if (!AudioObjectAddPropertyListenerBlock(systemID, &list, self->queue, self->listener)) {
            AudioObjectAddPropertyListenerBlock(systemID, &device, self->queue, self->listener);
            [self refresh];
        } else self->deliver(nullptr, 0);
    });
}

- (void)stop {
    dispatch_sync(queue, ^{
        self->deliver = nil;
        for (auto key : {list, device})
            AudioObjectRemovePropertyListenerBlock(systemID, &key, self->queue, self->listener);
        for (ID client : self->watched) [self remove:client];
        self->watched.clear();
    });
}
@end

void *ArriveOutputWatch(ArriveOutputChange changed) {
    if (@available(macOS 14.2, *)) {
        auto *observer = [ArriveOutputObserver new];
        [observer start:changed];
        return (__bridge_retained void *)observer;
    }
    return nullptr;
}

void ArriveOutputUnwatch(void *watch) {
    ArriveOutputObserver *observer = (__bridge_transfer ArriveOutputObserver *)watch;
    [observer stop];
}
