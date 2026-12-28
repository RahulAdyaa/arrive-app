#pragma once

#include <CoreAudio/CoreAudioTypes.h>
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdint>

// A single Core Audio writer and one serial worker. Audio samples never
// leave the callback. The filters keep only their state and window energy.
class WaveBands {
public:
    explicit WaveBands(double sampleRate, bool meter = false) noexcept {
        if (meter) framesPerBin = unsigned(std::round(sampleRate / 10));
        constexpr double cutoff[] = {120, 400, 1500, 5000};
        for (unsigned i = 0; i < 4; ++i)
            coefficient[i] = float(1 - std::exp(-6.283185307179586 * cutoff[i] / sampleRate));
        window = unsigned(sampleRate * 0.020);
    }

    void consume(const AudioBufferList *data) noexcept {
        if (!data || !data->mNumberBuffers) return;
        const auto &first = data->mBuffers[0];
        const auto *left = static_cast<const float *>(first.mData);
        if (!left || !first.mDataByteSize) return;
        bool nonzero = false;
        auto consumeFrame = [&](float l, float r) {
            if (framesPerBin) measure(l, r);
            nonzero |= l != 0 || r != 0;
            sample(l, r);
        };
        if (data->mNumberBuffers == 1 && first.mNumberChannels == 2 &&
            first.mDataByteSize % (2 * sizeof(float)) == 0) {
            const auto samples = first.mDataByteSize / sizeof(float);
            for (size_t i = 0; i < samples; i += 2) consumeFrame(left[i], left[i+1]);
        } else if (data->mNumberBuffers == 2 && first.mNumberChannels == 1 &&
                   first.mDataByteSize % sizeof(float) == 0) {
            const auto &second = data->mBuffers[1];
            const auto *right = static_cast<const float *>(second.mData);
            if (!right || second.mNumberChannels != 1 || second.mDataByteSize != first.mDataByteSize)
                return;
            const auto frames = first.mDataByteSize / sizeof(float);
            for (size_t i = 0; i < frames; ++i) consumeFrame(left[i], right[i]);
        } else return;

        // Publish once per callback, even for a partial 20 ms window.
        // A later silent buffer clears the heights, but never erases the
        // fact that at least one input sample was nonzero since the poll.
        if (nonzero) latest.store(packed | signal, std::memory_order_relaxed);
        else latest.fetch_and(signal, std::memory_order_relaxed);
    }

    uint32_t takeWindows() noexcept { return bins.exchange(1, std::memory_order_relaxed); }

    using Clock = std::chrono::steady_clock;

    // Adapt to each band's recent peak on the worker. Using elapsed time
    // keeps the 4 dB/s fall independent of callback and display cadence.
    int32_t read(float *five, Clock::time_point now = Clock::now()) noexcept {
        const auto bits = latest.exchange(empty, std::memory_order_relaxed);
        if (bits == empty) return 0;
        const float elapsed = std::chrono::duration<float>(now - lastRead).count();
        lastRead = now;
        for (unsigned i = 0; i < 5; ++i) {
            const float rms = float((bits >> (12 * i)) & 4095) / 4095.0f;
            const float db = rms == 0 ? floorDB : 20 * std::log10(rms);
            peak[i] = std::max(db, peak[i] - 4 * elapsed);
            const float shape = std::clamp((db - peak[i] + 10) / 10, 0.0f, 1.0f);
            const float loudness = std::clamp((peak[i] + 66) / 40, 0.35f, 1.0f);
            five[i] = peak[i] < -66 ? 0 : std::pow(shape, 1.3f) * loudness;
        }
        return bits & signal ? 1 : 2;
    }

private:
    static_assert(std::atomic<uint64_t>::is_always_lock_free);
    static constexpr uint64_t empty = uint64_t{1} << 61;
    static constexpr uint64_t signal = uint64_t{1} << 60;
    std::atomic<uint64_t> latest{empty};

    // Worker only.
    static constexpr float floorDB = -120;
    float peak[5]{floorDB, floorDB, floorDB, floorDB, floorDB};
    Clock::time_point lastRead{};

    // One atomic word buffers the latest three seconds. The writer and reader
    // race only on a drain, never allocate, and never retain PCM.
    static_assert(std::atomic<uint32_t>::is_always_lock_free);
    std::atomic<uint32_t> bins{1};
    unsigned framesPerBin = 0, frames = 0;
    double power = 0;

    void measure(double l, double r) noexcept {
        power += l * l + r * r;
        if (++frames < framesPerBin) return;
        const uint32_t audible = std::isfinite(power) && power > 2.0 * frames * 1e-6;
        frames = 0;
        power = 0;
        uint32_t old = bins.load(std::memory_order_relaxed);
        constexpr uint32_t head = 1u << 30;
        while (!bins.compare_exchange_weak(old, ((old << 1) & 0x7fffffffu) |
                   (old & head) | audible,
                   std::memory_order_relaxed)) {}
    }

    // Audio callback only.
    uint64_t packed = 0;
    float coefficient[4], low[2][4]{}, energy[5]{};
    unsigned window, count = 0;

    void accumulate(float input, float *state) noexcept {
        input = std::isfinite(input) ? std::clamp(input, -1.0f, 1.0f) : 0;
        // Four parallel low-pass filters. Adjacent differences give the
        // middle bands. Separate channels retain out-of-phase stereo.
        float previous = 0;
        for (unsigned i = 0; i < 4; ++i) {
            state[i] += coefficient[i] * (input - state[i]);
            const float band = state[i] - previous;
            energy[i] += band * band;
            previous = state[i];
        }
        const float high = input - previous;
        energy[4] += high * high;
    }

    void sample(float left, float right) noexcept {
        accumulate(left, low[0]);
        accumulate(right, low[1]);
        if (++count < window) return;
        // Five 12-bit RMS values leave room for the input flags.
        packed = 0;
        for (unsigned i = 0; i < 5; ++i) {
            const float rms = std::sqrt(energy[i] / (2 * window));
            packed |= uint64_t(std::min(1.0f, rms) * 4095 + 0.5f) << (12 * i);
            energy[i] = 0;
        }
        count = 0;
    }
};
