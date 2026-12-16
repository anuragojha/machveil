/* engine/soft_fast3d/src/gfx_soft_neon.cpp
 * Standalone 320x240 ARM NEON CPU Fast3D (F3DEX2) software rasterizer for MachVeil.
 * Zero GPU, SDL, OpenGL, Metal, or libultraship dependencies.
 */
#include "gfx_soft_neon.h"

#if defined(__ARM_NEON) || defined(__ARM_NEON__)
#include <arm_neon.h>
#define XG2_SOFT_HAS_NEON 1
#else
#define XG2_SOFT_HAS_NEON 0
#endif

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>

#ifdef __APPLE__
#include <TargetConditionals.h>
#include <mach/mach.h>
#if TARGET_OS_OSX
#include <mach/mach_vm.h>
#else
#include <mach/vm_map.h>
#endif
#endif

/* Engine runtime hooks resolved at link time when linked with XG2Core / xg2-decomp runtime. */
extern "C" {
#ifdef __aarch64__
extern uintptr_t g_xg2_ptr_base;
#endif
__attribute__((weak)) void* xg2_n64_to_pc(unsigned int addr) {
    (void)addr;
    return nullptr;
}
__attribute__((weak)) int xg2_is_native16(const void* p) {
    (void)p;
    return 0;
}
__attribute__((weak)) unsigned int xg2_pc_to_n64(const void* p) {
    (void)p;
    return 0;
}

/* Diagnostics globals referenced by port/src/posix.cpp crash reporter. */
void* g_xg2_last_cmd = nullptr;
void xg2_print_gfx_stack(void) {}

/* Stubs for optional XG2_FLARE_CHECK developer check in port/src/flarez.cpp. */
void GfxGetPixelDepthPrepare(float x, float y) {
    (void)x;
    (void)y;
}
uint16_t GfxGetPixelDepth(float x, float y) {
    auto* inst = xg2::soft_fast3d::GetActiveSoftFast3D();
    if (!inst) return 65532;
    const float d = inst->DepthAt(x, 239.0f - y);
    return (uint16_t)std::clamp<int>((int)std::lround(d * 65532.0f), 0, 65532);
}
} // extern "C"

/* Bridge symbols expected by port/src/flarez.cpp and port/src/ultra.cpp without libultraship. */
namespace Fast {
bool gXg2WidePerspective = false;
float gXg2ScreenAspect = 4.0f / 3.0f;
bool gXg2DepthDiag = false;
float gXg2DepthSpots[128][2] = {};
int gXg2DepthSpotCount = -1;

float Xg2DepthAt(float px, float py, FILE* explain) {
    (void)explain;
    auto* inst = xg2::soft_fast3d::GetActiveSoftFast3D();
    return inst ? inst->DepthAt(px, py) : 1.0f;
}
} // namespace Fast

namespace xg2::soft_fast3d {

namespace {

SoftFast3D* gActiveInstance = nullptr;

/* F3DEX2 & RDP constants */
constexpr uint8_t OP_NOOP            = 0x00;
constexpr uint8_t OP_VTX             = 0x01;
constexpr uint8_t OP_MODIFYVTX       = 0x02;
constexpr uint8_t OP_CULLDL          = 0x03;
constexpr uint8_t OP_BRANCH_Z        = 0x04;
constexpr uint8_t OP_TRI1            = 0x05;
constexpr uint8_t OP_TRI2            = 0x06;
constexpr uint8_t OP_QUAD            = 0x07;
constexpr uint8_t OP_LINE3D          = 0x08;
constexpr uint8_t OP_DMA_IO          = 0xD6;
constexpr uint8_t OP_TEXTURE         = 0xD7;
constexpr uint8_t OP_POPMTX          = 0xD8;
constexpr uint8_t OP_GEOMETRYMODE    = 0xD9;
constexpr uint8_t OP_MTX             = 0xDA;
constexpr uint8_t OP_MOVEWORD        = 0xDB;
constexpr uint8_t OP_MOVEMEM         = 0xDC;
constexpr uint8_t OP_LOAD_UCODE      = 0xDD;
constexpr uint8_t OP_DL              = 0xDE;
constexpr uint8_t OP_ENDDL           = 0xDF;
constexpr uint8_t OP_SPNOOP          = 0xE0;
constexpr uint8_t OP_RDPHALF_1       = 0xE1;
constexpr uint8_t OP_SETOTHERMODE_L  = 0xE2;
constexpr uint8_t OP_SETOTHERMODE_H  = 0xE3;
constexpr uint8_t OP_TEXRECT         = 0xE4;
constexpr uint8_t OP_TEXRECTFLIP     = 0xE5;
constexpr uint8_t OP_RDPLOADSYNC     = 0xE6;
constexpr uint8_t OP_RDPPIPESYNC     = 0xE7;
constexpr uint8_t OP_RDPTILESYNC     = 0xE8;
constexpr uint8_t OP_RDPFULLSYNC     = 0xE9;
constexpr uint8_t OP_SETKEYGB        = 0xEA;
constexpr uint8_t OP_SETKEYR         = 0xEB;
constexpr uint8_t OP_SETCONVERT      = 0xEC;
constexpr uint8_t OP_SETSCISSOR      = 0xED;
constexpr uint8_t OP_SETPRIMDEPTH    = 0xEE;
constexpr uint8_t OP_RDPSETOTHERMODE = 0xEF;
constexpr uint8_t OP_LOADTLUT        = 0xF0;
constexpr uint8_t OP_RDPHALF_2       = 0xF1;
constexpr uint8_t OP_SETTILESIZE     = 0xF2;
constexpr uint8_t OP_LOADBLOCK       = 0xF3;
constexpr uint8_t OP_LOADTILE        = 0xF4;
constexpr uint8_t OP_SETTILE         = 0xF5;
constexpr uint8_t OP_FILLRECT        = 0xF6;
constexpr uint8_t OP_SETFILLCOLOR    = 0xF7;
constexpr uint8_t OP_SETFOGCOLOR     = 0xF8;
constexpr uint8_t OP_SETBLENDCOLOR   = 0xF9;
constexpr uint8_t OP_SETPRIMCOLOR    = 0xFA;
constexpr uint8_t OP_SETENVCOLOR     = 0xFB;
constexpr uint8_t OP_SETCOMBINE      = 0xFC;
constexpr uint8_t OP_SETTIMG         = 0xFD;
constexpr uint8_t OP_SETZIMG         = 0xFE;
constexpr uint8_t OP_SETCIMG         = 0xFF;

/* RSP geometry mode flags */
constexpr uint32_t GEO_ZBUFFER             = 0x00000001u;
constexpr uint32_t GEO_CULL_FRONT          = 0x00000200u;
constexpr uint32_t GEO_CULL_BACK           = 0x00000400u;
constexpr uint32_t GEO_CULL_BOTH           = 0x00000600u;
constexpr uint32_t GEO_FOG                 = 0x00010000u;
constexpr uint32_t GEO_LIGHTING            = 0x00020000u;
constexpr uint32_t GEO_TEXTURE_GEN         = 0x00040000u;
constexpr uint32_t GEO_TEXTURE_GEN_LINEAR  = 0x00080000u;
constexpr uint32_t GEO_SHADING_SMOOTH      = 0x00200000u;
constexpr uint32_t GEO_LIGHTING_POSITIONAL = 0x00400000u;

/* F3DEX2 matrix flags */
constexpr uint8_t MTX_PUSH       = 0x01u;
constexpr uint8_t MTX_LOAD       = 0x02u;
constexpr uint8_t MTX_PROJECTION = 0x04u;

/* F3DEX2 moveword / movemem indices */
constexpr uint8_t MW_NUMLIGHT  = 0x02u;
constexpr uint8_t MW_SEGMENT   = 0x06u;
constexpr uint8_t MW_FOG       = 0x08u;
constexpr uint8_t MW_LIGHTCOL  = 0x0Au;

constexpr uint8_t MV_VIEWPORT  = 8u;
constexpr uint8_t MV_LIGHT     = 10u;
constexpr uint8_t MV_MATRIX    = 14u;

constexpr uint8_t MWO_POINT_RGBA     = 0x10u;
constexpr uint8_t MWO_POINT_ST       = 0x14u;

/* Image formats and sizes */
constexpr uint8_t IM_FMT_RGBA = 0u;
constexpr uint8_t IM_FMT_CI   = 2u;
constexpr uint8_t IM_FMT_IA   = 3u;
constexpr uint8_t IM_FMT_I    = 4u;

constexpr uint8_t IM_SIZ_4b  = 0u;
constexpr uint8_t IM_SIZ_8b  = 1u;
constexpr uint8_t IM_SIZ_16b = 2u;
constexpr uint8_t IM_SIZ_32b = 3u;

constexpr uint8_t TX_MIRROR = 0x1u;
constexpr uint8_t TX_CLAMP  = 0x2u;

/* RDP other_mode_h shifts & values */
constexpr uint32_t MDSFT_TEXTFILT  = 12u;
constexpr uint32_t MDSFT_TEXTLUT   = 14u;
constexpr uint32_t MDSFT_TEXTLOD   = 16u;
constexpr uint32_t MDSFT_CYCLETYPE = 20u;

constexpr uint32_t CYC_1CYCLE = 0u << MDSFT_CYCLETYPE;
constexpr uint32_t CYC_2CYCLE = 1u << MDSFT_CYCLETYPE;
constexpr uint32_t CYC_COPY   = 2u << MDSFT_CYCLETYPE;
constexpr uint32_t CYC_FILL   = 3u << MDSFT_CYCLETYPE;

constexpr uint32_t TF_POINT = 0u << MDSFT_TEXTFILT;
constexpr uint32_t TT_NONE  = 0u << MDSFT_TEXTLUT;
constexpr uint32_t TT_IA16  = 3u << MDSFT_TEXTLUT;
constexpr uint32_t TL_LOD   = 1u << MDSFT_TEXTLOD;

/* RDP other_mode_l flags */
constexpr uint32_t AC_THRESHOLD = 1u;
constexpr uint32_t ZS_PRIM      = 1u << 2;
constexpr uint32_t OM_Z_CMP     = 0x0010u;
constexpr uint32_t OM_Z_UPD     = 0x0020u;
constexpr uint32_t OM_ZMODE_MASK = 0x0C00u;
constexpr uint32_t OM_ZMODE_DEC = 0x0C00u;
constexpr uint32_t OM_CVG_X_ALPHA = 0x1000u;

constexpr uint32_t BL_CLR_IN  = 0u;
constexpr uint32_t BL_CLR_MEM = 1u;
constexpr uint32_t BL_CLR_BL  = 2u;
constexpr uint32_t BL_CLR_FOG = 3u;
constexpr uint32_t BL_1MA     = 0u;
constexpr uint32_t BL_0       = 3u;

constexpr float kPrimDepthMax = 32767.0f;

/* Resolved internal combiner input sources */
enum CombSrc : uint8_t {
    SRC_ZERO = 0,
    SRC_ONE,
    SRC_COMBINED,
    SRC_COMBINED_A,
    SRC_TEX0,
    SRC_TEX1,
    SRC_TEX0_A,
    SRC_TEX1_A,
    SRC_PRIM,
    SRC_PRIM_A,
    SRC_SHADE,
    SRC_SHADE_A,
    SRC_ENV,
    SRC_ENV_A,
    SRC_LOD_FRAC,
    SRC_PRIM_LOD_FRAC,
    SRC_KEY_CENTER,
    SRC_KEY_SCALE,
    SRC_K4,
    SRC_K5,
    SRC_NOISE
};

inline uint8_t Scale5To8(uint32_t v) { return (uint8_t)((v * 0xFFu) / 0x1Fu); }
inline uint8_t Scale4To8(uint32_t v) { return (uint8_t)(v * 0x11u); }
inline uint8_t Scale3To8(uint32_t v) { return (uint8_t)(v * 0x24u); }

inline uint32_t PackRGBA(uint8_t r, uint8_t g, uint8_t b, uint8_t a) {
    return (uint32_t)r | ((uint32_t)g << 8) | ((uint32_t)b << 16) | ((uint32_t)a << 24);
}

inline int16_t SignExtend9(uint32_t v) {
    return (int16_t)((v & 0x100u) ? (int32_t)(v | 0xFFFFFE00u) : (int32_t)v);
}

uint64_t HashBytes64(const uint8_t* p, size_t n, uint64_t h) {
    if (!p || n == 0) return h;
    size_t i = 0;
    for (; i + 8 <= n; i += 8) {
        uint64_t w;
        std::memcpy(&w, p + i, 8);
        h = (h ^ w) * 0x100000001B3ULL;
        h ^= h >> 29;
    }
    for (; i < n; i++) {
        h = (h ^ p[i]) * 0x100000001B3ULL;
    }
    return h ^ (h >> 32) ^ n;
}

void IdentityMatrix(float m[4][4]) {
    std::memset(m, 0, sizeof(float) * 16);
    m[0][0] = m[1][1] = m[2][2] = m[3][3] = 1.0f;
}

void MatrixMul4x4(float res[4][4], const float a[4][4], const float b[4][4]) {
    float tmp[4][4];
    for (int i = 0; i < 4; i++) {
        for (int j = 0; j < 4; j++) {
            tmp[i][j] = a[i][0] * b[0][j] + a[i][1] * b[1][j] + a[i][2] * b[2][j] + a[i][3] * b[3][j];
        }
    }
    std::memcpy(res, tmp, sizeof(tmp));
}

void TransposedMul3x3(float res[3], const float a[3], const float b[4][4]) {
    res[0] = a[0] * b[0][0] + a[1] * b[0][1] + a[2] * b[0][2];
    res[1] = a[0] * b[1][0] + a[1] * b[1][1] + a[2] * b[1][2];
    res[2] = a[0] * b[2][0] + a[1] * b[2][1] + a[2] * b[2][2];
}

void Normalize3(float v[3]) {
    const float s = std::sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]);
    if (s > 1e-8f) {
        const float inv = 1.0f / s;
        v[0] *= inv;
        v[1] *= inv;
        v[2] *= inv;
    }
}

uint32_t GetEffectiveLineSize(uint32_t lineSizeBytes, uint32_t fullImageLineSizeBytes,
                              uint32_t sizeBytes, uint32_t tileLineSizeBytes) {
    if ((lineSizeBytes != sizeBytes || fullImageLineSizeBytes != sizeBytes) && lineSizeBytes > 0) {
        return lineSizeBytes;
    }
    return tileLineSizeBytes;
}

inline uint32_t DecodeTlutEntry(uint16_t col16, bool ia16) {
    if (ia16) {
        const uint8_t i = (uint8_t)(col16 >> 8);
        const uint8_t a = (uint8_t)col16;
        return PackRGBA(i, i, i, a);
    }
    const uint8_t r = Scale5To8(col16 >> 11);
    const uint8_t g = Scale5To8((col16 >> 6) & 0x1Fu);
    const uint8_t b = Scale5To8((col16 >> 1) & 0x1Fu);
    const uint8_t a = (col16 & 1u) ? 255u : 0u;
    return PackRGBA(r, g, b, a);
}

inline int32_t WrapCoord(int32_t i, int32_t size, uint8_t mode, int32_t maskPeriod) {
    if (size <= 1) return 0;
    if (mode == 2) {
        return i < 0 ? 0 : (i >= size ? size - 1 : i);
    }
    const int32_t effSize = (maskPeriod > 0 && maskPeriod < size) ? maskPeriod : size;
    if (mode == 1) {
        const int32_t period = effSize * 2;
        if ((effSize & (effSize - 1)) == 0) {
            i &= (period - 1);
        } else {
            i %= period;
            if (i < 0) i += period;
        }
        const int32_t w = i < effSize ? i : (period - 1 - i);
        return w < size ? w : (size - 1);
    }
    int32_t w;
    if ((effSize & (effSize - 1)) == 0) {
        w = i & (effSize - 1);
    } else {
        w = i % effSize;
        if (w < 0) w += effSize;
    }
    return w < size ? w : (size - 1);
}

} // namespace

void SetActiveSoftFast3D(SoftFast3D* instance) {
    gActiveInstance = instance;
}

SoftFast3D* GetActiveSoftFast3D() {
    return gActiveInstance;
}

size_t SoftFast3D::TexCacheKeyHash::operator()(const TexCacheKey& k) const {
    uintptr_t h = reinterpret_cast<uintptr_t>(k.addr);
    h ^= (uintptr_t)k.strideBytes * 2654435761u;
    h ^= ((uintptr_t)k.fmt << 24) | ((uintptr_t)k.siz << 16) | ((uintptr_t)k.palette << 8) | k.ia16Tlut;
    h ^= ((uintptr_t)k.width << 12) ^ k.height;
    return (size_t)h;
}

SoftFast3D::SoftFast3D() {
    mIsNative16 = [](const void* addr) { return xg2_is_native16(addr) != 0; };
    mN64ToPc = &xg2_n64_to_pc;
    mTexCache.reserve(1024);
    ResetState();
    ClearFrame();
}

void SoftFast3D::ResetState() {
    std::memset(mSegmentPointers, 0, sizeof(mSegmentPointers));
    std::memset(mTmem, 0, sizeof(mTmem));
    std::memset(mTlut, 0, sizeof(mTlut));
    mRdpHalf1 = 0;
    mRdpHalf2 = 0;

    mRsp = {};
    IdentityMatrix(mRsp.modelviewStack[0]);
    IdentityMatrix(mRsp.proj);
    IdentityMatrix(mRsp.mp);
    mRsp.modelviewDepth = 1;
    mRsp.numLights = 2;
    mRsp.lightsChanged = true;
    mRsp.lookat[0].dir[0] = 0;
    mRsp.lookat[0].dir[1] = 127;
    mRsp.lookat[0].dir[2] = 0;
    mRsp.lookat[1].dir[0] = 127;
    mRsp.lookat[1].dir[1] = 0;
    mRsp.lookat[1].dir[2] = 0;
    mRsp.vpTx = 160.0f;
    mRsp.vpTy = 120.0f;
    mRsp.vpSx = 160.0f;
    mRsp.vpSy = 120.0f;

    mRdp = {};
    mRdp.scissor[0] = 0.0f;
    mRdp.scissor[1] = 0.0f;
    mRdp.scissor[2] = (float)kWidth;
    mRdp.scissor[3] = (float)kHeight;
    mComb = {};
}

