/* apps/iOS-Duo/NativeBridge/IOSMetalFast3D.mm
 * Self-contained native iOS Metal + EDR F3DEX2 display-list interpreter & renderer for MachVeilDuo.
 * Zero dependencies on SDL3, ImGui, OpenGL, or macOS Homebrew dylibs.
 */
#import "IOSMetalFast3D.h"

#import <CoreGraphics/CoreGraphics.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <UIKit/UIKit.h>

#include <mach/mach.h>
#include <mach/vm_map.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <mutex>
#include <unordered_map>
#include <utility>
#include <vector>

#include "p32.h"

extern "C" {
extern uintptr_t g_xg2_ptr_base;
void* xg2_n64_to_pc(unsigned int addr);
unsigned int xg2_pc_to_n64(const void* p);
int xg2_is_native16(const void* p);

void* g_xg2_last_cmd = nullptr;
}

namespace {

// ---------------------------------------------------------------------------
// F3DEX2 & N64 RDP Constants (matches engine/xg2-decomp/port/libultraship)
// ---------------------------------------------------------------------------
constexpr uint32_t kNativeWidth = 320;
constexpr uint32_t kNativeHeight = 240;
constexpr size_t kMaxVertices = 64;
constexpr size_t kMaxLights = 32;
constexpr size_t kMaxExecDepth = 32;
constexpr size_t kMaxCommandsPerFrame = 300000;
constexpr float kN64PrimDepthMax = 32767.0f;

// F3DEX2 opcodes
constexpr uint8_t OP_NOOP            = 0x00;
constexpr uint8_t OP_VTX             = 0x01;
constexpr uint8_t OP_MODIFYVTX       = 0x02;
constexpr uint8_t OP_CULLDL          = 0x03;
constexpr uint8_t OP_BRANCH_Z        = 0x04;
constexpr uint8_t OP_TRI1            = 0x05;
constexpr uint8_t OP_TRI2            = 0x06;
constexpr uint8_t OP_QUAD            = 0x07;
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

// F3DEX2 Matrix & GeometryMode flags
constexpr uint8_t F3DEX2_MTX_PUSH       = 0x01;
constexpr uint8_t F3DEX2_MTX_LOAD       = 0x02;
constexpr uint8_t F3DEX2_MTX_PROJECTION = 0x04;

constexpr uint32_t GEO_ZBUFFER             = 0x00000001u;
constexpr uint32_t GEO_SHADE               = 0x00000004u;
constexpr uint32_t GEO_CULL_FRONT          = 0x00000200u;
constexpr uint32_t GEO_CULL_BACK           = 0x00000400u;
constexpr uint32_t GEO_CULL_BOTH           = 0x00000600u;
constexpr uint32_t GEO_FOG                 = 0x00010000u;
constexpr uint32_t GEO_LIGHTING            = 0x00020000u;
constexpr uint32_t GEO_TEXTURE_GEN         = 0x00040000u;
constexpr uint32_t GEO_TEXTURE_GEN_LINEAR  = 0x00080000u;
constexpr uint32_t GEO_SHADING_SMOOTH      = 0x00200000u;
constexpr uint32_t GEO_LIGHTING_POSITIONAL = 0x00400000u;

constexpr uint8_t MV_VIEWPORT = 8;
constexpr uint8_t MV_LIGHT    = 10;
constexpr uint8_t MV_MATRIX   = 14;

constexpr uint8_t MW_NUMLIGHT = 0x02;
constexpr uint8_t MW_SEGMENT  = 0x06;
constexpr uint8_t MW_FOG      = 0x08;

constexpr uint8_t MWO_POINT_RGBA = 0x10;
constexpr uint8_t MWO_POINT_ST   = 0x14;

// Image formats & sizes
constexpr uint8_t IM_FMT_RGBA = 0;
constexpr uint8_t IM_FMT_YUV  = 1;
constexpr uint8_t IM_FMT_CI   = 2;
constexpr uint8_t IM_FMT_IA   = 3;
constexpr uint8_t IM_FMT_I    = 4;

constexpr uint8_t IM_SIZ_4b  = 0;
constexpr uint8_t IM_SIZ_8b  = 1;
constexpr uint8_t IM_SIZ_16b = 2;
constexpr uint8_t IM_SIZ_32b = 3;

// Tile wrap/clamp flags
constexpr uint8_t TX_WRAP   = 0x0;
constexpr uint8_t TX_MIRROR = 0x1;
constexpr uint8_t TX_CLAMP  = 0x2;
constexpr uint8_t TX_LOADTILE   = 7;
constexpr uint8_t TX_RENDERTILE = 0;

// OtherMode_H shifts & values
constexpr uint32_t MDSFT_TEXTFILT  = 12;
constexpr uint32_t MDSFT_TEXTLUT   = 14;
constexpr uint32_t MDSFT_CYCLETYPE = 20;

constexpr uint32_t CYC_1CYCLE = (0u << MDSFT_CYCLETYPE);
constexpr uint32_t CYC_2CYCLE = (1u << MDSFT_CYCLETYPE);
constexpr uint32_t CYC_COPY   = (2u << MDSFT_CYCLETYPE);
constexpr uint32_t CYC_FILL   = (3u << MDSFT_CYCLETYPE);

constexpr uint32_t TT_NONE   = (0u << MDSFT_TEXTLUT);
constexpr uint32_t TT_RGBA16 = (2u << MDSFT_TEXTLUT);
constexpr uint32_t TT_IA16   = (3u << MDSFT_TEXTLUT);

constexpr uint32_t TF_POINT  = (0u << MDSFT_TEXTFILT);
constexpr uint32_t OMH_TL_LOD = (1u << 16);

// OtherMode_L flags
constexpr uint32_t MDSFT_ALPHACOMPARE = 0;
constexpr uint32_t AC_THRESHOLD = (1u << MDSFT_ALPHACOMPARE);
constexpr uint32_t AC_DITHER    = (3u << MDSFT_ALPHACOMPARE);
constexpr uint32_t ZS_PRIM      = (1u << 2);
constexpr uint32_t OML_Z_CMP    = 0x0010u;
constexpr uint32_t OML_Z_UPD    = 0x0020u;
constexpr uint32_t OML_ZMODE_DEC   = 0x0C00u;
constexpr uint32_t OML_CVG_X_ALPHA = 0x1000u;

constexpr uint32_t BL_CLR_IN  = 0u;
constexpr uint32_t BL_CLR_MEM = 1u;
constexpr uint32_t BL_CLR_BL  = 2u;
constexpr uint32_t BL_CLR_FOG = 3u;
constexpr uint32_t BL_1MA     = 0u;
constexpr uint32_t BL_0       = 3u;

// Raw N64 Color Combiner mux constants
constexpr uint8_t CCMUX_COMBINED        = 0;
constexpr uint8_t CCMUX_TEXEL0          = 1;
constexpr uint8_t CCMUX_TEXEL1          = 2;
constexpr uint8_t CCMUX_PRIMITIVE       = 3;
constexpr uint8_t CCMUX_SHADE           = 4;
constexpr uint8_t CCMUX_ENVIRONMENT     = 5;
constexpr uint8_t CCMUX_1               = 6;
constexpr uint8_t CCMUX_COMBINED_ALPHA  = 7;
constexpr uint8_t CCMUX_NOISE           = 7;
constexpr uint8_t CCMUX_TEXEL0_ALPHA    = 8;
constexpr uint8_t CCMUX_TEXEL1_ALPHA    = 9;
constexpr uint8_t CCMUX_PRIMITIVE_ALPHA = 10;
constexpr uint8_t CCMUX_SHADE_ALPHA     = 11;
constexpr uint8_t CCMUX_ENV_ALPHA       = 12;
constexpr uint8_t CCMUX_LOD_FRACTION    = 13;
constexpr uint8_t CCMUX_PRIM_LOD_FRAC   = 14;
constexpr uint8_t CCMUX_K5              = 15;
constexpr uint8_t CCMUX_0               = 31;

constexpr uint8_t ACMUX_COMBINED      = 0;
constexpr uint8_t ACMUX_LOD_FRACTION  = 0;
constexpr uint8_t ACMUX_TEXEL0        = 1;
constexpr uint8_t ACMUX_TEXEL1        = 2;
constexpr uint8_t ACMUX_PRIMITIVE     = 3;
constexpr uint8_t ACMUX_SHADE         = 4;
constexpr uint8_t ACMUX_ENVIRONMENT   = 5;
constexpr uint8_t ACMUX_1             = 6;
constexpr uint8_t ACMUX_PRIM_LOD_FRAC = 6;
constexpr uint8_t ACMUX_0             = 7;

// Unambiguous canonical shader mux codes shared between CPU Xg2DepthAt and MSL Uber-Shader
enum CanonicalMux : uint8_t {
    MUX_ZERO = 0,
    MUX_ONE = 1,
    MUX_COMBINED = 2,
    MUX_COMBINED_ALPHA = 3,
    MUX_TEXEL0 = 4,
    MUX_TEXEL0_ALPHA = 5,
    MUX_TEXEL1 = 6,
    MUX_TEXEL1_ALPHA = 7,
    MUX_PRIM = 8,
    MUX_PRIM_ALPHA = 9,
    MUX_SHADE = 10,
    MUX_SHADE_ALPHA = 11,
    MUX_ENV = 12,
    MUX_ENV_ALPHA = 13,
    MUX_LOD_FRAC = 14,
    MUX_PRIM_LOD_FRAC = 15,
    MUX_NOISE = 16,
    MUX_KEY_CENTER = 17,
    MUX_KEY_SCALE = 18,
    MUX_K4 = 19,
    MUX_K5 = 20
};

struct GfxWord {
    uint32_t w0;
    uint32_t w1;
};
static_assert(sizeof(GfxWord) == 8, "N64 Gfx command must be 8 bytes");

union N64Vtx {
    struct {
        int16_t ob[3];
        uint16_t flag;
        int16_t tc[2];
        uint8_t cn[4];
    } v;
    struct {
        int16_t ob[3];
        uint16_t flag;
        int16_t tc[2];
        int8_t n[3];
        uint8_t a;
    } n;
};
static_assert(sizeof(N64Vtx) == 16, "N64 Vtx must be 16 bytes");

struct N64Vp {
    int16_t vscale[4];
    int16_t vtrans[4];
};

struct N64LightDir {
    uint8_t col[3];
    int8_t pad1;
    uint8_t colc[3];
    int8_t pad2;
    int8_t dir[3];
    int8_t pad3;
};

struct N64LightPos {
    uint8_t col[3];
    uint8_t unk3;
    uint8_t colc[3];
    uint8_t unk7;
    int16_t pos[3];
    uint8_t unkE;
    uint8_t padF;
};

union N64Light {
    N64LightDir l;
    N64LightPos p;
    uint64_t align[2];
};

struct RGBA8 {
    uint8_t r, g, b, a;
};

struct LoadedVtx {
    float x, y, z, w;
    float depthX, depthY; // Un-aspect-scaled clip X/Y matching flarez.cpp's game camera projection
    float u, v;
    RGBA8 color;
    uint8_t clipRej;
};

inline uint8_t Scale5To8(uint32_t v) { return (uint8_t)(((v & 0x1Fu) * 0xFFu) / 0x1Fu); }
inline uint8_t Scale4To8(uint32_t v) { return (uint8_t)((v & 0x0Fu) * 0x11u); }
inline uint8_t Scale3To8(uint32_t v) { return (uint8_t)((v & 0x07u) * 0x24u); }

inline uint32_t ColorComb(uint32_t a, uint32_t b, uint32_t c, uint32_t d) {
    return (a & 0xfu) | ((b & 0xfu) << 4) | ((c & 0x1fu) << 8) | ((d & 0x7u) << 13);
}
inline uint32_t AlphaComb(uint32_t a, uint32_t b, uint32_t c, uint32_t d) {
    return (a & 0x7u) | ((b & 0x7u) << 3) | ((c & 0x7u) << 6) | ((d & 0x7u) << 9);
}
inline int16_t SignExtend9(uint32_t v) {
    return (int16_t)((v & 0x100u) ? (int32_t)(v | 0xFFFFFE00u) : (int32_t)v);
}

// ---------------------------------------------------------------------------
// CPU Depth Tracker for Lens Flares (Fast::Xg2DepthAt in port/src/flarez.cpp)
// ---------------------------------------------------------------------------
struct Xg2TexAlpha {
    uint32_t width = 0;
    uint32_t height = 0;
    std::vector<uint8_t> a;
};

struct Xg2DepthTex {
    std::shared_ptr<const Xg2TexAlpha> alpha;
    float clampS = 0.0f;
    float clampT = 0.0f;
    uint8_t wrapS = 0; // 0 repeat, 1 mirror, 2 clamp
    uint8_t wrapT = 0;
    bool linear = false;
};

struct Xg2DepthCut {
    Xg2DepthTex tex[2];
    // Per corner: u0, v0, u1, v1, shadeA, lodFrac (all divided by w)
    float at[3][6] = {};
    float iw[3] = {};
    uint8_t alphaMux[2][4] = {};
    float primA = 1.0f;
    float envA = 1.0f;
    float primLod = 1.0f;
    bool twoCycle = false;
    bool edge = false;
    bool threshold = false;
};

struct Xg2DepthTri {
    float x[3] = {}, y[3] = {}, z[3] = {};
    float minX = 0, minY = 0, maxX = 0, maxY = 0;
    float clipX0 = 0, clipY0 = 0, clipX1 = 320, clipY1 = 240;
    int32_t cut = -1;
    uint8_t kind = 0; // 0 triangle, 1 clear all, 2 clear rect
    bool test = false;
};

std::mutex gDepthMutex;
std::vector<Xg2DepthTri> gPublishedDepthTris;
std::vector<Xg2DepthCut> gPublishedDepthCuts;

// Active display-list call stack snapshot for crash diagnostics
std::mutex gStackDiagMutex;
std::vector<const GfxWord*> gActiveDlStack;

float SampleAlphaAt(const Xg2DepthTex& k, float s, float t) {
    if (!k.alpha || k.alpha->width == 0 || k.alpha->height == 0) return 1.0f;
    const Xg2TexAlpha& m = *k.alpha;
    const int w = (int)m.width;
    const int h = (int)m.height;
    if (k.clampS > 0.0f) {
        s = std::clamp(s, 0.5f / w, k.clampS);
    }
    if (k.clampT > 0.0f) {
        t = std::clamp(t, 0.5f / h, k.clampT);
    }
    auto wrapIdx = [](int i, int size, uint8_t mode) -> int {
        if (mode == 2) return i < 0 ? 0 : (i >= size ? size - 1 : i);
        if (mode == 1) {
            const int p = 2 * size;
            i %= p;
            if (i < 0) i += p;
            return i < size ? i : (p - 1 - i);
        }
        i %= size;
        return i < 0 ? i + size : i;
    };
    auto at = [&](int x, int y) -> float {
        return m.a[(size_t)wrapIdx(y, h, k.wrapT) * (size_t)w + (size_t)wrapIdx(x, w, k.wrapS)] / 255.0f;
    };
    if (!k.linear) {
        return at((int)std::floor(s * w), (int)std::floor(t * h));
    }
    const float fx = s * w - 0.5f;
    const float fy = t * h - 0.5f;
    const float x0 = std::floor(fx);
    const float y0 = std::floor(fy);
    const float dx = fx - x0;
    const float dy = fy - y0;
    const int ix = (int)x0;
    const int iy = (int)y0;
    const float top = at(ix, iy) + (at(ix + 1, iy) - at(ix, iy)) * dx;
    const float bot = at(ix, iy + 1) + (at(ix + 1, iy + 1) - at(ix, iy + 1)) * dx;
    return top + (bot - top) * dy;
}

inline float WrapVal(float x, float lo, float hi) {
    const float d = hi - lo;
    const float v = x - lo;
    return v - d * std::floor(v / d) + lo;
}

bool EvalDepthAlphaCutOut(const Xg2DepthCut& k, float w0, float w1, float w2, float area) {
    const float iw = (w0 * k.iw[0] + w1 * k.iw[1] + w2 * k.iw[2]) / area;
    if ( std::fabs(iw) < 1e-12f ) return false;
    float a[6];
    for (int m = 0; m < 6; m++) {
        a[m] = ((w0 * k.at[0][m] + w1 * k.at[1][m] + w2 * k.at[2][m]) / area) / iw;
    }
    const float t0 = SampleAlphaAt(k.tex[0], a[0], a[1]);
    const float t1 = SampleAlphaAt(k.tex[1], a[2], a[3]);
    const float shadeA = a[4];
    const float lodFrac = a[5];

    float combA = 0.0f;
    for (int cyc = 0; cyc < (k.twoCycle ? 2 : 1); cyc++) {
        if (cyc == 1) {
            combA = (k.alphaMux[1][2] == MUX_COMBINED || k.alphaMux[1][2] == MUX_COMBINED_ALPHA)
                        ? WrapVal(combA, -1.01f, 1.01f)
                        : WrapVal(combA, -0.51f, 1.51f);
        }
        auto evalItem = [&](uint8_t mux) -> float {
            switch (mux) {
                case MUX_ZERO: return 0.0f;
                case MUX_ONE: return 1.0f;
                case MUX_COMBINED:
                case MUX_COMBINED_ALPHA: return combA;
                case MUX_TEXEL0:
                case MUX_TEXEL0_ALPHA: return t0;
                case MUX_TEXEL1:
                case MUX_TEXEL1_ALPHA: return t1;
                case MUX_PRIM:
                case MUX_PRIM_ALPHA: return k.primA;
                case MUX_SHADE:
                case MUX_SHADE_ALPHA: return shadeA;
                case MUX_ENV:
                case MUX_ENV_ALPHA: return k.envA;
                case MUX_LOD_FRAC: return lodFrac;
                case MUX_PRIM_LOD_FRAC: return k.primLod;
                case MUX_NOISE: return 0.5f;
                default: return 0.0f;
            }
        };
        const float vA = evalItem(k.alphaMux[cyc][0]);
        const float vB = evalItem(k.alphaMux[cyc][1]);
        const float vC = evalItem(k.alphaMux[cyc][2]);
        const float vD = evalItem(k.alphaMux[cyc][3]);
        combA = (vA - vB) * vC + vD;
    }
    if (k.edge) {
        if (!(combA > 0.19f)) return true;
        combA = 1.0f;
    }
    combA = std::clamp(WrapVal(combA, -0.51f, 1.51f), 0.0f, 1.0f);
    return k.threshold && (combA < (8.0f / 256.0f));
}

// ---------------------------------------------------------------------------
// Metal Shader Library Source (Precompiled Uber-Combiner + Clears + Overlays)
// ---------------------------------------------------------------------------
struct alignas(16) GPUVertex {
    float pos[4];     // clip x, y, z (0..w), w
    float uv0[2];     // normalized tex0 coords
    float uv1[2];     // normalized tex1 coords
    float clamp0[2];  // max clamp S/T for tex0 (0 = disabled)
    float clamp1[2];  // max clamp S/T for tex1 (0 = disabled)
    float shade[4];   // vertex shade RGB + effective shade alpha
    float fog[4];     // fog/blend RGB + fog factor
    float extra[2];   // [0] = lod_fraction, [1] = pad
};

enum DrawFlags : uint32_t {
    DRAW_FLAG_2CYC            = 1u << 0,
    DRAW_FLAG_TEXTURE_EDGE    = 1u << 1,
    DRAW_FLAG_ALPHA_THRESHOLD = 1u << 2,
    DRAW_FLAG_FOG             = 1u << 3,
    DRAW_FLAG_NOISE           = 1u << 4,
    DRAW_FLAG_INVISIBLE       = 1u << 5,
    DRAW_FLAG_USE_ALPHA       = 1u << 6,
    DRAW_FLAG_3POINT_TEX0     = 1u << 7,
    DRAW_FLAG_3POINT_TEX1     = 1u << 8,
};

struct alignas(16) GPUDrawUniforms {
    float primColor[4];
    float envColor[4];
    float keyCenter[4];
    float keyScale[4];
    float convertK4;
    float convertK5;
    float primLodFrac;
    float primDepth;
    float edrHeadroom;
    float noiseScale;
    uint32_t frameCount;
    uint32_t flags;
    uint8_t rgbMux[2][4];
    uint8_t alphaMux[2][4];
};

struct alignas(16) OverlayVertex {
    float pos[4];
    float color[4];
};

static NSString* const kMetalFast3DShaderSource = @R"MSL(
#include <metal_stdlib>
using namespace metal;

constant uint MUX_ZERO           = 0;
constant uint MUX_ONE            = 1;
constant uint MUX_COMBINED       = 2;
constant uint MUX_COMBINED_ALPHA = 3;
constant uint MUX_TEXEL0         = 4;
constant uint MUX_TEXEL0_ALPHA   = 5;
constant uint MUX_TEXEL1         = 6;
constant uint MUX_TEXEL1_ALPHA   = 7;
constant uint MUX_PRIM           = 8;
constant uint MUX_PRIM_ALPHA     = 9;
constant uint MUX_SHADE          = 10;
constant uint MUX_SHADE_ALPHA    = 11;
constant uint MUX_ENV            = 12;
constant uint MUX_ENV_ALPHA      = 13;
constant uint MUX_LOD_FRAC       = 14;
constant uint MUX_PRIM_LOD_FRAC  = 15;
constant uint MUX_NOISE          = 16;
constant uint MUX_KEY_CENTER     = 17;
constant uint MUX_KEY_SCALE      = 18;
constant uint MUX_K4             = 19;
constant uint MUX_K5             = 20;

constant uint DRAW_FLAG_2CYC            = 1u << 0;
constant uint DRAW_FLAG_TEXTURE_EDGE    = 1u << 1;
constant uint DRAW_FLAG_ALPHA_THRESHOLD = 1u << 2;
constant uint DRAW_FLAG_FOG             = 1u << 3;
constant uint DRAW_FLAG_NOISE           = 1u << 4;
constant uint DRAW_FLAG_INVISIBLE       = 1u << 5;
constant uint DRAW_FLAG_USE_ALPHA       = 1u << 6;
constant uint DRAW_FLAG_3POINT_TEX0     = 1u << 7;
constant uint DRAW_FLAG_3POINT_TEX1     = 1u << 8;

struct GPUVertexIn {
    float4 pos    [[attribute(0)]];
    float2 uv0    [[attribute(1)]];
    float2 uv1    [[attribute(2)]];
    float2 clamp0 [[attribute(3)]];
    float2 clamp1 [[attribute(4)]];
    float4 shade  [[attribute(5)]];
    float4 fog    [[attribute(6)]];
    float2 extra  [[attribute(7)]];
};

struct GPUVertexOut {
    float4 position [[position]];
    float2 uv0;
    float2 uv1;
    float2 clamp0;
    float2 clamp1;
    float4 shade;
    float4 fog;
    float  lodFrac;
};

struct GPUDrawUniforms {
    float4 primColor;
    float4 envColor;
    float4 keyCenter;
    float4 keyScale;
    float  convertK4;
    float  convertK5;
    float  primLodFrac;
    float  primDepth;
    float  edrHeadroom;
    float  noiseScale;
    uint   frameCount;
    uint   flags;
    uchar  rgbMux0[4];
    uchar  rgbMux1[4];
    uchar  alphaMux0[4];
    uchar  alphaMux1[4];
};

vertex GPUVertexOut fast3dVertex(GPUVertexIn in [[stage_in]]) {
    GPUVertexOut out;
    out.position = in.pos;
    out.uv0 = in.uv0;
    out.uv1 = in.uv1;
    out.clamp0 = in.clamp0;
    out.clamp1 = in.clamp1;
    out.shade = in.shade;
    out.fog = in.fog;
    out.lodFrac = in.extra.x;
    return out;
}

inline float wrap1(float x, float lo, float hi) {
    float d = hi - lo;
    float v = x - lo;
    return (v - d * floor(v / d)) + lo;
}

inline float3 wrap3(float3 x, float lo, float hi) {
    return float3(wrap1(x.x, lo, hi), wrap1(x.y, lo, hi), wrap1(x.z, lo, hi));
}

inline float n64Noise(float2 fragXY, float scale, uint frame) {
    float3 v = float3(floor(fragXY * scale), float(frame));
    float r = dot(sin(v), float3(12.9898, 78.233, 37.719));
    return (fract(sin(r) * 143758.5453) + 1.0) * 0.5;
}

inline float4 sampleN64Tex(texture2d<float> tex, sampler smp, float2 uv, float2 clampMax, bool threePoint) {
    float2 sz = float2(max(1u, tex.get_width()), max(1u, tex.get_height()));
    if (clampMax.x > 0.0) {
        uv.x = fast::clamp(uv.x, 0.5 / sz.x, clampMax.x);
    }
    if (clampMax.y > 0.0) {
        uv.y = fast::clamp(uv.y, 0.5 / sz.y, clampMax.y);
    }
    if (!threePoint) {
        return tex.sample(smp, uv);
    }
    float2 offset = fract((uv * sz) - float2(0.5));
    offset -= float2(step(1.0, offset.x + offset.y));
    float4 c0 = tex.sample(smp, uv - offset / sz);
    float4 c1 = tex.sample(smp, uv - float2(offset.x - sign(offset.x), offset.y) / sz);
    float4 c2 = tex.sample(smp, uv - float2(offset.x, offset.y - sign(offset.y)) / sz);
    return c0 + abs(offset.x) * (c1 - c0) + abs(offset.y) * (c2 - c0);
}

inline float3 evalRgbMux(
    uint code,
    float4 combined,
    float4 tex0,
    float4 tex1,
    float4 shade,
    float lodFrac,
    float noiseVal,
    constant GPUDrawUniforms& u
) {
    switch (code) {
        case MUX_ZERO:           return float3(0.0);
        case MUX_ONE:            return float3(1.0);
        case MUX_COMBINED:       return combined.rgb;
        case MUX_COMBINED_ALPHA: return float3(combined.a);
        case MUX_TEXEL0:         return tex0.rgb;
        case MUX_TEXEL0_ALPHA:   return float3(tex0.a);
        case MUX_TEXEL1:         return tex1.rgb;
        case MUX_TEXEL1_ALPHA:   return float3(tex1.a);
        case MUX_PRIM:           return u.primColor.rgb;
        case MUX_PRIM_ALPHA:     return float3(u.primColor.a);
        case MUX_SHADE:          return shade.rgb;
        case MUX_SHADE_ALPHA:    return float3(shade.a);
        case MUX_ENV:            return u.envColor.rgb;
        case MUX_ENV_ALPHA:      return float3(u.envColor.a);
        case MUX_LOD_FRAC:       return float3(lodFrac);
        case MUX_PRIM_LOD_FRAC:  return float3(u.primLodFrac);
        case MUX_NOISE:          return float3(noiseVal);
        case MUX_KEY_CENTER:     return u.keyCenter.rgb;
        case MUX_KEY_SCALE:      return u.keyScale.rgb;
        case MUX_K4:             return float3(u.convertK4);
        case MUX_K5:             return float3(u.convertK5);
        default:                 return float3(0.0);
    }
}

inline float evalAlphaMux(
    uint code,
    float4 combined,
    float4 tex0,
    float4 tex1,
    float4 shade,
    float lodFrac,
    float noiseVal,
    constant GPUDrawUniforms& u
) {
    switch (code) {
        case MUX_ZERO:           return 0.0;
        case MUX_ONE:            return 1.0;
        case MUX_COMBINED:
        case MUX_COMBINED_ALPHA: return combined.a;
        case MUX_TEXEL0:
        case MUX_TEXEL0_ALPHA:   return tex0.a;
        case MUX_TEXEL1:
        case MUX_TEXEL1_ALPHA:   return tex1.a;
        case MUX_PRIM:
        case MUX_PRIM_ALPHA:     return u.primColor.a;
        case MUX_SHADE:
        case MUX_SHADE_ALPHA:    return shade.a;
        case MUX_ENV:
        case MUX_ENV_ALPHA:      return u.envColor.a;
        case MUX_LOD_FRAC:       return lodFrac;
        case MUX_PRIM_LOD_FRAC:  return u.primLodFrac;
        case MUX_NOISE:          return noiseVal;
        default:                 return 0.0;
    }
}

inline float4 evaluateFast3DPixel(
    GPUVertexOut in,
    constant GPUDrawUniforms& u,
    texture2d<float> uTex0,
    sampler uSmp0,
    texture2d<float> uTex1,
    sampler uSmp1,
    thread bool& shouldDiscard
) {
    shouldDiscard = false;
    bool three0 = (u.flags & DRAW_FLAG_3POINT_TEX0) != 0;
    bool three1 = (u.flags & DRAW_FLAG_3POINT_TEX1) != 0;
    float4 tex0 = sampleN64Tex(uTex0, uSmp0, in.uv0, in.clamp0, three0);
    float4 tex1 = sampleN64Tex(uTex1, uSmp1, in.uv1, in.clamp1, three1);
    float noiseVal = n64Noise(in.position.xy, u.noiseScale, u.frameCount);

    float4 texel = float4(0.0);

    // Cycle 0
    {
        float3 cA = evalRgbMux(uint(u.rgbMux0[0]), texel, tex0, tex1, in.shade, in.lodFrac, noiseVal, u);
        float3 cB = evalRgbMux(uint(u.rgbMux0[1]), texel, tex0, tex1, in.shade, in.lodFrac, noiseVal, u);
        float3 cC = evalRgbMux(uint(u.rgbMux0[2]), texel, tex0, tex1, in.shade, in.lodFrac, noiseVal, u);
        float3 cD = evalRgbMux(uint(u.rgbMux0[3]), texel, tex0, tex1, in.shade, in.lodFrac, noiseVal, u);
        float  aA = evalAlphaMux(uint(u.alphaMux0[0]), texel, tex0, tex1, in.shade, in.lodFrac, noiseVal, u);
        float  aB = evalAlphaMux(uint(u.alphaMux0[1]), texel, tex0, tex1, in.shade, in.lodFrac, noiseVal, u);
        float  aC = evalAlphaMux(uint(u.alphaMux0[2]), texel, tex0, tex1, in.shade, in.lodFrac, noiseVal, u);
        float  aD = evalAlphaMux(uint(u.alphaMux0[3]), texel, tex0, tex1, in.shade, in.lodFrac, noiseVal, u);
        texel = float4((cA - cB) * cC + cD, (aA - aB) * aC + aD);
    }

    // Cycle 1
    if ((u.flags & DRAW_FLAG_2CYC) != 0) {
        if (uint(u.alphaMux1[2]) == MUX_COMBINED || uint(u.alphaMux1[2]) == MUX_COMBINED_ALPHA) {
            texel.w = wrap1(texel.w, -1.01, 1.01);
        } else {
            texel.w = wrap1(texel.w, -0.51, 1.51);
        }
        if (uint(u.rgbMux1[2]) == MUX_COMBINED) {
            texel.xyz = wrap3(texel.xyz, -1.01, 1.01);
        } else {
            texel.xyz = wrap3(texel.xyz, -0.51, 1.51);
        }

        float3 cA = evalRgbMux(uint(u.rgbMux1[0]), texel, tex0, tex1, in.shade, in.lodFrac, noiseVal, u);
        float3 cB = evalRgbMux(uint(u.rgbMux1[1]), texel, tex0, tex1, in.shade, in.lodFrac, noiseVal, u);
        float3 cC = evalRgbMux(uint(u.rgbMux1[2]), texel, tex0, tex1, in.shade, in.lodFrac, noiseVal, u);
        float3 cD = evalRgbMux(uint(u.rgbMux1[3]), texel, tex0, tex1, in.shade, in.lodFrac, noiseVal, u);
        float  aA = evalAlphaMux(uint(u.alphaMux1[0]), texel, tex0, tex1, in.shade, in.lodFrac, noiseVal, u);
        float  aB = evalAlphaMux(uint(u.alphaMux1[1]), texel, tex0, tex1, in.shade, in.lodFrac, noiseVal, u);
        float  aC = evalAlphaMux(uint(u.alphaMux1[2]), texel, tex0, tex1, in.shade, in.lodFrac, noiseVal, u);
        float  aD = evalAlphaMux(uint(u.alphaMux1[3]), texel, tex0, tex1, in.shade, in.lodFrac, noiseVal, u);
        texel = float4((cA - cB) * cC + cD, (aA - aB) * aC + aD);
    }

    bool useAlpha = (u.flags & DRAW_FLAG_USE_ALPHA) != 0;
    if (useAlpha && (u.flags & DRAW_FLAG_TEXTURE_EDGE) != 0) {
        if (texel.w > 0.19) {
            texel.w = 1.0;
        } else {
            shouldDiscard = true;
            return float4(0.0);
        }
    }

    texel.xyz = clamp(wrap3(texel.xyz, -0.51, 1.51), 0.0, 1.0);
    texel.w   = clamp(wrap1(texel.w,   -0.51, 1.51), 0.0, 1.0);

    if ((u.flags & DRAW_FLAG_FOG) != 0) {
        texel.xyz = mix(texel.xyz, in.fog.xyz, in.fog.w);
    }

    if (useAlpha && (u.flags & DRAW_FLAG_NOISE) != 0) {
        texel.w *= round(saturate(noiseVal + texel.w - 0.5));
    }

    // Subtle emissive EDR neon boost on bright saturated cyber-track & laser highlights,
    // with smooth shoulder roll-off into [0, u.edrHeadroom] so highlights never clip when display headroom drops.
    if (u.edrHeadroom > 1.001) {
        float peak = max(texel.r, max(texel.g, texel.b));
        float trough = min(texel.r, min(texel.g, texel.b));
        float sat = clamp(peak - trough, 0.0, 1.0);
        float emissive = smoothstep(0.68, 1.0, clamp(peak, 0.0, 1.0)) * (0.50 + 0.50 * sat);
        float3 boosted = max(texel.rgb, float3(0.0)) * mix(1.0, u.edrHeadroom, emissive);
        float headroomSpan = max(u.edrHeadroom - 1.0, 1e-4);
        float3 over = max(boosted - float3(1.0), float3(0.0));
        texel.rgb = min(boosted, float3(1.0)) + headroomSpan * (over / (over + float3(headroomSpan)));
    } else {
        texel.rgb = clamp(texel.rgb, 0.0, 1.0);
    }

    if (useAlpha) {
        if ((u.flags & DRAW_FLAG_ALPHA_THRESHOLD) != 0 && texel.w < (8.0 / 256.0)) {
            shouldDiscard = true;
            return float4(0.0);
        }
        if ((u.flags & DRAW_FLAG_INVISIBLE) != 0) {
            texel.w = 0.0;
        }
        return texel;
    }
    return float4(texel.rgb, 1.0);
}

fragment float4 fast3dFragmentStandard(
    GPUVertexOut in [[stage_in]],
    constant GPUDrawUniforms& u [[buffer(0)]],
    texture2d<float> uTex0 [[texture(0)]],
    sampler uSmp0 [[sampler(0)]],
    texture2d<float> uTex1 [[texture(1)]],
    sampler uSmp1 [[sampler(1)]]
) {
    bool discardFrag = false;
    float4 c = evaluateFast3DPixel(in, u, uTex0, uSmp0, uTex1, uSmp1, discardFrag);
    if (discardFrag) discard_fragment();
    return c;
}

struct PrimDepthFragOut {
    float4 color [[color(0)]];
    float  depth [[depth(any)]];
};

fragment PrimDepthFragOut fast3dFragmentPrimDepth(
    GPUVertexOut in [[stage_in]],
    constant GPUDrawUniforms& u [[buffer(0)]],
    texture2d<float> uTex0 [[texture(0)]],
    sampler uSmp0 [[sampler(0)]],
    texture2d<float> uTex1 [[texture(1)]],
    sampler uSmp1 [[sampler(1)]]
) {
    bool discardFrag = false;
    float4 c = evaluateFast3DPixel(in, u, uTex0, uSmp0, uTex1, uSmp1, discardFrag);
    if (discardFrag) discard_fragment();
    PrimDepthFragOut out;
    out.color = c;
    out.depth = u.primDepth;
    return out;
}

// In-pass fullscreen / scissored depth+stencil clear quad
struct ClearVSOut {
    float4 position [[position]];
};

vertex ClearVSOut clearDepthStencilVS(uint vid [[vertex_id]], constant float& clearDepth [[buffer(0)]]) {
    ClearVSOut out;
    float2 uv = float2((vid << 1) & 2u, vid & 2u);
    out.position = float4(uv * 2.0 - 1.0, clearDepth, 1.0);
    return out;
}

fragment float4 clearDepthStencilFS() {
    return float4(0.0);
}

// Present / Blit quad for CAMetalLayer drawables (uvRect = x0, y0, uSpan, vSpan)
struct BlitVSOut {
    float4 position [[position]];
    float2 uv;
};

vertex BlitVSOut presentBlitVS(uint vid [[vertex_id]], constant float4& uvRect [[buffer(0)]]) {
    BlitVSOut out;
    float2 uv = float2((vid << 1) & 2u, vid & 2u);
    out.position = float4(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0, 0.0, 1.0);
    out.uv = uvRect.xy + uv * uvRect.zw;
    return out;
}

fragment float4 presentBlitFS(
    BlitVSOut in [[stage_in]],
    constant float& maxHeadroom [[buffer(0)]],
    texture2d<float> srcTex [[texture(0)]],
    sampler smp [[sampler(0)]]
) {
    float4 c = srcTex.sample(smp, in.uv);
    if (maxHeadroom > 1.001) {
        float span = max(maxHeadroom - 1.0, 1e-4);
        float3 base = clamp(c.rgb, 0.0, 1.0);
        float3 over = max(c.rgb - float3(1.0), float3(0.0));
        c.rgb = base + span * (over / (over + float3(span)));
    } else {
        c.rgb = clamp(c.rgb, 0.0, 1.0);
    }
    return c;
}

// Neon 3D Wireframe / Overlay shader (Ghost Bike hologram & Rear-View Mirror 3D threat corridor)
struct OverlayVSIn {
    float4 pos   [[attribute(0)]];
    float4 color [[attribute(1)]];
};

struct OverlayVSOut {
    float4 position [[position]];
    float4 color;
};

vertex OverlayVSOut overlayVS(OverlayVSIn in [[stage_in]]) {
    OverlayVSOut out;
    out.position = in.pos;
    out.color = in.color;
    return out;
}

fragment float4 overlayFS(OverlayVSOut in [[stage_in]]) {
    return in.color;
}
)MSL";

