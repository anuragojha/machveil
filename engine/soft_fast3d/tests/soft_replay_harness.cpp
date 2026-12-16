/* engine/soft_fast3d/tests/soft_replay_harness.cpp
 * Headless macOS pixel-verification harness for SoftFast3D (gfx_soft_neon.cpp)
 * against deterministic replay traces (menus.xg2r & race.xg2r) with a user-supplied ROM.
 * Uses ONLY SoftFast3D for 3D/2D rendering and CoreGraphics/ImageIO solely to write PNG files.
 */
#include "gfx_soft_neon.h"
#include "xg2_pure_runtime.h"

#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <ImageIO/ImageIO.h>

#include <algorithm>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <set>
#include <string>
#include <unordered_set>
#include <vector>

std::string Xg2LoadRomData(const std::string& appDir, const std::string& romPathHint);

namespace {

bool WriteRgbaPng(const std::string& path, const uint32_t* rgbaPixels, int width, int height) {
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (!cs) return false;

    CGDataProviderRef provider = CGDataProviderCreateWithData(
        nullptr, rgbaPixels, (size_t)width * (size_t)height * 4u, nullptr);
    if (!provider) {
        CGColorSpaceRelease(cs);
        return false;
    }

    const CGBitmapInfo bmpInfo = (CGBitmapInfo)((uint32_t)kCGImageAlphaNoneSkipLast | (uint32_t)kCGBitmapByteOrder32Big);
    CGImageRef img = CGImageCreate(
        (size_t)width, (size_t)height, 8, 32, (size_t)width * 4u,
        cs, bmpInfo, provider, nullptr, false, kCGRenderingIntentDefault);
    CGDataProviderRelease(provider);
    CGColorSpaceRelease(cs);
    if (!img) return false;

    CFStringRef cfPath = CFStringCreateWithCString(kCFAllocatorDefault, path.c_str(), kCFStringEncodingUTF8);
    CFURLRef url = CFURLCreateWithFileSystemPath(kCFAllocatorDefault, cfPath, kCFURLPOSIXPathStyle, false);
    CFRelease(cfPath);
    if (!url) {
        CGImageRelease(img);
        return false;
    }

    CGImageDestinationRef dest = CGImageDestinationCreateWithURL(url, CFSTR("public.png"), 1, nullptr);
    CFRelease(url);
    if (!dest) {
        CGImageRelease(img);
        return false;
    }

    CGImageDestinationAddImage(dest, img, nullptr);
    const bool ok = CGImageDestinationFinalize(dest);
    CFRelease(dest);
    CGImageRelease(img);
    return ok;
}

bool ReadRgbaPng(const std::string& path, std::vector<uint32_t>& outPixels, int& outW, int& outH) {
    CFStringRef cfPath = CFStringCreateWithCString(kCFAllocatorDefault, path.c_str(), kCFStringEncodingUTF8);
    CFURLRef url = CFURLCreateWithFileSystemPath(kCFAllocatorDefault, cfPath, kCFURLPOSIXPathStyle, false);
    CFRelease(cfPath);
    if (!url) return false;

    CGImageSourceRef src = CGImageSourceCreateWithURL(url, nullptr);
    CFRelease(url);
    if (!src) return false;

    CGImageRef img = CGImageSourceCreateImageAtIndex(src, 0, nullptr);
    CFRelease(src);
    if (!img) return false;

    outW = (int)CGImageGetWidth(img);
    outH = (int)CGImageGetHeight(img);
    outPixels.assign((size_t)outW * (size_t)outH, 0xFF000000u);

    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    const CGBitmapInfo bmpInfo = (CGBitmapInfo)((uint32_t)kCGImageAlphaPremultipliedLast | (uint32_t)kCGBitmapByteOrder32Big);
    CGContextRef ctx = CGBitmapContextCreate(
        outPixels.data(), (size_t)outW, (size_t)outH, 8, (size_t)outW * 4u, cs, bmpInfo);
    CGColorSpaceRelease(cs);
    if (!ctx) {
        CGImageRelease(img);
        return false;
    }
    CGContextDrawImage(ctx, CGRectMake(0, 0, outW, outH), img);
    CGContextRelease(ctx);
    CGImageRelease(img);
    return true;
}

/* Minimal 5x7 bitmap glyph drawer for crisp single-line frame labels on the contact sheet */
void DrawChar5x7(std::vector<uint32_t>& canvas, int cw, int ch, int ox, int oy, int scale, char c, uint32_t color) {
    auto glyph = [](char ch) -> const uint8_t* {
        static const uint8_t kSpace[7] = { 0,0,0,0,0,0,0 };
        static const uint8_t kHash[7]  = { 0x0A,0x1F,0x0A,0x0A,0x1F,0x0A,0x00 };
        static const uint8_t kDash[7]  = { 0x00,0x00,0x00,0x1F,0x00,0x00,0x00 };
        static const uint8_t k0[7] = { 0x0E,0x11,0x13,0x15,0x19,0x11,0x0E };
        static const uint8_t k1[7] = { 0x04,0x0C,0x04,0x04,0x04,0x04,0x0E };
        static const uint8_t k2[7] = { 0x0E,0x11,0x01,0x06,0x08,0x10,0x1F };
        static const uint8_t k3[7] = { 0x1F,0x02,0x04,0x02,0x01,0x11,0x0E };
        static const uint8_t k4[7] = { 0x02,0x06,0x0A,0x12,0x1F,0x02,0x02 };
        static const uint8_t k6[7] = { 0x06,0x08,0x10,0x1E,0x11,0x11,0x0E };
        static const uint8_t k7[7] = { 0x1F,0x01,0x02,0x04,0x08,0x08,0x08 };
        static const uint8_t k8[7] = { 0x0E,0x11,0x11,0x0E,0x11,0x11,0x0E };
        static const uint8_t kA[7] = { 0x0E,0x11,0x11,0x1F,0x11,0x11,0x11 };
        static const uint8_t kC[7] = { 0x0E,0x11,0x10,0x10,0x10,0x11,0x0E };
        static const uint8_t kE[7] = { 0x1F,0x10,0x10,0x1E,0x10,0x10,0x1F };
        static const uint8_t kF[7] = { 0x1F,0x10,0x10,0x1E,0x10,0x10,0x10 };
        static const uint8_t kM[7] = { 0x11,0x1B,0x15,0x15,0x11,0x11,0x11 };
        static const uint8_t kN[7] = { 0x11,0x19,0x15,0x13,0x11,0x11,0x11 };
        static const uint8_t kO[7] = { 0x0E,0x11,0x11,0x11,0x11,0x11,0x0E };
        static const uint8_t kR[7] = { 0x1E,0x11,0x11,0x1E,0x14,0x12,0x11 };
        static const uint8_t kS[7] = { 0x0F,0x10,0x10,0x0E,0x01,0x01,0x1E };
        static const uint8_t kT[7] = { 0x1F,0x04,0x04,0x04,0x04,0x04,0x04 };
        static const uint8_t kU[7] = { 0x11,0x11,0x11,0x11,0x11,0x11,0x0E };
        switch (ch) {
            case '#': return kHash;
            case '-': return kDash;
            case '0': return k0;
            case '1': return k1;
            case '2': return k2;
            case '3': return k3;
            case '4': return k4;
            case '6': return k6;
            case '7': return k7;
            case '8': return k8;
            case 'A': return kA;
            case 'C': return kC;
            case 'E': return kE;
            case 'F': return kF;
            case 'M': return kM;
            case 'N': return kN;
            case 'O': return kO;
            case 'R': return kR;
            case 'S': return kS;
            case 'T': return kT;
            case 'U': return kU;
            default:  return kSpace;
        }
    };
    const uint8_t* rows = glyph(c);
    for (int r = 0; r < 7; r++) {
        for (int col = 0; col < 5; col++) {
            if ((rows[r] >> (4 - col)) & 1u) {
                for (int dy = 0; dy < scale; dy++) {
                    for (int dx = 0; dx < scale; dx++) {
                        const int px = ox + col * scale + dx;
                        const int py = oy + r * scale + dy;
                        if (px >= 0 && px < cw && py >= 0 && py < ch) {
                            canvas[(size_t)py * (size_t)cw + (size_t)px] = color;
                        }
                    }
                }
            }
        }
    }
}

void DrawLabel(std::vector<uint32_t>& canvas, int cw, int ch, int ox, int oy, int scale,
               const std::string& text, uint32_t color) {
    for (size_t i = 0; i < text.size(); i++) {
        DrawChar5x7(canvas, cw, ch, ox + (int)i * 6 * scale, oy, scale, text[i], color);
    }
}

int StitchContactSheet(const std::string& inDir, const std::string& outPng) {
    const char* prefixes[2] = { "menus", "race" };
    const char* rowTitles[2] = { "MENUS", "RACE" };
    const int frames[4] = { 360, 720, 1080, 1440 };

    constexpr int kTileW = 640; /* 2x integer nearest-neighbor upscale of 320x240 */
    constexpr int kTileH = 480;
    constexpr int kPad = 16;
    constexpr int kHeaderH = 34;

    const int sheetW = kPad + 4 * (kTileW + kPad);
    const int sheetH = kPad + 2 * (kHeaderH + kTileH + kPad);
    std::vector<uint32_t> sheet((size_t)sheetW * (size_t)sheetH, 0xFF12100Eu);

    for (int row = 0; row < 2; row++) {
        for (int col = 0; col < 4; col++) {
            char fn[256];
            std::snprintf(fn, sizeof(fn), "%s/%s_frame_%04d.png", inDir.c_str(), prefixes[row], frames[col]);
            std::vector<uint32_t> src;
            int sw = 0, sh = 0;
            if (!ReadRgbaPng(fn, src, sw, sh) || sw != 320 || sh != 240) {
                std::fprintf(stderr, "[soft_harness] missing or wrong-sized tile %s (%dx%d)\n", fn, sw, sh);
                return 2;
            }
            int tileNonBlack = 0;
            std::unordered_set<uint32_t> tileColors;
            tileColors.reserve(4096);
            for (uint32_t pxVal : src) {
                const uint32_t rgb = pxVal & 0x00FFFFFFu;
                if (rgb != 0) tileNonBlack++;
                tileColors.insert(rgb);
            }
            const double tileNonBlackPct = 100.0 * (double)tileNonBlack / (double)(sw * sh);
            if (tileNonBlackPct < 50.0 || tileColors.size() < 1000) {
                std::fprintf(stderr,
                             "[soft_harness] tile %s failed quality gate (nonBlack=%.1f%%, uniqueColors=%zu)\n",
                             fn, tileNonBlackPct, tileColors.size());
                return 2;
            }

            const int dstX = kPad + col * (kTileW + kPad);
            const int labelY = kPad + row * (kHeaderH + kTileH + kPad) + 8;
            const int dstY = kPad + row * (kHeaderH + kTileH + kPad) + kHeaderH;

            char label[64];
            std::snprintf(label, sizeof(label), "SOFT NEON %s #%d", rowTitles[row], frames[col]);
            DrawLabel(sheet, sheetW, sheetH, dstX + 4, labelY, 2, label, 0xFF40F5FFu);

            for (int y = 0; y < kTileH; y++) {
                const uint32_t* srcRow = src.data() + (y / 2) * 320;
                uint32_t* dstRow = sheet.data() + (size_t)(dstY + y) * (size_t)sheetW + dstX;
                for (int x = 0; x < kTileW; x++) {
                    dstRow[x] = srcRow[x / 2];
                }
            }
        }
    }

    if (!WriteRgbaPng(outPng, sheet.data(), sheetW, sheetH)) {
        std::fprintf(stderr, "[soft_harness] failed to write contact sheet %s\n", outPng.c_str());
        return 3;
    }
    std::fprintf(stderr, "[soft_harness] wrote contact sheet %s (%dx%d)\n", outPng.c_str(), sheetW, sheetH);
    return 0;
}

} // namespace

