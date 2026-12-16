# Ptr32Arm64

`Ptr32Arm64` is a self-contained Clang/LLVM pass plugin (LLVM 19–22) and runtime header that brings Microsoft/Clang 4-byte stored pointers (`__ptr32 __uptr`, LLVM `addrspace(270)` / `addrspace(271)`) to **Apple Silicon (`arm64` Mach-O)** and 64-bit AArch64 PIE executables.

## Why It Exists

Decompiled 32-bit console and PC games (N64, PS1, PS2, Win32) frequently embed 4-byte pointers inside packed structs, display lists, union message queues, and ROM-loaded tables. On Windows/Linux x86-64, an executable can be linked below 4 GB (`0x90000000`) so `__ptr32 __uptr` zero-extends directly to a valid 64-bit virtual address.

On **Apple Silicon macOS (`arm64-apple-darwin`)**:
1. The kernel enforces a mandatory 4 GB unmapped `__PAGEZERO` (`0x000000000..0x100000000`).
2. All executables are PIE with ASLR slide above `0x100000000`.
3. Mach-O `arm64` has no 4-byte absolute pointer relocation for static data initializers.

`Ptr32Arm64` solves all three transparently in LLVM IR while keeping x86-64 low-4GB behavior untouched.

## Provenance & License

Released under the **MIT License** (`LICENSE`). `src/xg2_ptr32.cpp` builds on the MIT-licensed x86-64/Linux `port/clang/xg2_ptr32.cpp` pass from `jrnelluc/xg2-decomp` (`Copyright (c) 2026 jrnelluc and the xg2-decomp contributors`), adding Anurag Ojha's two-phase AArch64/Darwin Mach-O base+offset compiler passes, AArch64 ABI parameter/vararg normalization, link-order-proof `@llvm.global_ctors` lowering, and `include/ptr32_arm64.h`.

## Arena & Encoding Contract

At early startup, the host application exports an idempotent `xg2_init_ptr_base()` (also invoked from `__attribute__((constructor(101)))`) that sets a 16 KB (`0x4000`) page-aligned base symbol:

```c
uintptr_t g_xg2_ptr_base;
void xg2_init_ptr_base(void) {
    if (g_xg2_ptr_base) return;
    g_xg2_ptr_base = ((uintptr_t)&_mh_execute_header & ~(uintptr_t)0x3FFF) - 0x90000000ULL;
}
```

Every generated `@xg2_ptr32_global_init` static constructor calls `xg2_init_ptr_base()` before reading `g_xg2_ptr_base` (with an automatic weak no-op fallback if `xg2_init_ptr_base` is not defined), making static `P32` initialization completely immune to `.o` link ordering in Apple's `ld-prime`.

All 32-bit-addressable memory (the Mach-O binary image, game heaps, thread stacks, and frame buffers) resides inside the 2 GB window `[g_xg2_ptr_base + 0x80000000, g_xg2_ptr_base + 0x100000000)`:

| Direction | Formula | Preserved Non-Pointer Values |
| :--- | :--- | :--- |
| **64 → 32** | `(u - (base + 0x80000000)) < 0x80000000 ? (uint32_t)(u - base) : (uint32_t)u` | `NULL` (`0`), integer message tokens (`(OSMesg)5`), linker size constants (`0x85388`) |
| **32 → 64** | `w >= 0x80000000u ? (void*)(base + (uintptr_t)w) : (void*)(uintptr_t)w` | `NULL` (`0`), integer message tokens `< 0x80000000u` |

Key properties:
- **Negative signed 32-bit pointers**: Every encoded pointer has bit 31 set (`(int32_t)w < 0`), matching MIPS `KSEG0` (`0x80000000+`) sign checks (`N64_IS_PTR`).
- **Page-offset invariance**: Because `g_xg2_ptr_base` is 16 KB aligned, `(uint32_t)p & 0x3FFF` equals `(uintptr_t)p & 0x3FFF`.
- **32-bit pointer arithmetic stays 32-bit**: `GetElementPtr` and `icmp` on `ptr addrspace(271)` execute natively in 32-bit registers and only decode at the memory access or `addrspacecast` boundary.

## LLVM Passes Included