// ---------------------------------------------------------------------------
// Texture Cache Key & Entry
// ---------------------------------------------------------------------------
struct TexCacheKey {
    const uint8_t* texAddr = nullptr;
    const uint8_t* palAddr0 = nullptr;
    const uint8_t* palAddr1 = nullptr;
    uint32_t sizeBytes = 0;
    uint32_t loadedSizeBytes = 0;
    uint32_t fullLineBytes = 0;
    uint32_t lineBytes = 0;
    uint32_t tileLineSizeBytes = 0;
    uint16_t tileW = 0;
    uint16_t tileH = 0;
    uint8_t fmt = 0;
    uint8_t siz = 0;
    uint8_t paletteIdx = 0;
    uint8_t clampFlags = 0;

    bool operator==(const TexCacheKey& o) const noexcept {
        return texAddr == o.texAddr && palAddr0 == o.palAddr0 && palAddr1 == o.palAddr1 &&
               sizeBytes == o.sizeBytes && loadedSizeBytes == o.loadedSizeBytes &&
               fullLineBytes == o.fullLineBytes && lineBytes == o.lineBytes &&
               tileLineSizeBytes == o.tileLineSizeBytes && tileW == o.tileW && tileH == o.tileH &&
               fmt == o.fmt && siz == o.siz && paletteIdx == o.paletteIdx && clampFlags == o.clampFlags;
    }
};

struct TexCacheHasher {
    size_t operator()(const TexCacheKey& k) const noexcept {
        uintptr_t a = (uintptr_t)k.texAddr;
        size_t h = (size_t)(a ^ (a >> 5));
        h ^= ((size_t)k.fmt << 24) ^ ((size_t)k.siz << 20) ^ ((size_t)k.paletteIdx << 16) ^
             ((size_t)k.clampFlags << 12) ^ k.sizeBytes;
        h = (h * 0x9E3779B1u) ^ ((size_t)k.tileW << 16) ^ (size_t)k.tileH ^ k.tileLineSizeBytes;
        h = (h * 0x85EBCA77u) ^ k.loadedSizeBytes ^ (k.fullLineBytes << 7) ^ k.lineBytes;
        return h;
    }
};

struct CachedMetalTex {
    id<MTLTexture> texture = nil;
    uint64_t contentHash = 0;
    uint32_t width = 1;
    uint32_t height = 1;
    uint64_t lastUsedFrame = 0;
    std::shared_ptr<const Xg2TexAlpha> alpha;
};

uint64_t HashBytes64(const uint8_t* p, size_t n, uint64_t h) {
    if (!p || n == 0) return h;
    size_t i = 0;
    for (; i + 8 <= n; i += 8) {
        uint64_t w = 0;
        std::memcpy(&w, p + i, 8);
        h = (h ^ w) * 0x100000001B3ull;
        h ^= h >> 29;
    }
    for (; i < n; i++) {
        h = (h ^ p[i]) * 0x100000001B3ull;
    }
    return h ^ (h >> 32) ^ n;
}

inline void DecodeTlutEntry(uint16_t col16, bool ia16, uint8_t* out) {
    if (ia16) {
        out[0] = out[1] = out[2] = (uint8_t)(col16 >> 8);
        out[3] = (uint8_t)(col16 & 0xFFu);
        return;
    }
    out[0] = Scale5To8(col16 >> 11);
    out[1] = Scale5To8((col16 >> 6) & 0x1Fu);
    out[2] = Scale5To8((col16 >> 1) & 0x1Fu);
    out[3] = (col16 & 1u) ? 255u : 0u;
}

uint32_t EffectiveLineBytes(uint32_t lineSizeBytes, uint32_t fullLineBytes, uint32_t sizeBytes, uint32_t tileLineBytes) {
    if ((lineSizeBytes != sizeBytes || fullLineBytes != sizeBytes) && lineSizeBytes > 0) {
        return lineSizeBytes;
    }
    return tileLineBytes;
}

template <typename T>
T ReadMemAt(const uint8_t* base, size_t off) {
    T v{};
    std::memcpy(&v, base + off, sizeof(T));
    return v;
}

uint64_t NowSteadyNsec() {
    const auto d = std::chrono::steady_clock::now().time_since_epoch();
    return static_cast<uint64_t>(std::chrono::duration_cast<std::chrono::nanoseconds>(d).count());
}

} // namespace

// ---------------------------------------------------------------------------
// Global Fast:: hooks consumed by engine/xg2-decomp/port/src/flarez.cpp & ultra.cpp
// ---------------------------------------------------------------------------
namespace Fast {
bool gXg2WidePerspective = true;
float gXg2ScreenAspect = 4.0f / 3.0f;
bool gXg2DepthDiag = false;
float gXg2DepthSpots[128][2] = {};
int gXg2DepthSpotCount = -1;

float Xg2DepthAt(float px, float py, FILE* explain) {
    (void)explain;
    std::lock_guard<std::mutex> lk(gDepthMutex);
    float cur = 1.0f;
    for (const Xg2DepthTri& t : gPublishedDepthTris) {
        if (t.kind == 1 || t.kind == 2) {
            if (t.kind == 1 || (px >= t.minX && px < t.maxX && py >= t.minY && py < t.maxY)) {
                cur = t.z[0];
            }
            continue;
        }
        if (px < t.minX || px > t.maxX || py < t.minY || py > t.maxY) continue;
        if (px < t.clipX0 || px >= t.clipX1 || py < t.clipY0 || py >= t.clipY1) continue;

        const float area = (t.x[1] - t.x[0]) * (t.y[2] - t.y[0]) - (t.y[1] - t.y[0]) * (t.x[2] - t.x[0]);
        if (area == 0.0f) continue;

        const float w0 = (t.x[2] - t.x[1]) * (py - t.y[1]) - (t.y[2] - t.y[1]) * (px - t.x[1]);
        const float w1 = (t.x[0] - t.x[2]) * (py - t.y[2]) - (t.y[0] - t.y[2]) * (px - t.x[2]);
        const float w2 = (t.x[1] - t.x[0]) * (py - t.y[0]) - (t.y[1] - t.y[0]) * (px - t.x[0]);
        if (area > 0.0f ? (w0 < 0.0f || w1 < 0.0f || w2 < 0.0f) : (w0 > 0.0f || w1 > 0.0f || w2 > 0.0f)) {
            continue;
        }
        float z = (w0 * t.z[0] + w1 * t.z[1] + w2 * t.z[2]) / area;
        z = std::clamp(z, 0.0f, 1.0f);
        if (t.cut >= 0 && (size_t)t.cut < gPublishedDepthCuts.size()) {
            if (EvalDepthAlphaCutOut(gPublishedDepthCuts[(size_t)t.cut], w0, w1, w2, area)) {
                continue;
            }
        }
        if (t.test && !(z < cur)) continue;
        cur = z;
    }
    return cur;
}
} // namespace Fast

namespace {
std::mutex gGpuDepthCheckMutex;
std::vector<float> gPublishedGpuDepth;
uint32_t gPublishedGpuDepthW = 0;
uint32_t gPublishedGpuDepthH = 0;
uint32_t gPublishedGpuNativeW = 320;
uint32_t gPublishedGpuNativeH = 240;
float gPublishedGpuWideFactor = 1.0f;
} // namespace

extern "C" void GfxGetPixelDepthPrepare(float x, float y) {
    (void)x;
    (void)y;
}

extern "C" uint16_t GfxGetPixelDepth(float x, float y) {
    std::lock_guard<std::mutex> lk(gGpuDepthCheckMutex);
    if (!gPublishedGpuDepth.empty() && gPublishedGpuDepthW > 0 && gPublishedGpuDepthH > 0) {
        const float natW = (float)std::max<uint32_t>(1u, gPublishedGpuNativeW);
        const float natH = (float)std::max<uint32_t>(1u, gPublishedGpuNativeH);
        const float wf = std::max(1.0f, gPublishedGpuWideFactor);
        const float midX = 0.5f * natW;
        // flarez.cpp:189 always passes (zx + 0.5f, 239.0f - zy) regardless of nativeW/nativeH,
        // so zy in native N64 picture coords is always (239.0f - y), and its pixel center from the top is zy + 0.5f.
        const float rowFromTop = (239.0f - y) + 0.5f;
        const float normX = (midX + (x - midX) / wf) / natW;
        const float normY = rowFromTop / natH;
        const int px = std::clamp((int)(normX * (float)gPublishedGpuDepthW), 0, (int)gPublishedGpuDepthW - 1);
        const int py = std::clamp((int)(normY * (float)gPublishedGpuDepthH), 0, (int)gPublishedGpuDepthH - 1);
        const float d = std::clamp(gPublishedGpuDepth[(size_t)py * gPublishedGpuDepthW + (size_t)px], 0.0f, 1.0f);
        return (uint16_t)std::lround(d * 65532.0f);
    }
    float d = Fast::Xg2DepthAt(x, 239.0f - y + 0.5f, nullptr);
    d = std::clamp(d, 0.0f, 1.0f);
    return (uint16_t)std::lround(d * 65532.0f);
}

extern "C" void xg2_print_gfx_stack(void) {
    std::lock_guard<std::mutex> lk(gStackDiagMutex);
    for (auto it = gActiveDlStack.rbegin(); it != gActiveDlStack.rend(); ++it) {
        const GfxWord* c = *it;
        if (c) {
            std::fprintf(stderr, "    called from N64 %08X: %08X %08X\n",
                         xg2_pc_to_n64(c), c->w0, c->w1);
        }
    }
}

namespace xg2ios {

// ---------------------------------------------------------------------------
// MetalFast3DRenderer::Impl
// ---------------------------------------------------------------------------
struct MetalFast3DRenderer::Impl {
    static constexpr size_t kInFlightSlots = 3;
    static constexpr size_t kInitialVboBytes = 8u << 20;
    static constexpr uint32_t kRearMirrorW = 256;
    static constexpr uint32_t kRearMirrorH = 96;

    id<MTLDevice> device = nil;
    id<MTLCommandQueue> commandQueue = nil;
    dispatch_semaphore_t frameSemaphore = nil;
    bool ready = false;

    std::mutex layerMutex;
    __weak CAMetalLayer* primaryLayer = nil;
    __weak CAMetalLayer* secondaryLayer = nil;
    uint32_t primaryDrawableW = 852;
    uint32_t primaryDrawableH = 480;
    uint32_t secondaryDrawableW = 0;
    uint32_t secondaryDrawableH = 0;
    bool secondaryLayerActive = false;
    std::atomic<float> screenAspect{ 16.0f / 9.0f };
    std::atomic<float> fallbackAspect{ 16.0f / 9.0f };
    std::atomic<float> desiredGameAspect{ 16.0f / 9.0f };
    std::atomic<float> appliedGameAspect{ 4.0f / 3.0f };
    std::atomic<float> primaryEdrHeadroom{ 1.0f };
    std::atomic<uint64_t> primaryEdrLeaseUntilNs{ 0 };
    std::atomic<float> secondaryEdrHeadroom{ 1.0f };
    std::atomic<uint64_t> secondaryEdrLeaseUntilNs{ 0 };
    std::atomic<bool> player0ActivelyRacing{ false };
    std::mutex bikePosesMutex;
    std::array<XG2BikeWorldPose, 12> allBikePoses{};
    uint32_t allBikePoseCount = 0;
    uint32_t frameNativeW = kNativeWidth;
    uint32_t frameNativeH = kNativeHeight;
    float framePrimaryPaneAspect = 16.0f / 9.0f;
    float frameSecondaryPaneAspect = 16.0f / 9.0f;
    float frameAppliedGameAspect = 4.0f / 3.0f;
    bool frameSecondaryActive = false;

    // Precompiled pipeline set for both BGRA8Unorm (idx 0) and RGBA16Float EDR (idx 1)
    struct FormatPipelines {
        id<MTLRenderPipelineState> stdOpaque = nil;
        id<MTLRenderPipelineState> stdAlpha = nil;
        id<MTLRenderPipelineState> stdNoColor = nil;
        id<MTLRenderPipelineState> primOpaque = nil;
        id<MTLRenderPipelineState> primAlpha = nil;
        id<MTLRenderPipelineState> primNoColor = nil;
        id<MTLRenderPipelineState> clearDepthStencil = nil;
        id<MTLRenderPipelineState> presentBlit = nil;
        id<MTLRenderPipelineState> overlayAlpha = nil;
    };
    FormatPipelines pipelines[2]; // 0 = BGRA8Unorm, 1 = RGBA16Float

    // Depth-stencil states: [depthWrite 0..1][cmp 0=Always, 1=Less, 2=LessEqual, 3=Equal]
    id<MTLDepthStencilState> normalDS[2][4] = {};
    id<MTLDepthStencilState> decalMarkDS = nil;
    id<MTLDepthStencilState> decalDrawDS[2] = {};
    id<MTLDepthStencilState> clearBothDS = nil;
    id<MTLDepthStencilState> clearDepthOnlyDS = nil;
    id<MTLDepthStencilState> clearStencilOnlyDS = nil;

    // Cached sampler states: [linear 0..1][cms 0..3][cmt 0..3]
    id<MTLSamplerState> samplers[2][4][4] = {};
    id<MTLSamplerState> linearClampSampler = nil;
    id<MTLTexture> whiteFallbackTex = nil;

    // Triple-buffered dynamic vertex buffers
    id<MTLBuffer> vboPool[kInFlightSlots] = {};
    size_t vboSlot = 0;
    size_t vboOffset = 0;

    // Main offscreen render target (matches primary drawable size & format)
    id<MTLTexture> mainColorTex = nil;
    id<MTLTexture> mainDepthStencilTex = nil;
    uint32_t targetW = 640;
    uint32_t targetH = 480;
    MTLPixelFormat activeColorFormat = MTLPixelFormatBGRA8Unorm;

    // Secondary 256x96 Rear-View Mirror triple-buffered offscreen render targets & CPU snapshots for Player 1 (0) and Player 2 (1)
    id<MTLTexture> mirrorColorTex[2][kInFlightSlots] = {};
    id<MTLTexture> mirrorDepthTex[2] = { nil, nil };
    std::atomic<bool> extraRearMirrorEnabled[2] = { false, false };
    // Secondary Tabletop Co-Pilot / Tail-Gunner offscreen render target (when single-camera race is in 2P Tabletop)
    id<MTLTexture> secondaryCoPilotColorTex = nil;
    id<MTLTexture> secondaryCoPilotDepthTex = nil;
    uint32_t secondaryTargetW = 0;
    uint32_t secondaryTargetH = 0;
    MTLPixelFormat secondaryTargetFmt = MTLPixelFormatBGRA8Unorm;
    std::mutex mirrorImageMutex;
    CGImageRef latestMirrorImage[2] = { nullptr, nullptr };
    CGColorSpaceRef srgbColorSpace = nullptr;
    CGColorSpaceRef edrColorSpace = nullptr;

    // Per-frame kernel-verified readable VM address spans (populated via vm_region_64)
    std::vector<std::pair<uintptr_t, uintptr_t>> readableVmRanges;
    bool sawTopHalf3D = false;
    bool sawBottomHalf3D = false;
    bool sawLeftHalf3D = false;
    bool sawRightHalf3D = false;

    // Texture cache
    std::unordered_map<TexCacheKey, CachedMetalTex, TexCacheHasher> texCache;
    std::vector<uint8_t> texUploadScratch;
    uint64_t frameCounter = 0;

    // Active encoder state during display-list execution
    id<MTLRenderCommandEncoder> encoder = nil;
    uint32_t decalStencilRef = 0;
    std::vector<GPUVertex> batchVerts;
    GPUDrawUniforms pendingUniforms = {};
    id<MTLTexture> pendingTex[2] = { nil, nil };
    id<MTLSamplerState> pendingSmp[2] = { nil, nil };
    bool pendingDepthTest = false;
    bool pendingDepthMask = false;
    bool pendingDecal = false;
    bool pendingDecalPrim = false;
    bool pendingPrimDepth = false;
    bool pendingUseAlpha = false;
    MTLViewport currentMtlVp = { 0.0, 0.0, 640.0, 480.0, 0.0, 1.0 };
    MTLScissorRect currentMtlScissor = { 0, 0, 640, 480 };
    bool currentScissorEmpty = false;

    // Capture of primary race 3D perspective camera matrix & viewport for Ghost Bike hologram
    bool haveRaceCamera = false;
    float raceProjMatrix[4][4] = {};
    float raceClipScaleX = 1.0f;
    float raceClipScaleY = 1.0f;
    MTLViewport raceMtlViewport = { 0.0, 0.0, 640.0, 480.0, 0.0, 1.0 };

    // Per-frame CPU depth list (published atomically after DL completion)
    std::vector<Xg2DepthTri> workingDepthTris;
    std::vector<Xg2DepthCut> workingDepthCuts;

    // RSP & RDP interpreter state
    struct RSPState {
        float mvStack[16][4][4] = {};
        int mvDepth = 1;
        float pMatrix[4][4] = {};
        float mpMatrix[4][4] = {};
        N64LightDir lookat[2] = {};
        N64Light lights[kMaxLights + 1] = {};
        float lightCoeffs[kMaxLights][3] = {};
        float lookatCoeffs[2][3] = {};
        int numLights = 2;
        bool lightsChanged = true;
        uint32_t geometryMode = 0;
        int16_t fogMul = 0;
        int16_t fogOffset = 0;
        uint16_t texScaleS = 0xFFFF;
        uint16_t texScaleT = 0xFFFF;
        LoadedVtx verts[kMaxVertices + 4] = {};
    } rsp;

    struct TileDesc {
        uint8_t fmt = 0;
        uint8_t siz = 0;
        uint8_t cms = 0;
        uint8_t cmt = 0;
        uint8_t shifts = 0;
        uint8_t shiftt = 0;
        uint16_t uls = 0, ult = 0, lrs = 0, lrt = 0;
        uint16_t tmem = 0;
        uint32_t lineSizeBytes = 0;
        uint8_t palette = 0;
        uint8_t tmemIndex = 0;
    };

    struct LoadedTexSlot {
        const uint8_t* addr = nullptr;
        uint32_t origSizeBytes = 0;
        uint32_t sizeBytes = 0;
        uint32_t fullLineBytes = 0;
        uint32_t lineBytes = 0;
    };

    struct RDPState {
        uintptr_t segments[16] = {};
        const uint8_t* palettes[2] = { nullptr, nullptr };
        const uint8_t* paletteDramAddr[2] = { nullptr, nullptr };
        uint8_t paletteStaging[2][256] = {};
        uint64_t palHash = 0;
        bool palDirty = true;

        struct {
            const uint8_t* addr = nullptr;
            uint8_t fmt = 0;
            uint8_t siz = 0;
            uint32_t width = 1;
        } texToLoad;

        LoadedTexSlot loadedTex[2] = {};
        TileDesc tiles[8] = {};
        bool texChanged[2] = { true, true };
        uint8_t firstTile = 0;

        uint32_t otherModeL = 0;
        uint32_t otherModeH = 0;
        uint64_t combineMode = 0;
        uint8_t primLodFrac = 0;
        uint16_t primDepth = 0;
        RGBA8 envColor = { 255, 255, 255, 255 };
        RGBA8 primColor = { 255, 255, 255, 255 };
        RGBA8 fogColor = { 0, 0, 0, 255 };
        RGBA8 blendColor = { 0, 0, 0, 255 };
        RGBA8 fillColor = { 0, 0, 0, 255 };
        uint32_t fillRaw = 0;
        RGBA8 keyCenter = { 0, 0, 0, 255 };
        RGBA8 keyScale = { 0, 0, 0, 255 };
        int16_t convertK[6] = {};

        // N64 320x240 pixel space viewport & scissor
        float vpX = 0.0f, vpY = 0.0f, vpW = 320.0f, vpH = 240.0f;
        float vpTx = 160.0f, vpTy = 120.0f, vpSx = 160.0f, vpSy = 120.0f;
        bool vpFlipX = false;
        bool vpFlipY = false;

        float scX0 = 0.0f, scY0 = 0.0f, scX1 = 320.0f, scY1 = 240.0f;
        bool vpScissorDirty = true;

        void* zBufAddr = nullptr;
        void* colorImgAddr = nullptr;
        uint32_t rdpHalf1 = 0;
        uint32_t rdpHalf2 = 0;
    } rdp;

    CachedMetalTex* activeSlotTex[2] = { nullptr, nullptr };
    float currentEdrHeadroom = 1.0f;
    bool customOffscreenPass = false;
    bool customMirrorFlipCull = false;
    bool suppressCpuDepthRecording = false;
    id<MTLBuffer> gpuDepthReadbackBuf = nil;

    ~Impl() {
        for (int p = 0; p < 2; p++) {
            if (latestMirrorImage[p]) {
                CGImageRelease(latestMirrorImage[p]);
                latestMirrorImage[p] = nullptr;
            }
        }
        if (srgbColorSpace) {
            CGColorSpaceRelease(srgbColorSpace);
            srgbColorSpace = nullptr;
        }
        if (edrColorSpace) {
            CGColorSpaceRelease(edrColorSpace);
            edrColorSpace = nullptr;
        }
    }

    bool initMetal() {
        device = MTLCreateSystemDefaultDevice();
        if (!device) {
            std::fprintf(stderr, "[xg2-ios] fatal: MTLCreateSystemDefaultDevice returned nil\n");
            return false;
        }
        commandQueue = [device newCommandQueue];
        if (!commandQueue) return false;

        frameSemaphore = dispatch_semaphore_create(kInFlightSlots);
        if (!frameSemaphore) return false;
        srgbColorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        edrColorSpace = CGColorSpaceCreateWithName(kCGColorSpaceExtendedSRGB);
        if (!srgbColorSpace || !edrColorSpace) return false;
        texUploadScratch.resize(2048 * 2048 * 4);
        batchVerts.reserve(1024 * 3);
        readableVmRanges.reserve(32);

        for (size_t i = 0; i < kInFlightSlots; i++) {
            vboPool[i] = [device newBufferWithLength:kInitialVboBytes options:MTLResourceStorageModeShared];
            if (!vboPool[i] || !vboPool[i].contents) return false;
        }

        // 1x1 white fallback texture
        {
            MTLTextureDescriptor* td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                          width:1
                                                                                         height:1
                                                                                      mipmapped:NO];
            td.storageMode = MTLStorageModeShared;
            td.usage = MTLTextureUsageShaderRead;
            whiteFallbackTex = [device newTextureWithDescriptor:td];
            if (!whiteFallbackTex) return false;
            const uint8_t white[4] = { 255, 255, 255, 255 };
            [whiteFallbackTex replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:white bytesPerRow:4];
        }

        // Samplers
        auto addrMode = [](int cm) -> MTLSamplerAddressMode {
            switch (cm & 3) {
                case (TX_MIRROR | TX_WRAP):  return MTLSamplerAddressModeMirrorRepeat;
                case (TX_MIRROR | TX_CLAMP): return MTLSamplerAddressModeMirrorClampToEdge;
                case TX_CLAMP:               return MTLSamplerAddressModeClampToEdge;
                default:                     return MTLSamplerAddressModeRepeat;
            }
        };
        for (int lin = 0; lin < 2; lin++) {
            for (int cms = 0; cms < 4; cms++) {
                for (int cmt = 0; cmt < 4; cmt++) {
                    MTLSamplerDescriptor* sd = [[MTLSamplerDescriptor alloc] init];
                    sd.minFilter = lin ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
                    sd.magFilter = lin ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
                    sd.sAddressMode = addrMode(cms);
                    sd.tAddressMode = addrMode(cmt);
                    samplers[lin][cms][cmt] = [device newSamplerStateWithDescriptor:sd];
                }
            }
        }
        linearClampSampler = samplers[1][TX_CLAMP][TX_CLAMP];

        // Depth-stencil states
        const MTLCompareFunction kCmp[4] = {
            MTLCompareFunctionAlways,
            MTLCompareFunctionLess,
            MTLCompareFunctionLessEqual,
            MTLCompareFunctionEqual,
        };
        for (int mask = 0; mask < 2; mask++) {
            for (int c = 0; c < 4; c++) {
                MTLDepthStencilDescriptor* dd = [[MTLDepthStencilDescriptor alloc] init];
                dd.depthWriteEnabled = (mask != 0);
                dd.depthCompareFunction = kCmp[c];
                normalDS[mask][c] = [device newDepthStencilStateWithDescriptor:dd];
            }
        }
        {
            MTLDepthStencilDescriptor* markD = [[MTLDepthStencilDescriptor alloc] init];
            markD.depthWriteEnabled = NO;
            markD.depthCompareFunction = MTLCompareFunctionGreaterEqual;
            MTLStencilDescriptor* st = [[MTLStencilDescriptor alloc] init];
            st.stencilCompareFunction = MTLCompareFunctionAlways;
            st.stencilFailureOperation = MTLStencilOperationKeep;
            st.depthFailureOperation = MTLStencilOperationKeep;
            st.depthStencilPassOperation = MTLStencilOperationReplace;
            st.readMask = 0xFF;
            st.writeMask = 0xFF;
            markD.frontFaceStencil = st;
            markD.backFaceStencil = st;
            decalMarkDS = [device newDepthStencilStateWithDescriptor:markD];

            for (int mask = 0; mask < 2; mask++) {
                MTLDepthStencilDescriptor* drawD = [[MTLDepthStencilDescriptor alloc] init];
                drawD.depthWriteEnabled = (mask != 0);
                drawD.depthCompareFunction = MTLCompareFunctionLessEqual;
                MTLStencilDescriptor* dst = [[MTLStencilDescriptor alloc] init];
                dst.stencilCompareFunction = MTLCompareFunctionEqual;
                dst.stencilFailureOperation = MTLStencilOperationKeep;
                dst.depthFailureOperation = MTLStencilOperationKeep;
                dst.depthStencilPassOperation = MTLStencilOperationKeep;
                dst.readMask = 0xFF;
                dst.writeMask = 0x00;
                drawD.frontFaceStencil = dst;
                drawD.backFaceStencil = dst;
                decalDrawDS[mask] = [device newDepthStencilStateWithDescriptor:drawD];
            }
        }
        {
            MTLStencilDescriptor* repSt = [[MTLStencilDescriptor alloc] init];
            repSt.stencilCompareFunction = MTLCompareFunctionAlways;
            repSt.stencilFailureOperation = MTLStencilOperationReplace;
            repSt.depthFailureOperation = MTLStencilOperationReplace;
            repSt.depthStencilPassOperation = MTLStencilOperationReplace;
            repSt.readMask = 0xFF;
            repSt.writeMask = 0xFF;

            MTLDepthStencilDescriptor* bothD = [[MTLDepthStencilDescriptor alloc] init];
            bothD.depthWriteEnabled = YES;
            bothD.depthCompareFunction = MTLCompareFunctionAlways;
            bothD.frontFaceStencil = repSt;
            bothD.backFaceStencil = repSt;
            clearBothDS = [device newDepthStencilStateWithDescriptor:bothD];

            MTLDepthStencilDescriptor* dOnly = [[MTLDepthStencilDescriptor alloc] init];
            dOnly.depthWriteEnabled = YES;
            dOnly.depthCompareFunction = MTLCompareFunctionAlways;
            clearDepthOnlyDS = [device newDepthStencilStateWithDescriptor:dOnly];

            MTLDepthStencilDescriptor* sOnly = [[MTLDepthStencilDescriptor alloc] init];
            sOnly.depthWriteEnabled = NO;
            sOnly.depthCompareFunction = MTLCompareFunctionAlways;
            sOnly.frontFaceStencil = repSt;
            sOnly.backFaceStencil = repSt;
            clearStencilOnlyDS = [device newDepthStencilStateWithDescriptor:sOnly];
        }

        // Compile MSL shader library once at startup
        NSError* err = nil;
        id<MTLLibrary> lib = [device newLibraryWithSource:kMetalFast3DShaderSource options:nil error:&err];
        if (!lib) {
            std::fprintf(stderr, "[xg2-ios] fatal: Metal shader compile failed: %s\n",
                         err ? err.localizedDescription.UTF8String : "unknown");
            return false;
        }

        id<MTLFunction> fnFastVS   = [lib newFunctionWithName:@"fast3dVertex"];
        id<MTLFunction> fnFastFS   = [lib newFunctionWithName:@"fast3dFragmentStandard"];
        id<MTLFunction> fnPrimFS   = [lib newFunctionWithName:@"fast3dFragmentPrimDepth"];
        id<MTLFunction> fnClearVS  = [lib newFunctionWithName:@"clearDepthStencilVS"];
        id<MTLFunction> fnClearFS  = [lib newFunctionWithName:@"clearDepthStencilFS"];
        id<MTLFunction> fnBlitVS   = [lib newFunctionWithName:@"presentBlitVS"];
        id<MTLFunction> fnBlitFS   = [lib newFunctionWithName:@"presentBlitFS"];
        id<MTLFunction> fnOverVS   = [lib newFunctionWithName:@"overlayVS"];
        id<MTLFunction> fnOverFS   = [lib newFunctionWithName:@"overlayFS"];

        MTLVertexDescriptor* fastVD = [MTLVertexDescriptor vertexDescriptor];
        fastVD.attributes[0].format = MTLVertexFormatFloat4;
        fastVD.attributes[0].offset = offsetof(GPUVertex, pos);
        fastVD.attributes[0].bufferIndex = 0;
        fastVD.attributes[1].format = MTLVertexFormatFloat2;
        fastVD.attributes[1].offset = offsetof(GPUVertex, uv0);
        fastVD.attributes[1].bufferIndex = 0;
        fastVD.attributes[2].format = MTLVertexFormatFloat2;
        fastVD.attributes[2].offset = offsetof(GPUVertex, uv1);
        fastVD.attributes[2].bufferIndex = 0;
        fastVD.attributes[3].format = MTLVertexFormatFloat2;
        fastVD.attributes[3].offset = offsetof(GPUVertex, clamp0);
        fastVD.attributes[3].bufferIndex = 0;
        fastVD.attributes[4].format = MTLVertexFormatFloat2;
        fastVD.attributes[4].offset = offsetof(GPUVertex, clamp1);
        fastVD.attributes[4].bufferIndex = 0;
        fastVD.attributes[5].format = MTLVertexFormatFloat4;
        fastVD.attributes[5].offset = offsetof(GPUVertex, shade);
        fastVD.attributes[5].bufferIndex = 0;
        fastVD.attributes[6].format = MTLVertexFormatFloat4;
        fastVD.attributes[6].offset = offsetof(GPUVertex, fog);
        fastVD.attributes[6].bufferIndex = 0;
        fastVD.attributes[7].format = MTLVertexFormatFloat2;
        fastVD.attributes[7].offset = offsetof(GPUVertex, extra);
        fastVD.attributes[7].bufferIndex = 0;
        fastVD.layouts[0].stride = sizeof(GPUVertex);
        fastVD.layouts[0].stepFunction = MTLVertexStepFunctionPerVertex;

