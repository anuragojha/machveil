/* engine/soft_fast3d/include/gfx_soft_neon.h
 * Standalone 320x240 ARM NEON CPU Fast3D (F3DEX2) software rasterizer for MachVeil.
 * Zero GPU, SDL, OpenGL, Metal, or libultraship dependencies.
 */
#ifndef XG2_GFX_SOFT_NEON_H
#define XG2_GFX_SOFT_NEON_H

#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <unordered_map>
#include <vector>

namespace xg2::soft_fast3d {

class SoftFast3D {
public:
    static constexpr int kWidth = 320;
    static constexpr int kHeight = 240;
    static constexpr int kPixelCount = kWidth * kHeight;

    using Native16Predicate = bool (*)(const void* addr);
    using N64ToPcResolver = void* (*)(unsigned int n64_addr);

    SoftFast3D();
    ~SoftFast3D() = default;

    SoftFast3D(const SoftFast3D&) = delete;
    SoftFast3D& operator=(const SoftFast3D&) = delete;

    void SetNative16Predicate(Native16Predicate pred) { mIsNative16 = pred; }
    void SetN64ToPcResolver(N64ToPcResolver resolver) { mN64ToPc = resolver; }

    void ResetState();
    void ClearFrame(uint32_t clearRgba = 0xFF000000u, uint16_t clearDepth = 0xFFFFu);
    void ClearTextureCache();

    /* Interprets and rasterizes a full converted F3DEX2 display list into the 320x240 buffers. */
    void RunDisplayList(const void* displayList);

    /* Returns normalized [0.0f .. 1.0f] depth at N64 screen pixel coordinates (px, py)
     * for CPU lens-flare occlusion (port/src/flarez.cpp). */
    float DepthAt(float px, float py) const;

    /* RGBA8888 little-endian bytes [R, G, B, A] per pixel (320 * 240 * 4 bytes). */
    const uint32_t* ColorBuffer() const { return mColorBuffer; }
    uint32_t* MutableColorBuffer() { return mColorBuffer; }
    const uint8_t* ColorBytes() const { return reinterpret_cast<const uint8_t*>(mColorBuffer); }

    /* 16-bit depth buffer [0 = near 0.0, 65535 = far 1.0] (320 * 240 * 2 bytes). */
    const uint16_t* DepthBuffer() const { return mDepthBuffer; }
    uint16_t* MutableDepthBuffer() { return mDepthBuffer; }

    struct FrameStats {
        uint32_t commands = 0;
        uint32_t trianglesSubmitted = 0;
        uint32_t trianglesDrawn = 0;
        uint32_t texRects = 0;
        uint32_t fillRects = 0;
    };
    const FrameStats& LastFrameStats() const { return mStats; }

private:
    struct GfxCmd {
        uint32_t w0;
        uint32_t w1;
    };

    struct RGBA8 {
        uint8_t r, g, b, a;
    };

    struct VtxRaw {
        int16_t ob[3];
        uint16_t flag;
        int16_t tc[2];
        uint8_t cn[4];
    };

    struct LoadedVtx {
        float x, y, z, w;
        int16_t u, v;
        RGBA8 color;
        uint8_t clipRej;
    };

    struct LightDir {
        uint8_t col[3];
        uint8_t pad1;
        uint8_t colc[3];
        uint8_t pad2;
        int8_t dir[3];
        uint8_t pad3;
    };

    struct LightPos {
        uint8_t col[3];
        uint8_t unk3;
        uint8_t colc[3];
        uint8_t unk7;
        int16_t pos[3];
        uint8_t padE;
        uint8_t unkE;
    };

    union LightSlot {
        LightDir l;
        LightPos p;
        uint8_t raw[16];
    };

    struct TileDesc {
        uint8_t fmt = 0;
        uint8_t siz = 0;
        uint8_t cms = 0;
        uint8_t cmt = 0;
        uint8_t masks = 0;
        uint8_t maskt = 0;
        uint8_t shifts = 0;
        uint8_t shiftt = 0;
        uint8_t palette = 0;
        uint16_t lineSizeBytes = 0;
        uint16_t tmem = 0;
        uint8_t tmemIndex = 0;
        uint16_t uls = 0;
        uint16_t ult = 0;
        uint16_t lrs = 0;
        uint16_t lrt = 0;
    };