void SoftFast3D::ClearTextureCache() {
    mTexCache.clear();
}

void SoftFast3D::ClearFrame(uint32_t clearRgba, uint16_t clearDepth) {
#if XG2_SOFT_HAS_NEON
    const uint32x4_t c4 = vdupq_n_u32(clearRgba);
    for (int i = 0; i < kPixelCount; i += 16) {
        vst1q_u32(mColorBuffer + i + 0, c4);
        vst1q_u32(mColorBuffer + i + 4, c4);
        vst1q_u32(mColorBuffer + i + 8, c4);
        vst1q_u32(mColorBuffer + i + 12, c4);
    }
    const uint16x8_t d8 = vdupq_n_u16(clearDepth);
    for (int i = 0; i < kPixelCount; i += 32) {
        vst1q_u16(mDepthBuffer + i + 0, d8);
        vst1q_u16(mDepthBuffer + i + 8, d8);
        vst1q_u16(mDepthBuffer + i + 16, d8);
        vst1q_u16(mDepthBuffer + i + 24, d8);
    }
#else
    std::fill(std::begin(mColorBuffer), std::end(mColorBuffer), clearRgba);
    std::fill(std::begin(mDepthBuffer), std::end(mDepthBuffer), clearDepth);
#endif
}

float SoftFast3D::DepthAt(float px, float py) const {
    const int ix = (int)std::floor(px);
    const int iy = (int)std::floor(py);
    if (ix < 0 || ix >= kWidth || iy < 0 || iy >= kHeight) {
        return 1.0f;
    }
    return (float)mDepthBuffer[iy * kWidth + ix] * (1.0f / 65535.0f);
}

bool SoftFast3D::IsReadableSpan(const void* ptr, size_t byteCount) const {
    if (!ptr) return false;
    if (byteCount == 0) return true;
    constexpr size_t kMaxSpan = 64u * 1024u * 1024u;
    if (byteCount > kMaxSpan) return false;
    const uintptr_t u = reinterpret_cast<uintptr_t>(ptr);
    if (u + byteCount < u) return false;
#if defined(__APPLE__) && defined(__aarch64__)
    if (u < 0x100000000ULL) return false;
#endif
#ifdef __APPLE__
    constexpr uintptr_t kPageMask = ~static_cast<uintptr_t>(0xFFFULL);
    const uintptr_t firstPage = u & kPageMask;
    const uintptr_t lastPage = (u + byteCount - 1u) & kPageMask;
    uint8_t probe = 0;
    for (uintptr_t page = firstPage;; page += 0x1000ULL) {
        const size_t slot = (page >> 12) & 255u;
        const uintptr_t tag = page | 1ULL;
        if (mReadablePages[slot] != tag) {
            const uintptr_t checkAddr = (page == firstPage) ? u : page;
#if TARGET_OS_OSX
            mach_vm_size_t outSize = 0;
            if (mach_vm_read_overwrite(mach_task_self(),
                                       static_cast<mach_vm_address_t>(checkAddr),
                                       1,
                                       reinterpret_cast<mach_vm_address_t>(&probe),
                                       &outSize) != KERN_SUCCESS ||
                outSize != 1) {
                return false;
            }
#else
            vm_size_t outSize = 0;
            if (vm_read_overwrite(mach_task_self(),
                                  static_cast<vm_address_t>(checkAddr),
                                  1,
                                  reinterpret_cast<vm_address_t>(&probe),
                                  &outSize) != KERN_SUCCESS ||
                outSize != 1) {
                return false;
            }
#endif
            mReadablePages[slot] = tag;
        }
        if (page == lastPage) break;
    }
#endif
    return true;
}

void* SoftFast3D::DecodeAddr(uint32_t w) const {
    if (w == 0) {
        return nullptr;
    }
    if (w < 0x10000000u) {
        const uint32_t seg = (w >> 24) & 0x0Fu;
        const uint32_t off = w & 0x00FFFFFFu;
        if (mSegmentPointers[seg] != 0) {
            return reinterpret_cast<void*>(mSegmentPointers[seg] + off);
        }
        if (mN64ToPc) {
            return mN64ToPc(0x80000000u | off);
        }
        return nullptr;
    }
    if (w >= 0x80000000u && w < 0x80800000u) {
        if (mN64ToPc) {
            return mN64ToPc(w);
        }
    }
#ifdef __aarch64__
    if (w >= 0x80000000u) {
        if (g_xg2_ptr_base == 0) return nullptr;
        return reinterpret_cast<void*>(g_xg2_ptr_base + (uintptr_t)w);
    }
#endif
    return nullptr;
}

void SoftFast3D::CmdMatrix(uint8_t params, const int32_t* addr) {
    if (!IsReadableSpan(addr, 64)) return;
    float matrix[4][4];
    for (int i = 0; i < 4; i++) {
        for (int j = 0; j < 4; j += 2) {
            const int32_t intPart = addr[i * 2 + j / 2];
            const uint32_t fracPart = (uint32_t)addr[8 + i * 2 + j / 2];
            matrix[i][j] = (int32_t)(((uint32_t)intPart & 0xFFFF0000u) | (fracPart >> 16)) * (1.0f / 65536.0f);
            matrix[i][j + 1] = (int32_t)(((uint32_t)intPart << 16) | (fracPart & 0xFFFFu)) * (1.0f / 65536.0f);
        }
    }

    if (params & MTX_PROJECTION) {
        if (params & MTX_LOAD) {
            std::memcpy(mRsp.proj, matrix, sizeof(matrix));
        } else {
            MatrixMul4x4(mRsp.proj, matrix, mRsp.proj);
        }
    } else {
        if ((params & MTX_PUSH) && mRsp.modelviewDepth < 18) {
            std::memcpy(mRsp.modelviewStack[mRsp.modelviewDepth],
                        mRsp.modelviewStack[mRsp.modelviewDepth - 1], sizeof(matrix));
            mRsp.modelviewDepth++;
        }
        if (params & MTX_LOAD) {
            if (mRsp.modelviewDepth <= 0) mRsp.modelviewDepth = 1;
            std::memcpy(mRsp.modelviewStack[mRsp.modelviewDepth - 1], matrix, sizeof(matrix));
        } else {
            MatrixMul4x4(mRsp.modelviewStack[mRsp.modelviewDepth - 1], matrix,
                         mRsp.modelviewStack[mRsp.modelviewDepth - 1]);
        }
        mRsp.lightsChanged = true;
    }
    MatrixMul4x4(mRsp.mp, mRsp.modelviewStack[mRsp.modelviewDepth - 1], mRsp.proj);
}

void SoftFast3D::CmdPopMatrix(uint32_t count) {
    while (count-- > 0) {
        if (mRsp.modelviewDepth > 1) {
            mRsp.modelviewDepth--;
        }
    }
    MatrixMul4x4(mRsp.mp, mRsp.modelviewStack[mRsp.modelviewDepth - 1], mRsp.proj);
    mRsp.lightsChanged = true;
}

void SoftFast3D::CalcViewport(const int16_t* vp) {
    if (!vp) return;
    float width = 2.0f * (float)vp[0] * 0.25f;
    mRsp.vpFlipX = width < 0.0f;
    if (mRsp.vpFlipX) {
        width = -width;
    }
    mRsp.vpTx = (float)vp[4] * 0.25f;
    mRsp.vpTy = (float)vp[5] * 0.25f;
    mRsp.vpSx = width * 0.5f;
    mRsp.vpSy = (float)vp[1] * 0.25f;
}

void SoftFast3D::CmdMoveMem(uint8_t index, uint8_t offsetBytes, const void* data) {
    if (!data) return;
    switch (index) {
        case MV_VIEWPORT:
            if (!IsReadableSpan(data, 16)) return;
            CalcViewport(static_cast<const int16_t*>(data));
            break;
        case MV_LIGHT: {
            if (!IsReadableSpan(data, 16)) return;
            const int lightIdx = (int)(offsetBytes / 24) - 2;
            if (lightIdx >= 0 && lightIdx < 16) {
                std::memcpy(&mRsp.lights[lightIdx], data, 16);
                mRsp.lightsChanged = true;
            } else if (lightIdx < 0 && (offsetBytes / 24) < 2) {
                std::memcpy(&mRsp.lookat[offsetBytes / 24], data, sizeof(LightDir));
                mRsp.lightsChanged = true;
            }
            break;
        }
        case MV_MATRIX: {
            if (!IsReadableSpan(data, 64)) return;
            const int32_t* addr = static_cast<const int32_t*>(data);
            for (int i = 0; i < 4; i++) {
                for (int j = 0; j < 4; j += 2) {
                    const int32_t intPart = addr[i * 2 + j / 2];
                    const uint32_t fracPart = (uint32_t)addr[8 + i * 2 + j / 2];
                    mRsp.mp[i][j] =
                        (int32_t)(((uint32_t)intPart & 0xFFFF0000u) | (fracPart >> 16)) * (1.0f / 65536.0f);
                    mRsp.mp[i][j + 1] =
                        (int32_t)(((uint32_t)intPart << 16) | (fracPart & 0xFFFFu)) * (1.0f / 65536.0f);
                }
            }
            break;
        }
        default:
            break;
    }
}

void SoftFast3D::CmdMoveWord(uint8_t index, uint16_t offset, uint32_t data) {
    switch (index) {
        case MW_NUMLIGHT:
            mRsp.numLights = std::clamp<int>((int)(data / 24u) + 1, 1, 16);
            mRsp.lightsChanged = true;
            break;
        case MW_FOG:
            mRsp.fogMul = (int16_t)(data >> 16);
            mRsp.fogOffset = (int16_t)data;
            break;
        case MW_SEGMENT: {
            const uint32_t seg = (offset / 4u) & 0x0Fu;
            mSegmentPointers[seg] = (data == 0) ? 0 : reinterpret_cast<uintptr_t>(DecodeAddr(data));
            break;
        }
        case MW_LIGHTCOL: {
            const int lightIdx = (int)(offset / 24u);
            if (lightIdx >= 0 && lightIdx < 16 && (offset % 24u) < 8u) {
                mRsp.lights[lightIdx].l.col[0] = mRsp.lights[lightIdx].l.colc[0] = (uint8_t)(data >> 24);
                mRsp.lights[lightIdx].l.col[1] = mRsp.lights[lightIdx].l.colc[1] = (uint8_t)(data >> 16);
                mRsp.lights[lightIdx].l.col[2] = mRsp.lights[lightIdx].l.colc[2] = (uint8_t)(data >> 8);
            }
            break;
        }
        default:
            break;
    }
}

void SoftFast3D::CmdVertex(uint32_t count, uint32_t destIndex, const VtxRaw* vertices) {
    if (!vertices || count == 0 || destIndex + count > 64) {
        return;
    }
    if (!IsReadableSpan(vertices, (size_t)count * sizeof(VtxRaw))) {
        return;
    }

    if ((mRsp.geometryMode & GEO_LIGHTING) && mRsp.lightsChanged) {
        const auto& mv = mRsp.modelviewStack[mRsp.modelviewDepth - 1];
        for (int i = 0; i < mRsp.numLights - 1; i++) {
            const float dir[3] = {
                mRsp.lights[i].l.dir[0] / 127.0f,
                mRsp.lights[i].l.dir[1] / 127.0f,
                mRsp.lights[i].l.dir[2] / 127.0f
            };
            TransposedMul3x3(mRsp.lightCoeffs[i], dir, mv);
            Normalize3(mRsp.lightCoeffs[i]);
        }
        for (int k = 0; k < 2; k++) {
            const float dir[3] = {
                mRsp.lookat[k].dir[0] / 127.0f,
                mRsp.lookat[k].dir[1] / 127.0f,
                mRsp.lookat[k].dir[2] / 127.0f
            };
            TransposedMul3x3(mRsp.lookatCoeffs[k], dir, mv);
            Normalize3(mRsp.lookatCoeffs[k]);
        }
        mRsp.lightsChanged = false;
    }

    const auto& mp = mRsp.mp;
    const auto& mv = mRsp.modelviewStack[mRsp.modelviewDepth - 1];

    for (uint32_t i = 0; i < count; i++, destIndex++) {
        const VtxRaw& src = vertices[i];
        LoadedVtx& dst = mRsp.verts[destIndex];

        const float ox = (float)src.ob[0];
        const float oy = (float)src.ob[1];
        const float oz = (float)src.ob[2];

        float x = ox * mp[0][0] + oy * mp[1][0] + oz * mp[2][0] + mp[3][0];
        if (mRsp.vpFlipX) {
            x = -x;
        }
        const float y = ox * mp[0][1] + oy * mp[1][1] + oz * mp[2][1] + mp[3][1];
        const float z = ox * mp[0][2] + oy * mp[1][2] + oz * mp[2][2] + mp[3][2];
        const float w = ox * mp[0][3] + oy * mp[1][3] + oz * mp[2][3] + mp[3][3];

        int16_t u = (int16_t)(((int32_t)src.tc[0] * (int32_t)mRsp.texScaleS) >> 16);
        int16_t v = (int16_t)(((int32_t)src.tc[1] * (int32_t)mRsp.texScaleT) >> 16);

        if (mRsp.geometryMode & GEO_LIGHTING) {
            const int8_t nx = (int8_t)src.cn[0];
            const int8_t ny = (int8_t)src.cn[1];
            const int8_t nz = (int8_t)src.cn[2];

            float worldPos[3] = {};
            if (mRsp.geometryMode & GEO_LIGHTING_POSITIONAL) {
                worldPos[0] = ox * mv[0][0] + oy * mv[1][0] + oz * mv[2][0] + mv[3][0];
                worldPos[1] = ox * mv[0][1] + oy * mv[1][1] + oz * mv[2][1] + mv[3][1];
                worldPos[2] = ox * mv[0][2] + oy * mv[1][2] + oz * mv[2][2] + mv[3][2];
            }

            int r = mRsp.lights[mRsp.numLights - 1].l.col[0];
            int g = mRsp.lights[mRsp.numLights - 1].l.col[1];
            int b = mRsp.lights[mRsp.numLights - 1].l.col[2];

            for (int li = 0; li < mRsp.numLights - 1; li++) {
                float intensity = 0.0f;
                if ((mRsp.geometryMode & GEO_LIGHTING_POSITIONAL) && (mRsp.lights[li].p.unk3 != 0)) {
                    const float dv[3] = {
                        (float)mRsp.lights[li].p.pos[0] - worldPos[0],
                        (float)mRsp.lights[li].p.pos[1] - worldPos[1],
                        (float)mRsp.lights[li].p.pos[2] - worldPos[2]
                    };
                    const float distSq = dv[0] * dv[0] + dv[1] * dv[1] + dv[2] * dv[2] * 2.0f;
                    if (distSq > 1e-6f) {
                        const float dist = std::sqrt(distSq);
                        float lm[3];
                        TransposedMul3x3(lm, dv, mv);
                        float liVec[3];
                        for (int c = 0; c < 3; c++) {
                            liVec[c] = std::clamp(4.0f * lm[c] / distSq, -1.0f, 1.0f);
                        }
                        const float tot = std::clamp((liVec[0] * nx + liVec[1] * ny + liVec[2] * nz) / 127.0f,
                                                     -1.0f, 1.0f);
                        const float df = std::floor(dist);
                        const float atten =
                            (df * mRsp.lights[li].p.unk7 * 2.0f + df * df * mRsp.lights[li].p.unkE * 0.125f) /
                                65535.0f +
                            1.0f;
                        intensity = tot / atten;
                    }
                } else {
                    intensity = (nx * mRsp.lightCoeffs[li][0] + ny * mRsp.lightCoeffs[li][1] +
                                 nz * mRsp.lightCoeffs[li][2]) /
                                127.0f;
                }
                if (intensity > 0.0f) {
                    r += (int)(intensity * mRsp.lights[li].l.col[0]);
                    g += (int)(intensity * mRsp.lights[li].l.col[1]);
                    b += (int)(intensity * mRsp.lights[li].l.col[2]);
                }
            }

            dst.color.r = (uint8_t)std::min(255, r);
            dst.color.g = (uint8_t)std::min(255, g);
            dst.color.b = (uint8_t)std::min(255, b);

            if (mRsp.geometryMode & GEO_TEXTURE_GEN) {
                float dotx = (nx * mRsp.lookatCoeffs[0][0] + ny * mRsp.lookatCoeffs[0][1] +
                              nz * mRsp.lookatCoeffs[0][2]) /
                             127.0f;
                float doty = (nx * mRsp.lookatCoeffs[1][0] + ny * mRsp.lookatCoeffs[1][1] +
                              nz * mRsp.lookatCoeffs[1][2]) /
                             127.0f;
                dotx = std::clamp(dotx, -1.0f, 1.0f);
                doty = std::clamp(doty, -1.0f, 1.0f);
                if (mRsp.geometryMode & GEO_TEXTURE_GEN_LINEAR) {
                    dotx = std::acos(-dotx) * 0.159155f;
                    doty = std::acos(-doty) * 0.159155f;
                } else {
                    dotx = (dotx + 1.0f) * 0.25f;
                    doty = (doty + 1.0f) * 0.25f;
                }
                u = (int16_t)(int32_t)(dotx * (float)mRsp.texScaleS);
                v = (int16_t)(int32_t)(doty * (float)mRsp.texScaleT);
            }
        } else {
            dst.color.r = src.cn[0];
            dst.color.g = src.cn[1];
            dst.color.b = src.cn[2];
        }

        dst.u = u;
        dst.v = v;
        dst.x = x;
        dst.y = y;
        dst.z = z;
        dst.w = w;

        uint8_t rej = 0;
        if (x < -w) rej |= 1u;
        if (x > w) rej |= 2u;
        if (y < -w) rej |= 4u;
        if (y > w) rej |= 8u;
        if (z > w) rej |= 32u;
        dst.clipRej = rej;

        if (mRsp.geometryMode & GEO_FOG) {
            const float wSafe = std::fabs(w) < 0.001f ? 0.001f : w;
            float winv = 1.0f / wSafe;
            if (winv < 0.0f) winv = 32767.0f;
            const float fogZ = std::clamp(z * winv * (float)mRsp.fogMul + (float)mRsp.fogOffset, 0.0f, 255.0f);
            dst.color.a = (uint8_t)fogZ;
        } else {
            dst.color.a = src.cn[3];
        }
    }
}