        MTLVertexDescriptor* overVD = [MTLVertexDescriptor vertexDescriptor];
        overVD.attributes[0].format = MTLVertexFormatFloat4;
        overVD.attributes[0].offset = offsetof(OverlayVertex, pos);
        overVD.attributes[0].bufferIndex = 0;
        overVD.attributes[1].format = MTLVertexFormatFloat4;
        overVD.attributes[1].offset = offsetof(OverlayVertex, color);
        overVD.attributes[1].bufferIndex = 0;
        overVD.layouts[0].stride = sizeof(OverlayVertex);
        overVD.layouts[0].stepFunction = MTLVertexStepFunctionPerVertex;

        const MTLPixelFormat kFormats[2] = { MTLPixelFormatBGRA8Unorm, MTLPixelFormatRGBA16Float };
        for (int fi = 0; fi < 2; fi++) {
            MTLPixelFormat pf = kFormats[fi];
            FormatPipelines& fp = pipelines[fi];

            auto makeFastPso = [&](id<MTLFunction> fs, bool alphaBlend, bool writeColor) -> id<MTLRenderPipelineState> {
                MTLRenderPipelineDescriptor* pd = [[MTLRenderPipelineDescriptor alloc] init];
                pd.vertexFunction = fnFastVS;
                pd.fragmentFunction = fs;
                pd.vertexDescriptor = fastVD;
                pd.colorAttachments[0].pixelFormat = pf;
                pd.colorAttachments[0].writeMask = writeColor ? MTLColorWriteMaskAll : MTLColorWriteMaskNone;
                if (alphaBlend && writeColor) {
                    pd.colorAttachments[0].blendingEnabled = YES;
                    pd.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
                    pd.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
                    pd.colorAttachments[0].rgbBlendOperation = MTLBlendOperationAdd;
                    pd.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorZero;
                    pd.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOne;
                    pd.colorAttachments[0].alphaBlendOperation = MTLBlendOperationAdd;
                } else {
                    pd.colorAttachments[0].blendingEnabled = NO;
                }
                pd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
                pd.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
                NSError* pErr = nil;
                id<MTLRenderPipelineState> pso = [device newRenderPipelineStateWithDescriptor:pd error:&pErr];
                if (!pso) {
                    std::fprintf(stderr, "[xg2-ios] pipeline build error: %s\n",
                                 pErr ? pErr.localizedDescription.UTF8String : "unknown");
                }
                return pso;
            };

            fp.stdOpaque   = makeFastPso(fnFastFS, false, true);
            fp.stdAlpha    = makeFastPso(fnFastFS, true,  true);
            fp.stdNoColor  = makeFastPso(fnFastFS, false, false);
            fp.primOpaque  = makeFastPso(fnPrimFS, false, true);
            fp.primAlpha   = makeFastPso(fnPrimFS, true,  true);
            fp.primNoColor = makeFastPso(fnPrimFS, false, false);

            {
                MTLRenderPipelineDescriptor* cd = [[MTLRenderPipelineDescriptor alloc] init];
                cd.vertexFunction = fnClearVS;
                cd.fragmentFunction = fnClearFS;
                cd.colorAttachments[0].pixelFormat = pf;
                cd.colorAttachments[0].writeMask = MTLColorWriteMaskNone;
                cd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
                cd.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
                fp.clearDepthStencil = [device newRenderPipelineStateWithDescriptor:cd error:&err];
            }
            {
                MTLRenderPipelineDescriptor* bd = [[MTLRenderPipelineDescriptor alloc] init];
                bd.vertexFunction = fnBlitVS;
                bd.fragmentFunction = fnBlitFS;
                bd.colorAttachments[0].pixelFormat = pf;
                fp.presentBlit = [device newRenderPipelineStateWithDescriptor:bd error:&err];
            }
            {
                MTLRenderPipelineDescriptor* od = [[MTLRenderPipelineDescriptor alloc] init];
                od.vertexFunction = fnOverVS;
                od.fragmentFunction = fnOverFS;
                od.vertexDescriptor = overVD;
                od.colorAttachments[0].pixelFormat = pf;
                od.colorAttachments[0].blendingEnabled = YES;
                od.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
                od.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
                od.colorAttachments[0].rgbBlendOperation = MTLBlendOperationAdd;
                od.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
                od.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
                od.colorAttachments[0].alphaBlendOperation = MTLBlendOperationAdd;
                od.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
                od.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
                fp.overlayAlpha = [device newRenderPipelineStateWithDescriptor:od error:&err];
            }
        }

        // Rear-View Mirror 256x96 triple-buffered offscreen targets for Player 1 & Player 2 (BGRA8Unorm shared for race-free CGImage readback)
        {
            MTLTextureDescriptor* mc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                          width:kRearMirrorW
                                                                                         height:kRearMirrorH
                                                                                      mipmapped:NO];
            mc.storageMode = MTLStorageModeShared;
            mc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            for (int p = 0; p < 2; p++) {
                for (size_t i = 0; i < kInFlightSlots; i++) {
                    mirrorColorTex[p][i] = [device newTextureWithDescriptor:mc];
                }
            }

