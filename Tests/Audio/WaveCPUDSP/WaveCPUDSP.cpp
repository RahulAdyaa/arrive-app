// Test process only. Never creates a device, opens a tap or emits sound.
#include "../../../Sources/ArriveAudio/WaveBands.hpp"
#include "../BeatMix.hpp"
#include "WaveCPUDSP.h"
#include <array>
#include <optional>

namespace {
struct Fixture {
    std::optional<WaveBands> bands{std::in_place, 48000};
    // Two seconds of opposing stereo channels, 1,600 frames per 30 Hz update.
    std::array<std::array<float, 3200>, 60> buffers{};
    unsigned next = 0;

    Fixture() {
        unsigned frame = 0;
        for (auto &block : buffers) {
            for (unsigned i = 0; i < 1600; ++i, ++frame) {
                const float value = beatMix(frame);
                block[i * 2] = value;
                block[i * 2 + 1] = -value;
            }
        }
    }
};

Fixture &signalFixture() {
    static Fixture fixture; // Single consumer, initialized during warm-up.
    return fixture;
}
}

// Match a new tap's filter and peak history when playback resumes after hover.
void WaveCPUReset() {
    auto &fixture = signalFixture();
    fixture.bands.emplace(48000);
    fixture.next = 0;
}

void WaveCPUSample(float gain, float *levels) {
    auto &fixture = signalFixture();
    auto &input = fixture.buffers[fixture.next++ % fixture.buffers.size()];
    std::array<float, 3200> scaled;
    if (gain != 1) {
        for (size_t i = 0; i < scaled.size(); ++i) scaled[i] = input[i] * gain;
    }
    AudioBufferList data{1, {{2, sizeof(input), gain == 1 ? input.data() : scaled.data()}}};
    fixture.bands->consume(&data);
    fixture.bands->read(levels);
}
