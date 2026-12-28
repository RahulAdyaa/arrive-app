#pragma once

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Call these functions on one serial worker off the main thread.
// Probe without opening a tap. 1 = active, 0 = idle, -1 = unavailable.
int32_t ArriveWaveHasOutput(int32_t playerPID, const char * _Nonnull expectedBundleID);

// Both starts can wait for system consent. On null, failure is zero for
// unavailable, or one of these values. Only a changed source can retry.
static const int32_t ArriveTapSourceChanged = 1;
static const int32_t ArriveTapPermissionDenied = 2;

// Call after HasOutput returns 1.
void * _Nullable ArriveWaveStart(int32_t playerPID, const char * _Nonnull expectedBundleID,
                                 int32_t * _Nonnull failure);

// Read five normalized levels, bass to treble. Since the last read,
// 1 = some nonzero input, 2 = only exact zeros, 0 = no fresh buffers.
// -1 means stop and rediscover the source.
int32_t ArriveWaveRead(void * _Nullable session, float * _Nonnull five);

// Output snapshots are valid only for this callback. Stop from outside it.
typedef struct {
    uint32_t objectID;
    int32_t pid, ownerPID;
    const char * _Nonnull key;
    const char * _Nonnull name;
    const char * _Nonnull path;
    uint64_t route;
} ArriveOutputClient;
#ifdef __BLOCKS__
typedef void (^ArriveOutputChange)(const ArriveOutputClient * _Nullable clients, int32_t count);
void * _Nullable ArriveOutputWatch(ArriveOutputChange _Nonnull changed);
void ArriveOutputUnwatch(void * _Nullable watch);
#endif

// Explicit, same-user output clients. On success rate is the sample rate
// used to size the meter's windows. Use WaveStop for both kinds of session.
void * _Nullable ArriveSoundStart(const uint32_t * _Nonnull objects, const int32_t * _Nonnull pids,
                                 int32_t count, double * _Nonnull rate, int32_t * _Nonnull failure);
// Query the current tap format on the serial worker. Zero means unavailable.
double ArriveSoundSampleRate(void * _Nonnull session);
// As WaveRead, plus up to 30 completed 100 ms decisions encoded oldest
// first, following a leading 1 bit (1 alone means no completed window).
int32_t ArriveSoundRead(void * _Nonnull session, float * _Nonnull five, uint32_t * _Nonnull windows);

// Release a successfully started session exactly once. Null is harmless.
void ArriveWaveStop(void * _Nullable session);

#ifdef __cplusplus
}
#endif