            MTLTextureDescriptor* md = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8
                                                                                          width:kRearMirrorW
                                                                                         height:kRearMirrorH
                                                                                      mipmapped:NO];
            md.storageMode = MTLStorageModePrivate;
            md.usage = MTLTextureUsageRenderTarget;
            for (int p = 0; p < 2; p++) {
                mirrorDepthTex[p] = [device newTextureWithDescriptor:md];
            }
        }

        bool ok = (whiteFallbackTex != nil && linearClampSampler != nil &&
                   decalMarkDS != nil && decalDrawDS[0] != nil && decalDrawDS[1] != nil &&
                   clearBothDS != nil && clearDepthOnlyDS != nil && clearStencilOnlyDS != nil &&
                   mirrorDepthTex[0] != nil && mirrorDepthTex[1] != nil);
        for (size_t i = 0; i < kInFlightSlots; i++) {
            ok = ok && (vboPool[i] != nil && vboPool[i].contents != nullptr &&
                        mirrorColorTex[0][i] != nil && mirrorColorTex[1][i] != nil);
        }
        for (int lin = 0; lin < 2; lin++) {
            for (int cms = 0; cms < 4; cms++) {
                for (int cmt = 0; cmt < 4; cmt++) {
                    ok = ok && (samplers[lin][cms][cmt] != nil);
                }
            }
        }
        for (int mask = 0; mask < 2; mask++) {
            for (int c = 0; c < 4; c++) {
                ok = ok && (normalDS[mask][c] != nil);
            }
        }
        for (int fi = 0; fi < 2; fi++) {
            const FormatPipelines& fp = pipelines[fi];
            ok = ok && fp.stdOpaque != nil && fp.stdAlpha != nil && fp.stdNoColor != nil &&
                 fp.primOpaque != nil && fp.primAlpha != nil && fp.primNoColor != nil &&
                 fp.clearDepthStencil != nil && fp.presentBlit != nil && fp.overlayAlpha != nil;
        }
        ready = ok;
        return ok;
    }

    bool ensureMainTargets(uint32_t w, uint32_t h, MTLPixelFormat colorFmt) {
        w = std::max(64u, std::min(4096u, w));
        h = std::max(64u, std::min(4096u, h));
        const bool needColor = !mainColorTex
            || mainColorTex.width != w
            || mainColorTex.height != h
            || mainColorTex.pixelFormat != colorFmt;
        const bool needDepth = !mainDepthStencilTex
            || mainDepthStencilTex.width != w
            || mainDepthStencilTex.height != h;

        id<MTLTexture> candColor = mainColorTex;
        id<MTLTexture> candDepth = mainDepthStencilTex;

        if (needColor) {
            MTLTextureDescriptor* cd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:colorFmt
                                                                                          width:w
                                                                                         height:h
                                                                                      mipmapped:NO];
            cd.storageMode = MTLStorageModePrivate;
            cd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            candColor = [device newTextureWithDescriptor:cd];
            if (!candColor) return false;
        }
        if (needDepth) {
            MTLTextureDescriptor* dd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8
                                                                                          width:w
                                                                                         height:h
                                                                                      mipmapped:NO];
            dd.storageMode = MTLStorageModePrivate;
            dd.usage = MTLTextureUsageRenderTarget;
            candDepth = [device newTextureWithDescriptor:dd];
            if (!candDepth) return false;
        }

        mainColorTex = candColor;
        mainDepthStencilTex = candDepth;
        activeColorFormat = colorFmt;
        targetW = w;
        targetH = h;
        return mainColorTex != nil && mainDepthStencilTex != nil;
    }

    bool ensureSecondaryCoPilotTargets(uint32_t w, uint32_t h, MTLPixelFormat colorFmt) {
        w = std::max(64u, w);
        h = std::max(64u, h);
        if (w > 2048u || h > 2048u) {
            const double scale = std::min(2048.0 / (double)w, 2048.0 / (double)h);
            w = std::max(64u, std::min(2048u, (uint32_t)std::lround((double)w * scale)));
            h = std::max(64u, std::min(2048u, (uint32_t)std::lround((double)h * scale)));
        }
        const bool needColor = !secondaryCoPilotColorTex
            || secondaryCoPilotColorTex.width != w
            || secondaryCoPilotColorTex.height != h
            || secondaryCoPilotColorTex.pixelFormat != colorFmt;
        const bool needDepth = !secondaryCoPilotDepthTex
            || secondaryCoPilotDepthTex.width != w
            || secondaryCoPilotDepthTex.height != h;

        id<MTLTexture> candColor = secondaryCoPilotColorTex;
        id<MTLTexture> candDepth = secondaryCoPilotDepthTex;

        if (needColor) {
            MTLTextureDescriptor* cd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:colorFmt
                                                                                          width:w
                                                                                         height:h
                                                                                      mipmapped:NO];
            cd.storageMode = MTLStorageModePrivate;
            cd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            candColor = [device newTextureWithDescriptor:cd];
            if (!candColor) return false;
        }
        if (needDepth) {
            MTLTextureDescriptor* dd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8
                                                                                          width:w
                                                                                         height:h
                                                                                      mipmapped:NO];
            dd.storageMode = MTLStorageModePrivate;
            dd.usage = MTLTextureUsageRenderTarget;
            candDepth = [device newTextureWithDescriptor:dd];
            if (!candDepth) return false;
        }

        secondaryCoPilotColorTex = candColor;
        secondaryCoPilotDepthTex = candDepth;
        secondaryTargetFmt = colorFmt;
        secondaryTargetW = w;
        secondaryTargetH = h;
        return secondaryCoPilotColorTex != nil && secondaryCoPilotDepthTex != nil;
    }

    bool appendToVbo(const void* bytes, size_t byteCount, size_t& outOffset) {
        if (!bytes || byteCount == 0) return false;
        id<MTLBuffer> buf = vboPool[vboSlot];
        if (!buf || !buf.contents) return false;
        if (vboOffset + byteCount > buf.length) {
            const size_t newLen = std::max(buf.length * 2, vboOffset + byteCount + (4u << 20));
            id<MTLBuffer> grown = [device newBufferWithLength:newLen options:MTLResourceStorageModeShared];
            if (!grown || !grown.contents) {
                return false;
            }
            if (vboOffset > 0) {
                std::memcpy(grown.contents, buf.contents, vboOffset);
            }
            vboPool[vboSlot] = grown;
            buf = grown;
        }
        outOffset = vboOffset;
        std::memcpy((uint8_t*)buf.contents + outOffset, bytes, byteCount);
        vboOffset = (vboOffset + byteCount + 15u) & ~size_t(15u);
        return true;
    }

    // -----------------------------------------------------------------------
    // Address Resolution, Readable VM Span Bounds & Matrix Helpers
    // -----------------------------------------------------------------------
    size_t readableBytesFrom(const void* ptr, size_t minWanted = 8) {
        if (!ptr) return 0;
        const uintptr_t addr = (uintptr_t)ptr;
        if (addr < 0x100000000ULL) return 0;

        for (const auto& r : readableVmRanges) {
            if (addr >= r.first && addr < r.second) {
                const size_t avail = r.second - addr;
                if (avail >= minWanted) return avail;
            }
        }

        uintptr_t probe = addr;
        uintptr_t regionStart = 0;
        uintptr_t regionEnd = 0;
        for (int hop = 0; hop < 8; hop++) {
            vm_address_t raddr = (vm_address_t)probe;
            vm_size_t rsize = 0;
            vm_region_basic_info_data_64_t binfo = {};
            mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
            mach_port_t obj = MACH_PORT_NULL;
            const kern_return_t kr = vm_region_64(
                mach_task_self(), &raddr, &rsize, VM_REGION_BASIC_INFO_64,
                (vm_region_info_t)&binfo, &count, &obj
            );
            if (obj != MACH_PORT_NULL) {
                mach_port_deallocate(mach_task_self(), obj);
            }
            if (kr != KERN_SUCCESS || rsize == 0) break;
            const uintptr_t lo = (uintptr_t)raddr;
            const uintptr_t hi = lo + (uintptr_t)rsize;
            if ((binfo.protection & VM_PROT_READ) == 0 || probe < lo || probe >= hi) {
                break;
            }
            if (hop == 0) {
                regionStart = lo;
            }
            regionEnd = hi;
            if (regionEnd - addr >= minWanted) {
                break;
            }
            probe = regionEnd;
        }

        if (regionEnd <= addr) return 0;
        bool merged = false;
        for (auto& r : readableVmRanges) {
            if (regionStart <= r.second && regionEnd >= r.first) {
                r.first = std::min(r.first, regionStart);
                r.second = std::max(r.second, regionEnd);
                merged = true;
                break;
            }
        }
        if (!merged) {
            if (readableVmRanges.size() >= 64) {
                readableVmRanges.clear();
            }
            readableVmRanges.emplace_back(regionStart, regionEnd);
        }
        return regionEnd - addr;
    }

    void* segAddr(uint32_t w1) const {
        if (w1 == 0) return nullptr;
        if (w1 < 0x10000000u) {
            const uint32_t seg = (w1 >> 24) & 0x0Fu;
            if (rdp.segments[seg] == 0) {
                return xg2_n64_to_pc(0x80000000u | (w1 & 0x00FFFFFFu));
            }
            return (void*)(rdp.segments[seg] + (uintptr_t)(w1 & 0x00FFFFFFu));
        }
        if (w1 >= 0x80000000u && w1 < 0x80800000u) {
            return xg2_n64_to_pc(w1);
        }
#ifdef __aarch64__
        if (w1 >= 0x80000000u) {
            return (void*)(g_xg2_ptr_base + (uintptr_t)w1);
        }
#endif
        return nullptr;
    }

    std::pair<void*, size_t> segAddrSpan(uint32_t w1, size_t minWanted = 8) {
        void* p = segAddr(w1);
        if (!p) return { nullptr, 0 };
        return { p, readableBytesFrom(p, minWanted) };
    }

    static void mtxIdentity(float m[4][4]) {
        std::memset(m, 0, sizeof(float) * 16);
        m[0][0] = m[1][1] = m[2][2] = m[3][3] = 1.0f;
    }

    static void mtxMul(float res[4][4], const float a[4][4], const float b[4][4]) {
        float tmp[4][4];
        for (int i = 0; i < 4; i++) {
            for (int j = 0; j < 4; j++) {
                tmp[i][j] = a[i][0] * b[0][j] + a[i][1] * b[1][j] + a[i][2] * b[2][j] + a[i][3] * b[3][j];
            }
        }
        std::memcpy(res, tmp, sizeof(tmp));
    }

    static void transposedMtxMul3(float res[3], const float a[3], const float b[4][4]) {
        res[0] = a[0] * b[0][0] + a[1] * b[0][1] + a[2] * b[0][2];
        res[1] = a[0] * b[1][0] + a[1] * b[1][1] + a[2] * b[1][2];
        res[2] = a[0] * b[2][0] + a[1] * b[2][1] + a[2] * b[2][2];
    }

    static void normalize3(float v[3]) {
        const float s = std::sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]);
        if (s > 1e-8f) {
            v[0] /= s;
            v[1] /= s;
            v[2] /= s;
        }
    }

    void calcNormalDir(const N64LightDir* light, float coeffs[3]) const {
        const float dir[3] = { light->dir[0] / 127.0f, light->dir[1] / 127.0f, light->dir[2] / 127.0f };
        const int top = std::max(0, rsp.mvDepth - 1);
        transposedMtxMul3(coeffs, dir, rsp.mvStack[top]);
        normalize3(coeffs);
    }

    float adjXForAspect(float x) const {
        const float aspect = std::max(4.0f / 3.0f, frameAppliedGameAspect);
        if (aspect <= 4.0f / 3.0f) return x;
        return x * (4.0f / 3.0f) / aspect;
    }

    void computePerspectiveClipScale(float& outScaleX, float& outScaleY) const {
        if (customOffscreenPass) {
            outScaleX = 1.0f;
            outScaleY = 1.0f;
            return;
        }
        const float fnW = (float)std::max<uint32_t>(1u, frameNativeW);
        const float fnH = (float)std::max<uint32_t>(1u, frameNativeH);
        const bool isTopBottom3D =
            (rdp.vpH > 0.16f * fnH && rdp.vpH <= 0.59f * fnH && rdp.vpW >= 0.625f * fnW &&
             (rdp.vpY < 0.25f * fnH || rdp.vpY >= 0.41f * fnH));
        const bool isLeftRight3D =
            (rdp.vpW > 0.125f * fnW && rdp.vpW <= 0.57f * fnW && rdp.vpH >= 0.75f * fnH &&
             (rdp.vpX < 0.25f * fnW || rdp.vpX >= 0.43f * fnW));
        const bool frameSplitTB = isTopBottom3D || sawTopHalf3D || sawBottomHalf3D;
        const bool frameSplitLR = !frameSplitTB && (isLeftRight3D || sawLeftHalf3D || sawRightHalf3D);

        // Extract the exact camera aspect built into THIS display list's combined View * Projection matrix
        // (V's upper 3x3 is orthonormal, so ||col1_3|| / ||col0_3|| == cot / (cot / camAspect) == camAspect).
        const float col0Norm = std::sqrt(
            rsp.pMatrix[0][0] * rsp.pMatrix[0][0] +
            rsp.pMatrix[1][0] * rsp.pMatrix[1][0] +
            rsp.pMatrix[2][0] * rsp.pMatrix[2][0]
        );
        const float col1Norm = std::sqrt(
            rsp.pMatrix[0][1] * rsp.pMatrix[0][1] +
            rsp.pMatrix[1][1] * rsp.pMatrix[1][1] +
            rsp.pMatrix[2][1] * rsp.pMatrix[2][1]
        );

        const float gameAsp = std::max(4.0f / 3.0f, frameAppliedGameAspect);
        const float camAspect = (col0Norm > 1e-5f && col1Norm > 1e-5f)
            ? (col1Norm / col0Norm)
            : (isTopBottom3D ? (2.0f * gameAsp) : (isLeftRight3D ? (0.5f * gameAsp) : gameAsp));

        // Compute the true on-screen physical pixel aspect of ANY N64 sub-viewport (full 320x240 / 448x336 / 192x144,
        // 2P split half, or stock inset such as the L-button rear-view window) after setViewport and presentBlit UV cropping.
        const float vpCenterX = rdp.vpX + 0.5f * rdp.vpW;
        const float vpCenterY = rdp.vpY + 0.5f * rdp.vpH;
        bool onSecondaryPane = false;
        if (frameSecondaryActive) {
            if (frameSplitTB && vpCenterY >= 0.5f * fnH) {
                onSecondaryPane = true;
            } else if (frameSplitLR && vpCenterX >= 0.5f * fnW) {
                onSecondaryPane = true;
            }
        }
        const float paneAspect = onSecondaryPane ? frameSecondaryPaneAspect : framePrimaryPaneAspect;
        const float cropUvW = frameSplitLR ? 0.5f : 1.0f;
        const float cropUvH = frameSplitTB ? 0.5f : 1.0f;
        const float safeVpW = std::max(1.0f, std::fabs(rdp.vpW));
        const float safeVpH = std::max(1.0f, std::fabs(rdp.vpH));
        const float normPhysicalW = (safeVpW / fnW) / cropUvW;
        const float normPhysicalH = (safeVpH / fnH) / cropUvH;
        const float destAspect = paneAspect * (normPhysicalW / normPhysicalH);

        const float ratio = (camAspect > 0.05f && destAspect > 0.05f) ? (destAspect / camAspect) : 1.0f;
        if (ratio < 0.9999f) {
            outScaleX = 1.0f;
            outScaleY = ratio;
        } else if (ratio > 1.0001f) {
            outScaleX = 1.0f / ratio;
            outScaleY = 1.0f;
        } else {
            outScaleX = 1.0f;
            outScaleY = 1.0f;
        }
    }

    void updateFrameNativeResolution(uint32_t cimgW) {
        if (cimgW != 192u && cimgW != 320u && cimgW != 448u) {
            return;
        }
        const uint32_t cimgH = (cimgW * 240u) / 320u;
        if (cimgW == frameNativeW && cimgH == frameNativeH) {
            return;
        }
        const float prevW = (float)frameNativeW;
        const float prevH = (float)frameNativeH;
        frameNativeW = cimgW;
        frameNativeH = cimgH;
        const float fnW = (float)frameNativeW;
        const float fnH = (float)frameNativeH;
        if (rdp.vpX == 0.0f && rdp.vpY == 0.0f && rdp.vpW == prevW && rdp.vpH == prevH) {
            rdp.vpW = fnW;
            rdp.vpH = fnH;
            rdp.vpTx = 0.5f * fnW;
            rdp.vpTy = 0.5f * fnH;
            rdp.vpSx = 0.5f * fnW;
            rdp.vpSy = 0.5f * fnH;
        }
        if (rdp.scX0 == 0.0f && rdp.scY0 == 0.0f && rdp.scX1 == prevW && rdp.scY1 == prevH) {
            rdp.scX1 = fnW;
            rdp.scY1 = fnH;
        }
        rdp.vpScissorDirty = true;
    }

    void resetSpStateForFrame() {
        frameNativeW = kNativeWidth;
        frameNativeH = kNativeHeight;
        if (const auto* pNativeW = reinterpret_cast<const int32_t*>(xg2_n64_to_pc(0x8017CA44u))) {
            int32_t gameW = 0;
            std::memcpy(&gameW, pNativeW, sizeof(int32_t));
            if (gameW == 192 || gameW == 320 || gameW == 448) {
                frameNativeW = static_cast<uint32_t>(gameW);
                frameNativeH = (frameNativeW * 240u) / 320u;
            }
        }
        const float fnW = (float)frameNativeW;
        const float fnH = (float)frameNativeH;

        rsp.mvDepth = 1;
        mtxIdentity(rsp.mvStack[0]);
        mtxIdentity(rsp.pMatrix);
        mtxIdentity(rsp.mpMatrix);
        rsp.numLights = 2;
        rsp.lightsChanged = true;
        rsp.geometryMode = 0;
        rsp.fogMul = 0;
        rsp.fogOffset = 0;
        rsp.lookat[0].dir[0] = 0;   rsp.lookat[0].dir[1] = 127; rsp.lookat[0].dir[2] = 0;
        rsp.lookat[1].dir[0] = 127; rsp.lookat[1].dir[1] = 0;   rsp.lookat[1].dir[2] = 0;
        calcNormalDir(&rsp.lookat[0], rsp.lookatCoeffs[0]);
        calcNormalDir(&rsp.lookat[1], rsp.lookatCoeffs[1]);

        rdp.vpX = 0.0f;  rdp.vpY = 0.0f;  rdp.vpW = fnW; rdp.vpH = fnH;
        rdp.vpTx = 0.5f * fnW; rdp.vpTy = 0.5f * fnH; rdp.vpSx = 0.5f * fnW; rdp.vpSy = 0.5f * fnH;
        rdp.vpFlipX = false;
        rdp.vpFlipY = false;
        rdp.scX0 = 0.0f; rdp.scY0 = 0.0f; rdp.scX1 = fnW; rdp.scY1 = fnH;
        rdp.vpScissorDirty = true;
        currentScissorEmpty = false;
        rdp.texChanged[0] = true;
        rdp.texChanged[1] = true;
        activeSlotTex[0] = nullptr;
        activeSlotTex[1] = nullptr;
        haveRaceCamera = false;
        sawTopHalf3D = false;
        sawBottomHalf3D = false;
        sawLeftHalf3D = false;
        sawRightHalf3D = false;
    }

    // -----------------------------------------------------------------------
    // Batch Flushing & In-Pass Clears
    // -----------------------------------------------------------------------
    void applyViewportAndScissorToEncoder() {
        if (!encoder) return;
        const float sx = (float)targetW / (float)std::max<uint32_t>(1u, frameNativeW);
        const float sy = (float)targetH / (float)std::max<uint32_t>(1u, frameNativeH);

        const double vx = (double)(rdp.vpX * sx);
        const double vy = (double)(rdp.vpY * sy);
        const double vw = std::max(1.0, (double)(rdp.vpW * sx));
        const double vh = std::max(1.0, (double)(rdp.vpH * sy));
        currentMtlVp = { vx, vy, vw, vh, 0.0, 1.0 };
        [encoder setViewport:currentMtlVp];

        const int scX0 = std::max(0, std::min<int>((int)std::floor(rdp.scX0 * sx), (int)targetW));
        const int scY0 = std::max(0, std::min<int>((int)std::floor(rdp.scY0 * sy), (int)targetH));
        const int scX1 = std::max(scX0, std::min<int>((int)std::ceil(rdp.scX1 * sx), (int)targetW));
        const int scY1 = std::max(scY0, std::min<int>((int)std::ceil(rdp.scY1 * sy), (int)targetH));
        if (scX1 <= scX0 || scY1 <= scY0 || targetW == 0 || targetH == 0) {
            currentScissorEmpty = true;
        } else {
            currentScissorEmpty = false;
            currentMtlScissor = {
                (NSUInteger)scX0,
                (NSUInteger)scY0,
                (NSUInteger)(scX1 - scX0),
                (NSUInteger)(scY1 - scY0)
            };
            [encoder setScissorRect:currentMtlScissor];
        }
        rdp.vpScissorDirty = false;
    }

    void clearDepthStencilInPass(float n64X0, float n64Y0, float n64X1, float n64Y1,
                                 bool fullTarget, bool clearDepth, float depthVal,
                                 bool clearStencil, uint32_t stencilVal) {
        flushBatch();
        if (!encoder) return;

        const int fmtIdx = (activeColorFormat == MTLPixelFormatRGBA16Float) ? 1 : 0;
        id<MTLRenderPipelineState> clearPso = pipelines[fmtIdx].clearDepthStencil;
        if (!clearPso) return;

        MTLScissorRect sc;
        if (fullTarget) {
            sc = { 0, 0, targetW, targetH };
        } else {
            const float sx = (float)targetW / (float)std::max<uint32_t>(1u, frameNativeW);
            const float sy = (float)targetH / (float)std::max<uint32_t>(1u, frameNativeH);
            int x0 = std::max(0, std::min<int>((int)std::floor(n64X0 * sx), (int)targetW));
            int y0 = std::max(0, std::min<int>((int)std::floor(n64Y0 * sy), (int)targetH));
            int x1 = std::max(x0, std::min<int>((int)std::ceil(n64X1 * sx), (int)targetW));
            int y1 = std::max(y0, std::min<int>((int)std::ceil(n64Y1 * sy), (int)targetH));
            if (x1 <= x0 || y1 <= y0) return;
            sc = { (NSUInteger)x0, (NSUInteger)y0, (NSUInteger)(x1 - x0), (NSUInteger)(y1 - y0) };
        }

        MTLViewport fullVp = { 0.0, 0.0, (double)targetW, (double)targetH, 0.0, 1.0 };
        [encoder setViewport:fullVp];
        [encoder setScissorRect:sc];
        [encoder setCullMode:MTLCullModeNone];
        [encoder setDepthBias:0.0f slopeScale:0.0f clamp:0.0f];
        [encoder setRenderPipelineState:clearPso];

        if (clearDepth && clearStencil) {
            [encoder setDepthStencilState:clearBothDS];
            [encoder setStencilReferenceValue:stencilVal];
        } else if (clearDepth) {
            [encoder setDepthStencilState:clearDepthOnlyDS];
        } else {
            [encoder setDepthStencilState:clearStencilOnlyDS];
            [encoder setStencilReferenceValue:stencilVal];
        }

        float clamped = std::clamp(depthVal, 0.0f, 1.0f);
        [encoder setVertexBytes:&clamped length:sizeof(float) atIndex:0];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];

        if (fullTarget && clearStencil && stencilVal == 0) {
            decalStencilRef = 0;
        }
        applyViewportAndScissorToEncoder();
    }

    void flushBatch() {
        if (batchVerts.empty() || !encoder || currentScissorEmpty) {
            batchVerts.clear();
            return;
        }

        const size_t vertCount = batchVerts.size();
        size_t vboOff = 0;
        const bool uploaded = appendToVbo(batchVerts.data(), vertCount * sizeof(GPUVertex), vboOff);
        batchVerts.clear();
        if (!uploaded) {
            return;
        }

        const int fmtIdx = (activeColorFormat == MTLPixelFormatRGBA16Float) ? 1 : 0;
        const FormatPipelines& fp = pipelines[fmtIdx];

        [encoder setCullMode:MTLCullModeNone];
        [encoder setDepthClipMode:MTLDepthClipModeClamp];
        [encoder setVertexBuffer:vboPool[vboSlot] offset:vboOff atIndex:0];
        [encoder setFragmentBytes:&pendingUniforms length:sizeof(GPUDrawUniforms) atIndex:0];
        [encoder setFragmentTexture:(pendingTex[0] ? pendingTex[0] : whiteFallbackTex) atIndex:0];
        [encoder setFragmentSamplerState:(pendingSmp[0] ? pendingSmp[0] : linearClampSampler) atIndex:0];
        [encoder setFragmentTexture:(pendingTex[1] ? pendingTex[1] : whiteFallbackTex) atIndex:1];
        [encoder setFragmentSamplerState:(pendingSmp[1] ? pendingSmp[1] : linearClampSampler) atIndex:1];

        const bool twoPassDecal = pendingDecal && pendingDepthTest && !pendingDecalPrim;
        if (twoPassDecal) {
            if (++decalStencilRef > 255) {
                // Reset stencil buffer without disturbing depth
                const int fmtI = (activeColorFormat == MTLPixelFormatRGBA16Float) ? 1 : 0;
                MTLViewport fullVp = { 0.0, 0.0, (double)targetW, (double)targetH, 0.0, 1.0 };
                MTLScissorRect fullSc = { 0, 0, targetW, targetH };
                [encoder setViewport:fullVp];
                [encoder setScissorRect:fullSc];
                [encoder setRenderPipelineState:pipelines[fmtI].clearDepthStencil];
                [encoder setDepthStencilState:clearStencilOnlyDS];
                [encoder setStencilReferenceValue:0];
                float dummyZ = 1.0f;
                [encoder setVertexBytes:&dummyZ length:sizeof(float) atIndex:0];
                [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                applyViewportAndScissorToEncoder();
                [encoder setVertexBuffer:vboPool[vboSlot] offset:vboOff atIndex:0];
                [encoder setFragmentBytes:&pendingUniforms length:sizeof(GPUDrawUniforms) atIndex:0];
                [encoder setFragmentTexture:(pendingTex[0] ? pendingTex[0] : whiteFallbackTex) atIndex:0];
                [encoder setFragmentSamplerState:(pendingSmp[0] ? pendingSmp[0] : linearClampSampler) atIndex:0];
                [encoder setFragmentTexture:(pendingTex[1] ? pendingTex[1] : whiteFallbackTex) atIndex:1];
                [encoder setFragmentSamplerState:(pendingSmp[1] ? pendingSmp[1] : linearClampSampler) atIndex:1];
                decalStencilRef = 1;
            }

            const float markSlope = std::max(2.0f, 2.0f * (float)targetH / 240.0f);
            [encoder setStencilReferenceValue:decalStencilRef];
            [encoder setRenderPipelineState:(pendingPrimDepth ? fp.primNoColor : fp.stdNoColor)];
            [encoder setDepthStencilState:decalMarkDS];
            [encoder setDepthBias:512.0f slopeScale:markSlope clamp:0.0f];
            [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:vertCount];

            id<MTLRenderPipelineState> colorPso = pendingPrimDepth
                ? (pendingUseAlpha ? fp.primAlpha : fp.primOpaque)
                : (pendingUseAlpha ? fp.stdAlpha  : fp.stdOpaque);
            [encoder setRenderPipelineState:colorPso];
            [encoder setDepthStencilState:decalDrawDS[pendingDepthMask ? 1 : 0]];
            [encoder setDepthBias:0.0f slopeScale:-2.0f clamp:0.0f];
            [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:vertCount];
            [encoder setDepthBias:0.0f slopeScale:0.0f clamp:0.0f];
        } else {
            int cmpIdx = 0;
            if (pendingDepthTest) {
                cmpIdx = pendingDecalPrim ? 3 : (pendingDecal ? 2 : 1);
            }
            [encoder setDepthStencilState:normalDS[pendingDepthMask ? 1 : 0][cmpIdx]];
            [encoder setDepthBias:0.0f slopeScale:(pendingDecal ? -2.0f : 0.0f) clamp:0.0f];
            id<MTLRenderPipelineState> colorPso = pendingPrimDepth
                ? (pendingUseAlpha ? fp.primAlpha : fp.primOpaque)
                : (pendingUseAlpha ? fp.stdAlpha  : fp.stdOpaque);
            [encoder setRenderPipelineState:colorPso];
            [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:vertCount];
            if (pendingDecal) {
                [encoder setDepthBias:0.0f slopeScale:0.0f clamp:0.0f];
            }
        }
    }

    // -----------------------------------------------------------------------
    // Texture Decoding & Caching (RGBA16/32, CI4/8, IA4/8/16, I4/8)
    // -----------------------------------------------------------------------
    void importTextureSlot(int slot, uint32_t tileIdx) {
        const TileDesc& tt = rdp.tiles[tileIdx & 7u];
        uint8_t fmt = tt.fmt;
        const uint8_t siz = tt.siz;
        if (fmt == IM_FMT_RGBA && (siz == IM_SIZ_4b || siz == IM_SIZ_8b)) {
            fmt = ((rdp.otherModeH & (3u << MDSFT_TEXTLUT)) != TT_NONE) ? IM_FMT_CI : IM_FMT_I;
        }

        uint32_t tmemIdx = tt.tmemIndex;
        const uint8_t* origAddr = rdp.loadedTex[tmemIdx].addr;
        uint32_t origSizeBytes = rdp.loadedTex[tmemIdx].origSizeBytes;
        if (!origAddr) {
            const uint32_t other = tmemIdx ^ 1u;
            origAddr = rdp.loadedTex[other].addr;
            if (!origAddr) {
                activeSlotTex[slot] = nullptr;
                return;
            }
            tmemIdx = other;
            origSizeBytes = rdp.loadedTex[other].origSizeBytes;
        }
        if (tt.lineSizeBytes == 0 || rdp.loadedTex[tmemIdx].sizeBytes == 0 || origSizeBytes == 0) {
            activeSlotTex[slot] = nullptr;
            return;
        }

        const LoadedTexSlot& lt = rdp.loadedTex[tmemIdx];
        const uint32_t sizeBytes = lt.sizeBytes;
        uint32_t fullLine = lt.fullLineBytes;
        const uint32_t lineBytes = lt.lineBytes;

        const uint32_t rowLen = (lineBytes > 0) ? lineBytes : origSizeBytes;
        const uint32_t rowStride = (fullLine > 0) ? fullLine : rowLen;
        const uint32_t rowCount = (rowLen > 0) ? (sizeBytes / rowLen) : 0;
        const bool isStridedTile = (rowCount > 1 && rowStride > rowLen);
        const size_t requiredSpan = isStridedTile
            ? ((size_t)(rowCount - 1) * (size_t)rowStride + (size_t)rowLen)
            : (size_t)std::max(origSizeBytes, sizeBytes);

        const size_t availTexBytes = readableBytesFrom(origAddr, requiredSpan);
        if (requiredSpan == 0 || availTexBytes < requiredSpan) {
            activeSlotTex[slot] = nullptr;
            return;
        }

        const uint32_t tileW = (tt.lrs >= tt.uls) ? ((uint32_t)(tt.lrs - tt.uls + 4) / 4u) : 0u;
        const uint32_t tileH = (tt.lrt >= tt.ult) ? ((uint32_t)(tt.lrt - tt.ult + 4) / 4u) : 0u;
        const bool clampS = (tt.cms & TX_CLAMP) != 0;
        const bool clampT = (tt.cmt & TX_CLAMP) != 0;

        const uint8_t palIdx = tt.palette;
        TexCacheKey key;
        key.texAddr = origAddr;
        key.sizeBytes = origSizeBytes;
        key.loadedSizeBytes = sizeBytes;
        key.fullLineBytes = fullLine;
        key.lineBytes = lineBytes;
        key.tileLineSizeBytes = tt.lineSizeBytes;
        key.tileW = (uint16_t)std::min<uint32_t>(tileW, 0xFFFFu);
        key.tileH = (uint16_t)std::min<uint32_t>(tileH, 0xFFFFu);
        key.fmt = fmt;
        key.siz = siz;
        key.paletteIdx = palIdx;
        key.clampFlags = (uint8_t)((clampS ? 1u : 0u) | (clampT ? 2u : 0u));
        if (fmt == IM_FMT_CI) {
            if (siz == IM_SIZ_4b) {
                const uint8_t palSlot = (palIdx / 8) & 1u;
                key.palAddr0 = (palSlot == 0) ? rdp.paletteDramAddr[0] : nullptr;
                key.palAddr1 = (palSlot == 1) ? rdp.paletteDramAddr[1] : nullptr;
            } else {
                key.palAddr0 = rdp.paletteDramAddr[0];
                key.palAddr1 = rdp.paletteDramAddr[1];
            }
        }

        uint64_t contentHash = 0x9E3779B97F4A7C15ull ^ ((uint64_t)rowStride << 32) ^ (uint64_t)rowLen;
        if (isStridedTile) {
            for (uint32_t r = 0; r < rowCount; r++) {
                contentHash = HashBytes64(origAddr + (size_t)r * (size_t)rowStride, rowLen, contentHash);
            }
        } else {
            contentHash = HashBytes64(origAddr, origSizeBytes, contentHash);
        }
        if (fmt == IM_FMT_CI) {
            if (siz == IM_SIZ_4b) {
                const uint8_t* p4 = rdp.palettes[(palIdx / 8) & 1u];
                if (!p4 || readableBytesFrom(p4, 256) < 256) p4 = rdp.paletteStaging[(palIdx / 8) & 1u];
                contentHash = HashBytes64(p4 + (palIdx % 8) * 32, 32, contentHash);
            } else {
                const uint8_t* p0 = (rdp.palettes[0] && readableBytesFrom(rdp.palettes[0], 256) >= 256)
                    ? rdp.palettes[0]
                    : rdp.paletteStaging[0];
                const uint8_t* p1 = (rdp.palettes[1] && readableBytesFrom(rdp.palettes[1], 256) >= 256)
                    ? rdp.palettes[1]
                    : rdp.paletteStaging[1];
                contentHash = HashBytes64(p0, 256, contentHash);
                contentHash = HashBytes64(p1, 256, contentHash);
            }
            contentHash ^= (uint64_t)(rdp.otherModeH & (3u << MDSFT_TEXTLUT)) << 40;
        }

        // Evict stale entries if cache grows large
        if (texCache.size() > 1536 && texCache.find(key) == texCache.end()) {
            for (auto it = texCache.begin(); it != texCache.end(); ) {
                if (frameCounter > it->second.lastUsedFrame + 180 &&
                    &it->second != activeSlotTex[0] && &it->second != activeSlotTex[1]) {
                    it = texCache.erase(it);
                    if (texCache.size() <= 1024) break;
                } else {
                    ++it;
                }
            }
        }

        CachedMetalTex& entry = texCache[key];
        entry.lastUsedFrame = frameCounter;
        if (entry.texture != nil && entry.contentHash == contentHash) {
            activeSlotTex[slot] = &entry;
            return;
        }

        auto clampPyramidDims = [&](uint32_t& w, uint32_t& h) {
            const uint32_t loadedPx = w * h;
            const uint32_t rendPx = tileW * tileH;
            const bool pyr = rendPx > 0 && loadedPx > rendPx && loadedPx * 8 < rendPx * 13;
            if ((pyr || clampS) && tileW > 0 && tileW < w) w = tileW;
            if ((pyr || clampT) && tileH > 0 && tileH < h) h = tileH;
        };

        uint32_t outW = 0, outH = 0;
        uint8_t* dst = texUploadScratch.data();
        const size_t maxPixels = texUploadScratch.size() / 4;

        auto hasRowSpan = [&](uint32_t rows, uint32_t strideBytes, uint32_t rowReadBytes) -> bool {
            if (rows == 0 || rowReadBytes == 0) return false;
            const size_t need = (size_t)(rows - 1) * (size_t)strideBytes + (size_t)rowReadBytes;
            return readableBytesFrom(origAddr, need) >= need;
        };

        auto decodeRgba16 = [&]() {
            const uint32_t wb = EffectiveLineBytes(lineBytes, fullLine, sizeBytes, tt.lineSizeBytes);
            outW = wb / 2;
            outH = wb > 0 ? (sizeBytes / wb) : 0;
            clampPyramidDims(outW, outH);
            uint32_t fl = (fullLine == sizeBytes) ? (outW * 2) : fullLine;
            if ((size_t)outW * outH > maxPixels || fl < 2 || !hasRowSpan(outH, fl, outW * 2)) { outW = outH = 0; return; }
            uint32_t idx = 0;
            for (uint32_t y = 0; y < outH; y++) {
                for (uint32_t x = 0; x < outW; x++, idx++) {
                    const uint32_t ci = y * (fl / 2) + x;
                    const uint16_t c16 = ((uint16_t)origAddr[2 * ci] << 8) | origAddr[2 * ci + 1];
                    dst[4 * idx + 0] = Scale5To8(c16 >> 11);
                    dst[4 * idx + 1] = Scale5To8((c16 >> 6) & 0x1Fu);
                    dst[4 * idx + 2] = Scale5To8((c16 >> 1) & 0x1Fu);
                    dst[4 * idx + 3] = (c16 & 1u) ? 255u : 0u;
                }
            }
        };

        auto decodeRgba32 = [&]() {
            const uint32_t wb = EffectiveLineBytes(lineBytes, fullLine, sizeBytes, tt.lineSizeBytes * 2);
            outW = wb / 4;
            outH = wb > 0 ? (sizeBytes / wb) : 0;
            clampPyramidDims(outW, outH);
            uint32_t fl = (fullLine == sizeBytes) ? (outW * 4) : fullLine;
            if ((size_t)outW * outH > maxPixels || fl < 4 || !hasRowSpan(outH, fl, outW * 4)) { outW = outH = 0; return; }
            const uint32_t stridePx = fl / 4;
            uint32_t idx = 0;
            for (uint32_t y = 0; y < outH; y++) {
                for (uint32_t x = 0; x < outW; x++, idx++) {
                    const uint32_t si = y * stridePx + x;
                    std::memcpy(dst + 4 * idx, origAddr + 4 * si, 4);
                }
            }
        };

        switch (fmt) {
            case IM_FMT_RGBA:
                if (siz == IM_SIZ_16b) decodeRgba16();
                else if (siz == IM_SIZ_32b) decodeRgba32();
                break;

            case IM_FMT_IA:
                if (siz == IM_SIZ_4b) {
                    const uint32_t wb = EffectiveLineBytes(lineBytes, fullLine, sizeBytes, tt.lineSizeBytes);
                    outW = wb * 2;
                    outH = wb > 0 ? (sizeBytes / wb) : 0;
                    uint32_t fl = (fullLine == sizeBytes) ? wb : fullLine;
                    if ((size_t)outW * outH > maxPixels || fl == 0 || !hasRowSpan(outH, fl, (outW + 1) / 2)) { outW = outH = 0; break; }
                    uint32_t idx = 0;
                    for (uint32_t y = 0; y < outH; y++) {
                        for (uint32_t x = 0; x < outW; x++, idx++) {
                            const uint32_t pi = y * (fl * 2) + x;
                            const uint8_t nib = (origAddr[pi / 2] >> (4 - (pi % 2) * 4)) & 0x0Fu;
                            const uint8_t iv = Scale3To8(nib >> 1);
                            dst[4 * idx + 0] = iv;
                            dst[4 * idx + 1] = iv;
                            dst[4 * idx + 2] = iv;
                            dst[4 * idx + 3] = (nib & 1u) ? 255u : 0u;
                        }
                    }
                } else if (siz == IM_SIZ_8b) {
                    outW = EffectiveLineBytes(lineBytes, fullLine, sizeBytes, tt.lineSizeBytes);
                    outH = outW > 0 ? (sizeBytes / outW) : 0;
                    uint32_t fl = (fullLine == sizeBytes) ? outW : fullLine;
                    if ((size_t)outW * outH > maxPixels || fl == 0 || !hasRowSpan(outH, fl, outW)) { outW = outH = 0; break; }
                    uint32_t idx = 0;
                    for (uint32_t y = 0; y < outH; y++) {
                        for (uint32_t x = 0; x < outW; x++, idx++) {
                            const uint8_t b = origAddr[y * fl + x];
                            const uint8_t iv = Scale4To8(b >> 4);
                            dst[4 * idx + 0] = iv;
                            dst[4 * idx + 1] = iv;
                            dst[4 * idx + 2] = iv;
                            dst[4 * idx + 3] = Scale4To8(b & 0x0Fu);
                        }
                    }
                } else if (siz == IM_SIZ_16b) {
                    const uint32_t wb = EffectiveLineBytes(lineBytes, fullLine, sizeBytes, tt.lineSizeBytes);
                    outW = wb / 2;
                    outH = wb > 0 ? (sizeBytes / wb) : 0;
                    uint32_t fl = (fullLine == sizeBytes) ? (outW * 2) : fullLine;
                    if ((size_t)outW * outH > maxPixels || fl < 2 || !hasRowSpan(outH, fl, outW * 2)) { outW = outH = 0; break; }
                    uint32_t idx = 0;
                    for (uint32_t y = 0; y < outH; y++) {
                        for (uint32_t x = 0; x < outW; x++, idx++) {
                            const uint32_t ci = y * (fl / 2) + x;
                            const uint8_t iv = origAddr[2 * ci];
                            dst[4 * idx + 0] = iv;
                            dst[4 * idx + 1] = iv;
                            dst[4 * idx + 2] = iv;
                            dst[4 * idx + 3] = origAddr[2 * ci + 1];
                        }
                    }
                }
                break;

            case IM_FMT_I:
                if (siz == IM_SIZ_4b) {
                    const uint32_t wb = EffectiveLineBytes(lineBytes, fullLine, sizeBytes, tt.lineSizeBytes);
                    outW = wb * 2;
                    outH = wb > 0 ? (sizeBytes / wb) : 0;
                    uint32_t fl = (fullLine == sizeBytes) ? (outW / 2) : fullLine;
                    if ((size_t)outW * outH > maxPixels || fl == 0 || !hasRowSpan(outH, fl, (outW + 1) / 2)) { outW = outH = 0; break; }
                    uint32_t idx = 0;
                    for (uint32_t y = 0; y < outH; y++) {
                        for (uint32_t x = 0; x < outW; x++, idx++) {
                            const uint32_t pi = y * (fl * 2) + x;
                            const uint8_t iv = Scale4To8((origAddr[pi / 2] >> (4 - (pi % 2) * 4)) & 0x0Fu);
                            dst[4 * idx + 0] = iv;
                            dst[4 * idx + 1] = iv;
                            dst[4 * idx + 2] = iv;
                            dst[4 * idx + 3] = iv;
                        }
                    }
                } else if (siz == IM_SIZ_8b) {
                    outW = EffectiveLineBytes(lineBytes, fullLine, sizeBytes, tt.lineSizeBytes);
                    outH = outW > 0 ? (sizeBytes / outW) : 0;
                    uint32_t fl = (fullLine == sizeBytes) ? outW : fullLine;
                    if ((size_t)outW * outH > maxPixels || fl == 0 || !hasRowSpan(outH, fl, outW)) { outW = outH = 0; break; }
                    uint32_t idx = 0;
                    for (uint32_t y = 0; y < outH; y++) {
                        for (uint32_t x = 0; x < outW; x++, idx++) {
                            const uint8_t iv = origAddr[y * fl + x];
                            dst[4 * idx + 0] = iv;
                            dst[4 * idx + 1] = iv;
                            dst[4 * idx + 2] = iv;
                            dst[4 * idx + 3] = iv;
                        }
                    }
                }
                break;

            case IM_FMT_CI: {
                const bool ia16 = (rdp.otherModeH & (3u << MDSFT_TEXTLUT)) == TT_IA16;
                if (siz == IM_SIZ_4b) {
                    const uint8_t* palHalf = rdp.palettes[(palIdx / 8) & 1u];
                    if (!palHalf || readableBytesFrom(palHalf, 256) < 256) palHalf = rdp.paletteStaging[(palIdx / 8) & 1u];
                    const uint8_t* pal = palHalf + (palIdx % 8) * 32;
                    const uint32_t wb = EffectiveLineBytes(lineBytes, fullLine, sizeBytes, tt.lineSizeBytes);
                    outW = wb * 2;
                    outH = wb > 0 ? (sizeBytes / wb) : 0;
                    clampPyramidDims(outW, outH);
                    uint32_t fl = (fullLine == sizeBytes) ? wb : fullLine;
                    if ((size_t)outW * outH > maxPixels || fl == 0 || !hasRowSpan(outH, fl, (outW + 1) / 2)) { outW = outH = 0; break; }
                    uint32_t idx = 0;
                    for (uint32_t y = 0; y < outH; y++) {
                        for (uint32_t x = 0; x < outW; x++, idx++) {
                            const uint32_t pi = y * (fl * 2) + x;
                            const uint8_t ci = (origAddr[pi / 2] >> (4 - (pi % 2) * 4)) & 0x0Fu;
                            const uint16_t c16 = ((uint16_t)pal[ci * 2] << 8) | pal[ci * 2 + 1];
                            DecodeTlutEntry(c16, ia16, dst + 4 * idx);
                        }
                    }
                } else if (siz == IM_SIZ_8b) {
                    const uint8_t* p0 = (rdp.palettes[0] && readableBytesFrom(rdp.palettes[0], 256) >= 256)
                        ? rdp.palettes[0]
                        : rdp.paletteStaging[0];
                    const uint8_t* p1 = (rdp.palettes[1] && readableBytesFrom(rdp.palettes[1], 256) >= 256)
                        ? rdp.palettes[1]
                        : rdp.paletteStaging[1];
                    const uint8_t* pals[2] = { p0, p1 };
                    const uint32_t wb = EffectiveLineBytes(lineBytes, fullLine, sizeBytes, tt.lineSizeBytes);
                    outW = wb;
                    outH = wb > 0 ? (sizeBytes / wb) : 0;
                    const uint32_t rowStride8 = std::max(fullLine, lineBytes);
                    if ((size_t)sizeBytes <= maxPixels && lineBytes > 0 && outH > 0 && hasRowSpan(outH, rowStride8, lineBytes)) {
                        for (uint32_t i = 0, j = 0; i < sizeBytes; j += (fullLine >= lineBytes ? (fullLine - lineBytes) : 0)) {
                            for (uint32_t k = 0; k < lineBytes && i < sizeBytes; i++, k++, j++) {
                                const uint8_t ci = origAddr[j];
                                const uint8_t* ph = pals[(ci / 128) & 1u];
                                const uint16_t c16 = ((uint16_t)ph[(ci % 128) * 2] << 8) | ph[(ci % 128) * 2 + 1];
                                DecodeTlutEntry(c16, ia16, dst + 4 * i);
                            }
                        }
                    } else {
                        outW = outH = 0;
                    }
                    clampPyramidDims(outW, outH);
                    if ((size_t)outW * outH > maxPixels) { outW = outH = 0; }
                } else if (siz == IM_SIZ_16b) {
                    decodeRgba16();
                } else if (siz == IM_SIZ_32b) {
                    decodeRgba32();
                }
                break;
            }
            default:
                break;
        }

        if (outW == 0 || outH == 0) {
            activeSlotTex[slot] = nullptr;
            return;
        }

        // Always allocate a fresh MTLTexture version whenever dimensions or contentHash change so in-flight
        // GPU draws earlier in this command buffer or prior frames never see mutated texels.
        MTLTextureDescriptor* td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                      width:outW
                                                                                     height:outH
                                                                                  mipmapped:NO];
        td.storageMode = MTLStorageModeShared;
        td.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> freshTex = [device newTextureWithDescriptor:td];
        if (!freshTex) {
            activeSlotTex[slot] = nullptr;
            return;
        }
        [freshTex replaceRegion:MTLRegionMake2D(0, 0, outW, outH)
                    mipmapLevel:0
                      withBytes:dst
                    bytesPerRow:(NSUInteger)outW * 4];
        entry.texture = freshTex;
        entry.width = outW;
        entry.height = outH;
        entry.contentHash = contentHash;

        // Keep CPU alpha mask only if any texel is non-opaque (for Fast::Xg2DepthAt)
        entry.alpha.reset();
        const size_t totalPx = (size_t)outW * outH;
        for (size_t k = 0; k < totalPx; k++) {
            if (dst[k * 4 + 3] != 255u) {
                auto alphaMap = std::make_shared<Xg2TexAlpha>();
                alphaMap->width = outW;
                alphaMap->height = outH;
                alphaMap->a.resize(totalPx);
                for (size_t j = 0; j < totalPx; j++) {
                    alphaMap->a[j] = dst[j * 4 + 3];
                }
                entry.alpha = std::move(alphaMap);
                break;
            }
        }
        activeSlotTex[slot] = &entry;
    }

    // -----------------------------------------------------------------------
    // Color Combiner Canonical Resolution
    // -----------------------------------------------------------------------
    void resolveCombiner(bool is2Cyc, uint8_t outRgb[2][4], uint8_t outAlpha[2][4], bool usedTex[2]) const {
        usedTex[0] = false;
        usedTex[1] = false;

        uint8_t rawRgb[2][4] = {};
        uint8_t rawAlpha[2][4] = {};
        for (int i = 0; i < 2; i++) {
            uint32_t rA = (uint32_t)((rdp.combineMode >> (i * 28)) & 0xFu);
            uint32_t rB = (uint32_t)((rdp.combineMode >> (i * 28 + 4)) & 0xFu);
            uint32_t rC = (uint32_t)((rdp.combineMode >> (i * 28 + 8)) & 0x1Fu);
            uint32_t rD = (uint32_t)((rdp.combineMode >> (i * 28 + 13)) & 0x7u);
            uint32_t aA = (uint32_t)((rdp.combineMode >> (i * 28 + 16)) & 0x7u);
            uint32_t aB = (uint32_t)((rdp.combineMode >> (i * 28 + 19)) & 0x7u);
            uint32_t aC = (uint32_t)((rdp.combineMode >> (i * 28 + 22)) & 0x7u);
            uint32_t aD = (uint32_t)((rdp.combineMode >> (i * 28 + 25)) & 0x7u);

            if (rA >= 8) rA = CCMUX_0;
            if (rB >= 8) rB = CCMUX_0;
            if (rC >= 16) rC = CCMUX_0;
            if (rD == 7) rD = CCMUX_0;
            if (rA == rB || rC == CCMUX_0) { rA = rB = rC = CCMUX_0; }
            if (aA == aB || aC == ACMUX_0) { aA = aB = aC = ACMUX_0; }

            rawRgb[i][0] = (uint8_t)rA; rawRgb[i][1] = (uint8_t)rB;
            rawRgb[i][2] = (uint8_t)rC; rawRgb[i][3] = (uint8_t)rD;
            rawAlpha[i][0] = (uint8_t)aA; rawAlpha[i][1] = (uint8_t)aB;
            rawAlpha[i][2] = (uint8_t)aC; rawAlpha[i][3] = (uint8_t)aD;
        }

        if (!is2Cyc) {
            for (int k = 0; k < 4; k++) {
                if (rawRgb[0][k] == CCMUX_TEXEL1) rawRgb[0][k] = CCMUX_TEXEL0;
                if (rawRgb[0][k] == CCMUX_TEXEL1_ALPHA) rawRgb[0][k] = CCMUX_TEXEL0_ALPHA;
                if (rawAlpha[0][k] == ACMUX_TEXEL1) rawAlpha[0][k] = ACMUX_TEXEL0;
                rawRgb[1][k] = CCMUX_0;
                rawAlpha[1][k] = ACMUX_0;
            }
        }

        for (int cyc = 0; cyc < 2; cyc++) {
            for (int j = 0; j < 4; j++) {
                const uint8_t v = rawRgb[cyc][j];
                CanonicalMux m = MUX_ZERO;
                switch (v) {
                    case CCMUX_0: m = MUX_ZERO; break;
                    case CCMUX_COMBINED: m = (cyc == 1) ? MUX_COMBINED : MUX_ZERO; break;
                    case CCMUX_TEXEL0:
                        m = (cyc == 0) ? MUX_TEXEL0 : MUX_TEXEL1;
                        usedTex[cyc == 0 ? 0 : 1] = true;
                        break;
                    case CCMUX_TEXEL1:
                        m = (cyc == 0) ? MUX_TEXEL1 : MUX_TEXEL0;
                        usedTex[cyc == 0 ? 1 : 0] = true;
                        break;
                    case CCMUX_TEXEL0_ALPHA:
                        m = (cyc == 0) ? MUX_TEXEL0_ALPHA : MUX_TEXEL1_ALPHA;
                        usedTex[cyc == 0 ? 0 : 1] = true;
                        break;
                    case CCMUX_TEXEL1_ALPHA:
                        m = (cyc == 0) ? MUX_TEXEL1_ALPHA : MUX_TEXEL0_ALPHA;
                        usedTex[cyc == 0 ? 1 : 0] = true;
                        break;
                    case CCMUX_PRIMITIVE:       m = MUX_PRIM; break;
                    case CCMUX_PRIMITIVE_ALPHA: m = MUX_PRIM_ALPHA; break;
                    case CCMUX_SHADE:           m = MUX_SHADE; break;
                    case CCMUX_SHADE_ALPHA:     m = MUX_SHADE_ALPHA; break;
                    case CCMUX_ENVIRONMENT:     m = MUX_ENV; break;
                    case CCMUX_ENV_ALPHA:       m = MUX_ENV_ALPHA; break;
                    case CCMUX_LOD_FRACTION:    m = MUX_LOD_FRAC; break;
                    case CCMUX_PRIM_LOD_FRAC:   m = MUX_PRIM_LOD_FRAC; break;
                    case 6:
                        if (j == 1) m = MUX_KEY_CENTER;
                        else if (j == 2) m = MUX_KEY_SCALE;
                        else m = MUX_ONE;
                        break;
                    case 7:
                        if (j == 1) m = MUX_K4;
                        else if (j == 2) m = (cyc == 1) ? MUX_COMBINED_ALPHA : MUX_ZERO;
                        else if (j == 3) m = MUX_ZERO;
                        else m = MUX_NOISE;
                        break;
                    case 15:
                        m = (j == 2) ? MUX_K5 : MUX_ZERO;
                        break;
                    default:
                        m = MUX_ZERO;
                        break;
                }
                outRgb[cyc][j] = (uint8_t)m;
            }

            for (int j = 0; j < 4; j++) {
                const uint8_t v = rawAlpha[cyc][j];
                CanonicalMux m = MUX_ZERO;
                switch (v) {
                    case ACMUX_0: m = MUX_ZERO; break;
                    case 0: // COMBINED (A,B,D) or LOD_FRACTION (C)
                        m = (j == 2) ? MUX_LOD_FRAC : ((cyc == 1) ? MUX_COMBINED_ALPHA : MUX_ZERO);
                        break;
                    case ACMUX_TEXEL0:
                        m = (cyc == 0) ? MUX_TEXEL0_ALPHA : MUX_TEXEL1_ALPHA;
                        usedTex[cyc == 0 ? 0 : 1] = true;
                        break;
                    case ACMUX_TEXEL1:
                        m = (cyc == 0) ? MUX_TEXEL1_ALPHA : MUX_TEXEL0_ALPHA;
                        usedTex[cyc == 0 ? 1 : 0] = true;
                        break;
                    case ACMUX_PRIMITIVE:   m = MUX_PRIM_ALPHA; break;
                    case ACMUX_SHADE:       m = MUX_SHADE_ALPHA; break;
                    case ACMUX_ENVIRONMENT: m = MUX_ENV_ALPHA; break;
                    case 6: // 1 (A,B,D) or PRIM_LOD_FRAC (C)
                        m = (j == 2) ? MUX_PRIM_LOD_FRAC : MUX_ONE;
                        break;
                    default:
                        m = MUX_ZERO;
                        break;
                }
                outAlpha[cyc][j] = (uint8_t)m;
            }
        }
    }

    // -----------------------------------------------------------------------
    // RSP & RDP Command Handlers
    // -----------------------------------------------------------------------
    void opMatrix(uint8_t params, const int32_t* addr) {
        if (!addr) return;
        float mtx[4][4];
        for (int i = 0; i < 4; i++) {
            for (int j = 0; j < 4; j += 2) {
                const int32_t ip = addr[i * 2 + j / 2];
                const uint32_t fp = (uint32_t)addr[8 + i * 2 + j / 2];
                mtx[i][j]     = (int32_t)(((uint32_t)ip & 0xFFFF0000u) | (fp >> 16)) / 65536.0f;
                mtx[i][j + 1] = (int32_t)(((uint32_t)ip << 16) | (fp & 0xFFFFu)) / 65536.0f;
            }
        }

        if (params & F3DEX2_MTX_PROJECTION) {
            if (params & F3DEX2_MTX_LOAD) {
                std::memcpy(rsp.pMatrix, mtx, sizeof(mtx));
            } else {
                mtxMul(rsp.pMatrix, mtx, rsp.pMatrix);
            }
            const bool isPerspProj =
                (rsp.pMatrix[0][3] != 0.0f || rsp.pMatrix[1][3] != 0.0f || rsp.pMatrix[2][3] != 0.0f);
            if (isPerspProj) {
                const float fnW = (float)std::max<uint32_t>(1u, frameNativeW);
                const float fnH = (float)std::max<uint32_t>(1u, frameNativeH);
                // Count mirrored reverse-view split viewports (`vpFlipX == true`) as well as forward viewports
                if (rdp.vpH > 0.16f * fnH && rdp.vpH <= 0.59f * fnH && rdp.vpW >= 0.625f * fnW) {
                    if (rdp.vpY < 0.25f * fnH) sawTopHalf3D = true;
                    else if (rdp.vpY >= 0.41f * fnH) sawBottomHalf3D = true;
                } else if (rdp.vpW > 0.125f * fnW && rdp.vpW <= 0.57f * fnW && rdp.vpH >= 0.75f * fnH) {
                    if (rdp.vpX < 0.25f * fnW) sawLeftHalf3D = true;
                    else if (rdp.vpX >= 0.43f * fnW) sawRightHalf3D = true;
                }
                if (!rdp.vpFlipX && !haveRaceCamera && rdp.vpW >= 0.43f * fnW && rdp.vpH >= 0.33f * fnH) {
                    std::memcpy(raceProjMatrix, rsp.pMatrix, sizeof(raceProjMatrix));
                    computePerspectiveClipScale(raceClipScaleX, raceClipScaleY);
                    const float sx = (float)targetW / fnW;
                    const float sy = (float)targetH / fnH;
                    raceMtlViewport = {
                        (double)(rdp.vpX * sx),
                        (double)(rdp.vpY * sy),
                        std::max(1.0, (double)(rdp.vpW * sx)),
                        std::max(1.0, (double)(rdp.vpH * sy)),
                        0.0,
                        1.0
                    };
                    haveRaceCamera = true;
                }
            }
        } else {
            if ((params & F3DEX2_MTX_PUSH) && rsp.mvDepth < 16) {
                std::memcpy(rsp.mvStack[rsp.mvDepth], rsp.mvStack[rsp.mvDepth - 1], sizeof(mtx));
                rsp.mvDepth++;
            }
            if (rsp.mvDepth <= 0) rsp.mvDepth = 1;
            if (params & F3DEX2_MTX_LOAD) {
                std::memcpy(rsp.mvStack[rsp.mvDepth - 1], mtx, sizeof(mtx));
            } else {
                mtxMul(rsp.mvStack[rsp.mvDepth - 1], mtx, rsp.mvStack[rsp.mvDepth - 1]);
            }
            rsp.lightsChanged = true;
        }
        mtxMul(rsp.mpMatrix, rsp.mvStack[std::max(0, rsp.mvDepth - 1)], rsp.pMatrix);
    }

    void opPopMatrix(uint32_t count) {
        while (count-- > 0) {
            if (rsp.mvDepth > 1) {
                rsp.mvDepth--;
                mtxMul(rsp.mpMatrix, rsp.mvStack[rsp.mvDepth - 1], rsp.pMatrix);
            }
        }
        rsp.lightsChanged = true;
    }

    void opVertex(size_t nVerts, size_t dstIdx, const N64Vtx* verts) {
        if (!verts || dstIdx + nVerts > kMaxVertices) return;
        const bool isPersp = (rsp.pMatrix[0][3] != 0.0f || rsp.pMatrix[1][3] != 0.0f || rsp.pMatrix[2][3] != 0.0f);

        float perspScaleX = 1.0f;
        float perspScaleY = 1.0f;
        if (isPersp) {
            computePerspectiveClipScale(perspScaleX, perspScaleY);
        }

        for (size_t i = 0; i < nVerts; i++, dstIdx++) {
            const auto& v = verts[i].v;
            const auto& vn = verts[i].n;
            LoadedVtx& d = rsp.verts[dstIdx];

            float x = v.ob[0] * rsp.mpMatrix[0][0] + v.ob[1] * rsp.mpMatrix[1][0] +
                      v.ob[2] * rsp.mpMatrix[2][0] + rsp.mpMatrix[3][0];
            float y = v.ob[0] * rsp.mpMatrix[0][1] + v.ob[1] * rsp.mpMatrix[1][1] +
                      v.ob[2] * rsp.mpMatrix[2][1] + rsp.mpMatrix[3][1];
            float z = v.ob[0] * rsp.mpMatrix[0][2] + v.ob[1] * rsp.mpMatrix[1][2] +
                      v.ob[2] * rsp.mpMatrix[2][2] + rsp.mpMatrix[3][2];
            float w = v.ob[0] * rsp.mpMatrix[0][3] + v.ob[1] * rsp.mpMatrix[1][3] +
                      v.ob[2] * rsp.mpMatrix[2][3] + rsp.mpMatrix[3][3];

            if (rdp.vpFlipX) x = -x;
            if (rdp.vpFlipY) y = -y;

            // Preserve un-aspect-scaled clip X/Y for flarez.cpp CPU depth queries (flarez.cpp projects flares
            // using the game's guPerspective matrix without Metal pane perspScaleX / perspScaleY).
            d.depthX = isPersp ? x : adjXForAspect(x);
            d.depthY = y;

            if (isPersp) {
                x *= perspScaleX;
                y *= perspScaleY;
            } else {
                x = d.depthX;
            }

            float worldPos[3] = { 0.0f, 0.0f, 0.0f };
            if (rsp.geometryMode & GEO_LIGHTING_POSITIONAL) {
                const auto& mv = rsp.mvStack[std::max(0, rsp.mvDepth - 1)];
                worldPos[0] = v.ob[0] * mv[0][0] + v.ob[1] * mv[1][0] + v.ob[2] * mv[2][0] + mv[3][0];
                worldPos[1] = v.ob[0] * mv[0][1] + v.ob[1] * mv[1][1] + v.ob[2] * mv[2][1] + mv[3][1];
                worldPos[2] = v.ob[0] * mv[0][2] + v.ob[1] * mv[1][2] + v.ob[2] * mv[2][2] + mv[3][2];
            }

            int16_t U = (int16_t)(((int32_t)v.tc[0] * (int32_t)rsp.texScaleS) >> 16);
            int16_t V = (int16_t)(((int32_t)v.tc[1] * (int32_t)rsp.texScaleT) >> 16);

            if (rsp.geometryMode & GEO_LIGHTING) {
                if (rsp.lightsChanged) {
                    for (int li = 0; li < rsp.numLights - 1 && li < (int)kMaxLights; li++) {
                        calcNormalDir(&rsp.lights[li].l, rsp.lightCoeffs[li]);
                    }
                    calcNormalDir(&rsp.lookat[0], rsp.lookatCoeffs[0]);
                    calcNormalDir(&rsp.lookat[1], rsp.lookatCoeffs[1]);
                    rsp.lightsChanged = false;
                }

                const int ambIdx = std::max(0, std::min<int>((int)kMaxLights, rsp.numLights - 1));
                float r = (float)rsp.lights[ambIdx].l.col[0];
                float g = (float)rsp.lights[ambIdx].l.col[1];
                float b = (float)rsp.lights[ambIdx].l.col[2];

                for (int li = 0; li < rsp.numLights - 1 && li < (int)kMaxLights; li++) {
                    float intensity = 0.0f;
                    if ((rsp.geometryMode & GEO_LIGHTING_POSITIONAL) && (rsp.lights[li].p.unk3 != 0)) {
                        const float dv[3] = {
                            rsp.lights[li].p.pos[0] - worldPos[0],
                            rsp.lights[li].p.pos[1] - worldPos[1],
                            rsp.lights[li].p.pos[2] - worldPos[2]
                        };
                        const float distSq = dv[0] * dv[0] + dv[1] * dv[1] + dv[2] * dv[2] * 2.0f;
                        if (distSq > 1e-6f) {
                            const float dist = std::sqrt(distSq);
                            float lightModel[3];
                            transposedMtxMul3(lightModel, dv, rsp.mvStack[std::max(0, rsp.mvDepth - 1)]);
                            float liAxis[3];
                            for (int a = 0; a < 3; a++) {
                                liAxis[a] = std::clamp(4.0f * lightModel[a] / distSq, -1.0f, 1.0f);
                            }
                            const float tot = std::clamp(
                                liAxis[0] * vn.n[0] + liAxis[1] * vn.n[1] + liAxis[2] * vn.n[2], -1.0f, 1.0f);
                            const float df = std::floor(dist);
                            const float atten = (df * rsp.lights[li].p.unk7 * 2.0f +
                                                 df * df * rsp.lights[li].p.unkE / 8.0f) / 65535.0f + 1.0f;
                            intensity = tot / atten;
                        }
                    } else {
                        intensity = (vn.n[0] * rsp.lightCoeffs[li][0] +
                                     vn.n[1] * rsp.lightCoeffs[li][1] +
                                     vn.n[2] * rsp.lightCoeffs[li][2]) / 127.0f;
                    }
                    if (intensity > 0.0f) {
                        r += intensity * rsp.lights[li].l.col[0];
                        g += intensity * rsp.lights[li].l.col[1];
                        b += intensity * rsp.lights[li].l.col[2];
                    }
                }
                d.color.r = (uint8_t)std::clamp((int)r, 0, 255);
                d.color.g = (uint8_t)std::clamp((int)g, 0, 255);
                d.color.b = (uint8_t)std::clamp((int)b, 0, 255);

                if (rsp.geometryMode & GEO_TEXTURE_GEN) {
                    float dotx = (vn.n[0] * rsp.lookatCoeffs[0][0] +
                                  vn.n[1] * rsp.lookatCoeffs[0][1] +
                                  vn.n[2] * rsp.lookatCoeffs[0][2]) / 127.0f;
                    float doty = (vn.n[0] * rsp.lookatCoeffs[1][0] +
                                  vn.n[1] * rsp.lookatCoeffs[1][1] +
                                  vn.n[2] * rsp.lookatCoeffs[1][2]) / 127.0f;
                    dotx = std::clamp(dotx, -1.0f, 1.0f);
                    doty = std::clamp(doty, -1.0f, 1.0f);
                    if (rsp.geometryMode & GEO_TEXTURE_GEN_LINEAR) {
                        dotx = std::acos(-dotx) * 0.159155f;
                        doty = std::acos(-doty) * 0.159155f;
                    } else {
                        dotx = (dotx + 1.0f) * 0.25f;
                        doty = (doty + 1.0f) * 0.25f;
                    }
                    U = (int16_t)(int32_t)(dotx * rsp.texScaleS);
                    V = (int16_t)(int32_t)(doty * rsp.texScaleT);
                }
            } else {
                d.color.r = v.cn[0];
                d.color.g = v.cn[1];
                d.color.b = v.cn[2];
            }

            d.u = (float)U;
            d.v = (float)V;
            d.clipRej = 0;
            if (x < -w) d.clipRej |= 1;
            if (x >  w) d.clipRej |= 2;
            if (y < -w) d.clipRej |= 4;
            if (y >  w) d.clipRej |= 8;
            if (z >  w) d.clipRej |= 32;

            d.x = x;
            d.y = y;
            d.z = z;
            d.w = w;

            if (rsp.geometryMode & GEO_FOG) {
                float safeW = (std::fabs(w) < 0.001f) ? 0.001f : w;
                float winv = 1.0f / safeW;
                if (winv < 0.0f) winv = 32767.0f;
                const float fogZ = std::clamp(z * winv * rsp.fogMul + rsp.fogOffset, 0.0f, 255.0f);
                d.color.a = (uint8_t)fogZ;
            } else {
                d.color.a = v.cn[3];
            }
        }
    }

    void recordCpuDepthTriangle(const LoadedVtx* va[3], bool isRect, bool depthTest, bool primDepthOn,
                                float primZ, const float uvOut[3][4], const float shadeAOut[3],
                                float lodFracVal, const uint8_t alphaMux[2][4], bool is2Cyc,
                                bool texEdge, bool alphaThresh, const bool usedTex[2],
                                uint32_t tmMask, const uint32_t texW[2], const uint32_t texH[2],
                                const uint32_t texW2[2], const uint32_t texH2[2], const uint32_t effTile[2]) {
        if (suppressCpuDepthRecording) return;
        constexpr int kN = 10; // x, y, z, w, u0, v0, u1, v1, shadeA, lodFrac
        constexpr float kNear = 1e-5f;
        float poly[2][8][kN];
        for (int i = 0; i < 3; i++) {
            poly[0][i][0] = va[i]->depthX;
            poly[0][i][1] = va[i]->depthY;
            poly[0][i][2] = va[i]->z;
            poly[0][i][3] = va[i]->w;
            poly[0][i][4] = uvOut[i][0];
            poly[0][i][5] = uvOut[i][1];
            poly[0][i][6] = uvOut[i][2];
            poly[0][i][7] = uvOut[i][3];
            poly[0][i][8] = shadeAOut[i];
            poly[0][i][9] = lodFracVal;
        }
        int n = 3;
        for (int pl = 0; pl < 5; pl++) {
            auto dist = [pl](const float* p) -> float {
                switch (pl) {
                    case 0: return p[3] - kNear;
                    case 1: return p[3] - p[0];
                    case 2: return p[3] + p[0];
                    case 3: return p[3] - p[1];
                    default: return p[3] + p[1];
                }
            };
            const float(*inP)[kN] = poly[pl & 1];
            float(*outP)[kN] = poly[(pl + 1) & 1];
            int m = 0;
            for (int i = 0; i < n; i++) {
                const float* p = inP[i];
                const float* q = inP[(i + 1) % n];
                const float dp = dist(p), dq = dist(q);
                if (dp >= 0.0f) {
                    std::memcpy(outP[m++], p, sizeof(float) * kN);
                }
                if ((dp >= 0.0f) != (dq >= 0.0f)) {
                    const float t = dp / (dp - dq);
                    for (int k = 0; k < kN; k++) outP[m][k] = p[k] + (q[k] - p[k]) * t;
                    m++;
                }
            }
            n = m;
            if (n < 3) return;
        }

        const float fnW = (float)std::max<uint32_t>(1u, frameNativeW);
        const float fnH = (float)std::max<uint32_t>(1u, frameNativeH);
        const float tx = isRect ? (0.5f * fnW) : rdp.vpTx;
        const float ty = isRect ? (0.5f * fnH) : rdp.vpTy;
        const float sx = isRect ? (0.5f * fnW) : rdp.vpSx;
        const float sy = isRect ? (0.5f * fnH) : rdp.vpSy;

        const float(*b)[kN] = poly[1];
        float screenPts[8][3];
        for (int i = 0; i < n; i++) {
            const float w = b[i][3];
            screenPts[i][0] = tx + (b[i][0] / w) * sx;
            screenPts[i][1] = ty - (b[i][1] / w) * sy;
            screenPts[i][2] = primDepthOn ? primZ : ((b[i][2] / w) * 0.5f + 0.5f);
        }

        const bool hasCut = texEdge || alphaThresh;
        Xg2DepthCut baseCut;
        if (hasCut) {
            baseCut.twoCycle = is2Cyc;
            baseCut.edge = texEdge;
            baseCut.threshold = alphaThresh;
            baseCut.primA = rdp.primColor.a / 255.0f;
            baseCut.envA = rdp.envColor.a / 255.0f;
            baseCut.primLod = rdp.primLodFrac / 255.0f;
            std::memcpy(baseCut.alphaMux, alphaMux, sizeof(baseCut.alphaMux));
            const bool linear = (rdp.otherModeH & (3u << MDSFT_TEXTFILT)) != TF_POINT;
            for (int t = 0; t < 2; t++) {
                if (usedTex[t] && activeSlotTex[t] && activeSlotTex[t]->alpha) {
                    baseCut.tex[t].alpha = activeSlotTex[t]->alpha;
                    baseCut.tex[t].linear = linear;
                    baseCut.tex[t].clampS = (tmMask & (1u << (2 * t))) ? ((texW2[t] - 0.5f) / (float)texW[t]) : 0.0f;
                    baseCut.tex[t].clampT = (tmMask & (1u << (2 * t + 1))) ? ((texH2[t] - 0.5f) / (float)texH[t]) : 0.0f;
                    const TileDesc& tt = rdp.tiles[effTile[t] & 7u];
                    const uint8_t cms = (tmMask & (1u << (2 * t))) ? (tt.cms & ~TX_CLAMP) : tt.cms;
                    const uint8_t cmt = (tmMask & (1u << (2 * t + 1))) ? (tt.cmt & ~TX_CLAMP) : tt.cmt;
                    baseCut.tex[t].wrapS = (cms & TX_CLAMP) ? 2 : ((cms & TX_MIRROR) ? 1 : 0);
                    baseCut.tex[t].wrapT = (cmt & TX_CLAMP) ? 2 : ((cmt & TX_MIRROR) ? 1 : 0);
                }
            }
        }

        for (int i = 1; i + 1 < n; i++) {
            const int idx[3] = { 0, i, i + 1 };
            Xg2DepthTri tri;
            for (int j = 0; j < 3; j++) {
                tri.x[j] = screenPts[idx[j]][0];
                tri.y[j] = screenPts[idx[j]][1];
                tri.z[j] = screenPts[idx[j]][2];
            }
            tri.minX = std::min({ tri.x[0], tri.x[1], tri.x[2] });
            tri.maxX = std::max({ tri.x[0], tri.x[1], tri.x[2] });
            tri.minY = std::min({ tri.y[0], tri.y[1], tri.y[2] });
            tri.maxY = std::max({ tri.y[0], tri.y[1], tri.y[2] });
            tri.clipX0 = std::max(tx - std::fabs(sx), rdp.scX0);
            tri.clipY0 = std::max(ty - std::fabs(sy), rdp.scY0);
            tri.clipX1 = std::min(tx + std::fabs(sx), rdp.scX1);
            tri.clipY1 = std::min(ty + std::fabs(sy), rdp.scY1);
            tri.kind = 0;
            tri.test = depthTest;
            tri.cut = -1;
            if (hasCut) {
                Xg2DepthCut c = baseCut;
                for (int j = 0; j < 3; j++) {
                    const float* corner = b[idx[j]];
                    c.iw[j] = 1.0f / corner[3];
                    for (int m = 0; m < 6; m++) c.at[j][m] = corner[4 + m] / corner[3];
                }
                tri.cut = (int32_t)workingDepthCuts.size();
                workingDepthCuts.push_back(std::move(c));
            }
            workingDepthTris.push_back(tri);
        }
    }

    void opTriangle(uint8_t i1, uint8_t i2, uint8_t i3, bool isRect) {
        if (i1 >= kMaxVertices + 4 || i2 >= kMaxVertices + 4 || i3 >= kMaxVertices + 4) return;
        const LoadedVtx* v1 = &rsp.verts[i1];
        const LoadedVtx* v2 = &rsp.verts[i2];
        const LoadedVtx* v3 = &rsp.verts[i3];
        const LoadedVtx* va[3] = { v1, v2, v3 };

        if (v1->clipRej & v2->clipRej & v3->clipRej) return;

        if ((rsp.geometryMode & GEO_CULL_BOTH) != 0) {
            const float dx1 = v1->x / v1->w - v2->x / v2->w;
            const float dy1 = v1->y / v1->w - v2->y / v2->w;
            const float dx2 = v3->x / v3->w - v2->x / v2->w;
            const float dy2 = v3->y / v3->w - v2->y / v2->w;
            float cross = dx1 * dy2 - dy1 * dx2;
            if ((v1->w < 0.0f) ^ (v2->w < 0.0f) ^ (v3->w < 0.0f)) {
                cross = -cross;
            }
            uint32_t cullType = rsp.geometryMode & GEO_CULL_BOTH;
            if (customMirrorFlipCull && (cullType == GEO_CULL_FRONT || cullType == GEO_CULL_BACK)) {
                cullType ^= GEO_CULL_BOTH;
            }
            if (cullType == GEO_CULL_FRONT) {
                if (cross <= 0.0f) return;
            } else if (cullType == GEO_CULL_BACK) {
                if (cross >= 0.0f) return;
            } else {
                return;
            }
        }

        const bool zbufOn = (rsp.geometryMode & GEO_ZBUFFER) == GEO_ZBUFFER;
        const bool primDepthOn = (rdp.otherModeL & ZS_PRIM) != 0;
        const bool depthTest = (zbufOn || primDepthOn) && ((rdp.otherModeL & OML_Z_CMP) != 0);
        const bool depthMask = (rdp.otherModeL & OML_Z_UPD) != 0;
        const bool zmodeDecal = (rdp.otherModeL & OML_ZMODE_DEC) == OML_ZMODE_DEC;
        const bool decalPrim = zmodeDecal && primDepthOn;

        if (rdp.vpScissorDirty) {
            flushBatch();
            applyViewportAndScissorToEncoder();
        }

        bool useAlpha = (((rdp.otherModeL & (3u << 20)) == (BL_CLR_MEM << 20)) &&
                         ((rdp.otherModeL & (3u << 16)) == (BL_1MA << 16))) ||
                        (((rdp.otherModeL & (3u << 22)) == (BL_CLR_MEM << 22)) &&
                         ((rdp.otherModeL & (3u << 18)) == (BL_1MA << 18)));
        const uint8_t blendSrc = (uint8_t)(rdp.otherModeL >> 30);
        const bool useBlendColor = (blendSrc == BL_CLR_BL);
        const bool useFog = (blendSrc == BL_CLR_FOG) || useBlendColor;
        bool texEdge = (rdp.otherModeL & OML_CVG_X_ALPHA) == OML_CVG_X_ALPHA;
        const bool useNoise = (rdp.otherModeL & (3u << MDSFT_ALPHACOMPARE)) == AC_DITHER;
        const bool use2Cyc = (rdp.otherModeH & (3u << MDSFT_CYCLETYPE)) == CYC_2CYCLE;
        bool alphaThreshold = (rdp.otherModeL & (3u << MDSFT_ALPHACOMPARE)) == AC_THRESHOLD;
        const bool invisible = ((rdp.otherModeL & (3u << 24)) == (BL_0 << 24)) &&
                               ((rdp.otherModeL & (3u << 20)) == (BL_CLR_MEM << 20));

        if (texEdge) {
            if (useAlpha) {
                alphaThreshold = true;
                texEdge = false;
            }
            useAlpha = true;
        }

        uint8_t rgbMux[2][4] = {};
        uint8_t alphaMux[2][4] = {};
        bool usedTex[2] = { false, false };
        resolveCombiner(use2Cyc, rgbMux, alphaMux, usedTex);

        uint32_t tmMask = 0;
        uint32_t texW[2] = { 1, 1 }, texH[2] = { 1, 1 }, texW2[2] = { 1, 1 }, texH2[2] = { 1, 1 };
        uint32_t effTile[2] = { 0, 0 };
        id<MTLTexture> slotMtlTex[2] = { whiteFallbackTex, whiteFallbackTex };
        id<MTLSamplerState> slotMtlSmp[2] = { linearClampSampler, linearClampSampler };

        const bool linearFilt = (rdp.otherModeH & (3u << MDSFT_TEXTFILT)) != TF_POINT;

        for (int i = 0; i < 2; i++) {
            uint32_t tile = (rdp.firstTile + (uint32_t)i) & 7u;
            if (i == 1 && rdp.firstTile >= 2) {
                tile = rdp.firstTile;
            }
            effTile[i] = tile;
            if (!usedTex[i]) continue;

            if (rdp.texChanged[i]) {
                flushBatch();
                importTextureSlot(i, tile);
                rdp.texChanged[i] = false;
            }

            const TileDesc& tt = rdp.tiles[tile];
            uint8_t cms = tt.cms;
            uint8_t cmt = tt.cmt;

            const LoadedTexSlot& lt = rdp.loadedTex[tt.tmemIndex];
            uint32_t lineSz = 0;
            uint32_t texBytes = 0;
            if ((lt.lineBytes != lt.sizeBytes || lt.fullLineBytes != lt.sizeBytes) && lt.lineBytes > 0) {
                lineSz = lt.lineBytes;
                texBytes = lt.sizeBytes;
            } else {
                lineSz = tt.lineSizeBytes;
                texBytes = lt.origSizeBytes;
                if (tt.siz == IM_SIZ_32b) lineSz *= 2;
            }
            if (lineSz == 0) lineSz = 1;

            texH[i] = std::max(1u, texBytes / lineSz);
            switch (tt.siz) {
                case IM_SIZ_4b:  lineSz <<= 1; break;
                case IM_SIZ_8b:  break;
                case IM_SIZ_16b: lineSz /= 2; break;
                case IM_SIZ_32b: lineSz /= 4; break;
            }
            texW[i] = std::max(1u, lineSz);
            texW2[i] = (tt.lrs >= tt.uls) ? std::max(1u, (uint32_t)(tt.lrs - tt.uls + 4) / 4u) : texW[i];
            texH2[i] = (tt.lrt >= tt.ult) ? std::max(1u, (uint32_t)(tt.lrt - tt.ult + 4) / 4u) : texH[i];

            const uint32_t loadedPx = texW[i] * texH[i];
            const uint32_t rendPx = texW2[i] * texH2[i];
            const bool pyrLike = rendPx > 0 && loadedPx > rendPx && loadedPx * 8 < rendPx * 13;
            if ((pyrLike || (cms & TX_CLAMP)) && texW2[i] > 0 && texW2[i] < texW[i]) texW[i] = texW2[i];
            if ((pyrLike || (cmt & TX_CLAMP)) && texH2[i] > 0 && texH2[i] < texH[i]) texH[i] = texH2[i];

            const uint32_t w1 = texW[i] << (cms & TX_MIRROR);
            const uint32_t h1 = texH[i] << (cmt & TX_MIRROR);
            if ((cms & TX_CLAMP) && ((cms & TX_MIRROR) || w1 != texW2[i])) {
                tmMask |= (1u << (2 * i));
                cms &= ~TX_CLAMP;
            }
            if ((cmt & TX_CLAMP) && ((cmt & TX_MIRROR) || h1 != texH2[i])) {
                tmMask |= (1u << (2 * i + 1));
                cmt &= ~TX_CLAMP;
            }

            if (activeSlotTex[i] && activeSlotTex[i]->texture) {
                slotMtlTex[i] = activeSlotTex[i]->texture;
                // 3-point filtering samples nearest texels explicitly in MSL
                slotMtlSmp[i] = samplers[0][cms & 3u][cmt & 3u];
            }
        }

        GPUDrawUniforms drawU = {};
        drawU.primColor[0] = rdp.primColor.r / 255.0f;
        drawU.primColor[1] = rdp.primColor.g / 255.0f;
        drawU.primColor[2] = rdp.primColor.b / 255.0f;
        drawU.primColor[3] = rdp.primColor.a / 255.0f;
        drawU.envColor[0]  = rdp.envColor.r / 255.0f;
        drawU.envColor[1]  = rdp.envColor.g / 255.0f;
        drawU.envColor[2]  = rdp.envColor.b / 255.0f;
        drawU.envColor[3]  = rdp.envColor.a / 255.0f;
        drawU.keyCenter[0] = rdp.keyCenter.r / 255.0f;
        drawU.keyCenter[1] = rdp.keyCenter.g / 255.0f;
        drawU.keyCenter[2] = rdp.keyCenter.b / 255.0f;
        drawU.keyScale[0]  = rdp.keyScale.r / 255.0f;
        drawU.keyScale[1]  = rdp.keyScale.g / 255.0f;
        drawU.keyScale[2]  = rdp.keyScale.b / 255.0f;
        drawU.convertK4    = rdp.convertK[4] / 255.0f;
        drawU.convertK5    = rdp.convertK[5] / 255.0f;
        drawU.primLodFrac  = rdp.primLodFrac / 255.0f;
        drawU.primDepth    = rdp.primDepth / kN64PrimDepthMax;
        drawU.edrHeadroom  = currentEdrHeadroom;
        drawU.noiseScale   = (float)kNativeHeight / (float)std::max(1u, targetH);
        drawU.frameCount   = (uint32_t)(frameCounter % 150u);

        uint32_t flags = 0;
        if (use2Cyc)        flags |= DRAW_FLAG_2CYC;
        if (texEdge)        flags |= DRAW_FLAG_TEXTURE_EDGE;
        if (alphaThreshold) flags |= DRAW_FLAG_ALPHA_THRESHOLD;
        if (useFog)         flags |= DRAW_FLAG_FOG;
        if (useNoise)       flags |= DRAW_FLAG_NOISE;
        if (invisible)      flags |= DRAW_FLAG_INVISIBLE;
        if (useAlpha)       flags |= DRAW_FLAG_USE_ALPHA;
        if (linearFilt && usedTex[0]) flags |= DRAW_FLAG_3POINT_TEX0;
        if (linearFilt && usedTex[1]) flags |= DRAW_FLAG_3POINT_TEX1;
        drawU.flags = flags;
        std::memcpy(drawU.rgbMux, rgbMux, sizeof(rgbMux));
        std::memcpy(drawU.alphaMux, alphaMux, sizeof(alphaMux));

        const bool stateChanged =
            !batchVerts.empty() &&
            (pendingDepthTest != depthTest ||
             pendingDepthMask != depthMask ||
             pendingDecal != zmodeDecal ||
             pendingDecalPrim != decalPrim ||
             pendingPrimDepth != primDepthOn ||
             pendingUseAlpha != useAlpha ||
             pendingTex[0] != slotMtlTex[0] ||
             pendingTex[1] != slotMtlTex[1] ||
             pendingSmp[0] != slotMtlSmp[0] ||
             pendingSmp[1] != slotMtlSmp[1] ||
             std::memcmp(&pendingUniforms, &drawU, sizeof(GPUDrawUniforms)) != 0);

        if (stateChanged || batchVerts.size() >= 1536) {
            flushBatch();
        }

        pendingDepthTest = depthTest;
        pendingDepthMask = depthMask;
        pendingDecal = zmodeDecal;
        pendingDecalPrim = decalPrim;
        pendingPrimDepth = primDepthOn;
        pendingUseAlpha = useAlpha;
        pendingTex[0] = slotMtlTex[0];
        pendingTex[1] = slotMtlTex[1];
        pendingSmp[0] = slotMtlSmp[0];
        pendingSmp[1] = slotMtlSmp[1];
        pendingUniforms = drawU;

        float lodFracVal = 1.0f;
        if (rdp.otherModeH & OMH_TL_LOD) {
            lodFracVal = std::clamp((v1->w - 3000.0f) / 3000.0f, 0.0f, 1.0f);
        }

        float uvOut[3][4] = {};
        float shadeAOut[3] = {};

        for (int vi = 0; vi < 3; vi++) {
            GPUVertex gv = {};
            gv.pos[0] = va[vi]->x;
            gv.pos[1] = va[vi]->y;
            gv.pos[2] = (va[vi]->z + va[vi]->w) * 0.5f; // Metal clip Z in [0, w]
            gv.pos[3] = va[vi]->w;

            for (int t = 0; t < 2; t++) {
                if (!usedTex[t]) continue;
                float u = va[vi]->u / 32.0f;
                float v = va[vi]->v / 32.0f;
                const TileDesc& tt = rdp.tiles[effTile[t] & 7u];
                if (tt.shifts != 0) {
                    if (tt.shifts <= 10) u /= (float)(1u << tt.shifts);
                    else u *= (float)(1u << (16u - tt.shifts));
                }
                if (tt.shiftt != 0) {
                    if (tt.shiftt <= 10) v /= (float)(1u << tt.shiftt);
                    else v *= (float)(1u << (16u - tt.shiftt));
                }
                u -= tt.uls / 4.0f;
                v -= tt.ult / 4.0f;
                if (linearFilt && !isRect) {
                    u += 0.5f;
                    v += 0.5f;
                }
                const float nu = u / (float)texW[t];
                const float nv = v / (float)texH[t];
                const float cs = (tmMask & (1u << (2 * t))) ? ((texW2[t] - 0.5f) / (float)texW[t]) : 0.0f;
                const float ct = (tmMask & (1u << (2 * t + 1))) ? ((texH2[t] - 0.5f) / (float)texH[t]) : 0.0f;
                if (t == 0) {
                    gv.uv0[0] = nu; gv.uv0[1] = nv;
                    gv.clamp0[0] = cs; gv.clamp0[1] = ct;
                } else {
                    gv.uv1[0] = nu; gv.uv1[1] = nv;
                    gv.clamp1[0] = cs; gv.clamp1[1] = ct;
                }
                uvOut[vi][t * 2 + 0] = nu;
                uvOut[vi][t * 2 + 1] = nv;
            }

            gv.shade[0] = va[vi]->color.r / 255.0f;
            gv.shade[1] = va[vi]->color.g / 255.0f;
            gv.shade[2] = va[vi]->color.b / 255.0f;
            gv.shade[3] = (useFog && !useBlendColor) ? 1.0f : (va[vi]->color.a / 255.0f);
            shadeAOut[vi] = gv.shade[3];

            if (useFog) {
                if (useBlendColor) {
                    gv.fog[0] = rdp.blendColor.r / 255.0f;
                    gv.fog[1] = rdp.blendColor.g / 255.0f;
                    gv.fog[2] = rdp.blendColor.b / 255.0f;
                    gv.fog[3] = rdp.fogColor.a / 255.0f;
                } else {
                    gv.fog[0] = rdp.fogColor.r / 255.0f;
                    gv.fog[1] = rdp.fogColor.g / 255.0f;
                    gv.fog[2] = rdp.fogColor.b / 255.0f;
                    gv.fog[3] = va[vi]->color.a / 255.0f;
                }
            }
            gv.extra[0] = lodFracVal;
            batchVerts.push_back(gv);
        }

        if (depthMask && !zmodeDecal) {
            recordCpuDepthTriangle(va, isRect, depthTest, primDepthOn, drawU.primDepth,
                                   uvOut, shadeAOut, lodFracVal, alphaMux, use2Cyc,
                                   texEdge, alphaThreshold, usedTex, tmMask,
                                   texW, texH, texW2, texH2, effTile);
        }
    }

    void opDrawRect(int32_t ulx, int32_t uly, int32_t lrx, int32_t lry) {
        const uint32_t savedOmh = rdp.otherModeH;
        const uint32_t cycType = (rdp.otherModeH & (3u << MDSFT_CYCLETYPE));
        if (cycType == CYC_COPY) {
            rdp.otherModeH = (rdp.otherModeH & ~(3u << MDSFT_TEXTFILT)) | TF_POINT;
        }

        const float fnW = (float)std::max<uint32_t>(1u, frameNativeW);
        const float fnH = (float)std::max<uint32_t>(1u, frameNativeH);
        const float halfW = 0.5f * fnW;
        const float halfH = 0.5f * fnH;
        float ulxf = adjXForAspect((float)ulx / (4.0f * halfW) - 1.0f);
        float lrxf = adjXForAspect((float)lrx / (4.0f * halfW) - 1.0f);
        float ulyf = 1.0f - (float)uly / (4.0f * halfH);
        float lryf = 1.0f - (float)lry / (4.0f * halfH);

        LoadedVtx* ul = &rsp.verts[kMaxVertices + 0];
        LoadedVtx* ll = &rsp.verts[kMaxVertices + 1];
        LoadedVtx* lr = &rsp.verts[kMaxVertices + 2];
        LoadedVtx* ur = &rsp.verts[kMaxVertices + 3];

        ul->x = ulxf; ul->y = ulyf; ul->depthX = ulxf; ul->depthY = ulyf; ul->z = -1.0f; ul->w = 1.0f; ul->clipRej = 0;
        ll->x = ulxf; ll->y = lryf; ll->depthX = ulxf; ll->depthY = lryf; ll->z = -1.0f; ll->w = 1.0f; ll->clipRej = 0;
        lr->x = lrxf; lr->y = lryf; lr->depthX = lrxf; lr->depthY = lryf; lr->z = -1.0f; lr->w = 1.0f; lr->clipRej = 0;
        ur->x = lrxf; ur->y = ulyf; ur->depthX = lrxf; ur->depthY = ulyf; ur->z = -1.0f; ur->w = 1.0f; ur->clipRej = 0;

        const float svX = rdp.vpX, svY = rdp.vpY, svW = rdp.vpW, svH = rdp.vpH;
        const uint32_t svGeo = rsp.geometryMode;

        rdp.vpX = 0.0f; rdp.vpY = 0.0f; rdp.vpW = fnW; rdp.vpH = fnH;
        rdp.vpScissorDirty = true;
        rsp.geometryMode = 0;

        opTriangle(kMaxVertices + 0, kMaxVertices + 1, kMaxVertices + 3, true);
        opTriangle(kMaxVertices + 1, kMaxVertices + 2, kMaxVertices + 3, true);

        rsp.geometryMode = svGeo;
        rdp.vpX = svX; rdp.vpY = svY; rdp.vpW = svW; rdp.vpH = svH;
        rdp.vpScissorDirty = true;

        if (cycType == CYC_COPY) {
            rdp.otherModeH = savedOmh;
        }
    }

    void opTexRect(int32_t ulx, int32_t uly, int32_t lrx, int32_t lry, uint8_t tile,
                   int16_t uls, int16_t ult, int16_t dsdx, int16_t dtdy, bool flip) {
        const uint64_t savedCombine = rdp.combineMode;
        if ((rdp.otherModeH & (3u << MDSFT_CYCLETYPE)) == CYC_COPY) {
            dsdx >>= 2;
            rdp.combineMode = (uint64_t)ColorComb(0, 0, 0, CCMUX_TEXEL0) |
                              ((uint64_t)AlphaComb(0, 0, 0, ACMUX_TEXEL0) << 16);
            lrx += 4;
            lry += 4;
        }

        // Expand untextured full/split-screen fades to widescreen edges (matches xg2-decomp interpreter.cpp)
        const int32_t xg2W = (int32_t)frameNativeW * 4;
        const int32_t xg2H = (int32_t)frameNativeH * 4;
        const bool reachL = ulx <= 0, reachT = uly <= 0, reachR = lrx >= xg2W - 4, reachB = lry >= xg2H - 4;
        if ((reachL || reachR || reachT || reachB) && (lrx - ulx >= xg2W / 2 - 4) && (lry - uly >= xg2H / 2 - 4)) {
            const uint64_t cm = rdp.combineMode;
            const bool two = (rdp.otherModeH & (3u << MDSFT_CYCLETYPE)) == CYC_2CYCLE;
            bool usesTex = false;
            for (int cyc = 0; cyc < (two ? 2 : 1); cyc++) {
                const uint32_t rgb = (uint32_t)(cm >> (cyc ? 28 : 0)) & 0xFFFFu;
                const uint32_t a   = (uint32_t)(cm >> (cyc ? 44 : 16)) & 0xFFFu;
                const uint32_t f[4] = { rgb & 0xFu, (rgb >> 4) & 0xFu, (rgb >> 8) & 0x1Fu, (rgb >> 13) & 7u };
                for (uint32_t v : f) usesTex |= (v == CCMUX_TEXEL0 || v == CCMUX_TEXEL1);
                usesTex |= (f[2] == CCMUX_TEXEL0_ALPHA || f[2] == CCMUX_TEXEL1_ALPHA);
                for (int k = 0; k < 4; k++) {
                    const uint32_t v = (a >> (k * 3)) & 7u;
                    usesTex |= (v == ACMUX_TEXEL0 || v == ACMUX_TEXEL1);
                }
            }
            if (!usesTex) {
                if (reachL) ulx = -4096;
                if (reachT) uly = -4096;
                if (reachR) lrx = 8192;
                if (reachB) lry = 8192;
            }
        }

        if (flip) {
            dsdx = (int16_t)-dsdx;
            dtdy = (int16_t)-dtdy;
        }
        const int16_t rw = !flip ? (int16_t)(lrx - ulx) : (int16_t)(lry - uly);
        const int16_t rh = !flip ? (int16_t)(lry - uly) : (int16_t)(lrx - ulx);
        const float lrs = (float)((((int32_t)uls << 7) + (int32_t)dsdx * (int32_t)rw) >> 7);
        const float lrt = (float)((((int32_t)ult << 7) + (int32_t)dtdy * (int32_t)rh) >> 7);

        LoadedVtx* ul = &rsp.verts[kMaxVertices + 0];
        LoadedVtx* ll = &rsp.verts[kMaxVertices + 1];
        LoadedVtx* lr = &rsp.verts[kMaxVertices + 2];
        LoadedVtx* ur = &rsp.verts[kMaxVertices + 3];
        ul->u = (float)uls; ul->v = (float)ult;
        lr->u = lrs;        lr->v = lrt;
        if (!flip) {
            ll->u = (float)uls; ll->v = lrt;
            ur->u = lrs;        ur->v = (float)ult;
        } else {
            ll->u = lrs;        ll->v = (float)ult;
            ur->u = (float)uls; ur->v = lrt;
        }

        const uint8_t savedTile = rdp.firstTile;
        if (savedTile != tile) {
            rdp.texChanged[0] = rdp.texChanged[1] = true;
        }
        rdp.firstTile = tile;

        opDrawRect(ulx, uly, lrx, lry);

        if (savedTile != tile) {
            rdp.texChanged[0] = rdp.texChanged[1] = true;
        }
        rdp.firstTile = savedTile;
        rdp.combineMode = savedCombine;
    }

    void opFillRect(int32_t ulx, int32_t uly, int32_t lrx, int32_t lry) {
        const uint32_t curNatW = std::max<uint32_t>(1u, frameNativeW);
        const uint32_t curNatH = std::max<uint32_t>(1u, frameNativeH);
        if (rdp.colorImgAddr != nullptr && rdp.colorImgAddr == rdp.zBufAddr) {
            const bool isFull = (ulx <= 0 && uly <= 0 &&
                                 lrx >= (int32_t)(curNatW - 1) * 4 &&
                                 lry >= (int32_t)(curNatH - 1) * 4);
            if (isFull) {
                const uint32_t z = (rdp.fillRaw & 0xFFFFu) >> 2;
                const float zVal = (z >= 0x3FF0u) ? 1.0f : ((float)z / 16383.0f);
                clearDepthStencilInPass(0, 0, (float)curNatW, (float)curNatH, true, true, zVal, true, 0);
                if (!suppressCpuDepthRecording) {
                    Xg2DepthTri clr = {};
                    clr.kind = 1;
                    clr.cut = -1;
                    clr.z[0] = zVal;
                    workingDepthTris.push_back(clr);
                }
                return;
            }
            const float x0 = ulx / 4.0f;
            const float y0 = uly / 4.0f;
            const float x1 = (lrx + 4) / 4.0f;
            const float y1 = (lry + 4) / 4.0f;
            clearDepthStencilInPass(x0, y0, x1, y1, false, true, 1.0f, false, 0);
            if (!suppressCpuDepthRecording) {
                Xg2DepthTri clr = {};
                clr.kind = 2;
                clr.cut = -1;
                clr.z[0] = 1.0f;
                clr.minX = x0;
                clr.minY = y0;
                clr.maxX = x1;
                clr.maxY = y1;
                workingDepthTris.push_back(clr);
            }
            return;
        }

        const uint32_t mode = (rdp.otherModeH & (3u << MDSFT_CYCLETYPE));
        if (ulx == 0 && uly == 0 &&
            lrx == (int32_t)(curNatW - 1) * 4 &&
            lry == (int32_t)(curNatH - 1) * 4) {
            ulx = -4096; uly = -4096; lrx = 8192; lry = 8192;
        }
        if (mode == CYC_COPY || mode == CYC_FILL) {
            lrx += 4;
            lry += 4;
        }
        for (size_t i = kMaxVertices; i < kMaxVertices + 4; i++) {
            rsp.verts[i].color = rdp.fillColor;
        }
        const uint64_t savedCombine = rdp.combineMode;
        if (mode == CYC_FILL) {
            rdp.combineMode = (uint64_t)ColorComb(0, 0, 0, CCMUX_SHADE) |
                              ((uint64_t)AlphaComb(0, 0, 0, ACMUX_SHADE) << 16);
        }
        opDrawRect(ulx, uly, lrx, lry);
        rdp.combineMode = savedCombine;
    }

    // -----------------------------------------------------------------------
    // Display List Execution Loop
    // -----------------------------------------------------------------------
    void executeDisplayList(const GfxWord* rootCmd) {
        if (!rootCmd) return;
        const size_t rootBytes = readableBytesFrom(rootCmd, sizeof(GfxWord));
        if (rootBytes < sizeof(GfxWord)) return;

        struct DlStackFrame {
            const GfxWord* ptr;
            size_t remWords;
        };
        DlStackFrame stack[kMaxExecDepth];
        size_t sp = 0;
        stack[sp++] = { rootCmd, rootBytes / sizeof(GfxWord) };

        auto C0 = [](uint32_t w0, int pos, int width) -> uint32_t {
            return (w0 >> pos) & ((1u << width) - 1u);
        };
        auto C1 = [](uint32_t w1, int pos, int width) -> uint32_t {
            return (w1 >> pos) & ((1u << width) - 1u);
        };

        size_t steps = 0;
        while (sp > 0 && steps++ < kMaxCommandsPerFrame) {
            DlStackFrame& top = stack[sp - 1];
            if (!top.ptr || top.remWords == 0) {
                sp--;
                continue;
            }
            if (top.remWords < 4) {
                // Re-probe to coalesce adjacent readable VM mappings if display list continues onto next page
                const size_t refreshedBytes = readableBytesFrom(top.ptr, 4 * sizeof(GfxWord));
                top.remWords = refreshedBytes / sizeof(GfxWord);
                if (top.remWords == 0) {
                    sp--;
                    continue;
                }
            }

            const GfxWord* cmd = top.ptr;
            g_xg2_last_cmd = (void*)cmd;
            const uint32_t w0 = cmd->w0;
            const uint32_t w1 = cmd->w1;
            const uint8_t op = (uint8_t)(w0 >> 24);

            // Advance instruction pointer before branch/call adjustments
            top.ptr = cmd + 1;
            top.remWords--;

            switch (op) {
                case OP_NOOP:
                case OP_SPNOOP:
                case OP_CULLDL:
                case OP_RDPLOADSYNC:
                case OP_RDPPIPESYNC:
                case OP_RDPTILESYNC:
                case OP_RDPFULLSYNC:
                    break;

                case OP_LOAD_UCODE:
                    rsp.fogMul = 0;
                    rsp.fogOffset = 0;
                    break;

                case OP_RDPHALF_1:
                    rdp.rdpHalf1 = w1;
                    break;

                case OP_RDPHALF_2:
                    rdp.rdpHalf2 = w1;
                    break;

                case OP_BRANCH_Z: {
                    const uint32_t vbIdx = ((w0 >> 12) & 0xFFFu) / 2u;
                    if (vbIdx < kMaxVertices && rsp.verts[vbIdx].z <= (float)(int32_t)w1) {
                        void* raw = (void*)((uintptr_t)segAddr(rdp.rdpHalf1) & ~(uintptr_t)7u);
                        const size_t span = readableBytesFrom(raw, sizeof(GfxWord));
                        if (raw && span >= sizeof(GfxWord)) {
                            stack[sp - 1] = { (const GfxWord*)raw, span / sizeof(GfxWord) };
                        }
                    }
                    break;
                }

                case OP_DL: {
                    void* raw = (void*)((uintptr_t)segAddr(w1) & ~(uintptr_t)7u);
                    const size_t span = readableBytesFrom(raw, sizeof(GfxWord));
                    if (!raw || span < sizeof(GfxWord)) break;
                    const DlStackFrame nextFrame = { (const GfxWord*)raw, span / sizeof(GfxWord) };
                    if (C0(w0, 16, 1) == 0) {
                        if (sp < kMaxExecDepth) {
                            stack[sp++] = nextFrame;
                        }
                    } else {
                        stack[sp - 1] = nextFrame;
                    }
                    break;
                }

                case OP_ENDDL:
                    sp--;
                    break;

                case OP_MTX: {
                    auto [mtxPtr, mtxSpan] = segAddrSpan(w1, 64);
                    if (mtxPtr && mtxSpan >= 64) {
                        opMatrix((uint8_t)(C0(w0, 0, 8) ^ F3DEX2_MTX_PUSH), (const int32_t*)mtxPtr);
                    }
                    break;
                }

                case OP_POPMTX:
                    opPopMatrix(w1 / 64u);
                    break;

                case OP_MOVEMEM: {
                    const uint8_t idx = (uint8_t)C0(w0, 0, 8);
                    const uint8_t off = (uint8_t)(C0(w0, 8, 8) * 8u);
                    const size_t wantLen = (idx == MV_MATRIX) ? 64u : ((idx == MV_VIEWPORT) ? sizeof(N64Vp) : sizeof(N64Light));
                    auto [data, dataSpan] = segAddrSpan(w1, wantLen);
                    if (!data || dataSpan < wantLen) break;
                    if (idx == MV_VIEWPORT) {
                        const auto* vp = (const N64Vp*)data;
                        float w = 2.0f * vp->vscale[0] / 4.0f;
                        float h = 2.0f * vp->vscale[1] / 4.0f;
                        rdp.vpFlipX = (w < 0.0f);
                        if (rdp.vpFlipX) w = -w;
                        rdp.vpFlipY = (h < 0.0f);
                        if (rdp.vpFlipY) h = -h;
                        const float cx = vp->vtrans[0] / 4.0f;
                        const float cy = vp->vtrans[1] / 4.0f;
                        rdp.vpX = cx - w * 0.5f;
                        rdp.vpY = cy - h * 0.5f;
                        rdp.vpW = w;
                        rdp.vpH = h;
                        rdp.vpTx = cx;
                        rdp.vpTy = cy;
                        rdp.vpSx = w * 0.5f;
                        rdp.vpSy = (vp->vscale[1] / 4.0f);
                        if (rdp.vpFlipY) rdp.vpSy = -rdp.vpSy;
                        rdp.vpScissorDirty = true;
                    } else if (idx == MV_LIGHT) {
                        const int lightIdx = (int)(off / 24) - 2;
                        if (lightIdx >= 0 && lightIdx <= (int)kMaxLights) {
                            std::memcpy(&rsp.lights[lightIdx], data, sizeof(N64Light));
                            rsp.lightsChanged = true;
                        } else if (lightIdx < 0 && (off / 24) < 2 && dataSpan >= sizeof(N64LightDir)) {
                            std::memcpy(&rsp.lookat[off / 24], data, sizeof(N64LightDir));
                            rsp.lightsChanged = true;
                        }
                    } else if (idx == MV_MATRIX) {
                        const int32_t* mAddr = (const int32_t*)data;
                        for (int i = 0; i < 4; i++) {
                            for (int j = 0; j < 4; j += 2) {
                                const int32_t ip = mAddr[i * 2 + j / 2];
                                const uint32_t fp = (uint32_t)mAddr[8 + i * 2 + j / 2];
                                rsp.mpMatrix[i][j]     = (int32_t)(((uint32_t)ip & 0xFFFF0000u) | (fp >> 16)) / 65536.0f;
                                rsp.mpMatrix[i][j + 1] = (int32_t)(((uint32_t)ip << 16) | (fp & 0xFFFFu)) / 65536.0f;
                            }
                        }
                    }
                    break;
                }

                case OP_MOVEWORD: {
                    const uint8_t idx = (uint8_t)C0(w0, 16, 8);
                    const uint16_t off = (uint16_t)C0(w0, 0, 16);
                    if (idx == MW_NUMLIGHT) {
                        rsp.numLights = (int)(w1 / 24u) + 1;
                        rsp.lightsChanged = true;
                    } else if (idx == MW_FOG) {
                        rsp.fogMul = (int16_t)(w1 >> 16);
                        rsp.fogOffset = (int16_t)(w1 & 0xFFFFu);
                    } else if (idx == MW_SEGMENT) {
                        const uint32_t seg = (off / 4u) & 0x0Fu;
                        rdp.segments[seg] = (w1 == 0) ? 0 : (uintptr_t)segAddr(w1);
                    }
                    break;
                }

                case OP_TEXTURE: {
                    rsp.texScaleS = (uint16_t)C1(w1, 16, 16);
                    rsp.texScaleT = (uint16_t)C1(w1, 0, 16);
                    const uint8_t tile = (uint8_t)C0(w0, 8, 3);
                    if (rdp.firstTile != tile) {
                        rdp.texChanged[0] = rdp.texChanged[1] = true;
                    }
                    rdp.firstTile = tile;
                    break;
                }

                case OP_VTX: {
                    const size_t n = C0(w0, 12, 8);
                    const size_t end = C0(w0, 1, 7);
                    if (n > 0 && end >= n) {
                        const size_t wantBytes = n * sizeof(N64Vtx);
                        auto [vtxPtr, vtxSpan] = segAddrSpan(w1, wantBytes);
                        if (vtxPtr && vtxSpan >= wantBytes) {
                            opVertex(n, end - n, (const N64Vtx*)vtxPtr);
                        }
                    }
                    break;
                }

                case OP_MODIFYVTX: {
                    const uint16_t vi = (uint16_t)C0(w0, 1, 15);
                    const uint8_t where = (uint8_t)C0(w0, 16, 8);
                    if (vi < kMaxVertices) {
                        if (where == MWO_POINT_ST) {
                            rsp.verts[vi].u = (float)(int16_t)(w1 >> 16);
                            rsp.verts[vi].v = (float)(int16_t)(w1 & 0xFFFFu);
                        } else if (where == MWO_POINT_RGBA) {
                            rsp.verts[vi].color.r = (uint8_t)(w1 >> 24);
                            rsp.verts[vi].color.g = (uint8_t)(w1 >> 16);
                            rsp.verts[vi].color.b = (uint8_t)(w1 >> 8);
                            rsp.verts[vi].color.a = (uint8_t)(w1 & 0xFFu);
                        }
                    }
                    break;
                }

                case OP_GEOMETRYMODE:
                    // F3DEX2 G_GEOMETRYMODE encodes the keep mask (~clearbits) in the low 24 bits of w0.
                    rsp.geometryMode = (rsp.geometryMode & C0(w0, 0, 24)) | w1;
                    break;

                case OP_TRI1:
                    opTriangle((uint8_t)(C0(w0, 16, 8) / 2u),
                               (uint8_t)(C0(w0, 8, 8) / 2u),
                               (uint8_t)(C0(w0, 0, 8) / 2u), false);
                    break;

                case OP_TRI2:
                    opTriangle((uint8_t)C0(w0, 17, 7), (uint8_t)C0(w0, 9, 7), (uint8_t)C0(w0, 1, 7), false);
                    opTriangle((uint8_t)C1(w1, 17, 7), (uint8_t)C1(w1, 9, 7), (uint8_t)C1(w1, 1, 7), false);
                    break;

                case OP_QUAD:
                    opTriangle((uint8_t)(C0(w0, 16, 8) / 2u),
                               (uint8_t)(C0(w0, 8, 8) / 2u),
                               (uint8_t)(C0(w0, 0, 8) / 2u), false);
                    opTriangle((uint8_t)(C1(w1, 16, 8) / 2u),
                               (uint8_t)(C1(w1, 8, 8) / 2u),
                               (uint8_t)(C1(w1, 0, 8) / 2u), false);
                    break;

                case OP_SETOTHERMODE_L: {
                    const uint32_t shift = 31u - C0(w0, 8, 8) - C0(w0, 0, 8);
                    const uint32_t bits = C0(w0, 0, 8) + 1u;
                    const uint64_t mask = (((uint64_t)1u << bits) - 1u) << shift;
                    uint64_t om = (uint64_t)rdp.otherModeL | ((uint64_t)rdp.otherModeH << 32);
                    om = (om & ~mask) | (uint64_t)w1;
                    rdp.otherModeL = (uint32_t)om;
                    rdp.otherModeH = (uint32_t)(om >> 32);
                    break;
                }

                case OP_SETOTHERMODE_H: {
                    const uint32_t shift = 63u - C0(w0, 8, 8) - C0(w0, 0, 8);
                    const uint32_t bits = C0(w0, 0, 8) + 1u;
                    const uint64_t mask = (((uint64_t)1u << bits) - 1u) << shift;
                    uint64_t om = (uint64_t)rdp.otherModeL | ((uint64_t)rdp.otherModeH << 32);
                    om = (om & ~mask) | ((uint64_t)w1 << 32);
                    rdp.otherModeL = (uint32_t)om;
                    rdp.otherModeH = (uint32_t)(om >> 32);
                    break;
                }

                case OP_RDPSETOTHERMODE:
                    rdp.otherModeH = C0(w0, 0, 24);
                    rdp.otherModeL = w1;
                    break;

                case OP_SETSCISSOR: {
                    rdp.scX0 = C0(w0, 12, 12) / 4.0f;
                    rdp.scY0 = C0(w0, 0, 12) / 4.0f;
                    rdp.scX1 = C1(w1, 12, 12) / 4.0f;
                    rdp.scY1 = C1(w1, 0, 12) / 4.0f;
                    rdp.vpScissorDirty = true;
                    break;
                }

                case OP_SETPRIMDEPTH: {
                    const uint16_t z = (uint16_t)((w1 >> 16) & 0x7FFFu);
                    if (z != rdp.primDepth) {
                        flushBatch();
                        rdp.primDepth = z;
                    }
                    break;
                }

                case OP_SETCOMBINE: {
                    const uint32_t rgb0 = ColorComb(C0(w0, 20, 4), C1(w1, 28, 4), C0(w0, 15, 5), C1(w1, 15, 3));
                    const uint32_t alp0 = AlphaComb(C0(w0, 12, 3), C1(w1, 12, 3), C0(w0, 9, 3),  C1(w1, 9, 3));
                    const uint32_t rgb1 = ColorComb(C0(w0, 5, 4),  C1(w1, 24, 4), C0(w0, 0, 5),  C1(w1, 6, 3));
                    const uint32_t alp1 = AlphaComb(C1(w1, 21, 3), C1(w1, 3, 3),  C1(w1, 18, 3), C1(w1, 0, 3));
                    rdp.combineMode = (uint64_t)rgb0 | ((uint64_t)alp0 << 16) |
                                      ((uint64_t)rgb1 << 28) | ((uint64_t)alp1 << 44);
                    break;
                }

                case OP_SETENVCOLOR:
                    rdp.envColor = { (uint8_t)C1(w1, 24, 8), (uint8_t)C1(w1, 16, 8),
                                     (uint8_t)C1(w1, 8, 8),  (uint8_t)C1(w1, 0, 8) };
                    break;

                case OP_SETPRIMCOLOR:
                    rdp.primLodFrac = (uint8_t)C0(w0, 0, 8);
                    rdp.primColor = { (uint8_t)C1(w1, 24, 8), (uint8_t)C1(w1, 16, 8),
                                      (uint8_t)C1(w1, 8, 8),  (uint8_t)C1(w1, 0, 8) };
                    break;

                case OP_SETFOGCOLOR:
                    rdp.fogColor = { (uint8_t)C1(w1, 24, 8), (uint8_t)C1(w1, 16, 8),
                                     (uint8_t)C1(w1, 8, 8),  (uint8_t)C1(w1, 0, 8) };
                    break;

                case OP_SETBLENDCOLOR:
                    rdp.blendColor = { (uint8_t)C1(w1, 24, 8), (uint8_t)C1(w1, 16, 8),
                                       (uint8_t)C1(w1, 8, 8),  (uint8_t)C1(w1, 0, 8) };
                    break;

                case OP_SETFILLCOLOR: {
                    rdp.fillRaw = w1;
                    const uint16_t c16 = (uint16_t)w1;
                    rdp.fillColor = {
                        Scale5To8(c16 >> 11),
                        Scale5To8((c16 >> 6) & 0x1Fu),
                        Scale5To8((c16 >> 1) & 0x1Fu),
                        (uint8_t)((c16 & 1u) ? 255u : 0u)
                    };
                    break;
                }

                case OP_SETKEYR:
                    rdp.keyCenter.r = (uint8_t)C1(w1, 8, 8);
                    rdp.keyScale.r  = (uint8_t)C1(w1, 0, 8);
                    break;

                case OP_SETKEYGB:
                    rdp.keyCenter.g = (uint8_t)C1(w1, 24, 8);
                    rdp.keyScale.g  = (uint8_t)C1(w1, 16, 8);
                    rdp.keyCenter.b = (uint8_t)C1(w1, 8, 8);
                    rdp.keyScale.b  = (uint8_t)C1(w1, 0, 8);
                    break;

                case OP_SETCONVERT:
                    rdp.convertK[0] = SignExtend9(C0(w0, 13, 9));
                    rdp.convertK[1] = SignExtend9(C0(w0, 4, 9));
                    rdp.convertK[2] = SignExtend9((C0(w0, 0, 4) << 5) | C1(w1, 27, 5));
                    rdp.convertK[3] = SignExtend9(C1(w1, 18, 9));
                    rdp.convertK[4] = SignExtend9(C1(w1, 9, 9));
                    rdp.convertK[5] = SignExtend9(C1(w1, 0, 9));
                    break;

                case OP_SETTIMG: {
                    const uintptr_t resolved = (uintptr_t)segAddr(w1);
                    if (resolved >= 0x100000000ull) {
                        rdp.texToLoad.addr = (const uint8_t*)resolved;
                        rdp.texToLoad.fmt = (uint8_t)C0(w0, 21, 3);
                        rdp.texToLoad.siz = (uint8_t)C0(w0, 19, 2);
                        rdp.texToLoad.width = C0(w0, 0, 12) + 1u;
                    }
                    break;
                }

                case OP_SETZIMG:
                    rdp.zBufAddr = segAddr(w1);
                    break;

                case OP_SETCIMG:
                    rdp.colorImgAddr = segAddr(w1);
                    updateFrameNativeResolution(C0(w0, 0, 12) + 1u);
                    break;

                case OP_SETTILE: {
                    const uint8_t tile = (uint8_t)C1(w1, 24, 3);
                    TileDesc& td = rdp.tiles[tile];
                    uint8_t cms = (uint8_t)C1(w1, 8, 2);
                    uint8_t cmt = (uint8_t)C1(w1, 18, 2);
                    const uint32_t masks = C1(w1, 4, 4);
                    const uint32_t maskt = C1(w1, 14, 4);
                    if (cms == TX_WRAP && masks == 0) cms = TX_CLAMP;
                    if (cmt == TX_WRAP && maskt == 0) cmt = TX_CLAMP;

                    td.fmt = (uint8_t)C0(w0, 21, 3);
                    td.siz = (uint8_t)C0(w0, 19, 2);
                    td.lineSizeBytes = C0(w0, 9, 9) * 8u;
                    td.tmem = (uint16_t)C0(w0, 0, 9);
                    td.tmemIndex = (td.tmem != 0) ? 1 : 0;
                    td.palette = (uint8_t)C1(w1, 20, 4);
                    td.cmt = cmt;
                    td.shiftt = (uint8_t)C1(w1, 10, 4);
                    td.cms = cms;
                    td.shifts = (uint8_t)C1(w1, 0, 4);
                    rdp.texChanged[0] = rdp.texChanged[1] = true;
                    break;
                }

                case OP_SETTILESIZE: {
                    const uint8_t tile = (uint8_t)C1(w1, 24, 3);
                    TileDesc& td = rdp.tiles[tile];
                    td.uls = (uint16_t)C0(w0, 12, 12);
                    td.ult = (uint16_t)C0(w0, 0, 12);
                    td.lrs = (uint16_t)C1(w1, 12, 12);
                    td.lrt = (uint16_t)C1(w1, 0, 12);
                    rdp.texChanged[0] = rdp.texChanged[1] = true;
                    break;
                }

                case OP_LOADTLUT: {
                    const uint8_t tile = (uint8_t)C1(w1, 24, 3);
                    const uint32_t highIdx = C1(w1, 14, 10);
                    const uint8_t* origSrc = rdp.texToLoad.addr;
                    if (!origSrc) break;
                    const uint32_t entryCount = highIdx + 1u;
                    const uint32_t byteCount = entryCount * 2u;
                    if (byteCount == 0 || byteCount > 512u || readableBytesFrom(origSrc, byteCount) < byteCount) {
                        break;
                    }
                    const uint8_t* src = origSrc;

                    uint8_t swapped[512];
                    if (xg2_is_native16(src) != 0) {
                        for (uint32_t k = 0; k < byteCount; k += 2) {
                            swapped[k] = src[k + 1];
                            swapped[k + 1] = src[k];
                        }
                        src = swapped;
                    }

                    const uint16_t tmem = rdp.tiles[tile].tmem;
                    if (tmem >= 256) {
                        const uint32_t palByteOff = (uint32_t)(tmem - 256u) * 2u;
                        rdp.palDirty = true;
                        if (highIdx == 255 && palByteOff == 0) {
                            std::memcpy(rdp.paletteStaging[0], src, 256);
                            std::memcpy(rdp.paletteStaging[1], src + 256, 256);
                            rdp.palettes[0] = rdp.paletteStaging[0];
                            rdp.palettes[1] = rdp.paletteStaging[1];
                            rdp.paletteDramAddr[0] = origSrc;
                            rdp.paletteDramAddr[1] = origSrc + 256;
                        } else if (palByteOff < 256) {
                            const uint32_t copyLen = std::min<uint32_t>(byteCount, 256u - palByteOff);
                            std::memcpy(rdp.paletteStaging[0] + palByteOff, src, copyLen);
                            rdp.palettes[0] = rdp.paletteStaging[0];
                            rdp.paletteDramAddr[0] = origSrc;
                        } else if (palByteOff < 512) {
                            const uint32_t off2 = palByteOff - 256u;
                            const uint32_t copyLen = std::min<uint32_t>(byteCount, 256u - off2);
                            std::memcpy(rdp.paletteStaging[1] + off2, src, copyLen);
                            rdp.palettes[1] = rdp.paletteStaging[1];
                            rdp.paletteDramAddr[1] = origSrc;
                        }
                    } else {
                        const uint32_t copyLen = std::min<uint32_t>(byteCount, 256u);
                        std::memcpy(rdp.paletteStaging[1], src, copyLen);
                        rdp.palettes[1] = rdp.paletteStaging[1];
                        rdp.paletteDramAddr[1] = origSrc;
                    }
                    rdp.texChanged[0] = rdp.texChanged[1] = true;
                    break;
                }

                case OP_LOADBLOCK: {
                    const uint8_t tile = (uint8_t)C1(w1, 24, 3);
                    const uint32_t lrs = C1(w1, 12, 12);
                    int shift = 0;
                    switch (rdp.texToLoad.siz) {
                        case IM_SIZ_4b:  shift = -1; break;
                        case IM_SIZ_8b:  shift = 0; break;
                        case IM_SIZ_16b: shift = 1; break;
                        case IM_SIZ_32b: shift = 2; break;
                    }
                    const uint32_t origBytes = (shift >= 0) ? ((lrs + 1u) << shift) : ((lrs + 1u) >> (-shift));
                    uint32_t actualLine = origBytes;
                    if (rdp.texToLoad.width > 1) {
                        uint32_t cand = rdp.texToLoad.width;
                        switch (rdp.texToLoad.siz) {
                            case IM_SIZ_4b:  cand = (rdp.texToLoad.width + 1u) / 2u; break;
                            case IM_SIZ_8b:  cand = rdp.texToLoad.width; break;
                            case IM_SIZ_16b: cand = rdp.texToLoad.width * 2u; break;
                            case IM_SIZ_32b: cand = rdp.texToLoad.width * 4u; break;
                        }
                        if (cand > 0 && cand < origBytes && (origBytes % cand) == 0) {
                            actualLine = cand;
                        }
                    }
                    const uint8_t tmIdx = rdp.tiles[tile].tmemIndex;
                    LoadedTexSlot& lt = rdp.loadedTex[tmIdx];
                    if (rdp.texToLoad.addr && origBytes > 0 &&
                        readableBytesFrom(rdp.texToLoad.addr, origBytes) >= origBytes) {
                        lt.addr = rdp.texToLoad.addr;
                        lt.origSizeBytes = origBytes;
                        lt.sizeBytes = origBytes;
                        lt.lineBytes = actualLine;
                        lt.fullLineBytes = actualLine;
                    } else {
                        lt = {};
                    }
                    rdp.texChanged[tmIdx] = true;
                    break;
                }

                case OP_LOADTILE: {
                    const uint8_t tile = (uint8_t)C1(w1, 24, 3);
                    const uint32_t uls = C0(w0, 12, 12);
                    const uint32_t ult = C0(w0, 0, 12);
                    const uint32_t lrs = C1(w1, 12, 12);
                    const uint32_t lrt = C1(w1, 0, 12);
                    uint32_t shift = 0;
                    if (rdp.texToLoad.siz == IM_SIZ_16b) shift = 1;
                    else if (rdp.texToLoad.siz == IM_SIZ_32b) shift = 2;

                    const uint32_t offX = (uls >> 2) << shift;
                    const uint32_t offY = (ult >> 2);
                    const uint32_t tw = (((lrs >= uls) ? (lrs - uls) : 0u) >> 2) + 1u;
                    const uint32_t th = (((lrt >= ult) ? (lrt - ult) : 0u) >> 2) + 1u;
                    const uint32_t tileLine = tw << shift;
                    const uint32_t fullLine = rdp.texToLoad.width << shift;
                    const uint32_t origBytes = tileLine * th;
                    const uint32_t startOff = fullLine * offY + offX;

                    const uint8_t tmIdx = rdp.tiles[tile].tmemIndex;
                    LoadedTexSlot& lt = rdp.loadedTex[tmIdx];
                    const uint8_t* candAddr = rdp.texToLoad.addr ? (rdp.texToLoad.addr + startOff) : nullptr;
                    const size_t needSpan = (th > 1 && fullLine > tileLine)
                        ? ((size_t)(th - 1) * (size_t)fullLine + (size_t)tileLine)
                        : (size_t)origBytes;
                    if (candAddr && needSpan > 0 && readableBytesFrom(candAddr, needSpan) >= needSpan) {
                        lt.addr = candAddr;
                        lt.origSizeBytes = origBytes;
                        lt.sizeBytes = origBytes;
                        lt.lineBytes = tileLine;
                        lt.fullLineBytes = fullLine;
                    } else {
                        lt = {};
                    }

                    rdp.tiles[tile].uls = (uint16_t)uls;
                    rdp.tiles[tile].ult = (uint16_t)ult;
                    rdp.tiles[tile].lrs = (uint16_t)lrs;
                    rdp.tiles[tile].lrt = (uint16_t)lrt;
                    rdp.texChanged[tmIdx] = true;
                    break;
                }

                case OP_TEXRECT:
                case OP_TEXRECTFLIP: {
                    int32_t lrx = (int32_t)C0(w0, 12, 12);
                    int32_t lry = (int32_t)C0(w0, 0, 12);
                    const uint8_t tile = (uint8_t)C1(w1, 24, 3);
                    int32_t ulx = (int32_t)C1(w1, 12, 12);
                    int32_t uly = (int32_t)C1(w1, 0, 12);
                    if (Fast::gXg2WidePerspective) {
                        const int32_t mid = (int32_t)kNativeWidth * 2;
                        if (ulx - mid > 0x800) ulx -= 0x1000;
                        if (lrx - mid > 0x800) lrx -= 0x1000;
                    }
                    DlStackFrame& cur = stack[sp - 1];
                    if (cur.remWords < 2) {
                        const size_t refreshed = readableBytesFrom(cur.ptr, 2 * sizeof(GfxWord));
                        cur.remWords = refreshed / sizeof(GfxWord);
                    }
                    if (!cur.ptr || cur.remWords < 2) break;
                    const GfxWord* c1 = cur.ptr;
                    const GfxWord* c2 = c1 + 1;
                    cur.ptr = c1 + 2;
                    cur.remWords -= 2;

                    const int16_t uls  = (int16_t)C1(c1->w1, 16, 16);
                    const int16_t ult  = (int16_t)C1(c1->w1, 0, 16);
                    const int16_t dsdx = (int16_t)C1(c2->w1, 16, 16);
                    const int16_t dtdy = (int16_t)C1(c2->w1, 0, 16);
                    opTexRect(ulx, uly, lrx, lry, tile, uls, ult, dsdx, dtdy, op == OP_TEXRECTFLIP);
                    break;
                }

                case OP_FILLRECT:
                    opFillRect((int32_t)C1(w1, 12, 12), (int32_t)C1(w1, 0, 12),
                               (int32_t)C0(w0, 12, 12), (int32_t)C0(w0, 0, 12));
                    break;

                default:
                    break;
            }
        }
    }

    // -----------------------------------------------------------------------
    // 3D Ghost Bike Hologram Overlay in Main Metal Pass
    // -----------------------------------------------------------------------
    static void appendCyberBikeWireframe(
        std::vector<OverlayVertex>& outLines,
        float cx, float cy, float cz,
        float fx, float fy, float fz,
        float ux, float uy, float uz,
        const float projMtx[4][4],
        float r, float g, float b, float alpha,
        float scale = 1.0f
    ) {
        float fwd[3] = { fx, fy, fz };
        if (std::sqrt(fwd[0]*fwd[0] + fwd[1]*fwd[1] + fwd[2]*fwd[2]) < 1e-4f) {
            fwd[0] = 0.0f; fwd[1] = 0.0f; fwd[2] = 1.0f;
        }
        normalize3(fwd);

        float up[3] = { ux, uy, uz };
        if (std::sqrt(up[0]*up[0] + up[1]*up[1] + up[2]*up[2]) < 1e-4f) {
            up[0] = 0.0f; up[1] = 1.0f; up[2] = 0.0f;
        }
        normalize3(up);

        float right[3] = {
            fwd[1] * up[2] - fwd[2] * up[1],
            fwd[2] * up[0] - fwd[0] * up[2],
            fwd[0] * up[1] - fwd[1] * up[0]
        };
        if (std::sqrt(right[0]*right[0] + right[1]*right[1] + right[2]*right[2]) < 1e-4f) {
            right[0] = 1.0f; right[1] = 0.0f; right[2] = 0.0f;
        }
        normalize3(right);

        auto toClip = [&](float lx, float ly, float lz, float clipOut[4]) {
            const float wx = cx + (right[0] * lx + up[0] * ly + fwd[0] * lz) * scale;
            const float wy = cy + (right[1] * lx + up[1] * ly + fwd[1] * lz) * scale;
            const float wz = cz + (right[2] * lx + up[2] * ly + fwd[2] * lz) * scale;
            const float px = wx * projMtx[0][0] + wy * projMtx[1][0] + wz * projMtx[2][0] + projMtx[3][0];
            const float py = wx * projMtx[0][1] + wy * projMtx[1][1] + wz * projMtx[2][1] + projMtx[3][1];
            const float pz = wx * projMtx[0][2] + wy * projMtx[1][2] + wz * projMtx[2][2] + projMtx[3][2];
            const float pw = wx * projMtx[0][3] + wy * projMtx[1][3] + wz * projMtx[2][3] + projMtx[3][3];
            clipOut[0] = px;
            clipOut[1] = py;
            clipOut[2] = (pz + pw) * 0.5f;
            clipOut[3] = pw;
        };

        // Futuristic cyber-bike hull vertices (N64 bike world scale ~28 units long, ~10 wide, ~11 tall)
        const float kPts[][3] = {
            {  0.0f,  5.0f,  18.0f }, // 0: nose cone tip
            { -5.5f,  3.5f,   4.0f }, // 1: left fairing
            {  5.5f,  3.5f,   4.0f }, // 2: right fairing
            {  0.0f,  9.5f,  -1.0f }, // 3: cockpit canopy peak
            { -4.5f,  4.0f, -15.0f }, // 4: left thruster tail
            {  4.5f,  4.0f, -15.0f }, // 5: right thruster tail
            {  0.0f,  1.2f,  12.0f }, // 6: front wheel keel
            {  0.0f,  1.2f, -14.0f }, // 7: rear wheel keel
            {  0.0f, 16.0f,   0.0f }, // 8: overhead holographic beacon apex
        };
        const int kEdges[][2] = {
            {0,1}, {0,2}, {0,3}, {0,6},
            {1,3}, {2,3}, {1,4}, {2,5},
            {3,4}, {3,5}, {4,5}, {4,7},
            {5,7}, {6,7}, {1,6}, {2,6},
            {3,8}, {1,8}, {2,8}
        };

        for (const auto& e : kEdges) {
            OverlayVertex v0 = {}, v1 = {};
            toClip(kPts[e[0]][0], kPts[e[0]][1], kPts[e[0]][2], v0.pos);
            toClip(kPts[e[1]][0], kPts[e[1]][1], kPts[e[1]][2], v1.pos);
            if (v0.pos[3] <= 0.1f && v1.pos[3] <= 0.1f) continue;
            const bool isBeacon = (e[1] == 8);
            const float a = isBeacon ? (alpha * 0.65f) : alpha;
            v0.color[0] = r; v0.color[1] = g; v0.color[2] = b; v0.color[3] = a;
            v1.color[0] = r; v1.color[1] = g; v1.color[2] = b; v1.color[3] = a;
            outLines.push_back(v0);
            outLines.push_back(v1);
        }
    }

    void renderGhostHologramIfActive(float edrPeak) {
        if (!encoder || !haveRaceCamera) return;
        if (!player0ActivelyRacing.load(std::memory_order_relaxed)) return;
        XG2BikeWorldPose ghost = {};
        if (!xg2_bridge_read_ghost_pose(&ghost) || !ghost.active || !ghost.in_race) return;
        XG2BikeWorldPose p0 = {};
        xg2_bridge_read_player_pose(0, &p0);
        if (!p0.active || !p0.in_race || ghost.track_id != p0.track_id) return;

        // Read active race camera world origin from D_80090EA0 (80067DB4.c)
        const auto* camBase = (const uint8_t*)xg2_n64_to_pc(0x80090EA0u);
        if (!camBase || readableBytesFrom(camBase, 12) < 12) return;
        const float camX = ReadMemAt<float>(camBase, 0x00);
        const float camY = ReadMemAt<float>(camBase, 0x04);
        const float camZ = ReadMemAt<float>(camBase, 0x08);
        if (!std::isfinite(camX) || !std::isfinite(camY) || !std::isfinite(camZ)) return;

        std::vector<OverlayVertex> lines;
        lines.reserve(64);
        const float glow = std::max(1.0f, std::min(edrPeak, 1.85f));
        float effProj[4][4];
        std::memcpy(effProj, raceProjMatrix, sizeof(effProj));
        for (int r = 0; r < 4; r++) {
            effProj[r][0] *= raceClipScaleX;
            effProj[r][1] *= raceClipScaleY;
        }
        appendCyberBikeWireframe(
            lines,
            ghost.pos_x - camX,
            ghost.pos_y - camY,
            ghost.pos_z - camZ,
            ghost.fwd_x, ghost.fwd_y, ghost.fwd_z,
            ghost.up_x,  ghost.up_y,  ghost.up_z,
            effProj,
            0.05f * glow, 0.96f * glow, 1.00f * glow, 0.86f,
            1.15f
        );
        if (lines.empty()) return;

        const int fmtIdx = (activeColorFormat == MTLPixelFormatRGBA16Float) ? 1 : 0;
        id<MTLRenderPipelineState> overPso = pipelines[fmtIdx].overlayAlpha;
        if (!overPso) return;

        size_t off = 0;
        if (!appendToVbo(lines.data(), lines.size() * sizeof(OverlayVertex), off)) return;
        [encoder setViewport:raceMtlViewport];
        MTLScissorRect fullSc = { 0, 0, targetW, targetH };
        [encoder setScissorRect:fullSc];
        [encoder setRenderPipelineState:overPso];
        [encoder setDepthStencilState:normalDS[0][2]]; // depth read LessEqual, no depth write
        [encoder setVertexBuffer:vboPool[vboSlot] offset:off atIndex:0];
        [encoder drawPrimitives:MTLPrimitiveTypeLine vertexStart:0 vertexCount:lines.size()];
    }

    // -----------------------------------------------------------------------
    // Secondary 256x96 Backward-Facing Rear-View Mirror Metal Pass (Real 3D Track Geometry + Depth-Occluded Bikes)
    // -----------------------------------------------------------------------
    static void buildRearMirrorCameraMatrices(
        const XG2BikeWorldPose& pose,
        float aspect,
        float farDist,
        float outEye[3],
        float outLookDir[3],
        float outZeroEyeVP[4][4],
        float outWorldVP[4][4]
    ) {
        // Rear camera mounted above the bike tail looking along -pose.fwd, mirrored horizontally (-X)
        float back[3] = { -pose.fwd_x, -pose.fwd_y, -pose.fwd_z };
        if (std::sqrt(back[0]*back[0] + back[1]*back[1] + back[2]*back[2]) < 1e-4f) {
            back[0] = 0.0f; back[1] = 0.0f; back[2] = -1.0f;
        }
        normalize3(back);

        float up[3] = { pose.up_x, pose.up_y, pose.up_z };
        if (std::sqrt(up[0]*up[0] + up[1]*up[1] + up[2]*up[2]) < 1e-4f) {
            up[0] = 0.0f; up[1] = 1.0f; up[2] = 0.0f;
        }
        normalize3(up);

        // Slight upward pitch so approaching rivals, bends, barriers, and horizon sit cleanly in the 256x96 mirror frame
        float lookDir[3] = {
            back[0] + up[0] * 0.08f,
            back[1] + up[1] * 0.08f,
            back[2] + up[2] * 0.08f
        };
        normalize3(lookDir);

        float right[3] = {
            lookDir[1] * up[2] - lookDir[2] * up[1],
            lookDir[2] * up[0] - lookDir[0] * up[2],
            lookDir[0] * up[1] - lookDir[1] * up[0]
        };
        if (std::sqrt(right[0]*right[0] + right[1]*right[1] + right[2]*right[2]) < 1e-4f) {
            right[0] = 1.0f; right[1] = 0.0f; right[2] = 0.0f;
        }
        normalize3(right);

        float orthoUp[3] = {
            right[1] * lookDir[2] - right[2] * lookDir[1],
            right[2] * lookDir[0] - right[0] * lookDir[2],
            right[0] * lookDir[1] - right[1] * lookDir[0]
        };
        normalize3(orthoUp);

        const float eyeX = pose.pos_x + orthoUp[0] * 14.0f + back[0] * 8.0f;
        const float eyeY = pose.pos_y + orthoUp[1] * 14.0f + back[1] * 8.0f;
        const float eyeZ = pose.pos_z + orthoUp[2] * 14.0f + back[2] * 8.0f;
        outEye[0] = eyeX; outEye[1] = eyeY; outEye[2] = eyeZ;
        outLookDir[0] = lookDir[0]; outLookDir[1] = lookDir[1]; outLookDir[2] = lookDir[2];

        float viewZero[4][4] = {};
        viewZero[0][0] = right[0];    viewZero[1][0] = right[1];    viewZero[2][0] = right[2];
        viewZero[0][1] = orthoUp[0];  viewZero[1][1] = orthoUp[1];  viewZero[2][1] = orthoUp[2];
        viewZero[0][2] = -lookDir[0]; viewZero[1][2] = -lookDir[1]; viewZero[2][2] = -lookDir[2];
        viewZero[3][3] = 1.0f;

        float viewWorld[4][4];
        std::memcpy(viewWorld, viewZero, sizeof(viewZero));
        viewWorld[3][0] = -(right[0]*eyeX + right[1]*eyeY + right[2]*eyeZ);
        viewWorld[3][1] = -(orthoUp[0]*eyeX + orthoUp[1]*eyeY + orthoUp[2]*eyeZ);
        viewWorld[3][2] =  (lookDir[0]*eyeX + lookDir[1]*eyeY + lookDir[2]*eyeZ);

        const float fovy = 54.0f * 3.14159265f / 180.0f;
        const float cot = 1.0f / std::tan(fovy * 0.5f);
        const float n = 12.0f, f = std::max(1500.0f, farDist);
        float persp[4][4] = {};
        // Negative X scale mirrors left/right like an optical automotive rear-view mirror
        persp[0][0] = -cot / std::max(0.2f, aspect);
        persp[1][1] = cot;
        persp[2][2] = (n + f) / (n - f);
        persp[2][3] = -1.0f;
        persp[3][2] = (2.0f * n * f) / (n - f);

        mtxMul(outZeroEyeVP, viewZero, persp);
        mtxMul(outWorldVP, viewWorld, persp);
    }

    // Rigid camera-relative Euclidean translation matrix for static rear-view mirror track geometry chunks.
    void buildTrackChunkModelMatrix(
        const uint8_t* trkObjPtr,
        const int32_t chunkPos[3],
        const float eye[3],
        int32_t animTick,
        float outMv[4][4]
    ) {
        (void)trkObjPtr;
        (void)animTick;
        mtxIdentity(outMv);
        outMv[3][0] = (float)chunkPos[0] - eye[0];
        outMv[3][1] = (float)chunkPos[1] - eye[1];
        outMv[3][2] = (float)chunkPos[2] - eye[2];
    }

    static void appendCyberBikeSolidHull(
        std::vector<OverlayVertex>& outTris,
        float cx, float cy, float cz,
        float fx, float fy, float fz,
        float ux, float uy, float uz,
        const float projMtx[4][4],
        float r, float g, float b, float alpha,
        float scale = 1.0f
    ) {
        float fwd[3] = { fx, fy, fz };
        if (std::sqrt(fwd[0]*fwd[0] + fwd[1]*fwd[1] + fwd[2]*fwd[2]) < 1e-4f) {
            fwd[0] = 0.0f; fwd[1] = 0.0f; fwd[2] = 1.0f;
        }
        normalize3(fwd);

        float up[3] = { ux, uy, uz };
        if (std::sqrt(up[0]*up[0] + up[1]*up[1] + up[2]*up[2]) < 1e-4f) {
            up[0] = 0.0f; up[1] = 1.0f; up[2] = 0.0f;
        }
        normalize3(up);

        float right[3] = {
            fwd[1] * up[2] - fwd[2] * up[1],
            fwd[2] * up[0] - fwd[0] * up[2],
            fwd[0] * up[1] - fwd[1] * up[0]
        };
        if (std::sqrt(right[0]*right[0] + right[1]*right[1] + right[2]*right[2]) < 1e-4f) {
            right[0] = 1.0f; right[1] = 0.0f; right[2] = 0.0f;
        }
        normalize3(right);

        auto toClip = [&](float lx, float ly, float lz, OverlayVertex& ov, float shade) {
            const float wx = cx + (right[0]*lx + up[0]*ly + fwd[0]*lz) * scale;
            const float wy = cy + (right[1]*lx + up[1]*ly + fwd[1]*lz) * scale;
            const float wz = cz + (right[2]*lx + up[2]*ly + fwd[2]*lz) * scale;
            const float px = wx * projMtx[0][0] + wy * projMtx[1][0] + wz * projMtx[2][0] + projMtx[3][0];
            const float py = wx * projMtx[0][1] + wy * projMtx[1][1] + wz * projMtx[2][1] + projMtx[3][1];
            const float pz = wx * projMtx[0][2] + wy * projMtx[1][2] + wz * projMtx[2][2] + projMtx[3][2];
            const float pw = wx * projMtx[0][3] + wy * projMtx[1][3] + wz * projMtx[2][3] + projMtx[3][3];
            ov.pos[0] = px;
            ov.pos[1] = py;
            ov.pos[2] = (pz + pw) * 0.5f;
            ov.pos[3] = pw;
            ov.color[0] = r * shade;
            ov.color[1] = g * shade;
            ov.color[2] = b * shade;
            ov.color[3] = alpha;
        };

        const float pts[7][3] = {
            {  0.0f,  4.0f,  20.0f }, // 0 nose
            { -6.0f,  3.5f,   4.0f }, // 1 front-left fairing
            {  6.0f,  3.5f,   4.0f }, // 2 front-right fairing
            {  0.0f, 10.5f,  -2.0f }, // 3 canopy peak
            { -6.5f,  4.0f, -15.0f }, // 4 rear-left pod
            {  6.5f,  4.0f, -15.0f }, // 5 rear-right pod
            {  0.0f,  1.2f,  -6.0f }, // 6 keel
        };
        struct TriDef { int a, b, c; float shade; };
        const TriDef faces[10] = {
            { 0, 1, 3, 0.92f }, { 0, 3, 2, 0.92f },
            { 1, 4, 3, 0.76f }, { 2, 3, 5, 0.76f },
            { 3, 4, 5, 0.88f }, { 4, 6, 5, 0.62f },
            { 0, 6, 1, 0.58f }, { 0, 2, 6, 0.58f },
            { 1, 6, 4, 0.54f }, { 2, 5, 6, 0.54f },
        };
        for (const TriDef& f : faces) {
            OverlayVertex v0 = {}, v1 = {}, v2 = {};
            toClip(pts[f.a][0], pts[f.a][1], pts[f.a][2], v0, f.shade);
            toClip(pts[f.b][0], pts[f.b][1], pts[f.b][2], v1, f.shade);
            toClip(pts[f.c][0], pts[f.c][1], pts[f.c][2], v2, f.shade);
            if (v0.pos[3] <= 0.1f || v1.pos[3] <= 0.1f || v2.pos[3] <= 0.1f) continue;
            outTris.push_back(v0);
            outTris.push_back(v1);
            outTris.push_back(v2);
        }
    }

    int renderActualRearTrackGeometryInActivePass(
        uint32_t outW,
        uint32_t outH,
        const float eye[3],
        const float lookDir[3],
        const float rearZeroVP[4][4],
        int32_t farDist,
        int32_t fogStart,
        uint8_t skyR,
        uint8_t skyG,
        uint8_t skyB
    ) {
        const uint8_t* headSlot = (const uint8_t*)xg2_n64_to_pc(0x80174BF8u);
        if (!headSlot || readableBytesFrom(headSlot, sizeof(uint32_t)) < sizeof(uint32_t)) {
            return 0;
        }
        uint32_t headNodeP32 = 0;
        std::memcpy(&headNodeP32, headSlot, sizeof(uint32_t));
        if (headNodeP32 == 0) {
            return 0;
        }

        int32_t animTick = 0;
        if (const uint8_t* animPtr = (const uint8_t*)xg2_n64_to_pc(0x80170874u)) {
            if (readableBytesFrom(animPtr, sizeof(int32_t)) >= sizeof(int32_t)) {
                std::memcpy(&animTick, animPtr, sizeof(int32_t));
            }
        }

        const GfxWord* dlInitB98 = (const GfxWord*)xg2_n64_to_pc(0x80093B98u);
        const GfxWord* dlMirrorA28 = (const GfxWord*)xg2_n64_to_pc(0x80093A28u);
        const GfxWord* dlInitB10 = (const GfxWord*)xg2_n64_to_pc(0x80093B10u);

        auto configureRearPassState = [&](bool translucentPass) {
            rdp.vpX = 0.0f; rdp.vpY = 0.0f;
            rdp.vpW = (float)outW; rdp.vpH = (float)outH;
            rdp.vpTx = 0.5f * (float)outW; rdp.vpTy = 0.5f * (float)outH;
            rdp.vpSx = 0.5f * (float)outW; rdp.vpSy = 0.5f * (float)outH;
            rdp.vpFlipX = false; rdp.vpFlipY = false;
            rdp.scX0 = 0.0f; rdp.scY0 = 0.0f;
            rdp.scX1 = (float)outW; rdp.scY1 = (float)outH;
            rdp.vpScissorDirty = true;

            if (dlInitB98) executeDisplayList(dlInitB98);
            if (dlMirrorA28) executeDisplayList(dlMirrorA28);
            if (dlInitB10) executeDisplayList(dlInitB10);

            // Re-assert offscreen mirror viewport, scissor, fog, and projection after static setup DLs
            rdp.vpX = 0.0f; rdp.vpY = 0.0f;
            rdp.vpW = (float)outW; rdp.vpH = (float)outH;
            rdp.vpTx = 0.5f * (float)outW; rdp.vpTy = 0.5f * (float)outH;
            rdp.vpSx = 0.5f * (float)outW; rdp.vpSy = 0.5f * (float)outH;
            rdp.scX0 = 0.0f; rdp.scY0 = 0.0f;
            rdp.scX1 = (float)outW; rdp.scY1 = (float)outH;
            rdp.vpScissorDirty = true;
            applyViewportAndScissorToEncoder();

            rdp.fogColor = { skyR, skyG, skyB, 255 };
            if (fogStart >= 991) {
                rsp.fogMul = (int16_t)0x3200;
                rsp.fogOffset = (int16_t)0xCF00;
                rdp.otherModeL = translucentPass ? 0x0C1849D8u : 0x0C183078u;
            } else {
                const int32_t fi = std::clamp<int32_t>(995 - (995 - fogStart) / 16, 0, 999);
                const int32_t denom = std::max<int32_t>(1, 1000 - fi);
                rsp.fogMul = (int16_t)(128000 / denom);
                rsp.fogOffset = (int16_t)(((500 - fi) << 8) / denom);
                rdp.otherModeL = translucentPass ? 0xC81049D8u : 0xC8103078u;
            }
            rsp.geometryMode = (rsp.geometryMode & ~GEO_CULL_BOTH) | GEO_CULL_BACK | GEO_ZBUFFER | GEO_SHADE | GEO_SHADING_SMOOTH | GEO_FOG;
            std::memcpy(rsp.pMatrix, rearZeroVP, sizeof(rsp.pMatrix));
        };

        const float rad = std::max(1500.0f, (float)farDist);
        int drawnChunks = 0;

        for (int pass = 0; pass < 2; pass++) {
            const bool isTranslucent = (pass == 1);
            configureRearPassState(isTranslucent);

            uint32_t curNodeP32 = headNodeP32;
            for (int hop = 0; hop < 64 && curNodeP32 != 0; hop++) {
                const uint8_t* ndPtr = (const uint8_t*)xg2_p32_decode(curNodeP32);
                if (!ndPtr || readableBytesFrom(ndPtr, 0x88) < 0x88) break;

                uint32_t nextP32 = 0, trkP32 = 0;
                std::memcpy(&nextP32, ndPtr + 0x00, sizeof(uint32_t));
                std::memcpy(&trkP32,  ndPtr + 0x84, sizeof(uint32_t));
                curNodeP32 = nextP32;

                const uint8_t* trkPtr = (const uint8_t*)xg2_p32_decode(trkP32);
                if (!trkPtr || readableBytesFrom(trkPtr, 0x28) < 0x28) continue;

                uint32_t chunksP32 = 0;
                int32_t opaqueCnt = 0, transCnt = 0;
                std::memcpy(&chunksP32, trkPtr + 0x18, sizeof(uint32_t));
                std::memcpy(&opaqueCnt, trkPtr + 0x20, sizeof(int32_t));
                std::memcpy(&transCnt,  trkPtr + 0x24, sizeof(int32_t));
                if (opaqueCnt < 0 || opaqueCnt > 4096) continue;
                if (transCnt < 0 || transCnt > 4096) transCnt = 0;

                const int32_t startIdx = isTranslucent ? opaqueCnt : 0;
                const int32_t count = isTranslucent ? transCnt : opaqueCnt;
                if (count <= 0) continue;

                const uint8_t* chunksBase = (const uint8_t*)xg2_p32_decode(chunksP32);
                const size_t totalBytesNeeded = (size_t)(startIdx + count) * 0x28u;
                if (!chunksBase || readableBytesFrom(chunksBase, totalBytesNeeded) < totalBytesNeeded) continue;

                for (int32_t ci = 0; ci < count; ci++) {
                    const uint8_t* bx = chunksBase + (size_t)(startIdx + ci) * 0x28u;
                    int32_t cPos[3], cMin[3], cMax[3];
                    uint32_t dlP32 = 0;
                    std::memcpy(cPos,   bx + 0x00, 12);
                    std::memcpy(cMin,   bx + 0x0C, 12);
                    std::memcpy(cMax,   bx + 0x18, 12);
                    std::memcpy(&dlP32, bx + 0x24, 4);
                    if (dlP32 == 0) continue;

                    const float minDx = (float)cMin[0] - eye[0], maxDx = (float)cMax[0] - eye[0];
                    const float minDy = (float)cMin[1] - eye[1], maxDy = (float)cMax[1] - eye[1];
                    const float minDz = (float)cMin[2] - eye[2], maxDz = (float)cMax[2] - eye[2];
                    if (minDx >= rad || minDy >= rad || minDz >= rad ||
                        maxDx <= -rad || maxDy <= -rad || maxDz <= -rad) {
                        continue;
                    }

                    bool inRearHalf = false;
                    const float xs[2] = { minDx, maxDx };
                    const float ys[2] = { minDy, maxDy };
                    const float zs[2] = { minDz, maxDz };
                    for (int corner = 0; corner < 8; corner++) {
                        const float vx = xs[corner & 1];
                        const float vy = ys[(corner & 2) >> 1];
                        const float vz = zs[(corner & 4) >> 2];
                        if (lookDir[0]*vx + lookDir[1]*vy + lookDir[2]*vz >= -32.0f) {
                            inRearHalf = true;
                            break;
                        }
                    }
                    if (!inRearHalf) continue;

                    const GfxWord* chunkDl = (const GfxWord*)segAddr(dlP32);
                    if (!chunkDl || readableBytesFrom(chunkDl, sizeof(GfxWord)) < sizeof(GfxWord)) continue;

                    rsp.mvDepth = 1;
                    buildTrackChunkModelMatrix(trkPtr, cPos, eye, animTick, rsp.mvStack[0]);
                    rsp.lightsChanged = true;
                    std::memcpy(rsp.pMatrix, rearZeroVP, sizeof(rsp.pMatrix));
                    mtxMul(rsp.mpMatrix, rsp.mvStack[0], rsp.pMatrix);
                    executeDisplayList(chunkDl);
                    drawnChunks++;
                }
            }
            flushBatch();
        }
        return drawnChunks;
    }

    void encodeBackward3DCorridorToTarget(
        id<MTLCommandBuffer> cmdBuf,
        id<MTLTexture> dstColorTex,
        id<MTLTexture> dstDepthTex,
        uint32_t outW,
        uint32_t outH,
        const XG2BikeWorldPose& pose,
        float edrPeak,
        int viewerBikeIndex = 0
    ) {
        if (!cmdBuf || !dstColorTex || !dstDepthTex) return;
        const uint32_t maxTexW = (uint32_t)std::min<NSUInteger>(dstColorTex.width, dstDepthTex.width);
        const uint32_t maxTexH = (uint32_t)std::min<NSUInteger>(dstColorTex.height, dstDepthTex.height);
        outW = std::min(outW, maxTexW);
        outH = std::min(outH, maxTexH);
        if (outW == 0 || outH == 0) return;
        const int fmtIdx = (dstColorTex.pixelFormat == MTLPixelFormatRGBA16Float) ? 1 : 0;
        id<MTLRenderPipelineState> overPso = pipelines[fmtIdx].overlayAlpha;
        if (!overPso) return;

        // Read live track sky/fog color & clip distance from camera 0 (D_80090EA0[0], 80067DB4.c:17-25, 99-103)
        int32_t camFarDist = 6000;
        int32_t camFogStart = 960;
        uint8_t skyR = 6, skyG = 12, skyB = 24;
        if (const uint8_t* cam0 = (const uint8_t*)xg2_n64_to_pc(0x80090EA0u)) {
            if (readableBytesFrom(cam0, 0x140) >= 0x140) {
                int32_t rawFar = 0, rawFog = 0, rawFlash = 0;
                std::memcpy(&rawFar,   cam0 + 0xB0,  sizeof(int32_t));
                std::memcpy(&rawFog,   cam0 + 0xB4,  sizeof(int32_t));
                std::memcpy(&rawFlash, cam0 + 0x134, sizeof(int32_t));
                if (rawFar >= 800 && rawFar <= 30000) camFarDist = rawFar;
                if (rawFog >= 0 && rawFog <= 1000) camFogStart = rawFog;
                const int32_t flash = std::clamp<int32_t>(rawFlash, 0, 255);
                const int32_t invF = 255 - flash;
                skyR = (uint8_t)std::clamp<int32_t>((cam0[0xBC] * invF) / 255 + flash, 0, 255);
                skyG = (uint8_t)std::clamp<int32_t>((cam0[0xBD] * invF) / 255 + flash, 0, 255);
                skyB = (uint8_t)std::clamp<int32_t>((cam0[0xBE] * invF) / 255 + flash, 0, 255);
            }
        }

        float eye[3] = {};
        float lookDir[3] = {};
        float rearZeroVP[4][4] = {};
        float rearWorldVP[4][4] = {};
        buildRearMirrorCameraMatrices(
            pose,
            (float)outW / (float)outH,
            (float)camFarDist * 0.85f,
            eye,
            lookDir,
            rearZeroVP,
            rearWorldVP
        );
        const float glow = (fmtIdx == 1) ? std::max(1.0f, std::min(edrPeak, 1.8f)) : 1.0f;

        float back[3] = { -pose.fwd_x, -pose.fwd_y, -pose.fwd_z };
        if (std::sqrt(back[0]*back[0] + back[1]*back[1] + back[2]*back[2]) < 1e-4f) {
            back[0] = 0.0f; back[1] = 0.0f; back[2] = -1.0f;
        }
        normalize3(back);

        MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = dstColorTex;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp.colorAttachments[0].clearColor = MTLClearColorMake(skyR / 255.0, skyG / 255.0, skyB / 255.0, 1.0);
        rp.depthAttachment.texture = dstDepthTex;
        rp.depthAttachment.loadAction = MTLLoadActionClear;
        rp.depthAttachment.storeAction = MTLStoreActionDontCare;
        rp.depthAttachment.clearDepth = 1.0;
        rp.stencilAttachment.texture = dstDepthTex;
        rp.stencilAttachment.loadAction = MTLLoadActionClear;
        rp.stencilAttachment.storeAction = MTLStoreActionDontCare;
        rp.stencilAttachment.clearStencil = 0;

        id<MTLRenderCommandEncoder> mEnc = [cmdBuf renderCommandEncoderWithDescriptor:rp];
        if (!mEnc) return;

        // Save main-pass renderer state so F3DEX2 track display-list execution leaves main-frame flags untouched
        const uint32_t savedTargetW = targetW;
        const uint32_t savedTargetH = targetH;
        const uint32_t savedNativeW = frameNativeW;
        const uint32_t savedNativeH = frameNativeH;
        const MTLPixelFormat savedColorFmt = activeColorFormat;
        const float savedEdr = currentEdrHeadroom;
        const bool savedTop3D = sawTopHalf3D;
        const bool savedBot3D = sawBottomHalf3D;
        const bool savedLeft3D = sawLeftHalf3D;
        const bool savedRight3D = sawRightHalf3D;
        const bool savedHaveCam = haveRaceCamera;
        uintptr_t savedSegments[16];
        std::memcpy(savedSegments, rdp.segments, sizeof(savedSegments));

        encoder = mEnc;
        targetW = outW;
        targetH = outH;
        frameNativeW = outW;
        frameNativeH = outH;
        activeColorFormat = dstColorTex.pixelFormat;
        currentEdrHeadroom = glow;
        decalStencilRef = 0;
        batchVerts.clear();
        customOffscreenPass = true;
        customMirrorFlipCull = true;
        suppressCpuDepthRecording = true;

        // 1. Render live 3D track geometry (bends, tunnels, walls, barriers, textures) from D_80174BF8
        const int drawnTrackChunks = renderActualRearTrackGeometryInActivePass(
            outW, outH, eye, lookDir, rearZeroVP, camFarDist, camFogStart, skyR, skyG, skyB
        );

        // Restore main-pass state flags immediately after F3DEX2 track rendering
        customOffscreenPass = false;
        customMirrorFlipCull = false;
        suppressCpuDepthRecording = false;
        targetW = savedTargetW;
        targetH = savedTargetH;
        frameNativeW = savedNativeW;
        frameNativeH = savedNativeH;
        activeColorFormat = savedColorFmt;
        currentEdrHeadroom = savedEdr;
        sawTopHalf3D = savedTop3D;
        sawBottomHalf3D = savedBot3D;
        sawLeftHalf3D = savedLeft3D;
        sawRightHalf3D = savedRight3D;
        haveRaceCamera = savedHaveCam;
        std::memcpy(rdp.segments, savedSegments, sizeof(savedSegments));
        encoder = nil;

        // 2. Render active rival cyber-bikes (1..11) and Ghost Bike with hardware depth testing against the 3D track
        std::vector<OverlayVertex> bikeHullTris;
        std::vector<OverlayVertex> bikeWireLines;
        bikeHullTris.reserve(256);
        bikeWireLines.reserve(256);

        if (drawnTrackChunks == 0) {
            // Minimal fallback horizon line only during the momentary pre-stream frame before D_80174BF8 populates
            float up[3] = { pose.up_x, pose.up_y, pose.up_z };
            if (std::sqrt(up[0]*up[0] + up[1]*up[1] + up[2]*up[2]) < 1e-4f) {
                up[0] = 0.0f; up[1] = 1.0f; up[2] = 0.0f;
            }
            normalize3(up);
            float side[3] = {
                back[1] * up[2] - back[2] * up[1],
                back[2] * up[0] - back[0] * up[2],
                back[0] * up[1] - back[1] * up[0]
            };
            normalize3(side);
            auto projW = [&](float wx, float wy, float wz, OverlayVertex& ov) {
                const float px = wx * rearWorldVP[0][0] + wy * rearWorldVP[1][0] + wz * rearWorldVP[2][0] + rearWorldVP[3][0];
                const float py = wx * rearWorldVP[0][1] + wy * rearWorldVP[1][1] + wz * rearWorldVP[2][1] + rearWorldVP[3][1];
                const float pz = wx * rearWorldVP[0][2] + wy * rearWorldVP[1][2] + wz * rearWorldVP[2][2] + rearWorldVP[3][2];
                const float pw = wx * rearWorldVP[0][3] + wy * rearWorldVP[1][3] + wz * rearWorldVP[2][3] + rearWorldVP[3][3];
                ov.pos[0] = px; ov.pos[1] = py; ov.pos[2] = (pz + pw) * 0.5f; ov.pos[3] = pw;
                ov.color[0] = 0.0f; ov.color[1] = 0.85f * glow; ov.color[2] = 1.0f * glow; ov.color[3] = 0.45f;
            };
            OverlayVertex h0 = {}, h1 = {};
            projW(pose.pos_x - side[0]*240.0f + back[0]*600.0f, pose.pos_y - side[1]*240.0f + back[1]*600.0f, pose.pos_z - side[2]*240.0f + back[2]*600.0f, h0);
            projW(pose.pos_x + side[0]*240.0f + back[0]*600.0f, pose.pos_y + side[1]*240.0f + back[1]*600.0f, pose.pos_z + side[2]*240.0f + back[2]*600.0f, h1);
            if (h0.pos[3] > 0.1f && h1.pos[3] > 0.1f) {
                bikeWireLines.push_back(h0);
                bikeWireLines.push_back(h1);
            }
        }

        std::array<XG2BikeWorldPose, 12> fieldPoses{};
        uint32_t fieldCount = 0;
        {
            std::lock_guard<std::mutex> lk(bikePosesMutex);
            fieldPoses = allBikePoses;
            fieldCount = std::min<uint32_t>(allBikePoseCount, 12u);
        }
        if (fieldCount == 0) {
            fieldCount = 4;
            for (uint32_t i = 0; i < 4; i++) {
                xg2_bridge_read_player_pose((int)i, &fieldPoses[i]);
            }
        }
        for (uint32_t i = 0; i < fieldCount; i++) {
            if ((int)i == viewerBikeIndex) continue;
            const XG2BikeWorldPose& rival = fieldPoses[i];
            if (!rival.active || !rival.in_race) continue;
            if (!std::isfinite(rival.pos_x) || !std::isfinite(rival.pos_y) || !std::isfinite(rival.pos_z)) continue;

            const float dx = rival.pos_x - eye[0];
            const float dy = rival.pos_y - eye[1];
            const float dz = rival.pos_z - eye[2];
            const float rearDist = dx * lookDir[0] + dy * lookDir[1] + dz * lookDir[2];
            if (rearDist < 4.0f || rearDist > (float)camFarDist) continue;

            const bool closeThreat = rearDist < 340.0f;
            const float rCol = 1.0f * glow;
            const float gCol = (closeThreat ? 0.22f : 0.72f) * glow;
            const float bCol = (closeThreat ? 0.34f : 0.14f) * glow;
            appendCyberBikeSolidHull(
                bikeHullTris,
                rival.pos_x, rival.pos_y, rival.pos_z,
                rival.fwd_x, rival.fwd_y, rival.fwd_z,
                rival.up_x,  rival.up_y,  rival.up_z,
                rearWorldVP,
                rCol * 0.55f, gCol * 0.55f, bCol * 0.55f, 0.94f,
                1.25f
            );
            appendCyberBikeWireframe(
                bikeWireLines,
                rival.pos_x, rival.pos_y, rival.pos_z,
                rival.fwd_x, rival.fwd_y, rival.fwd_z,
                rival.up_x,  rival.up_y,  rival.up_z,
                rearWorldVP,
                rCol, gCol, bCol, 0.98f,
                1.26f
            );
        }

        XG2BikeWorldPose ghost = {};
        if (player0ActivelyRacing.load(std::memory_order_relaxed) &&
            xg2_bridge_read_ghost_pose(&ghost) &&
            ghost.active &&
            ghost.in_race &&
            ghost.track_id == pose.track_id) {
            const float dx = ghost.pos_x - eye[0];
            const float dy = ghost.pos_y - eye[1];
            const float dz = ghost.pos_z - eye[2];
            const float rearDist = dx * lookDir[0] + dy * lookDir[1] + dz * lookDir[2];
            if (rearDist >= 4.0f && rearDist <= (float)camFarDist) {
                appendCyberBikeWireframe(
                    bikeWireLines,
                    ghost.pos_x, ghost.pos_y, ghost.pos_z,
                    ghost.fwd_x, ghost.fwd_y, ghost.fwd_z,
                    ghost.up_x,  ghost.up_y,  ghost.up_z,
                    rearWorldVP,
                    0.10f * glow, 0.96f * glow, 1.0f * glow, 0.92f, 1.25f
                );
            }
        }

        MTLViewport mVp = { 0.0, 0.0, (double)outW, (double)outH, 0.0, 1.0 };
        MTLScissorRect mSc = { 0, 0, outW, outH };
        [mEnc setViewport:mVp];
        [mEnc setScissorRect:mSc];
        [mEnc setCullMode:MTLCullModeNone];
        [mEnc setDepthClipMode:MTLDepthClipModeClamp];
        [mEnc setRenderPipelineState:overPso];

        if (!bikeHullTris.empty()) {
            size_t off = 0;
            if (appendToVbo(bikeHullTris.data(), bikeHullTris.size() * sizeof(OverlayVertex), off)) {
                [mEnc setDepthStencilState:normalDS[1][2]]; // Depth LessEqual + Depth Write (occluded by track bends/barriers!)
                [mEnc setVertexBuffer:vboPool[vboSlot] offset:off atIndex:0];
                [mEnc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:bikeHullTris.size()];
            }
        }
        if (!bikeWireLines.empty()) {
            size_t off = 0;
            if (appendToVbo(bikeWireLines.data(), bikeWireLines.size() * sizeof(OverlayVertex), off)) {
                [mEnc setDepthStencilState:normalDS[0][2]]; // Depth LessEqual against track & hull depth buffer
                [mEnc setVertexBuffer:vboPool[vboSlot] offset:off atIndex:0];
                [mEnc drawPrimitives:MTLPrimitiveTypeLine vertexStart:0 vertexCount:bikeWireLines.size()];
            }
        }
        [mEnc endEncoding];
    }

    void encodeRearMirrorPass(id<MTLCommandBuffer> cmdBuf, const XG2BikeWorldPose& pose, int playerIndex, size_t slotIdx) {
        if (playerIndex < 0 || playerIndex >= 2 || slotIdx >= kInFlightSlots) return;
        encodeBackward3DCorridorToTarget(
            cmdBuf, mirrorColorTex[playerIndex][slotIdx], mirrorDepthTex[playerIndex],
            kRearMirrorW, kRearMirrorH, pose, 1.0f, playerIndex
        );
    }

    void updateRearMirrorCGImageFromSlot(int playerIndex, size_t slotIdx) {
        if (playerIndex < 0 || playerIndex >= 2 || slotIdx >= kInFlightSlots) return;
        id<MTLTexture> srcTex = mirrorColorTex[playerIndex][slotIdx];
        if (!srcTex || !srgbColorSpace) return;
        std::vector<uint8_t> bgra(kRearMirrorW * kRearMirrorH * 4);
        [srcTex getBytes:bgra.data()
             bytesPerRow:kRearMirrorW * 4
              fromRegion:MTLRegionMake2D(0, 0, kRearMirrorW, kRearMirrorH)
             mipmapLevel:0];

        CFDataRef cfData = CFDataCreate(kCFAllocatorDefault, bgra.data(), (CFIndex)bgra.size());
        if (!cfData) return;
        CGDataProviderRef provider = CGDataProviderCreateWithCFData(cfData);
        CFRelease(cfData);
        if (!provider) return;

        const CGBitmapInfo bmpInfo = (CGBitmapInfo)kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little;
        CGImageRef img = CGImageCreate(
            kRearMirrorW,
            kRearMirrorH,
            8,
            32,
            kRearMirrorW * 4,
            srgbColorSpace,
            bmpInfo,
            provider,
            nullptr,
            false,
            kCGRenderingIntentDefault
        );
        CGDataProviderRelease(provider);
        if (!img) return;

        std::lock_guard<std::mutex> lk(mirrorImageMutex);
        if (latestMirrorImage[playerIndex]) {
            CGImageRelease(latestMirrorImage[playerIndex]);
        }
        latestMirrorImage[playerIndex] = img;
    }

    void clearRearMirrorImage(int playerIndex = -1) {
        std::lock_guard<std::mutex> lk(mirrorImageMutex);
        for (int p = 0; p < 2; p++) {
            if (playerIndex < 0 || playerIndex == p) {
                if (latestMirrorImage[p]) {
                    CGImageRelease(latestMirrorImage[p]);
                    latestMirrorImage[p] = nullptr;
                }
            }
        }
    }

    void configureLayerFormatIfNeeded(CAMetalLayer* layer, MTLPixelFormat fmt, bool wantEdr) {
        if (!layer) return;
        if (layer.pixelFormat != fmt) {
            layer.pixelFormat = fmt;
        }
        CGColorSpaceRef targetCS = wantEdr ? edrColorSpace : srgbColorSpace;
        if (targetCS && layer.colorspace != targetCS) {
            layer.colorspace = targetCS;
        }
    }

    float freshLayerEdrHeadroom(bool isSecondary) const {
        const uint64_t leaseUntilNs = isSecondary
            ? secondaryEdrLeaseUntilNs.load(std::memory_order_acquire)
            : primaryEdrLeaseUntilNs.load(std::memory_order_acquire);
        if (leaseUntilNs == 0 || NowSteadyNsec() > leaseUntilNs) {
            // Lease expired (main-actor VSync CADisplayLink stalled or layer detached): immediately clamp to SDR 1.0
            return 1.0f;
        }
        const float raw = isSecondary
            ? secondaryEdrHeadroom.load(std::memory_order_relaxed)
            : primaryEdrHeadroom.load(std::memory_order_relaxed);
        return std::clamp(raw, 1.0f, 3.0f);
    }

    void encodePresentToDrawable(
        id<MTLCommandBuffer> cmdBuf,
        id<CAMetalDrawable> drawable,
        id<MTLTexture> sourceTex,
        const float uvRect[4],
        bool isSecondaryLayer
    ) {
        if (!cmdBuf || !drawable || !sourceTex) return;
        id<MTLTexture> dstTex = drawable.texture;
        if (!dstTex) return;

        const int fmtIdx = (dstTex.pixelFormat == MTLPixelFormatRGBA16Float) ? 1 : 0;
        id<MTLRenderPipelineState> blitPso = pipelines[fmtIdx].presentBlit;
        if (!blitPso) return;

        MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = dstTex;
        rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;

        id<MTLRenderCommandEncoder> pEnc = [cmdBuf renderCommandEncoderWithDescriptor:rp];
        if (!pEnc) return;
        const float livePresentHeadroom = (fmtIdx == 1)
            ? freshLayerEdrHeadroom(isSecondaryLayer)
            : 1.0f;
        MTLViewport vp = { 0.0, 0.0, (double)dstTex.width, (double)dstTex.height, 0.0, 1.0 };
        [pEnc setViewport:vp];
        [pEnc setRenderPipelineState:blitPso];
        [pEnc setVertexBytes:uvRect length:sizeof(float) * 4 atIndex:0];
        [pEnc setFragmentBytes:&livePresentHeadroom length:sizeof(float) atIndex:0];
        [pEnc setFragmentTexture:sourceTex atIndex:0];
        [pEnc setFragmentSamplerState:linearClampSampler atIndex:0];
        [pEnc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [pEnc endEncoding];
    }
};