void SoftFast3D::CmdModifyVertex(uint16_t vtxIdx, uint8_t where, uint32_t val) {
    if (vtxIdx >= 64) return;
    LoadedVtx& v = mRsp.verts[vtxIdx];
    if (where == MWO_POINT_ST) {
        v.u = (int16_t)(val >> 16);
        v.v = (int16_t)val;
    } else if (where == MWO_POINT_RGBA) {
        v.color.r = (uint8_t)(val >> 24);
        v.color.g = (uint8_t)(val >> 16);
        v.color.b = (uint8_t)(val >> 8);
        v.color.a = (uint8_t)val;
    }
}

bool SoftFast3D::ShouldCullDisplayList(uint32_t vfirst, uint32_t vlast) const {
    if (vfirst > vlast || vlast >= 64) return false;
    uint8_t shared = 0x2Fu;
    for (uint32_t i = vfirst; i <= vlast; i++) {
        shared &= mRsp.verts[i].clipRej;
        if (shared == 0) return false;
    }
    return shared != 0;
}

void SoftFast3D::CmdLoadTlut(uint8_t tile, uint32_t highIndex) {
    const uint8_t* src = mRdp.texToLoad.addr;
    if (!src) return;
    const uint32_t entryCount = std::min<uint32_t>(highIndex + 1u, 256u);
    const uint32_t byteCount = entryCount * 2u;
    if (!IsReadableSpan(src, byteCount)) return;

    uint8_t swapped[512];
    if (mIsNative16 && byteCount <= sizeof(swapped) && mIsNative16(src)) {
        for (uint32_t k = 0; k < byteCount; k += 2) {
            swapped[k] = src[k + 1];
            swapped[k + 1] = src[k];
        }
        src = swapped;
    }

    const uint16_t tmem = mRdp.tiles[tile & 7].tmem;
    if (tmem >= 256u) {
        const uint32_t palByteOff = (uint32_t)(tmem - 256u) * 2u;
        if (palByteOff < sizeof(mTlut)) {
            const uint32_t copyLen = std::min<uint32_t>(byteCount, (uint32_t)sizeof(mTlut) - palByteOff);
            std::memcpy(mTlut + palByteOff, src, copyLen);
            const uint32_t tmemOff = std::min<uint32_t>((uint32_t)tmem * 8u, 4096u);
            if (tmemOff + copyLen <= sizeof(mTmem)) {
                std::memcpy(mTmem + tmemOff, src, copyLen);
            }
            if (highIndex == 255u && palByteOff == 0u) {
                mRdp.palDramAddr[0] = mRdp.texToLoad.addr;
                mRdp.palDramAddr[1] = mRdp.texToLoad.addr + 256;
            } else if (palByteOff < 256u) {
                mRdp.palDramAddr[0] = mRdp.texToLoad.addr;
            } else {
                mRdp.palDramAddr[1] = mRdp.texToLoad.addr;
            }
            mRdp.tlutDirty = true;
        }
    } else {
        const uint32_t copyLen = std::min<uint32_t>(byteCount, 256u);
        std::memcpy(mTlut + 256, src, copyLen);
        mRdp.palDramAddr[1] = mRdp.texToLoad.addr;
        mRdp.tlutDirty = true;
    }
}

SoftFast3D::LoadedTexSlot& SoftFast3D::AcquireLoadTexSlot(uint16_t tmem) {
    int emptyIdx = -1;
    int oldestIdx = 0;
    uint32_t oldestSeq = ~0u;
    for (int i = 0; i < kMaxLoadedTexSlots; i++) {
        if (mRdp.loadedTex[i].addr != nullptr && mRdp.loadedTex[i].tmem == tmem) {
            mRdp.loadedTex[i].loadSeq = ++mRdp.texLoadCounter;
            return mRdp.loadedTex[i];
        }
        if (mRdp.loadedTex[i].addr == nullptr && emptyIdx < 0) {
            emptyIdx = i;
        }
        if (mRdp.loadedTex[i].loadSeq < oldestSeq) {
            oldestSeq = mRdp.loadedTex[i].loadSeq;
            oldestIdx = i;
        }
    }
    const int pick = (emptyIdx >= 0) ? emptyIdx : oldestIdx;
    mRdp.loadedTex[pick].tmem = tmem;
    mRdp.loadedTex[pick].loadSeq = ++mRdp.texLoadCounter;
    return mRdp.loadedTex[pick];
}

const SoftFast3D::LoadedTexSlot* SoftFast3D::FindLoadedTexSlot(uint16_t tmem) const {
    const LoadedTexSlot* exact = nullptr;
    const LoadedTexSlot* latest = nullptr;
    for (int i = 0; i < kMaxLoadedTexSlots; i++) {
        const LoadedTexSlot& s = mRdp.loadedTex[i];
        if (!s.addr) continue;
        if (s.tmem == tmem) {
            if (!exact || s.loadSeq > exact->loadSeq) exact = &s;
        }
        if (!latest || s.loadSeq > latest->loadSeq) {
            latest = &s;
        }
    }
    return exact ? exact : latest;
}

void SoftFast3D::CmdLoadBlock(uint8_t tile, uint32_t uls, uint32_t ult, uint32_t lrs, uint32_t dxt) {
    (void)uls;
    (void)ult;
    (void)dxt;
    const TileDesc& td = mRdp.tiles[tile & 7];
    uint32_t origSizeBytes = 0;
    switch (mRdp.texToLoad.siz) {
        case IM_SIZ_4b:  origSizeBytes = (lrs + 1u) >> 1; break;
        case IM_SIZ_8b:  origSizeBytes = (lrs + 1u); break;
        case IM_SIZ_16b: origSizeBytes = (lrs + 1u) << 1; break;
        case IM_SIZ_32b: origSizeBytes = (lrs + 1u) << 2; break;
        default:         origSizeBytes = (lrs + 1u); break;
    }

    uint32_t actualLineBytes = origSizeBytes;
    if (mRdp.texToLoad.width > 1u) {
        uint32_t candidate = mRdp.texToLoad.width;
        switch (mRdp.texToLoad.siz) {
            case IM_SIZ_4b:  candidate = (mRdp.texToLoad.width + 1u) / 2u; break;
            case IM_SIZ_8b:  candidate = mRdp.texToLoad.width; break;
            case IM_SIZ_16b: candidate = mRdp.texToLoad.width * 2u; break;
            case IM_SIZ_32b: candidate = mRdp.texToLoad.width * 4u; break;
            default: break;
        }
        if (candidate > 0u && candidate < origSizeBytes && (origSizeBytes % candidate) == 0u) {
            actualLineBytes = candidate;
        }
    }

    LoadedTexSlot& slot = AcquireLoadTexSlot(td.tmem);
    slot.tmem = td.tmem;
    slot.isSubTile = false;
    slot.addr = (mRdp.texToLoad.addr && IsReadableSpan(mRdp.texToLoad.addr, origSizeBytes))
                    ? mRdp.texToLoad.addr
                    : nullptr;
    slot.origSizeBytes = origSizeBytes;
    slot.sizeBytes = origSizeBytes;
    slot.lineSizeBytes = actualLineBytes;
    slot.fullImageLineSizeBytes = actualLineBytes;

    if (slot.addr && origSizeBytes > 0) {
        const uint32_t tmemByteOff = (uint32_t)td.tmem * 8u;
        if (tmemByteOff < sizeof(mTmem)) {
            const uint32_t copyBytes = std::min<uint32_t>(origSizeBytes, (uint32_t)sizeof(mTmem) - tmemByteOff);
            std::memcpy(mTmem + tmemByteOff, slot.addr, copyBytes);
        }
    }
}

void SoftFast3D::CmdLoadTile(uint8_t tile, uint32_t uls, uint32_t ult, uint32_t lrs, uint32_t lrt) {
    TileDesc& td = mRdp.tiles[tile & 7];
    uint32_t wordShift = 0;
    switch (mRdp.texToLoad.siz) {
        case IM_SIZ_16b: wordShift = 1; break;
        case IM_SIZ_32b: wordShift = 2; break;
        default:         wordShift = 0; break;
    }

    const uint32_t offX = uls >> 2;
    const uint32_t offY = ult >> 2;
    const uint32_t tileW = ((lrs >= uls ? (lrs - uls) : 0u) >> 2) + 1u;
    const uint32_t tileH = ((lrt >= ult ? (lrt - ult) : 0u) >> 2) + 1u;
    const uint32_t fullW = std::max<uint32_t>(1u, mRdp.texToLoad.width);

    const uint32_t offXBytes = (mRdp.texToLoad.siz == IM_SIZ_4b) ? (offX >> 1) : (offX << wordShift);
    const uint32_t tileLineBytes = (mRdp.texToLoad.siz == IM_SIZ_4b) ? ((tileW + 1u) >> 1) : (tileW << wordShift);
    const uint32_t fullLineBytes = (mRdp.texToLoad.siz == IM_SIZ_4b) ? ((fullW + 1u) >> 1) : (fullW << wordShift);
    const bool columnsInBounds = (offX + tileW <= fullW) && (offXBytes + tileLineBytes <= fullLineBytes);
    const uint32_t origSizeBytes = tileLineBytes * tileH;
    const size_t startOffBytes = (size_t)fullLineBytes * offY + offXBytes;
    const size_t spanBytes = tileH > 0 ? ((size_t)(tileH - 1u) * fullLineBytes + tileLineBytes) : 0u;

    LoadedTexSlot& slot = AcquireLoadTexSlot(td.tmem);
    slot.tmem = td.tmem;
    slot.isSubTile = true;
    const uint8_t* candidateAddr =
        (columnsInBounds && mRdp.texToLoad.addr) ? (mRdp.texToLoad.addr + startOffBytes) : nullptr;
    slot.addr = (candidateAddr && spanBytes > 0 && IsReadableSpan(candidateAddr, spanBytes)) ? candidateAddr : nullptr;
    slot.origSizeBytes = origSizeBytes;
    slot.sizeBytes = origSizeBytes;
    slot.lineSizeBytes = tileLineBytes;
    slot.fullImageLineSizeBytes = fullLineBytes;

    td.uls = (uint16_t)uls;
    td.ult = (uint16_t)ult;
    td.lrs = (uint16_t)lrs;
    td.lrt = (uint16_t)lrt;
}

void SoftFast3D::UpdateCombinerState() {
    if (mComb.combineMode == mRdp.combineMode && mComb.otherModeH == mRdp.otherModeH &&
        mComb.otherModeL == mRdp.otherModeL) {
        return;
    }

    mComb.combineMode = mRdp.combineMode;
    mComb.otherModeH = mRdp.otherModeH;
    mComb.otherModeL = mRdp.otherModeL;

    const bool is2Cyc = (mRdp.otherModeH & (3u << MDSFT_CYCLETYPE)) == CYC_2CYCLE;
    mComb.is2Cyc = is2Cyc;

    bool useAlpha = ((mRdp.otherModeL & (3u << 20)) == (BL_CLR_MEM << 20) &&
                     (mRdp.otherModeL & (3u << 16)) == (BL_1MA << 16)) ||
                    ((mRdp.otherModeL & (3u << 22)) == (BL_CLR_MEM << 22) &&
                     (mRdp.otherModeL & (3u << 18)) == (BL_1MA << 18));
    const uint8_t blendSrc = (uint8_t)(mRdp.otherModeL >> 30);
    mComb.useBlendColor = (blendSrc == BL_CLR_BL);
    mComb.useFog = (blendSrc == BL_CLR_FOG) || mComb.useBlendColor;
    bool textureEdge = (mRdp.otherModeL & OM_CVG_X_ALPHA) == OM_CVG_X_ALPHA;
    const bool hwAlphaCompare = (mRdp.otherModeL & 3u) == AC_THRESHOLD;
    bool syntheticThreshold = false;
    const bool invisible =
        (!is2Cyc && (mRdp.otherModeL & (3u << 26)) == (BL_0 << 26) &&
         (mRdp.otherModeL & (3u << 22)) == (BL_CLR_MEM << 22)) ||
        ((mRdp.otherModeL & (3u << 24)) == (BL_0 << 24) &&
         (mRdp.otherModeL & (3u << 20)) == (BL_CLR_MEM << 20));

    if (textureEdge) {
        if (useAlpha) {
            syntheticThreshold = true;
            textureEdge = false;
        }
        useAlpha = true;
    }
    mComb.useAlpha = useAlpha;
    mComb.textureEdge = textureEdge;
    mComb.hwAlphaCompare = hwAlphaCompare;
    mComb.alphaThreshold = hwAlphaCompare || syntheticThreshold;
    mComb.invisible = invisible;
    mComb.usedTex[0] = false;
    mComb.usedTex[1] = false;

    uint8_t rawRgb[2][4] = {};
    uint8_t rawAlpha[2][4] = {};
    for (int cyc = 0; cyc < (is2Cyc ? 2 : 1); cyc++) {
        uint32_t rA = (uint32_t)((mRdp.combineMode >> (cyc * 28)) & 0xFu);
        uint32_t rB = (uint32_t)((mRdp.combineMode >> (cyc * 28 + 4)) & 0xFu);
        uint32_t rC = (uint32_t)((mRdp.combineMode >> (cyc * 28 + 8)) & 0x1Fu);
        uint32_t rD = (uint32_t)((mRdp.combineMode >> (cyc * 28 + 13)) & 0x7u);
        uint32_t aA = (uint32_t)((mRdp.combineMode >> (cyc * 28 + 16)) & 0x7u);
        uint32_t aB = (uint32_t)((mRdp.combineMode >> (cyc * 28 + 19)) & 0x7u);
        uint32_t aC = (uint32_t)((mRdp.combineMode >> (cyc * 28 + 22)) & 0x7u);
        uint32_t aD = (uint32_t)((mRdp.combineMode >> (cyc * 28 + 25)) & 0x7u);

        if (rA >= 8u) rA = 31u;
        if (rB >= 8u) rB = 31u;
        if (rC >= 16u) rC = 31u;
        if (rD == 7u) rD = 31u;

        if (rA == rB || rC == 31u) {
            rA = rB = rC = 31u;
        }
        if (aA == aB || aC == 7u) {
            aA = aB = aC = 7u;
        }

        rawRgb[cyc][0] = (uint8_t)rA;
        rawRgb[cyc][1] = (uint8_t)rB;
        rawRgb[cyc][2] = (uint8_t)rC;
        rawRgb[cyc][3] = (uint8_t)rD;
        rawAlpha[cyc][0] = (uint8_t)aA;
        rawAlpha[cyc][1] = (uint8_t)aB;
        rawAlpha[cyc][2] = (uint8_t)aC;
        rawAlpha[cyc][3] = (uint8_t)aD;
    }

    if (!is2Cyc) {
        for (int j = 0; j < 4; j++) {
            if (rawRgb[0][j] == 2u) rawRgb[0][j] = 1u;   /* TEXEL1 -> TEXEL0 */
            if (rawRgb[0][j] == 9u) rawRgb[0][j] = 8u;   /* TEXEL1_ALPHA -> TEXEL0_ALPHA */
            if (rawAlpha[0][j] == 2u) rawAlpha[0][j] = 1u;
        }
    }

    auto mapRgb = [&](int cyc, int slot, uint8_t mux) -> uint8_t {
        switch (mux) {
            case 0: return cyc == 1 ? SRC_COMBINED : SRC_ZERO;
            case 1: {
                const uint8_t s = (cyc == 0) ? SRC_TEX0 : SRC_TEX1;
                mComb.usedTex[cyc == 0 ? 0 : 1] = true;
                return s;
            }
            case 2: {
                const uint8_t s = (cyc == 0) ? SRC_TEX1 : SRC_TEX0;
                mComb.usedTex[cyc == 0 ? 1 : 0] = true;
                return s;
            }
            case 3: return SRC_PRIM;
            case 4: return SRC_SHADE;
            case 5: return SRC_ENV;
            case 6:
                if (slot == 1) return SRC_KEY_CENTER;
                if (slot == 2) return SRC_KEY_SCALE;
                return SRC_ONE;
            case 7:
                if (slot == 1) return SRC_K4;
                if (slot == 2) return cyc == 1 ? SRC_COMBINED_A : SRC_ZERO;
                if (slot == 3) return SRC_ZERO;
                return SRC_NOISE;
            case 8: {
                const uint8_t s = (cyc == 0) ? SRC_TEX0_A : SRC_TEX1_A;
                mComb.usedTex[cyc == 0 ? 0 : 1] = true;
                return s;
            }
            case 9: {
                const uint8_t s = (cyc == 0) ? SRC_TEX1_A : SRC_TEX0_A;
                mComb.usedTex[cyc == 0 ? 1 : 0] = true;
                return s;
            }
            case 10: return SRC_PRIM_A;
            case 11: return SRC_SHADE_A;
            case 12: return SRC_ENV_A;
            case 13: return SRC_LOD_FRAC;
            case 14: return SRC_PRIM_LOD_FRAC;
            case 15: return slot == 2 ? SRC_K5 : SRC_ZERO;
            default: return SRC_ZERO;
        }
    };

    auto mapAlpha = [&](int cyc, int slot, uint8_t mux) -> uint8_t {
        switch (mux) {
            case 0:
                if (slot == 2) return SRC_LOD_FRAC;
                return cyc == 1 ? SRC_COMBINED_A : SRC_ZERO;
            case 1: {
                const uint8_t s = (cyc == 0) ? SRC_TEX0_A : SRC_TEX1_A;
                mComb.usedTex[cyc == 0 ? 0 : 1] = true;
                return s;
            }
            case 2: {
                const uint8_t s = (cyc == 0) ? SRC_TEX1_A : SRC_TEX0_A;
                mComb.usedTex[cyc == 0 ? 1 : 0] = true;
                return s;
            }
            case 3: return SRC_PRIM_A;
            case 4: return SRC_SHADE_A;
            case 5: return SRC_ENV_A;
            case 6: return slot == 2 ? SRC_PRIM_LOD_FRAC : SRC_ONE;
            default: return SRC_ZERO;
        }
    };

    for (int cyc = 0; cyc < (is2Cyc ? 2 : 1); cyc++) {
        for (int j = 0; j < 4; j++) {
            mComb.rgb[cyc][j] = mapRgb(cyc, j, rawRgb[cyc][j]);
            mComb.alpha[cyc][j] = mapAlpha(cyc, j, rawAlpha[cyc][j]);
        }
    }
}

