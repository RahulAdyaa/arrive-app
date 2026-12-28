// Offline. From the repository root:
// xcrun clang++ -std=c++17 -O2 -I Sources/ArriveAudio Tests/Audio/WaveBandsTests.cpp -o /tmp/arrive-wave-tests
// /tmp/arrive-wave-tests
#include "WaveBands.hpp"
#include "BeatMix.hpp"
#include <cstdio>
#include <array>
#include <cassert>
#include <limits>

using Levels = std::array<float, 5>;
constexpr unsigned rate = 48000;
constexpr unsigned window = rate / 50;

static Levels tone(unsigned frequency, float amplitude) {
    // Exactly the same opposing channels, in both supported layouts.
    constexpr unsigned frames = 4 * window;
    float left[frames], right[frames], stereo[2 * frames];
    for (unsigned i = 0; i < frames; ++i) {
        left[i] = stereo[2 * i] = amplitude * std::sin(6.283185307179586 * frequency * i / rate);
        right[i] = stereo[2 * i + 1] = -left[i];
    }
    AudioBufferList interleaved{1, {{2, sizeof(stereo), stereo}}};
    struct Planes { UInt32 count; AudioBuffer channel[2]; };
    Planes split{2, {{1, sizeof(left), left}, {1, sizeof(right), right}}};
    WaveBands a(rate), b(rate);
    Levels x, y;
    a.consume(&interleaved);
    b.consume(reinterpret_cast<const AudioBufferList *>(&split));
    assert(a.read(x.data()) && b.read(y.data()) && x == y);
    for (auto band : x) assert(band >= 0 && band <= 1);
    // Only the latest complete window survives, even if four have elapsed.
    assert(!a.read(x.data()) && !b.read(y.data()));
    return x;
}

static float beatRange(float gain) {
    // 20 seconds at the worker's approximate poll rate. No real audio.
    constexpr unsigned frames = 1600;
    constexpr unsigned polls = 600;
    std::array<std::array<float, polls>, 5> bands{};
    WaveBands meter(rate);
    float input[2 * frames];
    AudioBufferList data{1, {{2, sizeof(input), input}}};
    float total = 0;
    for (unsigned n = 0; n < polls; ++n) {
        for (unsigned i = 0; i < frames; ++i) {
            const auto value = gain * beatMix(n * frames + i);
            input[2*i] = value;
            input[2*i+1] = -value;
        }
        meter.consume(&data);
        Levels levels;
        auto now = WaveBands::Clock::time_point{} + std::chrono::microseconds(n * 1'000'000 / 30);
        assert(meter.read(levels.data(), now) == (gain == 0 ? 2 : 1));
        for (unsigned i = 0; i < bands.size(); ++i) {
            assert(levels[i] >= 0 && levels[i] <= 1);
            bands[i][n] = levels[i] * 14;
            total += levels[i];
        }
    }
    int moving = 0;
    for (auto &row : bands) {
        std::sort(row.begin(), row.end());
        const auto span = row[polls * 9 / 10] - row[polls / 10];
        std::printf("%.2f ", span);
        if (span >= 4) moving++;
    }
    std::puts("pt (synthetic P90 minus P10)");
    if (gain == 0) assert(total == 0);
    else assert(moving >= 3);
    return total;
}

static void audibility() {
    for (unsigned hz : {44100u, 48000u, 96000u}) {
        WaveBands meter(hz, true);
        float stereo[2] = {};
        AudioBufferList data{1, {{2, sizeof(stereo), stereo}}};
        auto feed = [&](unsigned frames, float value) {
            stereo[0] = value;
            stereo[1] = -value;
            while (frames--) meter.consume(&data);
        };
        unsigned bin = hz / 10;
        feed(bin - 1, 0.0011f);
        assert(meter.takeWindows() == 1);
        feed(1, 0);
        assert(meter.takeWindows() == 3);
        feed(bin, 0.00099f);
        feed(bin, 0.00101f);
        feed(bin, 0);
        assert(meter.takeWindows() == 0b1010);
        // One brief impulse must not be classified by peak amplitude.
        feed(1, 0.025f);
        feed(bin - 1, 0);
        assert(meter.takeWindows() == 2);
        feed(bin * 4, 0.01f);
        feed(bin * 29, 0);
        assert(meter.takeWindows() == ((1u << 30) | (1u << 29)));
        assert(meter.takeWindows() == 1);
        data.mBuffers[0].mData = nullptr;
        meter.consume(&data);
        assert(meter.takeWindows() == 1);
    }
}

int main() {
    audibility();
    const float loudMix = beatRange(1);
    const float quietMix = beatRange(0.0355f);
    assert(loudMix > quietMix && quietMix > beatRange(0));
    WaveBands meter(rate);
    Levels levels;
    float silent[window]{};
    AudioBufferList data{1, {{2, sizeof(silent), silent}}};
    meter.consume(nullptr);
    meter.consume(&data);
    assert(meter.read(levels.data()) == 2 && levels == Levels{}); // Partial window.
    silent[0] = 1e-12f;
    meter.consume(&data);
    silent[0] = 0;
    meter.consume(&data);
    assert(meter.read(levels.data()) == 1 && levels == Levels{}); // Any nonzero survives.
    meter.consume(&data);
    assert(meter.read(levels.data()) == 2 && levels == Levels{});
    assert(!meter.read(levels.data()));

    data.mBuffers[0].mNumberChannels = 1;
    meter.consume(&data);
    meter.consume(&data);
    assert(!meter.read(levels.data()));
    assert(tone(400, std::numeric_limits<float>::quiet_NaN()) == Levels{});

    constexpr unsigned frequencies[] = {40, 250, 800, 2700, 12000};
    for (unsigned i = 0; i < 5; ++i) {
        const auto quiet = tone(frequencies[i], 0.002f);
        const auto loud = tone(frequencies[i], 0.03f);
        assert(quiet[i] > 0 && loud[i] > quiet[i]);
        assert(std::max_element(loud.begin(), loud.end()) == loud.begin() + i);
    }
}