// ---------------------------------------------------------------------------
// Public MetalFast3DRenderer Methods
// ---------------------------------------------------------------------------
MetalFast3DRenderer::MetalFast3DRenderer() : mImpl(std::make_shared<Impl>()) {}

MetalFast3DRenderer::~MetalFast3DRenderer() {
    if (mImpl && mImpl->frameSemaphore) {
        // Synchronize teardown with any in-flight command buffer completion blocks
        for (size_t i = 0; i < Impl::kInFlightSlots; i++) {
            dispatch_semaphore_wait(mImpl->frameSemaphore, DISPATCH_TIME_FOREVER);
        }
        for (size_t i = 0; i < Impl::kInFlightSlots; i++) {
            dispatch_semaphore_signal(mImpl->frameSemaphore);
        }
    }
}

bool MetalFast3DRenderer::initialize() {
    return mImpl && mImpl->initMetal();
}

bool MetalFast3DRenderer::isReady() const {
    return mImpl && mImpl->ready;
}

void MetalFast3DRenderer::setPrimaryLayer(CAMetalLayer* layer, uint32_t drawableW, uint32_t drawableH) {
    if (!mImpl) return;
    if (layer && mImpl->device && layer.device != mImpl->device) {
        layer.device = mImpl->device;
    }
    std::lock_guard<std::mutex> lk(mImpl->layerMutex);
    if (mImpl->primaryLayer != layer) {
        mImpl->primaryEdrHeadroom.store(1.0f, std::memory_order_relaxed);
        mImpl->primaryEdrLeaseUntilNs.store(0, std::memory_order_release);
    }
    mImpl->primaryLayer = layer;
    if (layer && drawableW >= 32 && drawableH >= 32) {
        mImpl->primaryDrawableW = drawableW;
        mImpl->primaryDrawableH = drawableH;
        const float aspect = (float)drawableW / (float)drawableH;
        mImpl->screenAspect.store(aspect, std::memory_order_relaxed);
    }
}