const SoftFast3D::DecodedTexture* SoftFast3D::PrepareTileTexture(int slot, uint32_t tile,
                                                                 uint32_t& outTexW, uint32_t& outTexH,
                                                                 uint32_t& outTileW, uint32_t& outTileH) {
    (void)slot;
    const TileDesc& td = mRdp.tiles[tile & 7];
    uint8_t fmt = td.fmt;
    const uint8_t siz = td.siz;
    const bool tlutEnabled = (mRdp.otherModeH & (3u << MDSFT_TEXTLUT)) != TT_NONE;
    const bool ia16Tlut = (mRdp.otherModeH & (3u << MDSFT_TEXTLUT)) == TT_IA16;

    if (fmt == IM_FMT_RGBA && (siz == IM_SIZ_4b || siz == IM_SIZ_8b)) {
        fmt = tlutEnabled ? IM_FMT_CI : IM_FMT_I;
    } else if (fmt == IM_FMT_CI && (siz == IM_SIZ_16b || siz == IM_SIZ_32b)) {
        fmt = IM_FMT_RGBA;
    }

    const LoadedTexSlot* ltPtr = FindLoadedTexSlot(td.tmem);
    if (!ltPtr || !ltPtr->addr) {
        outTexW = outTexH = outTileW = outTileH = 1;
        return nullptr;
    }
    const LoadedTexSlot& lt = *ltPtr;
    const uint8_t* addr = lt.addr;
    if (td.lineSizeBytes == 0 || lt.sizeBytes == 0) {
        outTexW = outTexH = outTileW = outTileH = 1;
        return nullptr;
    }

    const uint32_t tileLine = (siz == IM_SIZ_32b) ? ((uint32_t)td.lineSizeBytes * 2u) : (uint32_t)td.lineSizeBytes;
    uint32_t effLineBytes = GetEffectiveLineSize(lt.lineSizeBytes, lt.fullImageLineSizeBytes,
                                                 lt.sizeBytes, tileLine);
    if (effLineBytes == 0) {
        outTexW = outTexH = outTileW = outTileH = 1;
        return nullptr;
    }
    if (effLineBytes > lt.sizeBytes) {
        effLineBytes = lt.sizeBytes;
    }

    uint32_t width = effLineBytes;
    switch (siz) {
        case IM_SIZ_4b:  width = effLineBytes * 2u; break;
        case IM_SIZ_8b:  width = effLineBytes; break;
        case IM_SIZ_16b: width = effLineBytes / 2u; break;
        case IM_SIZ_32b: width = effLineBytes / 4u; break;
        default: break;
    }
    uint32_t height = lt.sizeBytes / effLineBytes;
    if (width == 0 || height == 0) {
        outTexW = outTexH = outTileW = outTileH = 1;
        return nullptr;
    }

    const int32_t rawTileW = ((int32_t)td.lrs - (int32_t)td.uls + 4) / 4;
    const int32_t rawTileH = ((int32_t)td.lrt - (int32_t)td.ult + 4) / 4;
    const uint32_t tileW = rawTileW > 0 ? (uint32_t)rawTileW : width;
    const uint32_t tileH = rawTileH > 0 ? (uint32_t)rawTileH : height;

    const uint32_t loadedPx = width * height;
    const uint32_t renderedPx = tileW * tileH;
    const bool pyramidLike = renderedPx > 0 && loadedPx > renderedPx && (loadedPx * 8u < renderedPx * 13u);
    const bool clampS = (td.cms & TX_CLAMP) != 0;
    const bool clampT = (td.cmt & TX_CLAMP) != 0;

    if (fmt == IM_FMT_RGBA || fmt == IM_FMT_CI) {
        if ((pyramidLike || clampS) && tileW > 0 && tileW < width) width = tileW;
        if ((pyramidLike || clampT) && tileH > 0 && tileH < height) height = tileH;
    }

    uint32_t rowUsedBytes = width;
    switch (siz) {
        case IM_SIZ_4b:  rowUsedBytes = (width + 1u) / 2u; break;
        case IM_SIZ_8b:  rowUsedBytes = width; break;
        case IM_SIZ_16b: rowUsedBytes = width * 2u; break;
        case IM_SIZ_32b: rowUsedBytes = width * 4u; break;
        default:         rowUsedBytes = width; break;
    }

    uint32_t fullLineBytes = lt.fullImageLineSizeBytes;
    if ((!lt.isSubTile && fullLineBytes == lt.sizeBytes) || fullLineBytes == 0 || fullLineBytes < rowUsedBytes) {
        fullLineBytes = rowUsedBytes;
    }
    if (siz == IM_SIZ_16b) {
        fullLineBytes = std::max<uint32_t>(width, fullLineBytes / 2u) * 2u;
    } else if (siz == IM_SIZ_32b) {
        fullLineBytes = std::max<uint32_t>(width, fullLineBytes / 4u) * 4u;
    }

    const size_t requiredSpanBytes = (size_t)(height - 1u) * fullLineBytes + rowUsedBytes;
    if (!IsReadableSpan(addr, requiredSpanBytes)) {
        outTexW = outTexH = outTileW = outTileH = 1;
        return nullptr;
    }

    outTexW = width;
    outTexH = height;
    outTileW = tileW;
    outTileH = tileH;

    uint64_t hash = 0x9E3779B97F4A7C15ULL;
    if (fullLineBytes == rowUsedBytes) {
        hash = HashBytes64(addr, (size_t)height * rowUsedBytes, hash);
    } else {
        for (uint32_t y = 0; y < height; y++) {
            hash = HashBytes64(addr + (size_t)y * fullLineBytes, rowUsedBytes, hash);
        }
    }
    if (fmt == IM_FMT_CI) {
        if (siz == IM_SIZ_4b) {
            const uint32_t palOff = (uint32_t)(td.palette & 0xFu) * 32u;
            hash = HashBytes64(mTlut + palOff, 32u, hash);
        } else {
            if (mRdp.tlutDirty) {
                mRdp.tlutHash = HashBytes64(mTlut, sizeof(mTlut), 0xC2B2AE3D27D4EB4FULL);
                mRdp.tlutDirty = false;
            }
            hash = (hash ^ mRdp.tlutHash) * 0x100000001B3ULL;
            hash ^= hash >> 29;
        }
        hash ^= (uint64_t)(ia16Tlut ? 1u : 0u) << 40;
    }

    const TexCacheKey key{
        addr, fmt, siz, (uint8_t)(fmt == IM_FMT_CI ? td.palette : 0u),
        (uint8_t)(ia16Tlut ? 1u : 0u), fullLineBytes, width, height
    };
    auto it = mTexCache.find(key);
    if (it != mTexCache.end() && it->second.contentHash == hash) {
        return &it->second;
    }

    DecodedTexture& dec = mTexCache[key];
    dec.width = width;
    dec.height = height;
    dec.contentHash = hash;
    dec.pixels.resize((size_t)width * height);

    uint32_t* dst = dec.pixels.data();
    switch (fmt) {
        case IM_FMT_RGBA: {
            if (siz == IM_SIZ_16b) {
                const uint32_t stridePx = std::max<uint32_t>(1u, fullLineBytes / 2u);
                for (uint32_t y = 0; y < height; y++) {
                    for (uint32_t x = 0; x < width; x++) {
                        const uint32_t idx = y * stridePx + x;
                        const uint16_t c16 = (uint16_t)((addr[2 * idx] << 8) | addr[2 * idx + 1]);
                        dst[y * width + x] = PackRGBA(
                            Scale5To8(c16 >> 11),
                            Scale5To8((c16 >> 6) & 0x1Fu),
                            Scale5To8((c16 >> 1) & 0x1Fu),
                            (c16 & 1u) ? 255u : 0u);
                    }
                }
            } else if (siz == IM_SIZ_32b) {
                const uint32_t stridePx = std::max<uint32_t>(1u, fullLineBytes / 4u);
                for (uint32_t y = 0; y < height; y++) {
                    for (uint32_t x = 0; x < width; x++) {
                        const uint32_t idx = y * stridePx + x;
                        dst[y * width + x] = PackRGBA(
                            addr[4 * idx + 0], addr[4 * idx + 1], addr[4 * idx + 2], addr[4 * idx + 3]);
                    }
                }
            }
            break;
        }
        case IM_FMT_CI: {
            if (siz == IM_SIZ_4b) {
                const uint8_t* pal = mTlut + (uint32_t)(td.palette & 0xFu) * 32u;
                uint32_t lut16[16];
                for (int p = 0; p < 16; p++) {
                    const uint16_t c16 = (uint16_t)((pal[p * 2] << 8) | pal[p * 2 + 1]);
                    lut16[p] = DecodeTlutEntry(c16, ia16Tlut);
                }
                const uint32_t stridePx = fullLineBytes * 2u;
                for (uint32_t y = 0; y < height; y++) {
                    for (uint32_t x = 0; x < width; x++) {
                        const uint32_t pIdx = y * stridePx + x;
                        const uint8_t byte = addr[pIdx >> 1];
                        const uint8_t ci = (byte >> (4u - (pIdx & 1u) * 4u)) & 0xFu;
                        dst[y * width + x] = lut16[ci];
                    }
                }
            } else if (siz == IM_SIZ_8b) {
                uint32_t lut256[256];
                for (int p = 0; p < 256; p++) {
                    const uint16_t c16 = (uint16_t)((mTlut[p * 2] << 8) | mTlut[p * 2 + 1]);
                    lut256[p] = DecodeTlutEntry(c16, ia16Tlut);
                }
                const uint32_t strideBytes = std::max<uint32_t>(width, fullLineBytes);
                for (uint32_t y = 0; y < height; y++) {
                    for (uint32_t x = 0; x < width; x++) {
                        const uint8_t ci = addr[y * strideBytes + x];
                        dst[y * width + x] = lut256[ci];
                    }
                }
            }
            break;
        }
        case IM_FMT_IA: {
            if (siz == IM_SIZ_4b) {
                const uint32_t stridePx = fullLineBytes * 2u;
                for (uint32_t y = 0; y < height; y++) {
                    for (uint32_t x = 0; x < width; x++) {
                        const uint32_t pIdx = y * stridePx + x;
                        const uint8_t nib = (addr[pIdx >> 1] >> (4u - (pIdx & 1u) * 4u)) & 0xFu;
                        const uint8_t iv = Scale3To8(nib >> 1);
                        const uint8_t av = (nib & 1u) ? 255u : 0u;
                        dst[y * width + x] = PackRGBA(iv, iv, iv, av);
                    }
                }
            } else if (siz == IM_SIZ_8b) {
                for (uint32_t y = 0; y < height; y++) {
                    for (uint32_t x = 0; x < width; x++) {
                        const uint8_t b = addr[y * fullLineBytes + x];
                        const uint8_t iv = Scale4To8(b >> 4);
                        const uint8_t av = Scale4To8(b & 0xFu);
                        dst[y * width + x] = PackRGBA(iv, iv, iv, av);
                    }
                }
            } else if (siz == IM_SIZ_16b) {
                const uint32_t stridePx = std::max<uint32_t>(1u, fullLineBytes / 2u);
                for (uint32_t y = 0; y < height; y++) {
                    for (uint32_t x = 0; x < width; x++) {
                        const uint32_t idx = y * stridePx + x;
                        const uint8_t iv = addr[2 * idx + 0];
                        const uint8_t av = addr[2 * idx + 1];
                        dst[y * width + x] = PackRGBA(iv, iv, iv, av);
                    }
                }
            }
            break;
        }
        case IM_FMT_I: {
            if (siz == IM_SIZ_4b) {
                const uint32_t stridePx = fullLineBytes * 2u;
                for (uint32_t y = 0; y < height; y++) {
                    for (uint32_t x = 0; x < width; x++) {
                        const uint32_t pIdx = y * stridePx + x;
                        const uint8_t iv = Scale4To8((addr[pIdx >> 1] >> (4u - (pIdx & 1u) * 4u)) & 0xFu);
                        dst[y * width + x] = PackRGBA(iv, iv, iv, iv);
                    }
                }
            } else if (siz == IM_SIZ_8b) {
                for (uint32_t y = 0; y < height; y++) {
                    for (uint32_t x = 0; x < width; x++) {
                        const uint8_t iv = addr[y * fullLineBytes + x];
                        dst[y * width + x] = PackRGBA(iv, iv, iv, iv);
                    }
                }
            }
            break;
        }
        default:
            std::fill(dec.pixels.begin(), dec.pixels.end(), 0xFFFFFFFFu);
            break;
    }

    return &dec;
}

void SoftFast3D::DrawRectTriangles(int32_t ulx, int32_t uly, int32_t lrx, int32_t lry) {
    const uint32_t savedOmh = mRdp.otherModeH;
    const uint32_t cycleType = mRdp.otherModeH & (3u << MDSFT_CYCLETYPE);
    if (cycleType == CYC_COPY) {
        mRdp.otherModeH = (mRdp.otherModeH & ~(3u << MDSFT_TEXTFILT)) | TF_POINT;
    }

    const float ulxf = (float)ulx / (4.0f * (kWidth * 0.5f)) - 1.0f;
    const float ulyf = -((float)uly / (4.0f * (kHeight * 0.5f))) + 1.0f;
    const float lrxf = (float)lrx / (4.0f * (kWidth * 0.5f)) - 1.0f;
    const float lryf = -((float)lry / (4.0f * (kHeight * 0.5f))) + 1.0f;

    LoadedVtx& ul = mRsp.verts[64];
    LoadedVtx& ll = mRsp.verts[65];
    LoadedVtx& lr = mRsp.verts[66];
    LoadedVtx& ur = mRsp.verts[67];

    ul.x = ulxf; ul.y = ulyf; ul.z = -1.0f; ul.w = 1.0f; ul.clipRej = 0;
    ll.x = ulxf; ll.y = lryf; ll.z = -1.0f; ll.w = 1.0f; ll.clipRej = 0;
    lr.x = lrxf; lr.y = lryf; lr.z = -1.0f; lr.w = 1.0f; lr.clipRej = 0;
    ur.x = lrxf; ur.y = ulyf; ur.z = -1.0f; ur.w = 1.0f; ur.clipRej = 0;

    const uint32_t savedGeo = mRsp.geometryMode;
    mRsp.geometryMode = 0;

    DrawTriangle(64, 65, 67, true);
    DrawTriangle(65, 66, 67, true);

    mRsp.geometryMode = savedGeo;
    if (cycleType == CYC_COPY) {
        mRdp.otherModeH = savedOmh;
    }
}

void SoftFast3D::CmdTexRect(int32_t ulx, int32_t uly, int32_t lrx, int32_t lry, uint8_t tile,
                            int16_t uls, int16_t ult, int16_t dsdx, int16_t dtdy, bool flip) {
    mStats.texRects++;
    const uint64_t savedCombine = mRdp.combineMode;
    const bool isCopy = (mRdp.otherModeH & (3u << MDSFT_CYCLETYPE)) == CYC_COPY;
    if (isCopy) {
        dsdx >>= 2;
        /* Copy mode turns off the color combiner and outputs TEXEL0 directly */
        const uint32_t rgb = (31u & 0xFu) | ((31u & 0xFu) << 4) | ((31u & 0x1Fu) << 8) | ((1u & 7u) << 13);
        const uint32_t alp = (7u & 7u) | ((7u & 7u) << 3) | ((7u & 7u) << 6) | ((1u & 7u) << 9);
        mRdp.combineMode = (uint64_t)rgb | ((uint64_t)alp << 16);
        lrx += 4;
        lry += 4;
    }

    if (flip) {
        dsdx = (int16_t)-dsdx;
        dtdy = (int16_t)-dtdy;
    }
    const int16_t width = !flip ? (int16_t)(lrx - ulx) : (int16_t)(lry - uly);
    const int16_t height = !flip ? (int16_t)(lry - uly) : (int16_t)(lrx - ulx);
    const int16_t lrs = (int16_t)((((int32_t)uls << 7) + (int32_t)dsdx * (int32_t)width) >> 7);
    const int16_t lrt = (int16_t)((((int32_t)ult << 7) + (int32_t)dtdy * (int32_t)height) >> 7);

    LoadedVtx& ul = mRsp.verts[64];
    LoadedVtx& ll = mRsp.verts[65];
    LoadedVtx& lr = mRsp.verts[66];
    LoadedVtx& ur = mRsp.verts[67];
    ul.u = uls; ul.v = ult;
    lr.u = lrs; lr.v = lrt;
    if (!flip) {
        ll.u = uls; ll.v = lrt;
        ur.u = lrs; ur.v = ult;
    } else {
        ll.u = lrs; ll.v = ult;
        ur.u = uls; ur.v = lrt;
    }
    ul.color = ll.color = lr.color = ur.color = { 255, 255, 255, 255 };

    const uint8_t savedTile = mRdp.firstTile;
    mRdp.firstTile = tile & 7u;
    DrawRectTriangles(ulx, uly, lrx, lry);
    mRdp.firstTile = savedTile;
    mRdp.combineMode = savedCombine;
}