    struct LoadedTexSlot {
        const uint8_t* addr = nullptr;
        uint32_t origSizeBytes = 0;
        uint32_t sizeBytes = 0;
        uint32_t lineSizeBytes = 0;
        uint32_t fullImageLineSizeBytes = 0;
        uint16_t tmem = 0;
        uint32_t loadSeq = 0;
        bool isSubTile = false;
    };

    struct TexCacheKey {
        const uint8_t* addr = nullptr;
        uint8_t fmt = 0;
        uint8_t siz = 0;
        uint8_t palette = 0;
        uint8_t ia16Tlut = 0;
        uint32_t strideBytes = 0;
        uint32_t width = 0;
        uint32_t height = 0;

        bool operator==(const TexCacheKey& o) const {
            return addr == o.addr && fmt == o.fmt && siz == o.siz && palette == o.palette &&
                   ia16Tlut == o.ia16Tlut && strideBytes == o.strideBytes &&
                   width == o.width && height == o.height;
        }
    };

    struct TexCacheKeyHash {
        size_t operator()(const TexCacheKey& k) const;
    };

    struct DecodedTexture {
        uint32_t width = 0;
        uint32_t height = 0;
        uint64_t contentHash = 0;
        std::vector<uint32_t> pixels; /* RGBA8888 little-endian */
    };

    struct BoundSampler {
        const uint32_t* pixels = nullptr;
        int32_t width = 1;
        int32_t height = 1;
        int32_t maskPeriodS = 0;
        int32_t maskPeriodT = 0;
        uint8_t wrapS = 0; /* 0 = repeat, 1 = mirror, 2 = clamp */
        uint8_t wrapT = 0;
        bool clampShaderS = false;
        bool clampShaderT = false;
        float clampMaxS = 1.0f;
        float clampMaxT = 1.0f;
        bool linear = false;
    };

    struct DecodedCombiner {
        uint64_t combineMode = ~0ULL;
        uint32_t otherModeH = ~0U;
        uint32_t otherModeL = ~0U;
        bool is2Cyc = false;
        bool usedTex[2] = { false, false };
        bool useAlpha = false;
        bool textureEdge = false;
        bool alphaThreshold = false;
        bool hwAlphaCompare = false;
        bool invisible = false;
        bool useFog = false;
        bool useBlendColor = false;
        uint8_t rgb[2][4] = {};
        uint8_t alpha[2][4] = {};
    };

    struct ClipVertex {
        float x, y, z, w;
        float s0, t0;
        float s1, t1;
        float r, g, b, a;
    };

    void* DecodeAddr(uint32_t w) const;
    bool IsReadableSpan(const void* ptr, size_t byteCount) const;
    LoadedTexSlot& AcquireLoadTexSlot(uint16_t tmem);
    const LoadedTexSlot* FindLoadedTexSlot(uint16_t tmem) const;

    void CmdMatrix(uint8_t params, const int32_t* addr);
    void CmdPopMatrix(uint32_t count);
    void CmdVertex(uint32_t count, uint32_t destIndex, const VtxRaw* vertices);
    void CmdModifyVertex(uint16_t vtxIdx, uint8_t where, uint32_t val);
    bool ShouldCullDisplayList(uint32_t vfirst, uint32_t vlast) const;
    void CmdMoveMem(uint8_t index, uint8_t offsetBytes, const void* data);
    void CmdMoveWord(uint8_t index, uint16_t offset, uint32_t data);
    void CalcViewport(const int16_t* vp);
    void CmdLoadTlut(uint8_t tile, uint32_t highIndex);
    void CmdLoadBlock(uint8_t tile, uint32_t uls, uint32_t ult, uint32_t lrs, uint32_t dxt);
    void CmdLoadTile(uint8_t tile, uint32_t uls, uint32_t ult, uint32_t lrs, uint32_t lrt);
    void CmdTexRect(int32_t ulx, int32_t uly, int32_t lrx, int32_t lry, uint8_t tile,
                    int16_t uls, int16_t ult, int16_t dsdx, int16_t dtdy, bool flip);
    void CmdFillRect(int32_t ulx, int32_t uly, int32_t lrx, int32_t lry);
    void DrawRectTriangles(int32_t ulx, int32_t uly, int32_t lrx, int32_t lry);
    void DrawTriangle(uint8_t i0, uint8_t i1, uint8_t i2, bool isRect);

