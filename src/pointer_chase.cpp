/**
 * pointer_chase.cpp
 * =================
 * Fine-grained pointer-chasing engine to measure memory hierarchy latency steps.
 *
 * Microarchitecture Context:
 * In Rowhammer and DRAM reliability investigations (such as GPUHammer),
 * measuring latency steps across memory tiers (L1, L2, Infinity Cache / MALL, and DRAM)
 * determines whether memory accesses are hitting on-chip SRAM caches or physically
 * reaching off-chip DRAM row-buffers.
 *
 * To avoid spatial stream prefetchers, we generate randomized cyclic permutations
 * (pseudo-random Hamiltonian cycles) across each buffer footprint.
 */

#include "timer.hpp"
#include <iostream>
#include <vector>
#include <numeric>
#include <random>
#include <algorithm>
#include <iomanip>
#include <fstream>
#include <cstring>

struct BenchmarkResult {
    size_t buffer_bytes;
    double buffer_kb;
    double buffer_mb;
    uint64_t total_hops;
    double elapsed_ns;
    double latency_ns_per_hop;
    double cycles_per_hop;
    std::string cache_tier_est;
};

// Classify memory tier based on buffer size in typical RDNA 2/3 hierarchy
std::string estimate_tier(size_t bytes) {
    if (bytes <= 32 * 1024) {
        return "L0/L1 Cache (32KB)";
    } else if (bytes <= 4 * 1024 * 1024) {
        return "L2 Cache (4MB)";
    } else if (bytes <= 128 * 1024 * 1024) {
        return "Infinity Cache / MALL (128MB)";
    } else {
        return "GDDR6 / DRAM (>128MB)";
    }
}

/**
 * Constructs a single randomized cyclic permutation (Hamiltonian cycle)
 * covering all elements in the buffer.
 *
 * array[i] points to the next index in the cycle.
 */
void build_random_cycle(std::vector<uint32_t>& buffer, size_t stride_elements, std::mt19937& rng) {
    size_t num_elements = buffer.size();
    if (num_elements == 0) return;

    // We step in units of stride_elements (e.g. 64-byte cache line = 16 uint32_t)
    size_t num_lines = num_elements / stride_elements;
    if (num_lines <= 1) {
        buffer[0] = 0;
        return;
    }

    std::vector<uint32_t> lines(num_lines);
    std::iota(lines.begin(), lines.end(), 0);

    // Modern Fisher-Yates shuffle to randomize line order
    for (size_t i = num_lines - 1; i > 0; --i) {
        std::uniform_int_distribution<size_t> dist(0, i);
        size_t j = dist(rng);
        std::swap(lines[i], lines[j]);
    }

    // Link lines into a closed cycle
    for (size_t i = 0; i < num_lines - 1; ++i) {
        size_t curr_idx = lines[i] * stride_elements;
        size_t next_idx = lines[i + 1] * stride_elements;
        buffer[curr_idx] = static_cast<uint32_t>(next_idx);
    }
    // Close the loop
    buffer[lines.back() * stride_elements] = static_cast<uint32_t>(lines[0] * stride_elements);
}

/**
 * Runs the pointer chase benchmark for a specific buffer size.
 */