void MetalFast3DRenderer::setSecondaryLayer(CAMetalLayer* layer, uint32_t drawableW, uint32_t drawableH) {
    if (!mImpl) return;
    if (layer && mImpl->device && layer.device != mImpl->device) {
        layer.device = mImpl->device;
    }
    std::lock_guard<std::mutex> lk(mImpl->layerMutex);
    if (mImpl->secondaryLayer != layer) {
        mImpl->secondaryEdrHeadroom.store(1.0f, std::memory_order_relaxed);
        mImpl->secondaryEdrLeaseUntilNs.store(0, std::memory_order_release);
    }
    mImpl->secondaryLayer = layer;
    if (layer && drawableW >= 32 && drawableH >= 32) {
        mImpl->secondaryDrawableW = drawableW;
        mImpl->secondaryDrawableH = drawableH;
    } else if (!layer) {
        mImpl->secondaryDrawableW = 0;
        mImpl->secondaryDrawableH = 0;
    }
}

void MetalFast3DRenderer::detachLayer(CAMetalLayer* layer) {
    if (!mImpl || !layer) return;
    std::lock_guard<std::mutex> lk(mImpl->layerMutex);
    if (mImpl->primaryLayer == layer) {
        mImpl->primaryLayer = nil;
        mImpl->primaryEdrHeadroom.store(1.0f, std::memory_order_relaxed);
        mImpl->primaryEdrLeaseUntilNs.store(0, std::memory_order_release);
    }
    if (mImpl->secondaryLayer == layer) {
        mImpl->secondaryLayer = nil;
        mImpl->secondaryDrawableW = 0;
        mImpl->secondaryDrawableH = 0;
        mImpl->secondaryEdrHeadroom.store(1.0f, std::memory_order_relaxed);
        mImpl->secondaryEdrLeaseUntilNs.store(0, std::memory_order_release);
    }
}

