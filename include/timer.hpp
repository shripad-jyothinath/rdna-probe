#ifndef TIMER_HPP
#define TIMER_HPP

#include <cstdint>
#include <chrono>

#if defined(__x86_64__) || defined(_M_X64)
#include <x86intrin.h>
#endif

namespace rdna_probe {

/**
 * High-precision host-side timer using hardware cycle counters
 * with serialization fences (lfence) to prevent speculative execution.
 */
inline uint64_t read_tsc_serialized() {
#if defined(__x86_64__) || defined(_M_X64)
    unsigned int aux;
    _mm_lfence();
    uint64_t tsc = __rdtscp(&aux);
    _mm_lfence();
    return tsc;
#else
    auto now = std::chrono::high_resolution_clock::now();
    return std::chrono::duration_cast<std::chrono::nanoseconds>(now.time_since_epoch()).count();
#endif
}

/**
 * Wall-clock time in nanoseconds using CLOCK_MONOTONIC_RAW.
 */
inline uint64_t get_time_ns() {
    auto now = std::chrono::steady_clock::now();
    return std::chrono::duration_cast<std::chrono::nanoseconds>(now.time_since_epoch()).count();
}

/**
 * Estimates CPU frequency in GHz by calibrating TSC against steady_clock.
 */
inline double calibrate_tsc_ghz() {
    auto t0_wall = std::chrono::steady_clock::now();
    uint64_t t0_tsc = read_tsc_serialized();

    // Busy wait 50ms for calibration
    while (true) {
        auto t1_wall = std::chrono::steady_clock::now();
        auto elapsed_ns = std::chrono::duration_cast<std::chrono::nanoseconds>(t1_wall - t0_wall).count();
        if (elapsed_ns >= 50'000'000) { // 50 ms
            uint64_t t1_tsc = read_tsc_serialized();
            return static_cast<double>(t1_tsc - t0_tsc) / static_cast<double>(elapsed_ns);
        }
    }
}

} // namespace rdna_probe

#endif // TIMER_HPP