void SoftFast3D::CmdFillRect(int32_t ulx, int32_t uly, int32_t lrx, int32_t lry) {
    mStats.fillRects++;
    const bool targetsDepth =
        (mRdp.colorImgAddr != nullptr && mRdp.colorImgAddr == mRdp.zImgAddr) ||
        (mRdp.zImgRaw != 0 && (mRdp.colorImgRaw & 0x0FFFFFFFu) == (mRdp.zImgRaw & 0x0FFFFFFFu));

    if (targetsDepth) {
        const uint32_t z14 = (mRdp.fillColorRaw & 0xFFFFu) >> 2;
        const uint16_t zU16 = (z14 >= 0x3FF0u)
                                  ? 0xFFFFu
                                  : (uint16_t)std::clamp<int>((int)std::lround(((float)z14 / 16383.0f) * 65535.0f),
                                                              0, 65535);
        const int x0 = std::max({ 0, ulx / 4, (int)std::ceil(mRdp.scissor[0]) });
        const int y0 = std::max({ 0, uly / 4, (int)std::ceil(mRdp.scissor[1]) });
        const int x1 = std::min({ kWidth, (lrx + 4) / 4, (int)std::floor(mRdp.scissor[2]) });
        const int y1 = std::min({ kHeight, (lry + 4) / 4, (int)std::floor(mRdp.scissor[3]) });
        if (x0 == 0 && y0 == 0 && x1 == kWidth && y1 == kHeight) {
#if XG2_SOFT_HAS_NEON
            const uint16x8_t d8 = vdupq_n_u16(zU16);
            for (int i = 0; i < kPixelCount; i += 32) {
                vst1q_u16(mDepthBuffer + i + 0, d8);
                vst1q_u16(mDepthBuffer + i + 8, d8);
                vst1q_u16(mDepthBuffer + i + 16, d8);
                vst1q_u16(mDepthBuffer + i + 24, d8);
            }
#else
            std::fill(std::begin(mDepthBuffer), std::end(mDepthBuffer), zU16);
#endif
            return;
        }

        for (int y = y0; y < y1; y++) {
            uint16_t* row = mDepthBuffer + y * kWidth;
            for (int x = x0; x < x1; x++) {
                row[x] = zU16;
            }
        }
        return;
    }

    const uint32_t mode = mRdp.otherModeH & (3u << MDSFT_CYCLETYPE);
    if (mode == CYC_FILL) {
        const int x0 = std::max({ 0, ulx / 4, (int)std::ceil(mRdp.scissor[0]) });
        const int y0 = std::max({ 0, uly / 4, (int)std::ceil(mRdp.scissor[1]) });
        const int x1 = std::min({ kWidth, (lrx + 4) / 4, (int)std::floor(mRdp.scissor[2]) });
        const int y1 = std::min({ kHeight, (lry + 4) / 4, (int)std::floor(mRdp.scissor[3]) });
        const uint32_t packed = PackRGBA(mRdp.fillColor.r, mRdp.fillColor.g, mRdp.fillColor.b, 255u);
        for (int y = y0; y < y1; y++) {
            uint32_t* row = mColorBuffer + y * kWidth;
            int x = x0;
#if XG2_SOFT_HAS_NEON
            const uint32x4_t p4 = vdupq_n_u32(packed);
            for (; x + 4 <= x1; x += 4) {
                vst1q_u32(row + x, p4);
            }
#endif
            for (; x < x1; x++) {
                row[x] = packed;
            }
        }
        return;
    }

    if (mode == CYC_COPY) {
        lrx += 4;
        lry += 4;
    }
    for (int i = 64; i < 68; i++) {
        mRsp.verts[i].color = mRdp.fillColor;
    }
    DrawRectTriangles(ulx, uly, lrx, lry);
}

void SoftFast3D::DrawTriangle(uint8_t i0, uint8_t i1, uint8_t i2, bool isRect) {
    if (i0 >= 68 || i1 >= 68 || i2 >= 68) return;
    mStats.trianglesSubmitted++;

    const LoadedVtx* v1 = &mRsp.verts[i0];
    const LoadedVtx* v2 = &mRsp.verts[i1];
    const LoadedVtx* v3 = &mRsp.verts[i2];

    if (v1->clipRej & v2->clipRej & v3->clipRej) {
        return;
    }

    if (!isRect && (mRsp.geometryMode & GEO_CULL_BOTH) != 0) {
        const float dx1 = v1->x / v1->w - v2->x / v2->w;
        const float dy1 = v1->y / v1->w - v2->y / v2->w;
        const float dx2 = v3->x / v3->w - v2->x / v2->w;
        const float dy2 = v3->y / v3->w - v2->y / v2->w;
        float cross = dx1 * dy2 - dy1 * dx2;
        if ((v1->w < 0.0f) ^ (v2->w < 0.0f) ^ (v3->w < 0.0f)) {
            cross = -cross;
        }
        const uint32_t cullType = mRsp.geometryMode & GEO_CULL_BOTH;
        if (cullType == GEO_CULL_FRONT) {
            if (cross <= 0.0f) return;
        } else if (cullType == GEO_CULL_BACK) {
            if (cross >= 0.0f) return;
        } else {
            return;
        }
    }

    UpdateCombinerState();

    const bool zbufEnabled = (mRsp.geometryMode & GEO_ZBUFFER) != 0;
    const bool primDepthEnabled = (mRdp.otherModeL & ZS_PRIM) != 0;
    const bool depthTest = (zbufEnabled || primDepthEnabled) && ((mRdp.otherModeL & OM_Z_CMP) != 0);
    const bool depthMask = (mRdp.otherModeL & OM_Z_UPD) != 0;
    const bool zmodeDecal = (mRdp.otherModeL & OM_ZMODE_MASK) == OM_ZMODE_DEC;
    const bool decalPrim = zmodeDecal && primDepthEnabled;
    const float primZ = (float)mRdp.primDepth / kPrimDepthMax;

    /* Evict texture cache ONLY before binding either sampler so slot 0's pixel buffer stays pinned through slot 1 + rasterization. */
    if (mTexCache.size() >= 2048) {
        mTexCache.clear();
    }

    BoundSampler samplers[2] = {};
    uint32_t texW[2] = { 1, 1 }, texH[2] = { 1, 1 }, tileW[2] = { 1, 1 }, tileH[2] = { 1, 1 };
    uint32_t effTile[2] = { mRdp.firstTile, (uint32_t)((mRdp.firstTile + 1u) & 7u) };
    if (mRdp.firstTile >= 2u) {
        effTile[1] = mRdp.firstTile;
    }
    const bool linearFilter = (mRdp.otherModeH & (3u << MDSFT_TEXTFILT)) != TF_POINT;

    for (int t = 0; t < 2; t++) {
        if (!mComb.usedTex[t]) continue;
        const uint32_t tile = effTile[t];
        const DecodedTexture* dec = PrepareTileTexture(t, tile, texW[t], texH[t], tileW[t], tileH[t]);
        if (!dec || dec->pixels.empty()) continue;

        const TileDesc& td = mRdp.tiles[tile & 7];
        uint8_t cms = td.cms;
        uint8_t cmt = td.cmt;
        const uint32_t texW1 = texW[t] << (cms & TX_MIRROR);
        const uint32_t texH1 = texH[t] << (cmt & TX_MIRROR);

        BoundSampler& bs = samplers[t];
        bs.pixels = dec->pixels.data();
        bs.width = (int32_t)dec->width;
        bs.height = (int32_t)dec->height;
        bs.maskPeriodS = (td.masks > 0u && td.masks <= 10u) ? (1 << td.masks) : 0;
        bs.maskPeriodT = (td.maskt > 0u && td.maskt <= 10u) ? (1 << td.maskt) : 0;
        bs.linear = linearFilter;

        if ((cms & TX_CLAMP) && ((cms & TX_MIRROR) || texW1 != tileW[t])) {
            bs.clampShaderS = true;
            bs.clampMaxS = ((float)tileW[t] - 0.5f) / (float)texW[t];
            cms &= ~TX_CLAMP;
        }
        if ((cmt & TX_CLAMP) && ((cmt & TX_MIRROR) || texH1 != tileH[t])) {
            bs.clampShaderT = true;
            bs.clampMaxT = ((float)tileH[t] - 0.5f) / (float)texH[t];
            cmt &= ~TX_CLAMP;
        }
        bs.wrapS = (cms & TX_CLAMP) ? 2 : ((cms & TX_MIRROR) ? 1 : 0);
        bs.wrapT = (cmt & TX_CLAMP) ? 2 : ((cmt & TX_MIRROR) ? 1 : 0);
    }

    const LoadedVtx* va[3] = { v1, v2, v3 };
    ClipVertex poly[2][10];

    for (int i = 0; i < 3; i++) {
        ClipVertex& cv = poly[0][i];
        cv.x = va[i]->x;
        cv.y = va[i]->y;
        cv.z = va[i]->z;
        cv.w = va[i]->w;

        const RGBA8& col = va[i]->color;
        cv.r = (float)col.r * (1.0f / 255.0f);
        cv.g = (float)col.g * (1.0f / 255.0f);
        cv.b = (float)col.b * (1.0f / 255.0f);
        cv.a = (float)col.a * (1.0f / 255.0f);

        float st[2][2] = {};
        for (int t = 0; t < 2; t++) {
            if (!mComb.usedTex[t]) continue;
            float u = (float)va[i]->u * (1.0f / 32.0f);
            float v = (float)va[i]->v * (1.0f / 32.0f);
            const TileDesc& td = mRdp.tiles[effTile[t] & 7];
            if (td.shifts != 0) {
                u = (td.shifts <= 10) ? (u / (float)(1 << td.shifts)) : (u * (float)(1 << (16 - td.shifts)));
            }
            if (td.shiftt != 0) {
                v = (td.shiftt <= 10) ? (v / (float)(1 << td.shiftt)) : (v * (float)(1 << (16 - td.shiftt)));
            }
            u -= (float)td.uls * 0.25f;
            v -= (float)td.ult * 0.25f;
            if (linearFilter && !isRect) {
                u += 0.5f;
                v += 0.5f;
            }
            st[t][0] = u / (float)texW[t];
            st[t][1] = v / (float)texH[t];
        }
        cv.s0 = st[0][0];
        cv.t0 = st[0][1];
        cv.s1 = st[1][0];
        cv.t1 = st[1][1];
    }

    /* 5-plane Sutherland-Hodgman frustum clipping (near w >= 1e-4, left/right/top/bottom; Z is clamped per pixel) */
    int n = 3;
    constexpr float kNearW = 1e-4f;
    for (int pl = 0; pl < 5; pl++) {
        auto planeDist = [pl](const ClipVertex& p) -> float {
            switch (pl) {
                case 0: return p.w - kNearW;
                case 1: return p.w - p.x;
                case 2: return p.w + p.x;
                case 3: return p.w - p.y;
                default: return p.w + p.y;
            }
        };
        const ClipVertex* in = poly[pl & 1];
        ClipVertex* out = poly[(pl + 1) & 1];
        int m = 0;
        for (int i = 0; i < n; i++) {
            const ClipVertex& p = in[i];
            const ClipVertex& q = in[(i + 1) % n];
            const float dp = planeDist(p);
            const float dq = planeDist(q);
            if (dp >= 0.0f) {
                out[m++] = p;
            }
            if ((dp >= 0.0f) != (dq >= 0.0f)) {
                const float t = dp / (dp - dq);
                ClipVertex& inter = out[m++];
                inter.x = p.x + (q.x - p.x) * t;
                inter.y = p.y + (q.y - p.y) * t;
                inter.z = p.z + (q.z - p.z) * t;
                inter.w = p.w + (q.w - p.w) * t;
                inter.s0 = p.s0 + (q.s0 - p.s0) * t;
                inter.t0 = p.t0 + (q.t0 - p.t0) * t;
                inter.s1 = p.s1 + (q.s1 - p.s1) * t;
                inter.t1 = p.t1 + (q.t1 - p.t1) * t;
                inter.r = p.r + (q.r - p.r) * t;
                inter.g = p.g + (q.g - p.g) * t;
                inter.b = p.b + (q.b - p.b) * t;
                inter.a = p.a + (q.a - p.a) * t;
            }
        }
        n = m;
        if (n < 3) return;
    }

    const ClipVertex* clipped = poly[1];
    const float vpTx = isRect ? 160.0f : mRsp.vpTx;
    const float vpTy = isRect ? 120.0f : mRsp.vpTy;
    const float vpSx = isRect ? 160.0f : mRsp.vpSx;
    const float vpSy = isRect ? 120.0f : mRsp.vpSy;

    const float clipX0 = std::max({ 0.0f, vpTx - std::fabs(vpSx), mRdp.scissor[0] });
    const float clipY0 = std::max({ 0.0f, vpTy - std::fabs(vpSy), mRdp.scissor[1] });
    const float clipX1 = std::min({ (float)kWidth, vpTx + std::fabs(vpSx), mRdp.scissor[2] });
    const float clipY1 = std::min({ (float)kHeight, vpTy + std::fabs(vpSy), mRdp.scissor[3] });
    if (clipX0 >= clipX1 || clipY0 >= clipY1) return;

    for (int i = 1; i + 1 < n; i++) {
        RasterizeClippedTri(clipped[0], clipped[i], clipped[i + 1],
                            vpTx, vpTy, vpSx, vpSy,
                            clipX0, clipY0, clipX1, clipY1,
                            depthTest, depthMask, zmodeDecal, decalPrim,
                            primDepthEnabled, primZ, samplers);
    }
}

