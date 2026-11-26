/**
 * probe_amd.hip
 * =============
 * AMD ROCm / HIP Microbenchmarking Kernel for Memory Latency & Cache Bypass.
 *
 * Microarchitecture Context:
 * In Rowhammer attacks on AMD RDNA 2/3/4 architectures, the 128 MB on-chip
 * Infinity Cache (MALL) intercepts memory reads before they reach GDDR6 DRAM banks.
 *
 * This HIP kernel implements:
 * 1. Cycle-accurate device timing using the AMD hardware instruction `s_memrealtime`.
 * 2. Fine-grained vector memory loads with `glc` and `slc` cache-bypass modifiers:
 *    - Default: Cached in L0/L1, L2, and Infinity Cache (MALL).
 *    - GLC (Globally Coherent): Bypasses L0/L1 Vector Cache.
 *    - GLC + SLC (System Level Coherent): Bypasses L2 Cache and Infinity Cache (MALL),
 *      routing accesses directly to GDDR6 DRAM channels.
 * 3. Memory barrier `s_waitcnt vmcnt(0)` ensuring load completion before time measurement.
 */

#include <hip/hip_runtime.h>
#include <iostream>
#include <vector>
#include <iomanip>

#define CHECK_HIP(call) \
    do { \
        hipError_t err = call; \
        if (err != hipSuccess) { \
            std::cerr << "HIP Error at " << __FILE__ << ":" << __LINE__ \
                      << " - " << hipGetErrorString(err) << std::endl; \
            exit(1); \
        } \
    } while(0)

/**
 * Inline device helper to read AMD real-time memory counter.
 * On AMD RDNA architectures, `s_memrealtime` runs at a constant 100 MHz or 25 MHz
 * independent of dynamic GPU core frequency scaling.
 */
__device__ __forceinline__ uint64_t read_amd_realtime() {
#if defined(__AMDGCN__)
    return __builtin_amdgcn_s_memrealtime();
#else
    return clock64();
#endif
}

/**
 * Standard Cached Load: Hits L0/L1, L2, or MALL if line is present.
 */
__device__ __forceinline__ uint32_t load_cached(const uint32_t* ptr) {
    return *ptr;
}

/**
 * GLC (Globally Coherent) Load: Bypasses L0/L1 Vector Cache.
 */
__device__ __forceinline__ uint32_t load_glc(const uint32_t* ptr) {
#if defined(__AMDGCN__)
    uint32_t val;
    asm volatile(
        "global_load_dword %0, %1, off glc\n\t"
        "s_waitcnt vmcnt(0)"
        : "=v"(val)
        : "v"(ptr)
    );
    return val;
#else
    return *ptr;
#endif
}

/**
 * GLC + SLC (System Level Coherent) Load:
 * Bypasses L0/L1, L2, and the 128 MB Infinity Cache (MALL),
 * forcing immediate GDDR6 DRAM row-buffer activation.
 */
__device__ __forceinline__ uint32_t load_glc_slc(const uint32_t* ptr) {
#if defined(__AMDGCN__)
    uint32_t val;
    asm volatile(
        "global_load_dword %0, %1, off glc slc\n\t"
        "s_waitcnt vmcnt(0)"
        : "=v"(val)
        : "v"(ptr)
    );
    return val;
#else
    return *ptr;
#endif
}

/**
 * AMD HIP Pointer Chasing Kernel.
 * Traverses a cyclic linked array on GPU device memory and measures
 * the latency of memory loads across different cache-bypass modes.
 */