    void UpdateCombinerState();
    const DecodedTexture* PrepareTileTexture(int slot, uint32_t tile, uint32_t& outTexW, uint32_t& outTexH,
                                             uint32_t& outTileW, uint32_t& outTileH);
    void RasterizeClippedTri(const ClipVertex& v0, const ClipVertex& v1, const ClipVertex& v2,
                             float vpTx, float vpTy, float vpSx, float vpSy,
                             float clipX0, float clipY0, float clipX1, float clipY1,
                             bool depthTest, bool depthMask, bool zmodeDecal, bool decalPrim,
                             bool primDepthEnabled, float primZ,
                             const BoundSampler samplers[2]);

    alignas(64) uint32_t mColorBuffer[kPixelCount];
    alignas(64) uint16_t mDepthBuffer[kPixelCount];
    alignas(64) uint8_t mTmem[4096];
    alignas(64) uint8_t mTlut[512];

    Native16Predicate mIsNative16 = nullptr;
    N64ToPcResolver mN64ToPc = nullptr;

    uintptr_t mSegmentPointers[16] = {};
    uint32_t mRdpHalf1 = 0;
    uint32_t mRdpHalf2 = 0;

    /* RSP state */
    struct {
        float modelviewStack[18][4][4] = {};
        int modelviewDepth = 1;
        float proj[4][4] = {};
        float mp[4][4] = {};
        uint32_t geometryMode = 0;
        uint16_t texScaleS = 0xFFFF;
        uint16_t texScaleT = 0xFFFF;
        int16_t fogMul = 0;
        int16_t fogOffset = 0;
        LightSlot lights[16] = {};
        LightDir lookat[2] = {};
        float lightCoeffs[16][3] = {};
        float lookatCoeffs[2][3] = {};
        int numLights = 2;
        bool lightsChanged = true;
        bool vpFlipX = false;
        float vpTx = 160.0f;
        float vpTy = 120.0f;
        float vpSx = 160.0f;
        float vpSy = 120.0f;
        LoadedVtx verts[68] = {};
    } mRsp;

    static constexpr int kMaxLoadedTexSlots = 16;

    /* RDP state */
    struct {
        uint64_t combineMode = 0;
        uint32_t otherModeL = 0;
        uint32_t otherModeH = 0;
        RGBA8 envColor = { 255, 255, 255, 255 };
        RGBA8 primColor = { 255, 255, 255, 255 };
        RGBA8 fogColor = { 0, 0, 0, 255 };
        RGBA8 blendColor = { 0, 0, 0, 8 };
        bool blendColorProgrammed = false;
        RGBA8 fillColor = { 0, 0, 0, 255 };
        RGBA8 keyCenter = { 0, 0, 0, 255 };
        RGBA8 keyScale = { 0, 0, 0, 255 };
        int16_t convertK[6] = {};
        uint8_t primLodFrac = 0;
        uint16_t primDepth = 0;
        uint16_t primDz = 0;
        uint32_t fillColorRaw = 0;
        void* zImgAddr = nullptr;
        void* colorImgAddr = nullptr;
        uint32_t zImgRaw = 0;
        uint32_t colorImgRaw = 0;
        float scissor[4] = { 0.0f, 0.0f, 320.0f, 240.0f };
        uint8_t firstTile = 0;
        struct {
            const uint8_t* addr = nullptr;
            uint32_t siz = 0;
            uint32_t width = 1;
            uint32_t fmt = 0;
        } texToLoad;
        TileDesc tiles[8] = {};
        LoadedTexSlot loadedTex[kMaxLoadedTexSlots] = {};
        uint32_t texLoadCounter = 0;
        const uint8_t* palDramAddr[2] = { nullptr, nullptr };
        bool tlutDirty = true;
        uint64_t tlutHash = 0;
    } mRdp;

    DecodedCombiner mComb;
    std::unordered_map<TexCacheKey, DecodedTexture, TexCacheKeyHash> mTexCache;
    mutable uintptr_t mReadablePages[256] = {};
    FrameStats mStats;
};

/* Sets the active SoftFast3D instance serviced by Fast::Xg2DepthAt() for port/src/flarez.cpp. */
void SetActiveSoftFast3D(SoftFast3D* instance);
SoftFast3D* GetActiveSoftFast3D();

} // namespace xg2::soft_fast3d

#endif /* XG2_GFX_SOFT_NEON_H */
