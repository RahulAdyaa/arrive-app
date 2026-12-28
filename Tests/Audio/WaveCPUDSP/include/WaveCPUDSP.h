#pragma once

#ifdef __cplusplus
extern "C" {
#endif
void WaveCPUReset(void);
void WaveCPUSample(float gain, float * _Nonnull levels);
#ifdef __cplusplus
}
#endif