`src/xg2_ptr32.cpp` registers four passes across two pipeline stages:

1. **`AArch64CastCapturePass` (`PipelineStartEP`, AArch64 only)**:
   - Runs *before* `InstCombine` and captures direct C 64-bit-pointer → 32-bit-int casts (`(int32_t)ptr64`, `(uint32_t)ptr64`) as calls to `@__xg2_ptr_to_i32(ptr)` so `InstCombine` cannot mis-fold signed checks like `((int32_t)ptr64 < 0)` into bit-31 tests on raw unencoded 64-bit host pointers.
   - Captures direct C 32-bit-int → 64-bit-pointer casts (`(Vtx *)(phys | 0x80000000)`) as calls to `@__xg2_i32_to_ptr(i32)` so bit-tagged physical address idioms decode cleanly through `g_xg2_ptr_base`.
2. **`Ptr32Pass` (`OptimizerLastEP`)**:
   - **AArch64 ABI parameter normalization**: Normalizes `ptr addrspace(270/271)` formal parameters and call arguments to 64-bit `ptr addrspace(0)` across all definitions, declarations, and call sites (encoding incoming 64-bit pointers to `ptr addrspace(270/271)` at callee entry while passing 32-bit `s32` words and small integers straight through), making callers declared with `void f();`, `void f(T *);`, `void f(T *P32);`, or `void f(int32_t);` 100% ABI-compatible.
   - Expands `@__xg2_ptr_to_i32` and `@__xg2_i32_to_ptr` inline (plus any `-O0` or post-`mem2reg` direct casts) and erases the temporary helper declarations.
   - Rewrites scalar and vector `addrspacecast` between `addrspace(270/271)` and `addrspace(0)`.
   - Rewrites `memcpy`, `memcpy.inline`, `memmove`, `memset`, `memset.inline`, and indirect `call` operands on `addrspace(270/271)` to 64-bit `addrspace(0)` pointers.
   - **AArch64**: Rewrites `LoadInst`, `StoreInst`, `AtomicRMWInst`, and `AtomicCmpXchgInst` pointer operands in `addrspace(270/271)` to decoded 64-bit pointers (which LLVM's AArch64 backend folds into branchless `cmp` + `csel` + `[xBase, wOff, uxtw]` addressing).
   - **AArch64**: Extracts static global initializers containing 4-byte encoded symbol addresses (including compiler-generated `switch.table` lookup tables), zeroes the static slot, marks the global writable in `__DATA`, and emits an `@llvm.global_ctors` constructor (`@xg2_ptr32_global_init`, priority `200`) that calls `xg2_init_ptr_base()` first.
3. **`ArrayAlignPass` (`PipelineStartEP`)**: Restores external array declarations to their element type alignment so packed console globals are not accessed with over-aligned vector instructions.
4. **`OwnWideningPass` (`PipelineStartEP`)**: Strips `signext`/`zeroext` caller-widening assumptions from defined functions' narrow parameters (`i8`/`i16`) so callees mask/extend narrow parameters themselves.

## Quick Start (CMake + Homebrew LLVM on macOS)

```cmake
add_subdirectory(packages/Ptr32Arm64)
ptr32_arm64_enable(my_game_target)
```

Or compile the plugin directly with Homebrew LLVM 19–22:

```bash
SDK="$(xcrun --show-sdk-path)"
LLVM_INC="$(/opt/homebrew/opt/llvm/bin/llvm-config --includedir)"

/opt/homebrew/opt/llvm/bin/clang++ -isysroot "$SDK" -O2 -std=c++17 \
  -fno-rtti -fno-exceptions \
  -D__STDC_CONSTANT_MACROS -D__STDC_FORMAT_MACROS -D__STDC_LIMIT_MACROS \
  -isystem "$LLVM_INC" -dynamiclib -undefined dynamic_lookup \
  packages/Ptr32Arm64/src/xg2_ptr32.cpp -o xg2ptr32.dylib

/opt/homebrew/opt/llvm/bin/clang -isysroot "$SDK" -fms-extensions \
  -fpass-plugin=./xg2ptr32.dylib -Ipackages/Ptr32Arm64/include \
  -O2 app.c -o app
```