void MetalFast3DRenderer::setSecondaryLayerActive(bool active) {
    if (!mImpl) return;
    std::lock_guard<std::mutex> lk(mImpl->layerMutex);
    mImpl->secondaryLayerActive = active;
}

void MetalFast3DRenderer::updateLayerDrawableSize(CAMetalLayer* layer, uint32_t drawableW, uint32_t drawableH) {
    if (!mImpl || !layer || drawableW < 16 || drawableH < 16) return;
    std::lock_guard<std::mutex> lk(mImpl->layerMutex);
    if (mImpl->primaryLayer == layer) {
        mImpl->primaryDrawableW = drawableW;
        mImpl->primaryDrawableH = drawableH;
        const float aspect = (float)drawableW / (float)drawableH;
        mImpl->screenAspect.store(aspect, std::memory_order_relaxed);
    }
    if (mImpl->secondaryLayer == layer) {
        mImpl->secondaryDrawableW = drawableW;
        mImpl->secondaryDrawableH = drawableH;
    }
}

float MetalFast3DRenderer::currentScreenAspect() const {
    if (!mImpl) return 16.0f / 9.0f;
    const float a = mImpl->screenAspect.load(std::memory_order_relaxed);
    return (a > 0.2f && a < 10.0f) ? a : mImpl->fallbackAspect.load(std::memory_order_relaxed);
}