void SoftFast3D::RasterizeClippedTri(const ClipVertex& c0, const ClipVertex& c1, const ClipVertex& c2,
                                     float vpTx, float vpTy, float vpSx, float vpSy,
                                     float clipX0, float clipY0, float clipX1, float clipY1,
                                     bool depthTest, bool depthMask, bool zmodeDecal, bool decalPrim,
                                     bool primDepthEnabled, float primZ,
                                     const BoundSampler samplers[2]) {
    ClipVertex cv[3] = { c0, c1, c2 };
    float sx[3], sy[3], sz[3], iw[3];
    /* Guard-band clamp in screen pixels [-1024, +1023] -> subpixels [-16384, +16368].
     * Max |X_b - X_a| <= 32752 and max |subPx - Y_a| <= 20232, so max |w_i| <= 2 * 32752 * 20232 = 1.325e9 < INT32_MAX,
     * guaranteeing 32-bit NEON edge evaluation and stepping never overflow for any on-screen sample. */
    for (int i = 0; i < 3; i++) {
        iw[i] = 1.0f / cv[i].w;
        sx[i] = std::clamp(vpTx + (cv[i].x * iw[i]) * vpSx, -1024.0f, 1023.0f);
        sy[i] = std::clamp(vpTy - (cv[i].y * iw[i]) * vpSy, -1024.0f, 1023.0f);
        sz[i] = primDepthEnabled ? primZ : ((cv[i].z * iw[i]) * 0.5f + 0.5f);
    }

    int32_t X[3] = {
        (int32_t)std::lround(sx[0] * 16.0f),
        (int32_t)std::lround(sx[1] * 16.0f),
        (int32_t)std::lround(sx[2] * 16.0f)
    };
    int32_t Y[3] = {
        (int32_t)std::lround(sy[0] * 16.0f),
        (int32_t)std::lround(sy[1] * 16.0f),
        (int32_t)std::lround(sy[2] * 16.0f)
    };

    int64_t area2 = (int64_t)(X[1] - X[0]) * (int64_t)(Y[2] - Y[0]) -
                    (int64_t)(Y[1] - Y[0]) * (int64_t)(X[2] - X[0]);
    if (area2 == 0) return;
    if (area2 < 0) {
        std::swap(cv[1], cv[2]);
        std::swap(sx[1], sx[2]);
        std::swap(sy[1], sy[2]);
        std::swap(sz[1], sz[2]);
        std::swap(iw[1], iw[2]);
        std::swap(X[1], X[2]);
        std::swap(Y[1], Y[2]);
        area2 = -area2;
    }

    const int minPxX = std::max((int)std::floor(clipX0), (std::min({ X[0], X[1], X[2] }) - 8) >> 4);
    const int maxPxX = std::min((int)std::ceil(clipX1) - 1, (std::max({ X[0], X[1], X[2] }) + 8) >> 4);
    const int minPxY = std::max((int)std::floor(clipY0), (std::min({ Y[0], Y[1], Y[2] }) - 8) >> 4);
    const int maxPxY = std::min((int)std::ceil(clipY1) - 1, (std::max({ Y[0], Y[1], Y[2] }) + 8) >> 4);
    if (minPxX > maxPxX || minPxY > maxPxY) return;

    const int clipSubX0 = (int)std::lround(clipX0 * 16.0f);
    const int clipSubY0 = (int)std::lround(clipY0 * 16.0f);
    const int clipSubX1 = (int)std::lround(clipX1 * 16.0f);
    const int clipSubY1 = (int)std::lround(clipY1 * 16.0f);

    mStats.trianglesDrawn++;

    /* Edge step deltas per whole pixel (+16 subpixels) */
    const int32_t dX0 = (Y[1] - Y[2]) * 16;
    const int32_t dX1 = (Y[2] - Y[0]) * 16;
    const int32_t dX2 = (Y[0] - Y[1]) * 16;

    const int32_t dY0 = (X[2] - X[1]) * 16;
    const int32_t dY1 = (X[0] - X[2]) * 16;
    const int32_t dY2 = (X[1] - X[0]) * 16;

    /* Top-left fill rule minimum threshold (0 if top/left edge, else 1) */
    const auto minEdgeVal = [](int32_t xa, int32_t ya, int32_t xb, int32_t yb) -> int32_t {
        const int32_t dx = xb - xa;
        const int32_t dy = yb - ya;
        const bool isTopLeft = (dy < 0) || (dy == 0 && dx > 0);
        return isTopLeft ? 0 : 1;
    };
    const int32_t minW0 = minEdgeVal(X[1], Y[1], X[2], Y[2]);
    const int32_t minW1 = minEdgeVal(X[2], Y[2], X[0], Y[0]);
    const int32_t minW2 = minEdgeVal(X[0], Y[0], X[1], Y[1]);

    const float invArea = 1.0f / (float)area2;

    /* Estimate Z slope per pixel in uint16 depth units for accurate ZMODE_DEC coplanar tolerance */
    int32_t decalNearTol = 96;
    int32_t decalFarTol = 512;
    if (zmodeDecal && !decalPrim) {
        const float dzDx = ((float)dX0 * sz[0] + (float)dX1 * sz[1] + (float)dX2 * sz[2]) * invArea * 65535.0f;
        const float dzDy = ((float)dY0 * sz[0] + (float)dY1 * sz[1] + (float)dY2 * sz[2]) * invArea * 65535.0f;
        const int32_t slope = (int32_t)std::ceil(2.0f * (std::fabs(dzDx) + std::fabs(dzDy)));
        decalNearTol = std::clamp<int32_t>(slope + 64, 96, 4096);
        decalFarTol = std::clamp<int32_t>(slope + 384, 512, 8192);
    }

    /* Pre-multiply perspective attributes by 1/w at the 3 corners */
    const float s0w[3] = { cv[0].s0 * iw[0], cv[1].s0 * iw[1], cv[2].s0 * iw[2] };
    const float t0w[3] = { cv[0].t0 * iw[0], cv[1].t0 * iw[1], cv[2].t0 * iw[2] };
    const float s1w[3] = { cv[0].s1 * iw[0], cv[1].s1 * iw[1], cv[2].s1 * iw[2] };
    const float t1w[3] = { cv[0].t1 * iw[0], cv[1].t1 * iw[1], cv[2].t1 * iw[2] };
    const float rw[3]  = { cv[0].r * iw[0],  cv[1].r * iw[1],  cv[2].r * iw[2] };
    const float gw[3]  = { cv[0].g * iw[0],  cv[1].g * iw[1],  cv[2].g * iw[2] };
    const float bw[3]  = { cv[0].b * iw[0],  cv[1].b * iw[1],  cv[2].b * iw[2] };
    const float aw[3]  = { cv[0].a * iw[0],  cv[1].a * iw[1],  cv[2].a * iw[2] };

    const float primR = mRdp.primColor.r * (1.0f / 255.0f);
    const float primG = mRdp.primColor.g * (1.0f / 255.0f);
    const float primB = mRdp.primColor.b * (1.0f / 255.0f);
    const float primA = mRdp.primColor.a * (1.0f / 255.0f);
    const float envR  = mRdp.envColor.r * (1.0f / 255.0f);
    const float envG  = mRdp.envColor.g * (1.0f / 255.0f);
    const float envB  = mRdp.envColor.b * (1.0f / 255.0f);
    const float envA  = mRdp.envColor.a * (1.0f / 255.0f);
    const float fogR  = (mComb.useBlendColor ? mRdp.blendColor.r : mRdp.fogColor.r) * (1.0f / 255.0f);
    const float fogG  = (mComb.useBlendColor ? mRdp.blendColor.g : mRdp.fogColor.g) * (1.0f / 255.0f);
    const float fogB  = (mComb.useBlendColor ? mRdp.blendColor.b : mRdp.fogColor.b) * (1.0f / 255.0f);
    const float fogConstA = mRdp.fogColor.a * (1.0f / 255.0f);
    const float primLod = mRdp.primLodFrac * (1.0f / 255.0f);
    const float lodFrac = (mRdp.otherModeH & TL_LOD)
                              ? std::clamp((cv[0].w - 3000.0f) / 3000.0f, 0.0f, 1.0f)
                              : 1.0f;
    const float keyCenterR = mRdp.keyCenter.r * (1.0f / 255.0f);
    const float keyCenterG = mRdp.keyCenter.g * (1.0f / 255.0f);
    const float keyCenterB = mRdp.keyCenter.b * (1.0f / 255.0f);
    const float keyScaleR  = mRdp.keyScale.r * (1.0f / 255.0f);
    const float keyScaleG  = mRdp.keyScale.g * (1.0f / 255.0f);
    const float keyScaleB  = mRdp.keyScale.b * (1.0f / 255.0f);
    const float k4Val = (float)mRdp.convertK[4] * (1.0f / 255.0f);
    const float k5Val = (float)mRdp.convertK[5] * (1.0f / 255.0f);

    const float alphaCutoff = (mComb.hwAlphaCompare && mRdp.blendColorProgrammed)
                                  ? ((float)mRdp.blendColor.a * (1.0f / 255.0f))
                                  : (8.0f / 256.0f);
    const bool earlyZAllowed = !mComb.textureEdge && !mComb.alphaThreshold;
    const bool writeDepth = depthMask && !zmodeDecal;
    const bool shadeAlphaIsOne = mComb.useFog && !mComb.useBlendColor;

    auto sampleTexel = [](const BoundSampler& bs, float s, float t, float& outR, float& outG, float& outB, float& outA) {
        if (!bs.pixels) {
            outR = outG = outB = outA = 1.0f;
            return;
        }
        const int32_t w = bs.width;
        const int32_t h = bs.height;
        if (bs.clampShaderS) {
            const float lo = 0.5f / (float)w;
            s = s < lo ? lo : (s > bs.clampMaxS ? bs.clampMaxS : s);
        }
        if (bs.clampShaderT) {
            const float lo = 0.5f / (float)h;
            t = t < lo ? lo : (t > bs.clampMaxT ? bs.clampMaxT : t);
        }
        if (!bs.linear) {
            const int32_t ix = WrapCoord((int32_t)std::floor(s * (float)w), w, bs.wrapS, bs.maskPeriodS);
            const int32_t iy = WrapCoord((int32_t)std::floor(t * (float)h), h, bs.wrapT, bs.maskPeriodT);
            const uint32_t p = bs.pixels[iy * w + ix];
            outR = (float)(p & 0xFFu) * (1.0f / 255.0f);
            outG = (float)((p >> 8) & 0xFFu) * (1.0f / 255.0f);
            outB = (float)((p >> 16) & 0xFFu) * (1.0f / 255.0f);
            outA = (float)(p >> 24) * (1.0f / 255.0f);
            return;
        }
        /* N64 3-point Bilerp filtering */
        const float fx = s * (float)w - 0.5f;
        const float fy = t * (float)h - 0.5f;
        const float x0f = std::floor(fx);
        const float y0f = std::floor(fy);
        const float ox = fx - x0f;
        const float oy = fy - y0f;
        const int32_t ix0 = (int32_t)x0f;
        const int32_t iy0 = (int32_t)y0f;

        const bool upperTri = (ox + oy) >= 1.0f;
        const int32_t bx = upperTri ? (ix0 + 1) : ix0;
        const int32_t by = upperTri ? (iy0 + 1) : iy0;
        const int32_t sx1 = upperTri ? ix0 : (ix0 + 1);
        const int32_t sy2 = upperTri ? iy0 : (iy0 + 1);
        const float wx = upperTri ? (1.0f - ox) : ox;
        const float wy = upperTri ? (1.0f - oy) : oy;

        const uint32_t p0 = bs.pixels[WrapCoord(by, h, bs.wrapT, bs.maskPeriodT) * w + WrapCoord(bx, w, bs.wrapS, bs.maskPeriodS)];
        const uint32_t p1 = bs.pixels[WrapCoord(by, h, bs.wrapT, bs.maskPeriodT) * w + WrapCoord(sx1, w, bs.wrapS, bs.maskPeriodS)];
        const uint32_t p2 = bs.pixels[WrapCoord(sy2, h, bs.wrapT, bs.maskPeriodT) * w + WrapCoord(bx, w, bs.wrapS, bs.maskPeriodS)];

        const float r0 = (float)(p0 & 0xFFu), r1 = (float)(p1 & 0xFFu), r2 = (float)(p2 & 0xFFu);
        const float g0 = (float)((p0 >> 8) & 0xFFu), g1 = (float)((p1 >> 8) & 0xFFu), g2 = (float)((p2 >> 8) & 0xFFu);
        const float b0 = (float)((p0 >> 16) & 0xFFu), b1 = (float)((p1 >> 16) & 0xFFu), b2 = (float)((p2 >> 16) & 0xFFu);
        const float a0 = (float)(p0 >> 24), a1 = (float)(p1 >> 24), a2 = (float)(p2 >> 24);

        outR = (r0 + wx * (r1 - r0) + wy * (r2 - r0)) * (1.0f / 255.0f);
        outG = (g0 + wx * (g1 - g0) + wy * (g2 - g0)) * (1.0f / 255.0f);
        outB = (b0 + wx * (b1 - b0) + wy * (b2 - b0)) * (1.0f / 255.0f);
        outA = (a0 + wx * (a1 - a0) + wy * (a2 - a0)) * (1.0f / 255.0f);
    };

    const int32_t startPxX = (minPxX << 4) + 8;
    const int32_t startPxY = (minPxY << 4) + 8;

    int32_t rowW0 = (int32_t)((int64_t)(X[2] - X[1]) * (startPxY - Y[1]) - (int64_t)(Y[2] - Y[1]) * (startPxX - X[1]));
    int32_t rowW1 = (int32_t)((int64_t)(X[0] - X[2]) * (startPxY - Y[2]) - (int64_t)(Y[0] - Y[2]) * (startPxX - X[2]));
    int32_t rowW2 = (int32_t)((int64_t)(X[1] - X[0]) * (startPxY - Y[0]) - (int64_t)(Y[1] - Y[0]) * (startPxX - X[0]));

#if XG2_SOFT_HAS_NEON
    const int32x4_t stepOff = { 0, 1, 2, 3 };
    const int32x4_t vStepX0 = vmulq_n_s32(stepOff, dX0);
    const int32x4_t vStepX1 = vmulq_n_s32(stepOff, dX1);
    const int32x4_t vStepX2 = vmulq_n_s32(stepOff, dX2);
    const int32x4_t vDX0_4  = vdupq_n_s32(dX0 * 4);
    const int32x4_t vDX1_4  = vdupq_n_s32(dX1 * 4);
    const int32x4_t vDX2_4  = vdupq_n_s32(dX2 * 4);
    const int32x4_t vMinW0  = vdupq_n_s32(minW0);
    const int32x4_t vMinW1  = vdupq_n_s32(minW1);
    const int32x4_t vMinW2  = vdupq_n_s32(minW2);
    const int32x4_t vMaxPxX = vdupq_n_s32(maxPxX);
    const int32x4_t vClipX0 = vdupq_n_s32(clipSubX0);
    const int32x4_t vClipX1 = vdupq_n_s32(clipSubX1);
    const int32x4_t vNearTol = vdupq_n_s32(decalNearTol);
    const int32x4_t vFarTol  = vdupq_n_s32(decalFarTol);
    const float32x4_t vZero = vdupq_n_f32(0.0f);
    const float32x4_t vOne  = vdupq_n_f32(1.0f);
    const float32x4_t v255  = vdupq_n_f32(255.0f);
    const float32x4_t v65535 = vdupq_n_f32(65535.0f);

    auto wrapVec = [](float32x4_t x, float lo, float span, float invSpan) -> float32x4_t {
        const float32x4_t v = vsubq_f32(x, vdupq_n_f32(lo));
        const float32x4_t q = vrndmq_f32(vmulq_n_f32(v, invSpan));
        return vaddq_f32(vfmsq_f32(v, q, vdupq_n_f32(span)), vdupq_n_f32(lo));
    };

    for (int py = minPxY; py <= maxPxY; py++) {
        const int32_t subY = (py << 4) + 8;
        if (subY >= clipSubY0 && subY < clipSubY1) {
            int32x4_t w0v = vaddq_s32(vdupq_n_s32(rowW0), vStepX0);
            int32x4_t w1v = vaddq_s32(vdupq_n_s32(rowW1), vStepX1);
            int32x4_t w2v = vaddq_s32(vdupq_n_s32(rowW2), vStepX2);

            uint32_t* colorRow = mColorBuffer + py * kWidth;
            uint16_t* depthRow = mDepthBuffer + py * kWidth;

            for (int px = minPxX; px <= maxPxX; px += 4,
                     w0v = vaddq_s32(w0v, vDX0_4),
                     w1v = vaddq_s32(w1v, vDX1_4),
                     w2v = vaddq_s32(w2v, vDX2_4)) {
                const int32x4_t pxv = vaddq_s32(vdupq_n_s32(px), stepOff);
                const int32x4_t subXv = vaddq_s32(vshlq_n_s32(pxv, 4), vdupq_n_s32(8));

                uint32x4_t mask = vandq_u32(vcleq_s32(pxv, vMaxPxX),
                                            vandq_u32(vcgeq_s32(subXv, vClipX0), vcltq_s32(subXv, vClipX1)));
                mask = vandq_u32(mask, vcgeq_s32(w0v, vMinW0));
                mask = vandq_u32(mask, vcgeq_s32(w1v, vMinW1));
                mask = vandq_u32(mask, vcgeq_s32(w2v, vMinW2));
                if (vmaxvq_u32(mask) == 0) continue;

                const float32x4_t b0 = vmulq_n_f32(vcvtq_f32_s32(w0v), invArea);
                const float32x4_t b1 = vmulq_n_f32(vcvtq_f32_s32(w1v), invArea);
                const float32x4_t b2 = vsubq_f32(vOne, vaddq_f32(b0, b1));

                float32x4_t zf = primDepthEnabled
                                     ? vdupq_n_f32(primZ)
                                     : vfmaq_f32(vfmaq_f32(vmulq_n_f32(b0, sz[0]), b1, vdupq_n_f32(sz[1])),
                                                 b2, vdupq_n_f32(sz[2]));
                zf = vminq_f32(vOne, vmaxq_f32(vZero, zf));
                const int32x4_t zi = vcvtnq_s32_f32(vmulq_f32(zf, v65535));

                uint16_t zbArr[4] = { 0xFFFFu, 0xFFFFu, 0xFFFFu, 0xFFFFu };
                const int validLanes = std::min(4, kWidth - px);
                for (int l = 0; l < validLanes; l++) zbArr[l] = depthRow[px + l];
                const int32x4_t zbi = vreinterpretq_s32_u32(vmovl_u16(vld1_u16(zbArr)));

                if (depthTest) {
                    uint32x4_t zpass;
                    if (decalPrim) {
                        zpass = vceqq_s32(zi, zbi);
                    } else if (zmodeDecal) {
                        zpass = vandq_u32(vcleq_s32(zi, vaddq_s32(zbi, vNearTol)),
                                          vcgeq_s32(zi, vsubq_s32(zbi, vFarTol)));
                    } else {
                        zpass = vcltq_s32(zi, zbi);
                    }
                    mask = vandq_u32(mask, zpass);
                    if (earlyZAllowed && vmaxvq_u32(mask) == 0) continue;
                }
                if (vmaxvq_u32(mask) == 0) continue;

                /* Depth-only fast path for invisible mask draws when no alpha cutout is active */
                if (mComb.invisible && earlyZAllowed) {
                    if (writeDepth) {
                        uint32_t mArr[4];
                        int32_t zOut[4];
                        vst1q_u32(mArr, mask);
                        vst1q_s32(zOut, zi);
                        for (int l = 0; l < validLanes; l++) {
                            if (mArr[l]) depthRow[px + l] = (uint16_t)zOut[l];
                        }
                    }
                    continue;
                }

                /* Perspective 1/w & fast Newton-Raphson reciprocal w */
                const float32x4_t iwv = vfmaq_f32(vfmaq_f32(vmulq_n_f32(b0, iw[0]), b1, vdupq_n_f32(iw[1])),
                                                  b2, vdupq_n_f32(iw[2]));
                float32x4_t wv = vrecpeq_f32(iwv);
                wv = vmulq_f32(vrecpsq_f32(iwv, wv), wv);
                wv = vmulq_f32(vrecpsq_f32(iwv, wv), wv);

                const float32x4_t shR = vminq_f32(vOne, vmaxq_f32(vZero, vmulq_f32(
                    vfmaq_f32(vfmaq_f32(vmulq_n_f32(b0, rw[0]), b1, vdupq_n_f32(rw[1])), b2, vdupq_n_f32(rw[2])), wv)));
                const float32x4_t shG = vminq_f32(vOne, vmaxq_f32(vZero, vmulq_f32(
                    vfmaq_f32(vfmaq_f32(vmulq_n_f32(b0, gw[0]), b1, vdupq_n_f32(gw[1])), b2, vdupq_n_f32(gw[2])), wv)));
                const float32x4_t shB = vminq_f32(vOne, vmaxq_f32(vZero, vmulq_f32(
                    vfmaq_f32(vfmaq_f32(vmulq_n_f32(b0, bw[0]), b1, vdupq_n_f32(bw[1])), b2, vdupq_n_f32(bw[2])), wv)));
                const float32x4_t vtxA = vminq_f32(vOne, vmaxq_f32(vZero, vmulq_f32(
                    vfmaq_f32(vfmaq_f32(vmulq_n_f32(b0, aw[0]), b1, vdupq_n_f32(aw[1])), b2, vdupq_n_f32(aw[2])), wv)));
                const float32x4_t shA = shadeAlphaIsOne ? vOne : vtxA;

                float32x4_t texR[2] = { vOne, vOne };
                float32x4_t texG[2] = { vOne, vOne };
                float32x4_t texB[2] = { vOne, vOne };
                float32x4_t texA[2] = { vOne, vOne };

                uint32_t mArr[4];
                vst1q_u32(mArr, mask);

                if (mComb.usedTex[0]) {
                    const float32x4_t sv = vmulq_f32(
                        vfmaq_f32(vfmaq_f32(vmulq_n_f32(b0, s0w[0]), b1, vdupq_n_f32(s0w[1])), b2, vdupq_n_f32(s0w[2])), wv);
                    const float32x4_t tv = vmulq_f32(
                        vfmaq_f32(vfmaq_f32(vmulq_n_f32(b0, t0w[0]), b1, vdupq_n_f32(t0w[1])), b2, vdupq_n_f32(t0w[2])), wv);
                    float sArr[4], tArr[4], rArr[4] = {}, gArr[4] = {}, bArr[4] = {}, aArr[4] = {};
                    vst1q_f32(sArr, sv);
                    vst1q_f32(tArr, tv);
                    for (int l = 0; l < 4; l++) {
                        if (mArr[l]) sampleTexel(samplers[0], sArr[l], tArr[l], rArr[l], gArr[l], bArr[l], aArr[l]);
                    }
                    texR[0] = vld1q_f32(rArr);
                    texG[0] = vld1q_f32(gArr);
                    texB[0] = vld1q_f32(bArr);
                    texA[0] = vld1q_f32(aArr);
                }
                if (mComb.usedTex[1]) {
                    const float32x4_t sv = vmulq_f32(
                        vfmaq_f32(vfmaq_f32(vmulq_n_f32(b0, s1w[0]), b1, vdupq_n_f32(s1w[1])), b2, vdupq_n_f32(s1w[2])), wv);
                    const float32x4_t tv = vmulq_f32(
                        vfmaq_f32(vfmaq_f32(vmulq_n_f32(b0, t1w[0]), b1, vdupq_n_f32(t1w[1])), b2, vdupq_n_f32(t1w[2])), wv);
                    float sArr[4], tArr[4], rArr[4] = {}, gArr[4] = {}, bArr[4] = {}, aArr[4] = {};
                    vst1q_f32(sArr, sv);
                    vst1q_f32(tArr, tv);
                    for (int l = 0; l < 4; l++) {
                        if (mArr[l]) sampleTexel(samplers[1], sArr[l], tArr[l], rArr[l], gArr[l], bArr[l], aArr[l]);
                    }
                    texR[1] = vld1q_f32(rArr);
                    texG[1] = vld1q_f32(gArr);
                    texB[1] = vld1q_f32(bArr);
                    texA[1] = vld1q_f32(aArr);
                }

                float32x4_t combR = vZero, combG = vZero, combB = vZero, combA = vZero;
                auto pickRgb = [&](uint8_t src, float32x4_t& oR, float32x4_t& oG, float32x4_t& oB) {
                    switch (src) {
                        case SRC_ONE:           oR = oG = oB = vOne; break;
                        case SRC_COMBINED:      oR = combR; oG = combG; oB = combB; break;
                        case SRC_COMBINED_A:    oR = oG = oB = combA; break;
                        case SRC_TEX0:          oR = texR[0]; oG = texG[0]; oB = texB[0]; break;
                        case SRC_TEX1:          oR = texR[1]; oG = texG[1]; oB = texB[1]; break;
                        case SRC_TEX0_A:        oR = oG = oB = texA[0]; break;
                        case SRC_TEX1_A:        oR = oG = oB = texA[1]; break;
                        case SRC_PRIM:          oR = vdupq_n_f32(primR); oG = vdupq_n_f32(primG); oB = vdupq_n_f32(primB); break;
                        case SRC_PRIM_A:        oR = oG = oB = vdupq_n_f32(primA); break;
                        case SRC_SHADE:         oR = shR; oG = shG; oB = shB; break;
                        case SRC_SHADE_A:       oR = oG = oB = shA; break;
                        case SRC_ENV:           oR = vdupq_n_f32(envR); oG = vdupq_n_f32(envG); oB = vdupq_n_f32(envB); break;
                        case SRC_ENV_A:         oR = oG = oB = vdupq_n_f32(envA); break;
                        case SRC_LOD_FRAC:      oR = oG = oB = vdupq_n_f32(lodFrac); break;
                        case SRC_PRIM_LOD_FRAC: oR = oG = oB = vdupq_n_f32(primLod); break;
                        case SRC_KEY_CENTER:    oR = vdupq_n_f32(keyCenterR); oG = vdupq_n_f32(keyCenterG); oB = vdupq_n_f32(keyCenterB); break;
                        case SRC_KEY_SCALE:     oR = vdupq_n_f32(keyScaleR); oG = vdupq_n_f32(keyScaleG); oB = vdupq_n_f32(keyScaleB); break;
                        case SRC_K4:            oR = oG = oB = vdupq_n_f32(k4Val); break;
                        case SRC_K5:            oR = oG = oB = vdupq_n_f32(k5Val); break;
                        case SRC_NOISE:         oR = oG = oB = vdupq_n_f32(0.5f); break;
                        default:                oR = oG = oB = vZero; break;
                    }
                };
                auto pickAlpha = [&](uint8_t src) -> float32x4_t {
                    switch (src) {
                        case SRC_ONE:           return vOne;
                        case SRC_COMBINED_A:    return combA;
                        case SRC_TEX0_A:        return texA[0];
                        case SRC_TEX1_A:        return texA[1];
                        case SRC_PRIM_A:        return vdupq_n_f32(primA);
                        case SRC_SHADE_A:       return shA;
                        case SRC_ENV_A:         return vdupq_n_f32(envA);
                        case SRC_LOD_FRAC:      return vdupq_n_f32(lodFrac);
                        case SRC_PRIM_LOD_FRAC: return vdupq_n_f32(primLod);
                        default:                return vZero;
                    }
                };

                for (int cyc = 0; cyc < (mComb.is2Cyc ? 2 : 1); cyc++) {
                    if (cyc == 1) {
                        if (mComb.rgb[1][2] == SRC_COMBINED) {
                            combR = wrapVec(combR, -1.01f, 2.02f, 1.0f / 2.02f);
                            combG = wrapVec(combG, -1.01f, 2.02f, 1.0f / 2.02f);
                            combB = wrapVec(combB, -1.01f, 2.02f, 1.0f / 2.02f);
                        } else {
                            combR = wrapVec(combR, -0.51f, 2.02f, 1.0f / 2.02f);
                            combG = wrapVec(combG, -0.51f, 2.02f, 1.0f / 2.02f);
                            combB = wrapVec(combB, -0.51f, 2.02f, 1.0f / 2.02f);
                        }
                        if (mComb.alpha[1][2] == SRC_COMBINED_A) {
                            combA = wrapVec(combA, -1.01f, 2.02f, 1.0f / 2.02f);
                        } else {
                            combA = wrapVec(combA, -0.51f, 2.02f, 1.0f / 2.02f);
                        }
                    }

                    float32x4_t aR, aG, aB, bR, bG, bB, cR, cG, cB, dR, dG, dB;
                    pickRgb(mComb.rgb[cyc][0], aR, aG, aB);
                    pickRgb(mComb.rgb[cyc][1], bR, bG, bB);
                    pickRgb(mComb.rgb[cyc][2], cR, cG, cB);
                    pickRgb(mComb.rgb[cyc][3], dR, dG, dB);

                    const float32x4_t aA = pickAlpha(mComb.alpha[cyc][0]);
                    const float32x4_t bA = pickAlpha(mComb.alpha[cyc][1]);
                    const float32x4_t cA = pickAlpha(mComb.alpha[cyc][2]);
                    const float32x4_t dA = pickAlpha(mComb.alpha[cyc][3]);

                    combR = vfmaq_f32(dR, vsubq_f32(aR, bR), cR);
                    combG = vfmaq_f32(dG, vsubq_f32(aG, bG), cG);
                    combB = vfmaq_f32(dB, vsubq_f32(aB, bB), cB);
                    combA = vfmaq_f32(dA, vsubq_f32(aA, bA), cA);
                }

                if (mComb.textureEdge) {
                    mask = vandq_u32(mask, vcgtq_f32(combA, vdupq_n_f32(0.19f)));
                    if (vmaxvq_u32(mask) == 0) continue;
                    combA = vOne;
                }

                combR = vminq_f32(vOne, vmaxq_f32(vZero, wrapVec(combR, -0.51f, 2.02f, 1.0f / 2.02f)));
                combG = vminq_f32(vOne, vmaxq_f32(vZero, wrapVec(combG, -0.51f, 2.02f, 1.0f / 2.02f)));
                combB = vminq_f32(vOne, vmaxq_f32(vZero, wrapVec(combB, -0.51f, 2.02f, 1.0f / 2.02f)));
                combA = vminq_f32(vOne, vmaxq_f32(vZero, wrapVec(combA, -0.51f, 2.02f, 1.0f / 2.02f)));

                if (mComb.alphaThreshold) {
                    mask = vandq_u32(mask, vcgeq_f32(combA, vdupq_n_f32(alphaCutoff)));
                    if (vmaxvq_u32(mask) == 0) continue;
                }

                if (mComb.useFog) {
                    const float32x4_t fFactor = mComb.useBlendColor ? vdupq_n_f32(fogConstA) : vtxA;
                    combR = vfmaq_f32(combR, vsubq_f32(vdupq_n_f32(fogR), combR), fFactor);
                    combG = vfmaq_f32(combG, vsubq_f32(vdupq_n_f32(fogG), combG), fFactor);
                    combB = vfmaq_f32(combB, vsubq_f32(vdupq_n_f32(fogB), combB), fFactor);
                }

                vst1q_u32(mArr, mask);
                if (writeDepth) {
                    int32_t zOut[4];
                    vst1q_s32(zOut, zi);
                    for (int l = 0; l < validLanes; l++) {
                        if (mArr[l]) depthRow[px + l] = (uint16_t)zOut[l];
                    }
                }
                if (mComb.invisible) {
                    continue;
                }

                /* Pack 4 RGBA8888 pixels via NEON uint8x16_t / uint32x4_t */
                float32x4_t outR = combR, outG = combG, outB = combB;
                if (mComb.useAlpha && !mComb.textureEdge) {
                    uint32_t dstPx[4] = {};
                    for (int l = 0; l < validLanes; l++) dstPx[l] = colorRow[px + l];
                    const uint8x16_t dstBytes = vreinterpretq_u8_u32(vld1q_u32(dstPx));
                    const uint32x4_t dstU32 = vreinterpretq_u32_u8(dstBytes);
                    const float32x4_t dR = vmulq_n_f32(vcvtq_f32_u32(vandq_u32(dstU32, vdupq_n_u32(0xFFu))), 1.0f / 255.0f);
                    const float32x4_t dG = vmulq_n_f32(vcvtq_f32_u32(vandq_u32(vshrq_n_u32(dstU32, 8), vdupq_n_u32(0xFFu))), 1.0f / 255.0f);
                    const float32x4_t dB = vmulq_n_f32(vcvtq_f32_u32(vandq_u32(vshrq_n_u32(dstU32, 16), vdupq_n_u32(0xFFu))), 1.0f / 255.0f);
                    outR = vfmaq_f32(dR, vsubq_f32(combR, dR), combA);
                    outG = vfmaq_f32(dG, vsubq_f32(combG, dG), combA);
                    outB = vfmaq_f32(dB, vsubq_f32(combB, dB), combA);
                }

                const uint32x4_t r8 = vcvtnq_u32_f32(vmulq_f32(outR, v255));
                const uint32x4_t g8 = vcvtnq_u32_f32(vmulq_f32(outG, v255));
                const uint32x4_t b8 = vcvtnq_u32_f32(vmulq_f32(outB, v255));
                const uint32x4_t packed4 = vorrq_u32(
                    vorrq_u32(r8, vshlq_n_u32(g8, 8)),
                    vorrq_u32(vshlq_n_u32(b8, 16), vdupq_n_u32(0xFF000000u)));
                uint32_t outPx[4];
                vst1q_u32(outPx, vreinterpretq_u32_u8(vreinterpretq_u8_u32(packed4)));
                for (int l = 0; l < validLanes; l++) {
                    if (mArr[l]) {
                        colorRow[px + l] = outPx[l];
                    }
                }
            }
        }
        rowW0 += dY0;
        rowW1 += dY1;
        rowW2 += dY2;
    }
#else
    auto wrapScalar = [](float x, float lo, float span) -> float {
        const float v = x - lo;
        return v - span * std::floor(v / span) + lo;
    };

    for (int py = minPxY; py <= maxPxY; py++) {
        const int32_t subY = (py << 4) + 8;
        if (subY >= clipSubY0 && subY < clipSubY1) {
            int32_t w0 = rowW0;
            int32_t w1 = rowW1;
            int32_t w2 = rowW2;
            uint32_t* colorRow = mColorBuffer + py * kWidth;
            uint16_t* depthRow = mDepthBuffer + py * kWidth;

            for (int px = minPxX; px <= maxPxX; px++, w0 += dX0, w1 += dX1, w2 += dX2) {
                const int32_t subX = (px << 4) + 8;
                if (subX < clipSubX0 || subX >= clipSubX1) continue;
                if (w0 < minW0 || w1 < minW1 || w2 < minW2) continue;

                const float b0 = (float)w0 * invArea;
                const float b1 = (float)w1 * invArea;
                const float b2 = 1.0f - b0 - b1;
                const float zf = std::clamp(primDepthEnabled ? primZ : (b0 * sz[0] + b1 * sz[1] + b2 * sz[2]), 0.0f, 1.0f);
                const int32_t zi = (int32_t)std::lround(zf * 65535.0f);
                const int32_t zbi = depthRow[px];
                if (depthTest) {
                    if (decalPrim) {
                        if (zi != zbi) continue;
                    } else if (zmodeDecal) {
                        if (zi > zbi + decalNearTol || zi < zbi - decalFarTol) continue;
                    } else if (!(zi < zbi)) {
                        continue;
                    }
                }
                if (mComb.invisible && earlyZAllowed) {
                    if (writeDepth) depthRow[px] = (uint16_t)zi;
                    continue;
                }

                const float wRec = 1.0f / (b0 * iw[0] + b1 * iw[1] + b2 * iw[2]);
                const float shR = std::clamp((b0 * rw[0] + b1 * rw[1] + b2 * rw[2]) * wRec, 0.0f, 1.0f);
                const float shG = std::clamp((b0 * gw[0] + b1 * gw[1] + b2 * gw[2]) * wRec, 0.0f, 1.0f);
                const float shB = std::clamp((b0 * bw[0] + b1 * bw[1] + b2 * bw[2]) * wRec, 0.0f, 1.0f);
                const float vtxA = std::clamp((b0 * aw[0] + b1 * aw[1] + b2 * aw[2]) * wRec, 0.0f, 1.0f);
                const float shA = shadeAlphaIsOne ? 1.0f : vtxA;

                float texR[2] = { 1, 1 }, texG[2] = { 1, 1 }, texB[2] = { 1, 1 }, texA[2] = { 1, 1 };
                if (mComb.usedTex[0]) {
                    sampleTexel(samplers[0], (b0 * s0w[0] + b1 * s0w[1] + b2 * s0w[2]) * wRec,
                                (b0 * t0w[0] + b1 * t0w[1] + b2 * t0w[2]) * wRec,
                                texR[0], texG[0], texB[0], texA[0]);
                }
                if (mComb.usedTex[1]) {
                    sampleTexel(samplers[1], (b0 * s1w[0] + b1 * s1w[1] + b2 * s1w[2]) * wRec,
                                (b0 * t1w[0] + b1 * t1w[1] + b2 * t1w[2]) * wRec,
                                texR[1], texG[1], texB[1], texA[1]);
                }

                float cR = 0, cG = 0, cB = 0, cA = 0;
                auto pickRgb = [&](uint8_t src, float& oR, float& oG, float& oB) {
                    switch (src) {
                        case SRC_ONE: oR = oG = oB = 1.0f; break;
                        case SRC_COMBINED: oR = cR; oG = cG; oB = cB; break;
                        case SRC_COMBINED_A: oR = oG = oB = cA; break;
                        case SRC_TEX0: oR = texR[0]; oG = texG[0]; oB = texB[0]; break;
                        case SRC_TEX1: oR = texR[1]; oG = texG[1]; oB = texB[1]; break;
                        case SRC_TEX0_A: oR = oG = oB = texA[0]; break;
                        case SRC_TEX1_A: oR = oG = oB = texA[1]; break;
                        case SRC_PRIM: oR = primR; oG = primG; oB = primB; break;
                        case SRC_PRIM_A: oR = oG = oB = primA; break;
                        case SRC_SHADE: oR = shR; oG = shG; oB = shB; break;
                        case SRC_SHADE_A: oR = oG = oB = shA; break;
                        case SRC_ENV: oR = envR; oG = envG; oB = envB; break;
                        case SRC_ENV_A: oR = oG = oB = envA; break;
                        case SRC_LOD_FRAC: oR = oG = oB = lodFrac; break;
                        case SRC_PRIM_LOD_FRAC: oR = oG = oB = primLod; break;
                        case SRC_KEY_CENTER: oR = keyCenterR; oG = keyCenterG; oB = keyCenterB; break;
                        case SRC_KEY_SCALE: oR = keyScaleR; oG = keyScaleG; oB = keyScaleB; break;
                        case SRC_K4: oR = oG = oB = k4Val; break;
                        case SRC_K5: oR = oG = oB = k5Val; break;
                        case SRC_NOISE: oR = oG = oB = 0.5f; break;
                        default: oR = oG = oB = 0.0f; break;
                    }
                };
                auto pickAlpha = [&](uint8_t src) -> float {
                    switch (src) {
                        case SRC_ONE: return 1.0f;
                        case SRC_COMBINED_A: return cA;
                        case SRC_TEX0_A: return texA[0];
                        case SRC_TEX1_A: return texA[1];
                        case SRC_PRIM_A: return primA;
                        case SRC_SHADE_A: return shA;
                        case SRC_ENV_A: return envA;
                        case SRC_LOD_FRAC: return lodFrac;
                        case SRC_PRIM_LOD_FRAC: return primLod;
                        default: return 0.0f;
                    }
                };
                for (int cyc = 0; cyc < (mComb.is2Cyc ? 2 : 1); cyc++) {
                    if (cyc == 1) {
                        const float loRgb = (mComb.rgb[1][2] == SRC_COMBINED) ? -1.01f : -0.51f;
                        const float loA = (mComb.alpha[1][2] == SRC_COMBINED_A) ? -1.01f : -0.51f;
                        cR = wrapScalar(cR, loRgb, 2.02f);
                        cG = wrapScalar(cG, loRgb, 2.02f);
                        cB = wrapScalar(cB, loRgb, 2.02f);
                        cA = wrapScalar(cA, loA, 2.02f);
                    }
                    float aR, aG, aB, bR, bG, bB, mR, mG, mB, dR, dG, dB;
                    pickRgb(mComb.rgb[cyc][0], aR, aG, aB);
                    pickRgb(mComb.rgb[cyc][1], bR, bG, bB);
                    pickRgb(mComb.rgb[cyc][2], mR, mG, mB);
                    pickRgb(mComb.rgb[cyc][3], dR, dG, dB);
                    cR = (aR - bR) * mR + dR;
                    cG = (aG - bG) * mG + dG;
                    cB = (aB - bB) * mB + dB;
                    cA = (pickAlpha(mComb.alpha[cyc][0]) - pickAlpha(mComb.alpha[cyc][1])) *
                             pickAlpha(mComb.alpha[cyc][2]) +
                         pickAlpha(mComb.alpha[cyc][3]);
                }
                if (mComb.textureEdge) {
                    if (!(cA > 0.19f)) continue;
                    cA = 1.0f;
                }
                cR = std::clamp(wrapScalar(cR, -0.51f, 2.02f), 0.0f, 1.0f);
                cG = std::clamp(wrapScalar(cG, -0.51f, 2.02f), 0.0f, 1.0f);
                cB = std::clamp(wrapScalar(cB, -0.51f, 2.02f), 0.0f, 1.0f);
                cA = std::clamp(wrapScalar(cA, -0.51f, 2.02f), 0.0f, 1.0f);
                if (mComb.alphaThreshold && cA < alphaCutoff) continue;
                if (mComb.useFog) {
                    const float ff = mComb.useBlendColor ? fogConstA : vtxA;
                    cR += (fogR - cR) * ff;
                    cG += (fogG - cG) * ff;
                    cB += (fogB - cB) * ff;
                }
                if (writeDepth) depthRow[px] = (uint16_t)zi;
                if (mComb.invisible) continue;
                if (mComb.useAlpha && !mComb.textureEdge) {
                    const uint32_t dp = colorRow[px];
                    const float dR = (dp & 0xFFu) * (1.0f / 255.0f);
                    const float dG = ((dp >> 8) & 0xFFu) * (1.0f / 255.0f);
                    const float dB = ((dp >> 16) & 0xFFu) * (1.0f / 255.0f);
                    cR = dR + (cR - dR) * cA;
                    cG = dG + (cG - dG) * cA;
                    cB = dB + (cB - dB) * cA;
                }
                colorRow[px] = PackRGBA((uint8_t)std::lround(cR * 255.0f),
                                        (uint8_t)std::lround(cG * 255.0f),
                                        (uint8_t)std::lround(cB * 255.0f), 255u);
            }
        }
        rowW0 += dY0;
        rowW1 += dY1;
        rowW2 += dY2;
    }
#endif
}