BenchmarkResult run_chase(size_t buffer_bytes, size_t min_hops, double tsc_ghz, std::mt19937& rng) {
    // 64-byte cache line stride = 16 uint32_t elements
    constexpr size_t stride = 16;
    size_t num_elements = buffer_bytes / sizeof(uint32_t);
    if (num_elements < stride) num_elements = stride;

    std::vector<uint32_t> buffer(num_elements, 0);
    build_random_cycle(buffer, stride, rng);

    // Warm-up pass to populate cache lines
    volatile uint32_t curr = 0;
    for (size_t i = 0; i < std::min(num_elements, size_t(10000)); ++i) {
        curr = buffer[curr];
    }

    // Determine number of hops to ensure statistically significant timing (>= 15ms)
    size_t hops = std::max(min_hops, size_t(2000000));

    // Timed pointer chase execution
    uint64_t t0 = rdna_probe::read_tsc_serialized();
    curr = 0;
    for (size_t i = 0; i < hops; ++i) {
        curr = buffer[curr];
    }
    uint64_t t1 = rdna_probe::read_tsc_serialized();

    // Prevent compiler optimization of the chase loop
    volatile uint32_t sink __attribute__((unused)) = curr;

    uint64_t total_cycles = (t1 > t0) ? (t1 - t0) : 1;
    double elapsed_ns = (tsc_ghz > 0.0) ? (static_cast<double>(total_cycles) / tsc_ghz) : 0.0;
    double latency_ns = elapsed_ns / static_cast<double>(hops);
    double cycles_per_hop = static_cast<double>(total_cycles) / static_cast<double>(hops);

    BenchmarkResult res;
    res.buffer_bytes = buffer_bytes;
    res.buffer_kb = static_cast<double>(buffer_bytes) / 1024.0;
    res.buffer_mb = res.buffer_kb / 1024.0;
    res.total_hops = hops;
    res.elapsed_ns = elapsed_ns;
    res.latency_ns_per_hop = latency_ns;
    res.cycles_per_hop = cycles_per_hop;
    res.cache_tier_est = estimate_tier(buffer_bytes);

    return res;
}

int main(int argc, char** argv) {
    std::cout << "===========================================================================\n";
    std::cout << " RDNA-PROBE: Fine-Grained Memory Hierarchy Pointer Chaser\n";
    std::cout << " Microarchitectural Latency Step Profiler (L1 -> L2 -> MALL -> DRAM)\n";
    std::cout << "===========================================================================\n";

    double tsc_ghz = rdna_probe::calibrate_tsc_ghz();
    std::cout << "[*] Calibrated Host TSC Frequency: " << std::fixed << std::setprecision(3) 
              << tsc_ghz << " GHz\n\n";

    std::string csv_filename = "results/host_pointer_chase.csv";
    if (argc > 1) {
        csv_filename = argv[1];
    }

    std::ofstream csv(csv_filename);
    csv << "buffer_bytes,buffer_kb,buffer_mb,hops,latency_ns,cycles_per_hop,tier\n";

    // Sweep working set sizes from 8 KB to 128 MB (doubling each step)
    std::vector<size_t> test_sizes;
    // Granular sweep in KB
    for (size_t kb : {8, 16, 24, 32, 48, 64, 128, 256, 512, 1024, 2048, 4096, 8192, 16384, 32768, 65536, 131072}) {
        test_sizes.push_back(kb * 1024);
    }

    std::mt19937 rng(42); // Deterministic seed for reproducible cycle topology

    std::cout << std::left 
              << std::setw(12) << "Size (KB)" 
              << std::setw(12) << "Size (MB)" 
              << std::setw(16) << "Latency (ns)" 
              << std::setw(16) << "Cycles/Hop" 
              << "Estimated Memory Tier\n";
    std::cout << std::string(75, '-') << "\n";

    for (size_t sz : test_sizes) {
        BenchmarkResult r = run_chase(sz, 2000000, tsc_ghz, rng);

        std::cout << std::left 
                  << std::setw(12) << std::fixed << std::setprecision(1) << r.buffer_kb
                  << std::setw(12) << std::fixed << std::setprecision(3) << r.buffer_mb
                  << std::setw(16) << std::fixed << std::setprecision(2) << r.latency_ns_per_hop
                  << std::setw(16) << std::fixed << std::setprecision(2) << r.cycles_per_hop
                  << r.cache_tier_est << "\n";

        csv << r.buffer_bytes << ","
            << r.buffer_kb << ","
            << r.buffer_mb << ","
            << r.total_hops << ","
            << r.latency_ns_per_hop << ","
            << r.cycles_per_hop << ","
            << "\"" << r.cache_tier_est << "\"\n";
    }

    csv.close();
    std::cout << std::string(75, '-') << "\n";
    std::cout << "[+] Benchmark complete. Saved latency data to: " << csv_filename << "\n";

    return 0;
}