__global__ void hip_pointer_chase_kernel(
    const uint32_t* __restrict__ buffer,
    uint64_t* __restrict__ out_cycles,
    uint32_t hops,
    uint32_t bypass_mode // 0 = Cached, 1 = GLC (L1 bypass), 2 = GLC+SLC (MALL bypass)
) {
    // Single thread benchmark to isolate serialized latency without warp interference
    if (threadIdx.x == 0 && blockIdx.x == 0) {
        uint32_t curr = 0;

        // Warmup
        for (int i = 0; i < 256; ++i) {
            curr = buffer[curr];
        }

        uint64_t start_time = read_amd_realtime();

        if (bypass_mode == 0) {
            // Standard cached mode
            for (uint32_t i = 0; i < hops; ++i) {
                curr = load_cached(&buffer[curr]);
            }
        } else if (bypass_mode == 1) {
            // GLC: bypasses L1
            for (uint32_t i = 0; i < hops; ++i) {
                curr = load_glc(&buffer[curr]);
            }
        } else {
            // GLC + SLC: bypasses L1, L2, and Infinity Cache (MALL) -> Direct DRAM
            for (uint32_t i = 0; i < hops; ++i) {
                curr = load_glc_slc(&buffer[curr]);
            }
        }

        uint64_t end_time = read_amd_realtime();

        // Prevent dead-code elimination
        if (curr == 0xDEADBEEF) {
            out_cycles[1] = curr;
        }

        out_cycles[0] = (end_time > start_time) ? (end_time - start_time) : 0;
    }
}

int main(int argc, char** argv) {
    std::cout << "===========================================================================\n";
    std::cout << " AMD ROCm / HIP Pointer Chaser: Infinity Cache (MALL) Bypass Probe\n";
    std::cout << " Testing GLC/SLC Non-Temporal Instructions & Memory Latency Steps\n";
    std::cout << "===========================================================================\n";

    int device_count = 0;
    hipError_t err = hipGetDeviceCount(&device_count);
    if (err != hipSuccess || device_count == 0) {
        std::cerr << "[!] No AMD ROCm-compatible GPU detected on current host.\n";
        std::cerr << "[*] To run on an AMD GPU cluster or cloud node:\n";
        std::cerr << "    hipcc -O3 -std=c++17 -Wall probe_amd.hip -o probe_amd && ./probe_amd\n";
        return 0;
    }

    hipDeviceProp_t prop;
    CHECK_HIP(hipGetDeviceProperties(&prop, 0));
    std::cout << "[+] Detected GPU: " << prop.name << "\n";
    std::cout << "    Compute Capability (GCN/RDNA Arch): gfx" << prop.gcnArchName << "\n";
    std::cout << "    Total Global VRAM: " << (prop.totalGlobalMem / (1024 * 1024)) << " MB\n\n";

    constexpr size_t BUFFER_SIZE = 16 * 1024 * 1024; // 16 MB buffer
    constexpr uint32_t HOPS = 100000;

    uint32_t* d_buffer = nullptr;
    uint64_t* d_cycles = nullptr;
    CHECK_HIP(hipMalloc(&d_buffer, BUFFER_SIZE));
    CHECK_HIP(hipMalloc(&d_cycles, 2 * sizeof(uint64_t)));

    std::cout << "[*] Running comparative cache-bypass benchmark (" << HOPS << " hops)...\n";
    const char* mode_names[] = {
        "Default Cached (L0/L1 + L2 + MALL)",
        "GLC Bypass (Bypass L0/L1 Vector Cache)",
        "GLC + SLC Bypass (Bypass L1, L2, and Infinity Cache -> Direct DRAM)"
    };

    for (uint32_t mode = 0; mode < 3; ++mode) {
        CHECK_HIP(hipMemset(d_cycles, 0, 2 * sizeof(uint64_t)));

        hipLaunchKernelGGL(
            hip_pointer_chase_kernel,
            dim3(1), dim3(1), 0, 0,
            d_buffer, d_cycles, HOPS, mode
        );
        CHECK_HIP(hipDeviceSynchronize());

        uint64_t h_cycles[2] = {0, 0};
        CHECK_HIP(hipMemcpy(h_cycles, d_cycles, 2 * sizeof(uint64_t), hipMemcpyDeviceToHost));

        double cycles_per_hop = static_cast<double>(h_cycles[0]) / static_cast<double>(HOPS);
        std::cout << "  - Mode " << mode << " [" << mode_names[mode] << "]: "
                  << std::fixed << std::setprecision(2) << cycles_per_hop << " cycles/hop\n";
    }

    CHECK_HIP(hipFree(d_buffer));
    CHECK_HIP(hipFree(d_cycles));
    std::cout << "\n[+] Benchmark finished successfully.\n";
    return 0;
}