void SoftFast3D::RunDisplayList(const void* displayList) {
    mStats = {};
    if (!displayList) return;

    std::memset(mReadablePages, 0, sizeof(mReadablePages));
    ClearFrame();

    /* Per-frame RSP reset matching Fast::Interpreter::SpReset */
    mRsp.modelviewDepth = 1;
    IdentityMatrix(mRsp.modelviewStack[0]);
    IdentityMatrix(mRsp.proj);
    IdentityMatrix(mRsp.mp);
    mRsp.numLights = 2;
    mRsp.lightsChanged = true;
    mRsp.lookat[0].dir[0] = 0;
    mRsp.lookat[0].dir[1] = 127;
    mRsp.lookat[0].dir[2] = 0;
    mRsp.lookat[1].dir[0] = 127;
    mRsp.lookat[1].dir[1] = 0;
    mRsp.lookat[1].dir[2] = 0;

    std::array<const GfxCmd*, 32> callStack = {};
    int sp = 0;
    const GfxCmd* pc = reinterpret_cast<const GfxCmd*>((uintptr_t)displayList & ~(uintptr_t)7u);
    uint32_t safetyBudget = 250000;

    while (pc && safetyBudget-- > 0) {
        if (!IsReadableSpan(pc, sizeof(GfxCmd))) {
            pc = (sp > 0) ? callStack[--sp] : nullptr;
            continue;
        }
        g_xg2_last_cmd = const_cast<GfxCmd*>(pc);
        const uint32_t w0 = pc->w0;
        const uint32_t w1 = pc->w1;
        const uint8_t op = (uint8_t)(w0 >> 24);
        pc++;
        mStats.commands++;

        switch (op) {
            case OP_NOOP:
            case OP_SPNOOP:
            case OP_DMA_IO:
            case OP_LINE3D:
            case OP_RDPLOADSYNC:
            case OP_RDPPIPESYNC:
            case OP_RDPTILESYNC:
            case OP_RDPFULLSYNC:
                break;

            case OP_LOAD_UCODE:
                mRsp.fogMul = 0;
                mRsp.fogOffset = 0;
                break;

            case OP_RDPHALF_1:
                mRdpHalf1 = w1;
                break;

            case OP_RDPHALF_2:
                mRdpHalf2 = w1;
                break;

            case OP_VTX: {
                const uint32_t n = (w0 >> 12) & 0xFFu;
                const uint32_t end = (w0 >> 1) & 0x7Fu;
                if (end >= n) {
                    CmdVertex(n, end - n, static_cast<const VtxRaw*>(DecodeAddr(w1)));
                }
                break;
            }

            case OP_MODIFYVTX:
                CmdModifyVertex((uint16_t)((w0 >> 1) & 0x7FFFu), (uint8_t)((w0 >> 16) & 0xFFu), w1);
                break;

            case OP_CULLDL:
                if (ShouldCullDisplayList((w0 & 0xFFFFu) >> 1, (w1 & 0xFFFFu) >> 1)) {
                    pc = (sp > 0) ? callStack[--sp] : nullptr;
                }
                break;

            case OP_BRANCH_Z: {
                uint32_t vIdx = ((w0 >> 12) & 0xFFFu) >> 1;
                if (vIdx == 0 && (w0 & 0xFFFu) != 0) {
                    vIdx = (w0 & 0xFFFu) / 5u;
                }
                if (vIdx < 64 && mRdpHalf1 != 0) {
                    const LoadedVtx& lv = mRsp.verts[vIdx];
                    const float zNdc = (lv.w > 1e-4f) ? (lv.z / lv.w) : 1.0f;
                    const int32_t zScreenFixed = (int32_t)((zNdc * 511.0f + 511.0f) * 32.0f);
                    if (zScreenFixed <= (int32_t)w1) {
                        const auto* target =
                            reinterpret_cast<const GfxCmd*>((uintptr_t)DecodeAddr(mRdpHalf1) & ~(uintptr_t)7u);
                        if (target && IsReadableSpan(target, sizeof(GfxCmd))) pc = target;
                    }
                }
                break;
            }

            case OP_TRI1:
                DrawTriangle((uint8_t)(((w0 >> 16) & 0xFFu) >> 1),
                             (uint8_t)(((w0 >> 8) & 0xFFu) >> 1),
                             (uint8_t)((w0 & 0xFFu) >> 1), false);
                break;

            case OP_TRI2:
            case OP_QUAD:
                DrawTriangle((uint8_t)(((w0 >> 16) & 0xFFu) >> 1),
                             (uint8_t)(((w0 >> 8) & 0xFFu) >> 1),
                             (uint8_t)((w0 & 0xFFu) >> 1), false);
                DrawTriangle((uint8_t)(((w1 >> 16) & 0xFFu) >> 1),
                             (uint8_t)(((w1 >> 8) & 0xFFu) >> 1),
                             (uint8_t)((w1 & 0xFFu) >> 1), false);
                break;

            case OP_TEXTURE:
                mRsp.texScaleS = (uint16_t)(w1 >> 16);
                mRsp.texScaleT = (uint16_t)(w1 & 0xFFFFu);
                mRdp.firstTile = (uint8_t)((w0 >> 8) & 0x7u);
                break;

            case OP_POPMTX:
                CmdPopMatrix(w1 >= 64u ? (w1 / 64u) : 1u);
                break;

            case OP_GEOMETRYMODE:
                mRsp.geometryMode = (mRsp.geometryMode & (w0 & 0x00FFFFFFu)) | w1;
                break;

            case OP_MTX:
                CmdMatrix((uint8_t)((w0 & 0xFFu) ^ MTX_PUSH), static_cast<const int32_t*>(DecodeAddr(w1)));
                break;

            case OP_MOVEWORD:
                CmdMoveWord((uint8_t)((w0 >> 16) & 0xFFu), (uint16_t)(w0 & 0xFFFFu), w1);
                break;

            case OP_MOVEMEM:
                CmdMoveMem((uint8_t)(w0 & 0xFFu), (uint8_t)(((w0 >> 8) & 0xFFu) * 8u), DecodeAddr(w1));
                break;

            case OP_DL: {
                const auto* sub = reinterpret_cast<const GfxCmd*>((uintptr_t)DecodeAddr(w1) & ~(uintptr_t)7u);
                if (sub && IsReadableSpan(sub, sizeof(GfxCmd))) {
                    if (((w0 >> 16) & 1u) == 0u) {
                        if (sp < (int)callStack.size()) {
                            callStack[sp++] = pc;
                            pc = sub;
                        }
                    } else {
                        pc = sub;
                    }
                }
                break;
            }

            case OP_ENDDL:
                pc = (sp > 0) ? callStack[--sp] : nullptr;
                break;

            case OP_SETOTHERMODE_L: {
                const uint32_t len = (w0 & 0xFFu) + 1u;
                const uint32_t sft = 31u >= (((w0 >> 8) & 0xFFu) + (w0 & 0xFFu))
                                         ? (31u - ((w0 >> 8) & 0xFFu) - (w0 & 0xFFu))
                                         : 0u;
                const uint32_t mask = (len >= 32u) ? 0xFFFFFFFFu : (((1u << len) - 1u) << sft);
                mRdp.otherModeL = (mRdp.otherModeL & ~mask) | (w1 & mask);
                break;
            }

            case OP_SETOTHERMODE_H: {
                const uint32_t len = (w0 & 0xFFu) + 1u;
                const uint32_t sft = 31u >= (((w0 >> 8) & 0xFFu) + (w0 & 0xFFu))
                                         ? (31u - ((w0 >> 8) & 0xFFu) - (w0 & 0xFFu))
                                         : 0u;
                const uint32_t mask = (len >= 32u) ? 0xFFFFFFFFu : (((1u << len) - 1u) << sft);
                mRdp.otherModeH = (mRdp.otherModeH & ~mask) | (w1 & mask);
                break;
            }

            case OP_RDPSETOTHERMODE:
                mRdp.otherModeH = w0 & 0x00FFFFFFu;
                mRdp.otherModeL = w1;
                break;

            case OP_TEXRECT:
            case OP_TEXRECTFLIP: {
                if (!IsReadableSpan(pc, 2u * sizeof(GfxCmd))) {
                    pc = (sp > 0) ? callStack[--sp] : nullptr;
                    break;
                }
                const int32_t lrx = (int32_t)((w0 >> 12) & 0xFFFu);
                const int32_t lry = (int32_t)(w0 & 0xFFFu);
                const uint8_t tile = (uint8_t)((w1 >> 24) & 0x7u);
                const int32_t ulx = (int32_t)((w1 >> 12) & 0xFFFu);
                const int32_t uly = (int32_t)(w1 & 0xFFFu);
                const uint32_t c1w1 = pc[0].w1;
                const uint32_t c2w1 = pc[1].w1;
                pc += 2;
                mStats.commands += 2;
                CmdTexRect(ulx, uly, lrx, lry, tile,
                           (int16_t)(c1w1 >> 16), (int16_t)(c1w1 & 0xFFFFu),
                           (int16_t)(c2w1 >> 16), (int16_t)(c2w1 & 0xFFFFu),
                           op == OP_TEXRECTFLIP);
                break;
            }

            case OP_SETKEYGB:
                mRdp.keyCenter.g = (uint8_t)(w1 >> 24);
                mRdp.keyScale.g  = (uint8_t)(w1 >> 16);
                mRdp.keyCenter.b = (uint8_t)(w1 >> 8);
                mRdp.keyScale.b  = (uint8_t)w1;
                break;

            case OP_SETKEYR:
                mRdp.keyCenter.r = (uint8_t)(w1 >> 8);
                mRdp.keyScale.r  = (uint8_t)w1;
                break;

            case OP_SETCONVERT:
                mRdp.convertK[0] = SignExtend9((w0 >> 13) & 0x1FFu);
                mRdp.convertK[1] = SignExtend9((w0 >> 4) & 0x1FFu);
                mRdp.convertK[2] = SignExtend9((((w0 & 0xFu) << 5) | ((w1 >> 27) & 0x1Fu)) & 0x1FFu);
                mRdp.convertK[3] = SignExtend9((w1 >> 18) & 0x1FFu);
                mRdp.convertK[4] = SignExtend9((w1 >> 9) & 0x1FFu);
                mRdp.convertK[5] = SignExtend9(w1 & 0x1FFu);
                break;

            case OP_SETSCISSOR:
                mRdp.scissor[0] = (float)((w0 >> 12) & 0xFFFu) * 0.25f;
                mRdp.scissor[1] = (float)(w0 & 0xFFFu) * 0.25f;
                mRdp.scissor[2] = (float)((w1 >> 12) & 0xFFFu) * 0.25f;
                mRdp.scissor[3] = (float)(w1 & 0xFFFu) * 0.25f;
                break;

            case OP_SETPRIMDEPTH:
                mRdp.primDepth = (uint16_t)((w1 >> 16) & 0x7FFFu);
                mRdp.primDz = (uint16_t)(w1 & 0x7FFFu);
                break;

            case OP_LOADTLUT:
                CmdLoadTlut((uint8_t)((w1 >> 24) & 0x7u), (w1 >> 14) & 0x3FFu);
                break;

            case OP_SETTILESIZE: {
                TileDesc& td = mRdp.tiles[(w1 >> 24) & 0x7u];
                td.uls = (uint16_t)((w0 >> 12) & 0xFFFu);
                td.ult = (uint16_t)(w0 & 0xFFFu);
                td.lrs = (uint16_t)((w1 >> 12) & 0xFFFu);
                td.lrt = (uint16_t)(w1 & 0xFFFu);
                break;
            }

            case OP_LOADBLOCK:
                CmdLoadBlock((uint8_t)((w1 >> 24) & 0x7u), (w0 >> 12) & 0xFFFu, w0 & 0xFFFu,
                             (w1 >> 12) & 0xFFFu, w1 & 0xFFFu);
                break;

            case OP_LOADTILE:
                CmdLoadTile((uint8_t)((w1 >> 24) & 0x7u), (w0 >> 12) & 0xFFFu, w0 & 0xFFFu,
                            (w1 >> 12) & 0xFFFu, w1 & 0xFFFu);
                break;

            case OP_SETTILE: {
                TileDesc& td = mRdp.tiles[(w1 >> 24) & 0x7u];
                td.fmt = (uint8_t)((w0 >> 21) & 0x7u);
                td.siz = (uint8_t)((w0 >> 19) & 0x3u);
                td.lineSizeBytes = (uint16_t)(((w0 >> 9) & 0x1FFu) * 8u);
                td.tmem = (uint16_t)(w0 & 0x1FFu);
                td.tmemIndex = (uint8_t)(td.tmem != 0u ? 1u : 0u);
                td.palette = (uint8_t)((w1 >> 20) & 0xFu);
                td.cmt = (uint8_t)((w1 >> 18) & 0x3u);
                td.maskt = (uint8_t)((w1 >> 14) & 0xFu);
                td.shiftt = (uint8_t)((w1 >> 10) & 0xFu);
                td.cms = (uint8_t)((w1 >> 8) & 0x3u);
                td.masks = (uint8_t)((w1 >> 4) & 0xFu);
                td.shifts = (uint8_t)(w1 & 0xFu);
                if (td.cms == 0u && td.masks == 0u) td.cms = TX_CLAMP;
                if (td.cmt == 0u && td.maskt == 0u) td.cmt = TX_CLAMP;
                break;
            }

            case OP_FILLRECT:
                CmdFillRect((int32_t)((w1 >> 12) & 0xFFFu), (int32_t)(w1 & 0xFFFu),
                            (int32_t)((w0 >> 12) & 0xFFFu), (int32_t)(w0 & 0xFFFu));
                break;

            case OP_SETFILLCOLOR: {
                mRdp.fillColorRaw = w1;
                const uint16_t c16 = (uint16_t)w1;
                mRdp.fillColor.r = Scale5To8(c16 >> 11);
                mRdp.fillColor.g = Scale5To8((c16 >> 6) & 0x1Fu);
                mRdp.fillColor.b = Scale5To8((c16 >> 1) & 0x1Fu);
                mRdp.fillColor.a = (c16 & 1u) ? 255u : 0u;
                break;
            }

            case OP_SETFOGCOLOR:
                mRdp.fogColor = { (uint8_t)(w1 >> 24), (uint8_t)(w1 >> 16), (uint8_t)(w1 >> 8), (uint8_t)w1 };
                break;

            case OP_SETBLENDCOLOR:
                mRdp.blendColor = { (uint8_t)(w1 >> 24), (uint8_t)(w1 >> 16), (uint8_t)(w1 >> 8), (uint8_t)w1 };
                mRdp.blendColorProgrammed = true;
                break;

            case OP_SETPRIMCOLOR:
                mRdp.primLodFrac = (uint8_t)(w0 & 0xFFu);
                mRdp.primColor = { (uint8_t)(w1 >> 24), (uint8_t)(w1 >> 16), (uint8_t)(w1 >> 8), (uint8_t)w1 };
                break;

            case OP_SETENVCOLOR:
                mRdp.envColor = { (uint8_t)(w1 >> 24), (uint8_t)(w1 >> 16), (uint8_t)(w1 >> 8), (uint8_t)w1 };
                break;

            case OP_SETCOMBINE: {
                const auto ccRgb = [](uint32_t a, uint32_t b, uint32_t c, uint32_t d) -> uint32_t {
                    return (a & 0xFu) | ((b & 0xFu) << 4) | ((c & 0x1Fu) << 8) | ((d & 0x7u) << 13);
                };
                const auto ccAlp = [](uint32_t a, uint32_t b, uint32_t c, uint32_t d) -> uint32_t {
                    return (a & 0x7u) | ((b & 0x7u) << 3) | ((c & 0x7u) << 6) | ((d & 0x7u) << 9);
                };
                const uint32_t rgb0 = ccRgb((w0 >> 20) & 0xFu, (w1 >> 28) & 0xFu, (w0 >> 15) & 0x1Fu, (w1 >> 15) & 0x7u);
                const uint32_t alp0 = ccAlp((w0 >> 12) & 0x7u, (w1 >> 12) & 0x7u, (w0 >> 9) & 0x7u, (w1 >> 9) & 0x7u);
                const uint32_t rgb1 = ccRgb((w0 >> 5) & 0xFu, (w1 >> 24) & 0xFu, w0 & 0x1Fu, (w1 >> 6) & 0x7u);
                const uint32_t alp1 = ccAlp((w1 >> 21) & 0x7u, (w1 >> 3) & 0x7u, (w1 >> 18) & 0x7u, w1 & 0x7u);
                mRdp.combineMode = (uint64_t)rgb0 | ((uint64_t)alp0 << 16) |
                                   ((uint64_t)rgb1 << 28) | ((uint64_t)alp1 << 44);
                break;
            }

            case OP_SETTIMG: {
                void* p = DecodeAddr(w1);
#if defined(__APPLE__) && defined(__aarch64__)
                if ((uintptr_t)p < 0x100000000ULL) {
                    p = nullptr;
                }
#endif
                mRdp.texToLoad.fmt = (w0 >> 21) & 0x7u;
                mRdp.texToLoad.siz = (w0 >> 19) & 0x3u;
                mRdp.texToLoad.width = (w0 & 0xFFFu) + 1u;
                mRdp.texToLoad.addr = static_cast<const uint8_t*>(p);
                break;
            }

            case OP_SETZIMG:
                mRdp.zImgRaw = w1;
                mRdp.zImgAddr = DecodeAddr(w1);
                break;

            case OP_SETCIMG:
                mRdp.colorImgRaw = w1;
                mRdp.colorImgAddr = DecodeAddr(w1);
                break;

            default:
                break;
        }
    }
}

} // namespace xg2::soft_fast3d