float MetalFast3DRenderer::desiredGameProjectionAspect() const {
    if (!mImpl) return 4.0f / 3.0f;
    const float want = mImpl->desiredGameAspect.load(std::memory_order_relaxed);
    if (want > 0.2f && want < 20.0f) {
        return std::max(4.0f / 3.0f, want);
    }
    return std::max(4.0f / 3.0f, currentScreenAspect());
}

void MetalFast3DRenderer::notifyAppliedGameProjectionAspect(float appliedAspect) {
    if (!mImpl) return;
    if (appliedAspect > 0.2f && appliedAspect < 20.0f) {
        mImpl->appliedGameAspect.store(appliedAspect, std::memory_order_relaxed);
    }
}

void MetalFast3DRenderer::setDisplayEDRHeadroom(float availableHeadroom) {
    if (!mImpl) return;
    const float clamped = std::isfinite(availableHeadroom)
        ? std::clamp(availableHeadroom, 1.0f, 4.0f)
        : 1.0f;
    const uint64_t leaseUntilNs = (clamped > 1.001f) ? (NowSteadyNsec() + 20ULL * 1000000ULL) : 0ULL;
    mImpl->primaryEdrHeadroom.store(clamped, std::memory_order_relaxed);
    mImpl->primaryEdrLeaseUntilNs.store(leaseUntilNs, std::memory_order_release);
    mImpl->secondaryEdrHeadroom.store(clamped, std::memory_order_relaxed);
    mImpl->secondaryEdrLeaseUntilNs.store(leaseUntilNs, std::memory_order_release);
}

void MetalFast3DRenderer::updateLayerEDRHeadroom(CAMetalLayer* layer, float availableHeadroom, double leaseDurationSeconds) {
    if (!mImpl || !layer) return;
    const float clamped = std::isfinite(availableHeadroom)
        ? std::clamp(availableHeadroom, 1.0f, 4.0f)
        : 1.0f;
    const double clampedLeaseSec = std::isfinite(leaseDurationSeconds)
        ? std::clamp(leaseDurationSeconds, 0.0, 0.025)
        : 0.0;
    const uint64_t leaseUntilNs = (clamped > 1.001f && clampedLeaseSec > 0.0)
        ? (NowSteadyNsec() + static_cast<uint64_t>(clampedLeaseSec * 1e9))
        : 0ULL;

    std::lock_guard<std::mutex> lk(mImpl->layerMutex);
    if (mImpl->primaryLayer == layer) {
        mImpl->primaryEdrHeadroom.store(clamped, std::memory_order_relaxed);
        mImpl->primaryEdrLeaseUntilNs.store(leaseUntilNs, std::memory_order_release);
    }
    if (mImpl->secondaryLayer == layer) {
        mImpl->secondaryEdrHeadroom.store(clamped, std::memory_order_relaxed);
        mImpl->secondaryEdrLeaseUntilNs.store(leaseUntilNs, std::memory_order_release);
    }
}

void MetalFast3DRenderer::setPlayer0ActivelyRacing(bool activelyRacing) {
    if (!mImpl) return;
    mImpl->player0ActivelyRacing.store(activelyRacing, std::memory_order_relaxed);
}

void MetalFast3DRenderer::setAllBikeWorldPoses(const XG2BikeWorldPose* poses, uint32_t count) {
    if (!mImpl) return;
    const uint32_t clamped = (poses != nullptr) ? std::min<uint32_t>(count, 12u) : 0u;
    std::lock_guard<std::mutex> lk(mImpl->bikePosesMutex);
    mImpl->allBikePoseCount = clamped;
    for (uint32_t i = 0; i < clamped; i++) {
        mImpl->allBikePoses[i] = poses[i];
    }
    for (uint32_t i = clamped; i < 12u; i++) {
        mImpl->allBikePoses[i] = {};
    }
}

void MetalFast3DRenderer::setFallbackAspect(float aspect) {
    if (!mImpl) return;
    if (aspect > 0.2f && aspect < 10.0f) {
        std::lock_guard<std::mutex> lk(mImpl->layerMutex);
        mImpl->fallbackAspect.store(aspect, std::memory_order_relaxed);
        mImpl->screenAspect.store(aspect, std::memory_order_relaxed);
        mImpl->desiredGameAspect.store(std::max(4.0f / 3.0f, aspect), std::memory_order_relaxed);
    }
}

CGImageRef MetalFast3DRenderer::copyLatestRearMirrorImage(int playerIndex) {
    if (!mImpl || playerIndex < 0 || playerIndex >= 2) return nullptr;
    std::lock_guard<std::mutex> lk(mImpl->mirrorImageMutex);
    if (!mImpl->latestMirrorImage[playerIndex]) return nullptr;
    return CGImageRetain(mImpl->latestMirrorImage[playerIndex]);
}

void MetalFast3DRenderer::clearLatestRearMirrorImage(int playerIndex) {
    if (!mImpl) return;
    mImpl->clearRearMirrorImage(playerIndex);
}

void MetalFast3DRenderer::setExtraRearMirrorEnabled(int playerIndex, bool enabled) {
    if (!mImpl || playerIndex < 0 || playerIndex >= 2) return;
    mImpl->extraRearMirrorEnabled[playerIndex].store(enabled, std::memory_order_relaxed);
    if (!enabled) {
        mImpl->clearRearMirrorImage(playerIndex);
    }
}

bool MetalFast3DRenderer::renderDisplayList(const void* dlCommands, const XG2ViewportConfig& viewportCfg) {
    if (!dlCommands || !mImpl || !mImpl->ready || !mImpl->device || !mImpl->commandQueue) return false;

    @autoreleasepool {
        dispatch_semaphore_wait(mImpl->frameSemaphore, DISPATCH_TIME_FOREVER);

        CAMetalLayer* pLayer = nil;
        CAMetalLayer* sLayer = nil;
        uint32_t drawW = 852;
        uint32_t drawH = 480;
        uint32_t secW = 0;
        uint32_t secH = 0;
        bool secActive = false;
        {
            std::lock_guard<std::mutex> lk(mImpl->layerMutex);
            pLayer = mImpl->primaryLayer;
            sLayer = mImpl->secondaryLayer;
            if (pLayer && mImpl->primaryDrawableW >= 32 && mImpl->primaryDrawableH >= 32) {
                drawW = mImpl->primaryDrawableW;
                drawH = mImpl->primaryDrawableH;
                const float liveAspect = (float)drawW / (float)drawH;
                mImpl->screenAspect.store(liveAspect, std::memory_order_relaxed);
            } else {
                mImpl->screenAspect.store(
                    mImpl->fallbackAspect.load(std::memory_order_relaxed),
                    std::memory_order_relaxed
                );
            }
            secW = mImpl->secondaryDrawableW;
            secH = mImpl->secondaryDrawableH;
            secActive = mImpl->secondaryLayerActive;
        }

        const float freshPrimaryHeadroom = mImpl->freshLayerEdrHeadroom(false);
        const float freshSecondaryHeadroom = secActive ? mImpl->freshLayerEdrHeadroom(true) : 1.0f;
        const float availHeadroom = std::max(freshPrimaryHeadroom, freshSecondaryHeadroom);
        const float effectiveEdrPeak = viewportCfg.enable_edr_neon
            ? std::clamp(std::min(viewportCfg.edr_headroom_peak, availHeadroom), 1.0f, 3.0f)
            : 1.0f;
        const bool wantEdr = (effectiveEdrPeak > 1.01f);
        const bool primaryWantEdr = viewportCfg.enable_edr_neon && (freshPrimaryHeadroom > 1.01f);
        const bool secondaryWantEdr = viewportCfg.enable_edr_neon && secActive && (freshSecondaryHeadroom > 1.01f);
        const MTLPixelFormat targetFmt = wantEdr ? MTLPixelFormatRGBA16Float : MTLPixelFormatBGRA8Unorm;
        const MTLPixelFormat primaryLayerFmt = primaryWantEdr ? MTLPixelFormatRGBA16Float : MTLPixelFormatBGRA8Unorm;
        const MTLPixelFormat secondaryLayerFmt = secondaryWantEdr ? MTLPixelFormatRGBA16Float : MTLPixelFormatBGRA8Unorm;
        mImpl->currentEdrHeadroom = wantEdr ? effectiveEdrPeak : 1.0f;
        mImpl->framePrimaryPaneAspect = (drawH > 0) ? ((float)drawW / (float)drawH) : (16.0f / 9.0f);
        mImpl->frameSecondaryPaneAspect = (secActive && secW >= 32 && secH >= 32)
            ? ((float)secW / (float)secH)
            : mImpl->framePrimaryPaneAspect;
        mImpl->frameSecondaryActive = secActive;
        mImpl->frameAppliedGameAspect = mImpl->appliedGameAspect.load(std::memory_order_relaxed);

        if (pLayer) {
            mImpl->configureLayerFormatIfNeeded(pLayer, primaryLayerFmt, primaryWantEdr);
        }
        if (secActive && sLayer) {
            mImpl->configureLayerFormatIfNeeded(sLayer, secondaryLayerFmt, secondaryWantEdr);
        }

        if (!mImpl->ensureMainTargets(drawW, drawH, targetFmt)) {
            dispatch_semaphore_signal(mImpl->frameSemaphore);
            return false;
        }

        // Acquire command buffer BEFORE advancing vboSlot so a nil allocation never burns an in-flight slot index.
        id<MTLCommandBuffer> cmdBuf = [mImpl->commandQueue commandBuffer];
        if (!cmdBuf) {
            dispatch_semaphore_signal(mImpl->frameSemaphore);
            return false;
        }

        mImpl->frameCounter++;
        mImpl->vboSlot = (mImpl->vboSlot + 1) % Impl::kInFlightSlots;
        const size_t slotIdx = mImpl->vboSlot;
        mImpl->vboOffset = 0;
        mImpl->decalStencilRef = 0;
        mImpl->readableVmRanges.clear();
        mImpl->workingDepthTris.clear();
        mImpl->workingDepthCuts.clear();
        mImpl->batchVerts.clear();
        mImpl->resetSpStateForFrame();

        MTLRenderPassDescriptor* mainPass = [MTLRenderPassDescriptor renderPassDescriptor];
        mainPass.colorAttachments[0].texture = mImpl->mainColorTex;
        mainPass.colorAttachments[0].loadAction = MTLLoadActionClear;
        mainPass.colorAttachments[0].storeAction = MTLStoreActionStore;
        mainPass.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);
        mainPass.depthAttachment.texture = mImpl->mainDepthStencilTex;
        mainPass.depthAttachment.loadAction = MTLLoadActionClear;
        mainPass.depthAttachment.storeAction = MTLStoreActionStore;
        mainPass.depthAttachment.clearDepth = 1.0;
        mainPass.stencilAttachment.texture = mImpl->mainDepthStencilTex;
        mainPass.stencilAttachment.loadAction = MTLLoadActionClear;
        mainPass.stencilAttachment.storeAction = MTLStoreActionStore;
        mainPass.stencilAttachment.clearStencil = 0;

        mImpl->encoder = [cmdBuf renderCommandEncoderWithDescriptor:mainPass];
        if (mImpl->encoder) {
            mImpl->applyViewportAndScissorToEncoder();
            mImpl->executeDisplayList((const GfxWord*)dlCommands);
            mImpl->flushBatch();
            mImpl->renderGhostHologramIfActive(mImpl->currentEdrHeadroom);
            [mImpl->encoder endEncoding];
            mImpl->encoder = nil;
        }
        g_xg2_last_cmd = nullptr;

        // Publish CPU triangle depth scene immediately so xg2_flare_depth_update(1) reads exact N64 depth
        {
            std::lock_guard<std::mutex> lk(gDepthMutex);
            gPublishedDepthTris.swap(mImpl->workingDepthTris);
            gPublishedDepthCuts.swap(mImpl->workingDepthCuts);
        }

        // Optional developer parity readback of real Metal Depth32Float buffer when XG2_FLARE_CHECK is enabled
        static const bool kFlareCheckEnabled = (std::getenv("XG2_FLARE_CHECK") != nullptr);
        bool encodedGpuDepthCheck = false;
        const size_t depthCheckBytes = (size_t)drawW * (size_t)drawH * sizeof(float);
        if (kFlareCheckEnabled && mImpl->mainDepthStencilTex && depthCheckBytes > 0) {
            if (!mImpl->gpuDepthReadbackBuf || mImpl->gpuDepthReadbackBuf.length < depthCheckBytes) {
                mImpl->gpuDepthReadbackBuf = [mImpl->device newBufferWithLength:depthCheckBytes
                                                                        options:MTLResourceStorageModeShared];
            }
            if (mImpl->gpuDepthReadbackBuf) {
                id<MTLBlitCommandEncoder> blit = [cmdBuf blitCommandEncoder];
                if (blit) {
                    [blit copyFromTexture:mImpl->mainDepthStencilTex
                              sourceSlice:0
                              sourceLevel:0
                             sourceOrigin:MTLOriginMake(0, 0, 0)
                               sourceSize:MTLSizeMake(drawW, drawH, 1)
                                 toBuffer:mImpl->gpuDepthReadbackBuf
                        destinationOffset:0
                   destinationBytesPerRow:(NSUInteger)drawW * sizeof(float)
                 destinationBytesPerImage:depthCheckBytes
                                  options:MTLBlitOptionDepthFromDepthStencil];
                    [blit endEncoding];
                    encodedGpuDepthCheck = true;
                }
            }
        }

        // Optional secondary 256x96 Rear-View Mirror offscreen Metal passes for Player 1 (Clamshell or Tabletop REAR) and Player 2 (Tabletop REAR)
        XG2BikeWorldPose p0Pose = {};
        xg2_bridge_read_player_pose(0, &p0Pose);
        XG2BikeWorldPose p1Pose = {};
        xg2_bridge_read_player_pose(1, &p1Pose);
        const bool wantP0Mirror = viewportCfg.enable_rear_mirror || mImpl->extraRearMirrorEnabled[0].load(std::memory_order_relaxed);
        const bool wantP1Mirror = mImpl->extraRearMirrorEnabled[1].load(std::memory_order_relaxed);
        bool renderedMirrorP0 = false;
        bool renderedMirrorP1 = false;
        if (wantP0Mirror && p0Pose.active && p0Pose.in_race) {
            mImpl->encodeRearMirrorPass(cmdBuf, p0Pose, 0, slotIdx);
            renderedMirrorP0 = true;
        } else {
            mImpl->clearRearMirrorImage(0);
        }
        if (wantP1Mirror && p1Pose.active && p1Pose.in_race) {
            mImpl->encodeRearMirrorPass(cmdBuf, p1Pose, 1, slotIdx);
            renderedMirrorP1 = true;
        } else {
            mImpl->clearRearMirrorImage(1);
        }

        // Present main offscreen target to Primary CAMetalLayer (and active Tabletop Secondary 2P CAMetalLayer)
        id<CAMetalDrawable> primaryDrawable = (pLayer && drawW >= 32 && drawH >= 32)
            ? [pLayer nextDrawable]
            : nil;
        id<CAMetalDrawable> secondaryDrawable = (secActive && sLayer && secW >= 32 && secH >= 32)
            ? [sLayer nextDrawable]
            : nil;

        float primaryUvRect[4] = { 0.0f, 0.0f, 1.0f, 1.0f };
        float secondaryUvRect[4] = { 0.0f, 0.0f, 1.0f, 1.0f };
        id<MTLTexture> secondarySourceTex = mImpl->mainColorTex;

        const bool splitTopBottom = (mImpl->sawTopHalf3D && mImpl->sawBottomHalf3D);
        const bool splitLeftRight = (!splitTopBottom && mImpl->sawLeftHalf3D && mImpl->sawRightHalf3D);

        // Update next frame's desired game guPerspective aspect so neither 1P nor 2P split viewports crop horizontal FOV
        const float maxPaneAsp = secActive
            ? std::max(mImpl->framePrimaryPaneAspect, mImpl->frameSecondaryPaneAspect)
            : mImpl->framePrimaryPaneAspect;
        float nextDesiredGameAsp = std::max(4.0f / 3.0f, mImpl->framePrimaryPaneAspect);
        if (splitLeftRight) {
            nextDesiredGameAsp = std::max(4.0f / 3.0f, 2.0f * maxPaneAsp);
        } else if (splitTopBottom) {
            nextDesiredGameAsp = std::max(4.0f / 3.0f, 0.5f * maxPaneAsp);
        }
        mImpl->desiredGameAspect.store(nextDesiredGameAsp, std::memory_order_relaxed);

        // Crop Player 1's pane cleanly whenever XG2 emits a split-screen frame (both in 2P Tabletop and during 1P exit fade-out)
        if (splitTopBottom) {
            primaryUvRect[0] = 0.0f;   primaryUvRect[1] = 0.0f; primaryUvRect[2] = 1.0f; primaryUvRect[3] = 0.5f;
            secondaryUvRect[0] = 0.0f; secondaryUvRect[1] = 0.5f; secondaryUvRect[2] = 1.0f; secondaryUvRect[3] = 0.5f;
        } else if (splitLeftRight) {
            primaryUvRect[0] = 0.0f; primaryUvRect[1] = 0.0f; primaryUvRect[2] = 0.5f; primaryUvRect[3] = 1.0f;
            secondaryUvRect[0] = 0.5f; secondaryUvRect[1] = 0.0f; secondaryUvRect[2] = 0.5f; secondaryUvRect[3] = 1.0f;
        } else if (secActive && secondaryDrawable && p0Pose.active && p0Pose.in_race) {
            // Single-camera race in Tabletop 2P: render dedicated full-res P2 Tail-Gunner / Rival view
            XG2BikeWorldPose p2FocusPose = p0Pose;
            int p2ViewerIdx = 0;
            if (p1Pose.active && p1Pose.in_race) {
                p2FocusPose = p1Pose;
                p2ViewerIdx = 1;
            }
            if (mImpl->ensureSecondaryCoPilotTargets(secW, secH, targetFmt)) {
                mImpl->encodeBackward3DCorridorToTarget(
                    cmdBuf,
                    mImpl->secondaryCoPilotColorTex,
                    mImpl->secondaryCoPilotDepthTex,
                    mImpl->secondaryTargetW,
                    mImpl->secondaryTargetH,
                    p2FocusPose,
                    mImpl->currentEdrHeadroom,
                    p2ViewerIdx
                );
                secondarySourceTex = mImpl->secondaryCoPilotColorTex;
            }
        }

        if (primaryDrawable) {
            mImpl->encodePresentToDrawable(cmdBuf, primaryDrawable, mImpl->mainColorTex, primaryUvRect, false);
            [cmdBuf presentDrawable:primaryDrawable];
        }
        if (secondaryDrawable) {
            mImpl->encodePresentToDrawable(cmdBuf, secondaryDrawable, secondarySourceTex, secondaryUvRect, true);
            [cmdBuf presentDrawable:secondaryDrawable];
        }

        std::shared_ptr<Impl> sharedImpl = mImpl;
        dispatch_semaphore_t sem = mImpl->frameSemaphore;
        const uint32_t snapDrawW = drawW;
        const uint32_t snapDrawH = drawH;
        const uint32_t snapNatW = mImpl->frameNativeW;
        const uint32_t snapNatH = mImpl->frameNativeH;
        const float snapWideFactor = std::max(1.0f, mImpl->frameAppliedGameAspect / (4.0f / 3.0f));
        [cmdBuf addCompletedHandler:^(id<MTLCommandBuffer> _Nonnull) {
            if (renderedMirrorP0) {
                sharedImpl->updateRearMirrorCGImageFromSlot(0, slotIdx);
            }
            if (renderedMirrorP1) {
                sharedImpl->updateRearMirrorCGImageFromSlot(1, slotIdx);
            }
            if (encodedGpuDepthCheck && sharedImpl->gpuDepthReadbackBuf && sharedImpl->gpuDepthReadbackBuf.contents) {
                const size_t count = (size_t)snapDrawW * (size_t)snapDrawH;
                std::lock_guard<std::mutex> lk(gGpuDepthCheckMutex);
                gPublishedGpuDepth.resize(count);
                std::memcpy(gPublishedGpuDepth.data(), sharedImpl->gpuDepthReadbackBuf.contents, count * sizeof(float));
                gPublishedGpuDepthW = snapDrawW;
                gPublishedGpuDepthH = snapDrawH;
                gPublishedGpuNativeW = snapNatW;
                gPublishedGpuNativeH = snapNatH;
                gPublishedGpuWideFactor = snapWideFactor;
            }
            dispatch_semaphore_signal(sem);
        }];

        [cmdBuf commit];
        if (encodedGpuDepthCheck) {
            [cmdBuf waitUntilCompleted];
        }
        return primaryDrawable != nil;
    }
}

} // namespace xg2ios