int main(int argc, char** argv) {
    if (argc >= 4 && std::strcmp(argv[1], "--stitch") == 0) {
        return StitchContactSheet(argv[2], argv[3]);
    }

    std::string romPath;
    std::string outDir = ".";
    std::string prefix = "replay";
    int maxFrame = 1440;

    for (int i = 1; i < argc; i++) {
        if (std::strcmp(argv[i], "--rom") == 0 && i + 1 < argc) {
            romPath = argv[++i];
        } else if (std::strcmp(argv[i], "--out-dir") == 0 && i + 1 < argc) {
            outDir = argv[++i];
        } else if (std::strcmp(argv[i], "--prefix") == 0 && i + 1 < argc) {
            prefix = argv[++i];
        } else if (std::strcmp(argv[i], "--max-frame") == 0 && i + 1 < argc) {
            maxFrame = std::atoi(argv[++i]);
        }
    }

    if (romPath.empty()) {
        std::fprintf(stderr, "Usage: %s --rom <xg2.z64> --out-dir <dir> --prefix <menus|race>\n", argv[0]);
        return 1;
    }

    std::filesystem::create_directories(outDir);

    xg2_test_prestart();
    xg2_install_crash_handler();

    const std::string romErr = Xg2LoadRomData(outDir, romPath);
    if (!romErr.empty()) {
        std::fprintf(stderr, "[soft_harness] ROM load failed: %s\n", romErr.c_str());
        return 1;
    }

    xg2::soft_fast3d::SoftFast3D renderer;
    xg2::soft_fast3d::SetActiveSoftFast3D(&renderer);

    xg2_start_game();

    const std::set<int> captureFrames = { 360, 720, 1080, 1440 };
    int frameIndex = 0;
    double totalRasterMs = 0.0;
    double maxRasterMs = 0.0;

    auto lastProgressTime = std::chrono::steady_clock::now();
    const auto runDeadline = lastProgressTime + std::chrono::seconds(45);

    while (frameIndex < maxFrame) {
        xg2_main_beats = xg2_main_beats + 1u;
        void* dl = xg2_take_gfx(50);
        const auto now = std::chrono::steady_clock::now();
        if (!dl) {
            if (now - lastProgressTime > std::chrono::seconds(5) || now > runDeadline) {
                std::fprintf(stderr,
                             "[soft_harness] ERROR: stalled waiting for display list at frame %d/%d\n",
                             frameIndex, maxFrame);
                std::fflush(nullptr);
                std::quick_exit(4);
            }
            continue;
        }
        lastProgressTime = now;

        frameIndex++;
        const auto t0 = std::chrono::steady_clock::now();
        renderer.RunDisplayList(dl);
        const auto t1 = std::chrono::steady_clock::now();
        const double ms = std::chrono::duration<double, std::milli>(t1 - t0).count();
        totalRasterMs += ms;
        if (ms > maxRasterMs) maxRasterMs = ms;

        xg2_flare_depth_update(1);
        xg2_gfx_done();

        if (captureFrames.count(frameIndex)) {
            char fn[256];
            std::snprintf(fn, sizeof(fn), "%s/%s_frame_%04d.png", outDir.c_str(), prefix.c_str(), frameIndex);
            const uint32_t* px = renderer.ColorBuffer();
            int nonBlack = 0;
            std::unordered_set<uint32_t> uniqueColors;
            uniqueColors.reserve(4096);
            for (int p = 0; p < xg2::soft_fast3d::SoftFast3D::kPixelCount; p++) {
                const uint32_t c = px[p] & 0x00FFFFFFu;
                if (c != 0) nonBlack++;
                uniqueColors.insert(c);
            }
            const auto& st = renderer.LastFrameStats();
            const double nonBlackPct =
                100.0 * (double)nonBlack / (double)xg2::soft_fast3d::SoftFast3D::kPixelCount;
            const bool qualityOk = (nonBlackPct >= 50.0) && (uniqueColors.size() >= 1000) && (st.trianglesDrawn >= 50);
            const bool saved = WriteRgbaPng(fn, px, 320, 240);
            std::fprintf(stderr,
                         "[soft_harness] %s frame %4d: %.2f ms | cmds=%u tris=%u/%u texRects=%u fillRects=%u | "
                         "nonBlack=%.1f%% uniqueColors=%zu -> %s (%s)\n",
                         prefix.c_str(), frameIndex, ms,
                         st.commands, st.trianglesDrawn, st.trianglesSubmitted, st.texRects, st.fillRects,
                         nonBlackPct, uniqueColors.size(), fn, (saved && qualityOk) ? "OK" : "FAIL");
            if (!saved || !qualityOk) {
                std::fflush(nullptr);
                std::quick_exit(2);
            }
        }
    }

    const double avgMs = frameIndex > 0 ? (totalRasterMs / (double)frameIndex) : 0.0;
    std::fprintf(stderr,
                 "[soft_harness] %s completed %d frames: avg %.3f ms/frame (%.1f fps), peak %.3f ms/frame\n",
                 prefix.c_str(), frameIndex, avgMs, avgMs > 0.0 ? (1000.0 / avgMs) : 0.0, maxRasterMs);
    std::fflush(nullptr);
    std::quick_exit(0);
}
