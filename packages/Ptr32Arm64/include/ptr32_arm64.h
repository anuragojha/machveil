/* packages/Ptr32Arm64/include/ptr32_arm64.h
 *
 * Standalone C/C++ runtime contract for 32-bit stored pointers (__ptr32 __uptr) on 64-bit AArch64 (Apple Silicon
 * Mach-O PIE/ASLR and Linux AArch64) as well as x86-64 low-4GB builds.
 *
 * Arena contract on AArch64:
 *   1. Provide an idempotent `extern "C" void xg2_init_ptr_base(void)` (also called from `__attribute__((constructor(101)))`)
 *      that sets `g_xg2_ptr_base` and reserves a 2 GB window so every 32-bit-addressable pointer `p` lies in
 *      `[g_xg2_ptr_base + 0x80000000ULL, g_xg2_ptr_base + 0x100000000ULL)`.
 *   2. `g_xg2_ptr_base` MUST be 16 KB (`0x4000`) page-aligned so low-bit pointer alignment checks (`(uint32_t)p & 3`,
 *      `(uint32_t)p & 0xFFF`) match between 64-bit and encoded 32-bit addresses.
 *   3. Encoded pointers have bit 31 set (`>= 0x80000000u`, negative when viewed as `int32_t`, matching MIPS KSEG0),
 *      while values `< 0x80000000u` (`NULL = 0`, small integer message tokens, and linker size constants) pass
 *      through unchanged in both directions.
 */
#pragma once
#include <stdarg.h>
#include <stdint.h>

#ifdef __aarch64__
#ifdef __cplusplus
extern "C" {
#endif
extern uintptr_t g_xg2_ptr_base;
void xg2_init_ptr_base(void);
#ifdef __cplusplus
}
#endif

static inline uint32_t ptr32_arm64_encode(const void* p) {
    uintptr_t u = (uintptr_t)p;
    uintptr_t lo = g_xg2_ptr_base + (uintptr_t)0x80000000ULL;
    return (u - lo < (uintptr_t)0x80000000ULL) ? (uint32_t)(u - g_xg2_ptr_base) : (uint32_t)u;
}

static inline void* ptr32_arm64_decode(uint32_t w) {
    return (w >= 0x80000000u) ? (void*)(g_xg2_ptr_base + (uintptr_t)w) : (void*)(uintptr_t)w;
}

/* Decode a variadic `...` pointer slot that may hold either a full 64-bit arena/image pointer or a 32-bit encoded word */
static inline void* ptr32_arm64_va_ptr_decode(uint64_t raw) {
    uintptr_t lo = g_xg2_ptr_base + (uintptr_t)0x80000000ULL;
    if ((uintptr_t)raw - lo < (uintptr_t)0x80000000ULL) return (void*)(uintptr_t)raw;
    return ptr32_arm64_decode((uint32_t)raw);
}

#define PTR32_ARM64_ADDR(n) ((uintptr_t)ptr32_arm64_decode((uint32_t)(n)))
#define PTR32_ARM64_VA_PTR(ap, T) ((T)ptr32_arm64_va_ptr_decode(va_arg(ap, uint64_t)))
#else
static inline uint32_t ptr32_arm64_encode(const void* p) {
    return (uint32_t)(uintptr_t)p;
}

static inline void* ptr32_arm64_decode(uint32_t w) {
    return (void*)(uintptr_t)w;
}

#define PTR32_ARM64_ADDR(n) ((uintptr_t)(uint32_t)(n))
#define PTR32_ARM64_VA_PTR(ap, T) ((T)(uintptr_t)(uint32_t)va_arg(ap, uint64_t))
#endif

#ifndef P32
#if defined(_WIN64) || defined(__x86_64__) || defined(__aarch64__)
#define P32 __ptr32 __uptr
#else
#define P32
#endif
#endif

#ifndef PC_FN
#if (defined(_WIN64) || defined(__x86_64__) || defined(__aarch64__)) && !defined(__cplusplus) && defined(__clang__)
#define PC_FN(f) ((__typeof_unqual__(*(f)) *)(f))
#elif (defined(_WIN64) || defined(__x86_64__) || defined(__aarch64__)) && !defined(__cplusplus)
#define PC_FN(f) ((__typeof__(*(f)) *)(f))
#else
#define PC_FN(f) (f)
#endif
#endif
