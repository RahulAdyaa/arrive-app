// Offline. From the repository root:
// xcrun clang++ -std=c++17 -O2 -fobjc-arc -I Sources/ArriveAudio/include Sources/ArriveAudio/ArriveAudio.mm Tests/Audio/TapFailureTests.mm -framework AppKit -framework CoreAudio -o /tmp/arrive-tap-tests
// /tmp/arrive-tap-tests
#import "ArriveAudio.h"
#import <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CoreAudio.h>
#include <cassert>
#include <sys/sysctl.h>
#include <unistd.h>

// Link these fakes only into this test. Leave all handles empty so there
// is no real audio device or tap to tear down on the failure path.
enum class Step { none, tap, aggregate, callback, start };
static Step failAt, last;
static OSStatus injected;

static OSStatus result(Step step) {
    last = step;
    return step == failAt ? injected : noErr;
}

OSStatus AudioHardwareCreateProcessTap(CATapDescription *, AudioObjectID *) { return result(Step::tap); }
OSStatus AudioHardwareCreateAggregateDevice(CFDictionaryRef, AudioObjectID *) { return result(Step::aggregate); }
OSStatus AudioDeviceCreateIOProcID(AudioObjectID, AudioDeviceIOProc, void *, AudioDeviceIOProcID *) {
    return result(Step::callback);
}
OSStatus AudioDeviceStart(AudioObjectID, AudioDeviceIOProcID) { return result(Step::start); }

// One active, same-user output client with a valid tap format.
static constexpr pid_t owner = INT_MAX;
int sysctl(int *mib, u_int count, void *data, size_t *bytes, void *, size_t) {
    assert(count == 4 && mib[3] == owner && *bytes == sizeof(kinfo_proc));
    auto &process = static_cast<kinfo_proc *>(data)->kp_eproc;
    process.e_ucred.cr_uid = geteuid();
    process.e_pcred.p_ruid = getuid();
    return 0;
}

OSStatus AudioObjectGetPropertyData(AudioObjectID, const AudioObjectPropertyAddress *address,
                                    UInt32, const void *, UInt32 *, void *data) {
    switch (address->mSelector) {
        case kAudioProcessPropertyIsRunningOutput: *static_cast<UInt32 *>(data) = 1; break;
        case kAudioProcessPropertyPID: *static_cast<pid_t *>(data) = owner; break;
        case kAudioTapPropertyFormat:
            *static_cast<AudioStreamBasicDescription *>(data) = {
                48000, kAudioFormatLinearPCM, kAudioFormatFlagIsFloat, 8, 1, 8, 2, 32, 0
            };
            break;
        default: return kAudioHardwareUnknownPropertyError;
    }
    return noErr;
}

static void check(Step step, OSStatus status, int32_t expected) {
    failAt = step;
    injected = status;
    last = Step::none;
    uint32_t client = 42;
    double rate = 0;
    int32_t failure = -1;
    assert(!ArriveSoundStart(&client, &owner, 1, &rate, &failure));
    assert(last == step && failure == expected);
}

int main() {
    check(Step::tap, kAudioDevicePermissionsError, ArriveTapPermissionDenied);
    check(Step::tap, kAudioHardwareIllegalOperationError, 0);
    check(Step::aggregate, kAudioDevicePermissionsError, 0);
    check(Step::callback, kAudioDevicePermissionsError, 0);
    check(Step::start, kAudioDevicePermissionsError, 0);
}
