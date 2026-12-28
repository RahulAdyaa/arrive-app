#pragma once
#include <cmath>

// Two-second, 120 BPM, 48 kHz synthetic fixture shared by the movie and
// meter tests. The soft-clipped mix measures -7 dBFS RMS. No audio output.
inline float beatMix(unsigned frame) {
    frame %= 96000;
    constexpr double tau = 6.283185307179586;
    const double t = frame / 48000.0;
    const double beat = (frame % 24000) / 48000.0;
    const auto sine = [t](int hz) { return std::sin(tau * hz * t); };
    const auto kick = 0.8 * std::exp(-17 * beat) * sine(58);
    const auto bass = (0.14 + 0.36 * std::exp(-8 * beat)) * sine(110);
    const auto chords = (0.08 + 0.09 * std::sin(tau * 2 * t)) *
                        (sine(220) + sine(330) + sine(440));
    const auto snare = frame % 48000 < 24000 ? 0.0 :
        0.3 * std::exp(-15 * beat) * (sine(820) + sine(1600) + sine(2770));
    const auto hats = 0.14 * std::exp(-36 * std::fmod(t, 0.25)) * (sine(7800) + sine(11300));
    return float(std::tanh(2.5 * (kick + bass + chords + snare + hats)));
}
