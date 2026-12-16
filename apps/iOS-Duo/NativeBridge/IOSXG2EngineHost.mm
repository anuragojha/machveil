/* apps/iOS-Duo/NativeBridge/IOSXG2EngineHost.mm
 * Native iOS Engine Host, 32 kHz Stereo AudioQueue Output, C Port Hooks, and CAMetalLayer View
 * for MachVeilDuo.app.
 */
#import "IOSXG2EngineHost.h"
#import "IOSMetalFast3D.h"

#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CommonCrypto/CommonDigest.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <fcntl.h>
#include <filesystem>
#include <fstream>
#include <mutex>
#include <string>
#include <sys/stat.h>
#include <thread>
#include <unistd.h>
#include <unordered_set>
#include <vector>

#include "p32.h"
#include <zip.h>
#include "romdata.h"
#include "xg2_apple_bridge.h"

// ---------------------------------------------------------------------------
// External Engine Entry Points (from engine/xg2-decomp/port/src/*)
// ---------------------------------------------------------------------------
extern "C" {
void xg2_install_crash_handler(void);
void xg2_open_log(const char* logDir);
void xg2_log_system_info(void);
void xg2_test_prestart(void);
int xg2_test_mode(void);
int xg2_test_ports(int realPorts);
int xg2_test_replay(uint8_t* pads);
void xg2_test_read_done(const uint8_t* pads);

void xg2_start_game(void);
void* xg2_take_gfx(unsigned int timeoutMs);
void xg2_gfx_done(void);
void xg2_flare_depth_update(int drawn);

// Internal apple_bridge.cpp C hooks
int xg2_bridge_external_ports(void);
int xg2_bridge_apply_external_pad(int player_index, uint16_t* inout_buttons, int* inout_stick_x, int* inout_stick_y);
int xg2_bridge_suppress_hud(void);

// Game RAM global holding active cheat mask (read by xg2_cheats_entered on game thread)
extern unsigned char D_80092B8C[];
}

namespace Fast {
extern bool gXg2WidePerspective;
extern float gXg2ScreenAspect;
float Xg2DepthAt(float px, float py, FILE* explain);
}

// ---------------------------------------------------------------------------
// 32,000 Hz Stereo 16-bit PCM AudioQueue Ring Buffer & Resampler
// ---------------------------------------------------------------------------
namespace {

constexpr double kOutputSampleRate = 32000.0;
constexpr double kN64GameSampleRate = 22050.0;
constexpr uint32_t kAudioChannels = 2;
constexpr uint32_t kQueueBufferCount = 3;
constexpr uint32_t kFramesPerQueueBuffer = 1024;
constexpr size_t kRingCapacityFrames = 16384; // power-of-two (~0.51s at 32 kHz)
constexpr size_t kRingMask = kRingCapacityFrames - 1;
static_assert((kRingCapacityFrames & kRingMask) == 0, "kRingCapacityFrames must be a power of two");

constexpr size_t kCanonicalUsaRomByteCount = 12582912u;
constexpr size_t kMaxArchiveInputByteCount = 32u * 1024u * 1024u;
constexpr size_t kMaxInspectedRomMemberByteCount = 16u * 1024u * 1024u;

uint32_t ReadBE32(const uint8_t* p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}

bool NormalizeAnyN64HeaderOrderToBigEndian(std::vector<uint8_t>& rom) {
    if (rom.size() < 0x40u || (rom.size() % 4u) != 0) return false;
    const uint32_t magic = ReadBE32(rom.data());
    if (magic == 0x80371240u) {
        return true;
    }
    if (magic == 0x37804012u) {
        for (size_t i = 0; i + 1 < rom.size(); i += 2) {
            std::swap(rom[i], rom[i + 1]);
        }
        return true;
    }
    if (magic == 0x40123780u) {
        for (size_t i = 0; i + 3 < rom.size(); i += 4) {
            std::swap(rom[i], rom[i + 3]);
            std::swap(rom[i + 1], rom[i + 2]);
        }
        return true;
    }
    return false;
}

bool MatchesCanonicalUsaRomSha256(const uint8_t* data, size_t len) {
    if (!data || len != kCanonicalUsaRomByteCount) return false;
    // Expected supported USA big-endian .z64 SHA-256:
    // 0b5d9904cf45a92396396308506da0ae258afe44a902c96e50d0ff4969c67500
    static constexpr uint8_t kExpectedDigest[CC_SHA256_DIGEST_LENGTH] = {
        0x0b, 0x5d, 0x99, 0x04, 0xcf, 0x45, 0xa9, 0x23,
        0x96, 0x39, 0x63, 0x08, 0x50, 0x6d, 0xa0, 0xae,
        0x25, 0x8a, 0xfe, 0x44, 0xa9, 0x02, 0xc9, 0x6e,
        0x50, 0xd0, 0xff, 0x49, 0x69, 0xc6, 0x75, 0x00
    };
    uint8_t digest[CC_SHA256_DIGEST_LENGTH] = {};
    CC_SHA256(data, static_cast<CC_LONG>(len), digest);
    return std::memcmp(digest, kExpectedDigest, CC_SHA256_DIGEST_LENGTH) == 0;
}

std::string ExplainBigEndianN64RomMismatch(const std::vector<uint8_t>& rom) {
    if (rom.size() < 0x40u) {
        return "Selected file is too small to be a valid 64-bit ROM.";
    }
    std::string title(reinterpret_cast<const char*>(rom.data() + 0x20), 20);
    std::transform(title.begin(), title.end(), title.begin(), [](unsigned char c) {
        return static_cast<char>(std::toupper(c));
    });
    if (title.find("EXTREME") == std::string::npos && title.find("XG2") == std::string::npos) {
        return "Unrecognized cartridge header. Supply your supported USA .z64 ROM dump.";
    }
    switch (rom[0x3E]) {
        case 'P': case 'D': case 'F': case 'X': case 'Y':
            return "Detected PAL/European region ROM. Only the USA release is supported.";
        case 'J':
            return "Detected Japanese region ROM. Only the USA release is supported.";
        default:
            break;
    }
    if (rom.size() != kCanonicalUsaRomByteCount) {
        return "ROM size mismatch (12,582,912 bytes expected for supported USA dump).";
    }
    return "ROM SHA-256 checksum mismatch (modified or corrupted dump).";
}

// Memory-bounded single-member ROM validator & normalizer:
// Inspects at most ONE archive member (<= 16 MB) in memory at a time and verifies the full 12 MB SHA-256 digest.
std::string ValidateAndExtractCanonicalZ64(
    const std::filesystem::path& srcFs,
    std::vector<uint8_t>* outCanonicalRom
) {
    std::error_code ec;
    const auto fsz = std::filesystem::file_size(srcFs, ec);
    if (ec || fsz < 22u) {
        return "Could not open selected ROM file.";
    }
    if (fsz > kMaxArchiveInputByteCount) {
        return "Selected file exceeds the 32 MB ROM/archive import limit.";
    }

    uint8_t magic4[4] = {};
    {
        std::ifstream f(srcFs, std::ios::binary);
        if (!f) return "Could not open selected ROM file.";
        f.read(reinterpret_cast<char*>(magic4), 4);
        if (f.gcount() < 4) return "Selected ROM file is truncated.";
    }

    if (magic4[0] == 'P' && magic4[1] == 'K' && magic4[2] == 3 && magic4[3] == 4) {
        std::vector<uint8_t> zipBytes(static_cast<size_t>(fsz));
        {
            std::ifstream zfIn(srcFs, std::ios::binary);
            zfIn.read(reinterpret_cast<char*>(zipBytes.data()), static_cast<std::streamsize>(zipBytes.size()));
            if (!zfIn) return "Could not read ZIP archive.";
        }
        zip_error_t zerr = {};
        zip_error_init(&zerr);
        zip_source_t* zsrc = zip_source_buffer_create(zipBytes.data(), zipBytes.size(), 0, &zerr);
        if (!zsrc) {
            zip_error_fini(&zerr);
            return "Could not open ZIP archive buffer.";
        }
        zip_t* za = zip_open_from_source(zsrc, ZIP_RDONLY, &zerr);
        if (!za) {
            zip_source_free(zsrc);
            zip_error_fini(&zerr);
            return "Corrupt or unsupported ZIP archive.";
        }
        zip_error_fini(&zerr);

        std::string firstN64MismatchReason;
        const zip_int64_t nEntries = zip_get_num_entries(za, 0);
        constexpr size_t kMaxCumulativeWorkBytes = 64u * 1024u * 1024u;
        size_t cumulativeWorkBytes = 0;
        bool exceededDecompressBudget = false;
        std::unordered_set<size_t> inspectedPayloadOffsets;

        // Pass 1: inspect exact 12 MB canonical-sized candidates first, deduplicating shared ZIP payload offsets
        // and charging both compressed and uncompressed bytes against the 64 MB cumulative work budget.
        for (zip_int64_t idx = 0; idx < nEntries; ++idx) {
            zip_stat_t st = {};
            if (zip_stat_index(za, static_cast<zip_uint64_t>(idx), 0, &st) != 0) continue;
            if ((st.valid & ZIP_STAT_SIZE) == 0 || st.size != kCanonicalUsaRomByteCount) continue;
            const size_t dataOff = za->entries[idx].data_offset;
            if (!inspectedPayloadOffsets.insert(dataOff).second) continue;

            const size_t entryCost = static_cast<size_t>(za->entries[idx].comp_size) + static_cast<size_t>(st.size);
            if (cumulativeWorkBytes + entryCost > kMaxCumulativeWorkBytes) {
                exceededDecompressBudget = true;
                break;
            }
            cumulativeWorkBytes += entryCost;

            zip_file_t* zf = zip_fopen_index(za, static_cast<zip_uint64_t>(idx), 0);
            if (!zf) continue;
            std::vector<uint8_t> cand(static_cast<size_t>(st.size));
            const zip_int64_t got = zip_fread(zf, cand.data(), cand.size());
            zip_fclose(zf);
            if (got != static_cast<zip_int64_t>(cand.size())) continue;
            if (!NormalizeAnyN64HeaderOrderToBigEndian(cand)) continue;

            if (MatchesCanonicalUsaRomSha256(cand.data(), cand.size())) {
                if (outCanonicalRom) {
                    *outCanonicalRom = std::move(cand);
                }
                zip_close(za);
                return "";
            }
            if (firstN64MismatchReason.empty()) {
                firstN64MismatchReason = ExplainBigEndianN64RomMismatch(cand);
            }
        }

        // Pass 2: if no 12 MB member matched, inspect at most one unique non-12MB member for region/game diagnostic
        if (firstN64MismatchReason.empty() && !exceededDecompressBudget) {
            for (zip_int64_t idx = 0; idx < nEntries; ++idx) {
                zip_stat_t st = {};
                if (zip_stat_index(za, static_cast<zip_uint64_t>(idx), 0, &st) != 0) continue;
                if ((st.valid & ZIP_STAT_SIZE) == 0) continue;
                if (st.size < 0x40u || st.size > kMaxInspectedRomMemberByteCount || st.size == kCanonicalUsaRomByteCount) {
                    continue;
                }
                const size_t dataOff = za->entries[idx].data_offset;
                if (!inspectedPayloadOffsets.insert(dataOff).second) continue;

                const size_t entryCost = static_cast<size_t>(za->entries[idx].comp_size) + static_cast<size_t>(st.size);
                if (cumulativeWorkBytes + entryCost > kMaxCumulativeWorkBytes) {
                    exceededDecompressBudget = true;
                    break;
                }
                cumulativeWorkBytes += entryCost;

                zip_file_t* zf = zip_fopen_index(za, static_cast<zip_uint64_t>(idx), 0);
                if (!zf) continue;
                std::vector<uint8_t> cand(static_cast<size_t>(st.size));
                const zip_int64_t got = zip_fread(zf, cand.data(), cand.size());
                zip_fclose(zf);
                if (got != static_cast<zip_int64_t>(cand.size())) continue;
                if (!NormalizeAnyN64HeaderOrderToBigEndian(cand)) continue;
                firstN64MismatchReason = ExplainBigEndianN64RomMismatch(cand);
                break;
            }
        }

        zip_close(za);
        if (!firstN64MismatchReason.empty()) {
            return firstN64MismatchReason;
        }
        if (exceededDecompressBudget) {
            return "ZIP archive exceeds the 64 MB decompression budget without a matching USA ROM.";
        }
        return "ZIP archive did not contain a matching supported USA ROM.";
    }

    if (fsz < 0x40u || fsz > kMaxInspectedRomMemberByteCount) {
        return "ROM size mismatch (12 MB expected for supported USA dump).";
    }
    std::vector<uint8_t> cand(static_cast<size_t>(fsz));
    {
        std::ifstream f(srcFs, std::ios::binary);
        f.read(reinterpret_cast<char*>(cand.data()), static_cast<std::streamsize>(cand.size()));
        if (!f) return "Could not read selected ROM file.";
    }
    if (!NormalizeAnyN64HeaderOrderToBigEndian(cand)) {
        return "Unrecognized Nintendo 64 ROM header.";
    }
    if (cand.size() != kCanonicalUsaRomByteCount ||
        !MatchesCanonicalUsaRomSha256(cand.data(), cand.size())) {
        return ExplainBigEndianN64RomMismatch(cand);
    }
    if (outCanonicalRom) {
        *outCanonicalRom = std::move(cand);
    }
    return "";
}

uint64_t NowSteadyMsec() {
    const auto now = std::chrono::steady_clock::now().time_since_epoch();
    return static_cast<uint64_t>(std::chrono::duration_cast<std::chrono::milliseconds>(now).count());
}

class IOSAudioQueueOutput {
public:
    bool start() {
        std::lock_guard<std::mutex> lk(mControlMutex);
        mDesiredActive.store(true, std::memory_order_release);
        const bool ok = startUnlocked();
        mNeedsRecovery.store(!ok, std::memory_order_release);
        return ok;
    }

    void setPaused(bool paused) {
        std::lock_guard<std::mutex> lk(mControlMutex);
        if (paused) {
            mDesiredActive.store(false, std::memory_order_release);
            mNeedsRecovery.store(false, std::memory_order_release);
            mPaused.store(true, std::memory_order_release);
            mResetResampler.store(true, std::memory_order_release);
            mFlushRequested.store(true, std::memory_order_release);
            mBuffered32k.store(0, std::memory_order_relaxed);
            // Stop and dispose the AudioQueue cleanly so resume always allocates, primes, and enqueues fresh buffers
            disposeUnlocked();
        } else {
            mDesiredActive.store(true, std::memory_order_release);
            const bool ok = startUnlocked();
            mNeedsRecovery.store(!ok, std::memory_order_release);
        }
    }

    void markInvalidatedForRecovery() {
        mNeedsRecovery.store(true, std::memory_order_release);
    }

    void recoverIfNeeded() {
        if (!mDesiredActive.load(std::memory_order_acquire)) return;
        const uint64_t nowMs = NowSteadyMsec();
        const uint64_t lastCbMs = mLastCallbackSteadyMsec.load(std::memory_order_acquire);
        const bool callbackStalled = mStarted.load(std::memory_order_acquire)
            && !mPaused.load(std::memory_order_acquire)
            && lastCbMs > 0
            && nowMs > lastCbMs
            && (nowMs - lastCbMs) > 600;

        if (!callbackStalled &&
            mStarted.load(std::memory_order_acquire) &&
            !mNeedsRecovery.load(std::memory_order_acquire)) {
            return;
        }
        std::lock_guard<std::mutex> lk(mControlMutex);
        if (!mDesiredActive.load(std::memory_order_relaxed)) return;
        const uint64_t lockedNowMs = NowSteadyMsec();
        const uint64_t lockedLastCb = mLastCallbackSteadyMsec.load(std::memory_order_relaxed);
        const bool lockedStalled = mStarted.load(std::memory_order_relaxed)
            && !mPaused.load(std::memory_order_relaxed)
            && lockedLastCb > 0
            && lockedNowMs > lockedLastCb
            && (lockedNowMs - lockedLastCb) > 600;

        if (!lockedStalled &&
            mStarted.load(std::memory_order_relaxed) &&
            !mNeedsRecovery.load(std::memory_order_relaxed)) {
            return;
        }
        // Force a clean teardown and re-prime when recovering from a media-services reset or stalled callback stream
        mPaused.store(true, std::memory_order_release);
        disposeUnlocked();
        const bool ok = startUnlocked();
        mNeedsRecovery.store(!ok, std::memory_order_release);
    }

    // Lock-free SPSC producer (game audio thread / xg2_audio_write)
    void write32kHzFrames(const int16_t* pcm, int frames) {
        if (!pcm || frames <= 0) return;
        if (mPaused.load(std::memory_order_acquire)) return;

        uint64_t wp = mWritePos.load(std::memory_order_relaxed);
        const uint64_t rp = mReadPos.load(std::memory_order_acquire);
        const size_t used = (wp >= rp) ? (size_t)(wp - rp) : 0;
        const size_t space = (used < kRingCapacityFrames) ? (kRingCapacityFrames - used) : 0;
        const size_t toWrite = std::min<size_t>((size_t)frames, space);

        for (size_t i = 0; i < toWrite; ++i) {
            const size_t slot = (size_t)((wp + i) & kRingMask);
            mRing[slot * 2 + 0] = pcm[i * 2 + 0];
            mRing[slot * 2 + 1] = pcm[i * 2 + 1];
        }
        wp += toWrite;
        mWritePos.store(wp, std::memory_order_release);
        mBuffered32k.store((uint32_t)std::min<size_t>(kRingCapacityFrames, used + toWrite), std::memory_order_relaxed);
    }

    // Phase-continuous linear resampler from XG2's 22,050 Hz stereo DMA buffers into 32,000 Hz stereo frames.
    void resampleAndWriteFromN64(const int16_t* srcStereo, uint32_t srcFrames) {
        if (!srcStereo || srcFrames == 0) return;
        if (mPaused.load(std::memory_order_acquire)) return;

        if (mResetResampler.exchange(false, std::memory_order_acq_rel)) {
            mHasPrevSample = false;
            mPrevL = 0;
            mPrevR = 0;
            mPhase = 0.0;
        }

        constexpr double step = kN64GameSampleRate / kOutputSampleRate; // 0.6890625
        int16_t chunk[512 * 2];
        int chunkFrames = 0;

        if (!mHasPrevSample) {
            mPrevL = srcStereo[0];
            mPrevR = srcStereo[1];
            mHasPrevSample = true;
            mPhase = 0.0;
        }

        const double maxValidPhase = (double)(srcFrames - 1);
        while (mPhase <= maxValidPhase) {
            int16_t l0, r0, l1, r1;
            float frac = 0.0f;
            if (mPhase < 0.0) {
                // Continuous interpolation from previous DMA buffer's final frame into srcStereo[0]
                frac = std::clamp((float)(mPhase + 1.0), 0.0f, 1.0f);
                l0 = mPrevL;
                r0 = mPrevR;
                l1 = srcStereo[0];
                r1 = srcStereo[1];
            } else {
                const uint32_t idx0 = (uint32_t)std::floor(mPhase);
                frac = (float)(mPhase - (double)idx0);
                l0 = srcStereo[idx0 * 2 + 0];
                r0 = srcStereo[idx0 * 2 + 1];
                const uint32_t idx1 = (idx0 + 1 < srcFrames) ? (idx0 + 1) : idx0;
                l1 = srcStereo[idx1 * 2 + 0];
                r1 = srcStereo[idx1 * 2 + 1];
            }

            const float outL = (float)l0 + ((float)l1 - (float)l0) * frac;
            const float outR = (float)r0 + ((float)r1 - (float)r0) * frac;
            chunk[chunkFrames * 2 + 0] = (int16_t)std::clamp((int)std::lrintf(outL), -32768, 32767);
            chunk[chunkFrames * 2 + 1] = (int16_t)std::clamp((int)std::lrintf(outR), -32768, 32767);
            chunkFrames++;

            if (chunkFrames == 512) {
                xg2_audio_write(chunk, chunkFrames);
                chunkFrames = 0;
            }
            mPhase += step;
        }

        if (chunkFrames > 0) {
            xg2_audio_write(chunk, chunkFrames);
        }

        // Shift phase relative to next buffer start; yields (-1.0, -1.0 + step) so next buffer interpolates from mPrev
        mPhase -= (double)srcFrames;
        mPrevL = srcStereo[(srcFrames - 1) * 2 + 0];
        mPrevR = srcStereo[(srcFrames - 1) * 2 + 1];
    }

    unsigned int bufferedFramesAt22050Hz() const {
        if (!mStarted.load(std::memory_order_acquire) || mPaused.load(std::memory_order_acquire)) {
            return 0;
        }
        const uint32_t f32k = mBuffered32k.load(std::memory_order_relaxed);
        return (unsigned int)((uint64_t)f32k * 22050ull / 32000ull);
    }

private:
    void disposeUnlocked() {
        mStarted.store(false, std::memory_order_release);
        if (mQueue) {
            AudioQueueStop(mQueue, true);
            AudioQueueDispose(mQueue, true);
            mQueue = nullptr;
        }
    }

    bool startUnlocked() {
        if (mStarted.load(std::memory_order_relaxed) && mQueue) {
            mPaused.store(false, std::memory_order_release);
            return true;
        }
        mPaused.store(true, std::memory_order_release);
        disposeUnlocked();

        NSError* sessionErr = nil;
        AVAudioSession* session = [AVAudioSession sharedInstance];
        [session setCategory:AVAudioSessionCategoryAmbient
                 withOptions:AVAudioSessionCategoryOptionMixWithOthers
                       error:&sessionErr];
        [session setPreferredSampleRate:kOutputSampleRate error:nil];
        [session setPreferredIOBufferDuration:(double)kFramesPerQueueBuffer / kOutputSampleRate error:nil];
        [session setActive:YES error:&sessionErr];

        AudioStreamBasicDescription fmt = {};
        fmt.mSampleRate = kOutputSampleRate;
        fmt.mFormatID = kAudioFormatLinearPCM;
        fmt.mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked;
        fmt.mBytesPerPacket = kAudioChannels * sizeof(int16_t);
        fmt.mFramesPerPacket = 1;
        fmt.mBytesPerFrame = kAudioChannels * sizeof(int16_t);
        fmt.mChannelsPerFrame = kAudioChannels;
        fmt.mBitsPerChannel = 16;

        // Keep monotonic mReadPos/mWritePos intact across queue rebuilds; request consumer flush on first callback.
        mBuffered32k.store(0, std::memory_order_relaxed);
        mFlushRequested.store(true, std::memory_order_release);
        mResetResampler.store(true, std::memory_order_release);
        mLastOutL = 0;
        mLastOutR = 0;

        OSStatus st = AudioQueueNewOutput(&fmt, &IOSAudioQueueOutput::queueCallback, this,
                                          nullptr, nullptr, 0, &mQueue);
        if (st != noErr || !mQueue) {
            mQueue = nullptr;
            return false;
        }

        const UInt32 byteSize = kFramesPerQueueBuffer * fmt.mBytesPerFrame;
        for (uint32_t i = 0; i < kQueueBufferCount; ++i) {
            AudioQueueBufferRef buf = nullptr;
            if (AudioQueueAllocateBuffer(mQueue, byteSize, &buf) != noErr || !buf) {
                disposeUnlocked();
                return false;
            }
            std::memset(buf->mAudioData, 0, byteSize);
            buf->mAudioDataByteSize = byteSize;
            if (AudioQueueEnqueueBuffer(mQueue, buf, 0, nullptr) != noErr) {
                disposeUnlocked();
                return false;
            }
        }

        // Publish running state and seed callback heartbeat BEFORE AudioQueueStart
        mLastCallbackSteadyMsec.store(NowSteadyMsec(), std::memory_order_release);
        mStarted.store(true, std::memory_order_release);
        mPaused.store(false, std::memory_order_release);
        if (AudioQueueStart(mQueue, nullptr) != noErr) {
            mPaused.store(true, std::memory_order_release);
            disposeUnlocked();
            return false;
        }
        return true;
    }

    static void queueCallback(void* userData, AudioQueueRef queue, AudioQueueBufferRef buffer) {
        auto* self = static_cast<IOSAudioQueueOutput*>(userData);
        if (!self || !buffer) return;
        if (!self->mStarted.load(std::memory_order_acquire) || self->mPaused.load(std::memory_order_acquire)) {
            return;
        }
        self->mLastCallbackSteadyMsec.store(NowSteadyMsec(), std::memory_order_release);
        self->fillQueueBuffer(buffer);
        if (self->mStarted.load(std::memory_order_acquire)) {
            const OSStatus eqSt = AudioQueueEnqueueBuffer(queue, buffer, 0, nullptr);
            if (eqSt != noErr && self->mStarted.load(std::memory_order_acquire)) {
                self->mStarted.store(false, std::memory_order_release);
                self->mPaused.store(true, std::memory_order_release);
                self->mNeedsRecovery.store(true, std::memory_order_release);
            }
        }
    }

    // Lock-free SPSC consumer (AudioQueue real-time thread — never takes a mutex)
    void fillQueueBuffer(AudioQueueBufferRef buffer) {
        auto* dst = static_cast<int16_t*>(buffer->mAudioData);
        const uint32_t neededFrames = kFramesPerQueueBuffer;

        if (mFlushRequested.exchange(false, std::memory_order_acq_rel) ||
            mPaused.load(std::memory_order_acquire)) {
            const uint64_t wpNow = mWritePos.load(std::memory_order_acquire);
            mReadPos.store(wpNow, std::memory_order_release);
            mLastOutL = 0;
            mLastOutR = 0;
            std::memset(dst, 0, neededFrames * kAudioChannels * sizeof(int16_t));
            buffer->mAudioDataByteSize = neededFrames * kAudioChannels * sizeof(int16_t);
            mBuffered32k.store(0, std::memory_order_relaxed);
            return;
        }

        uint64_t rp = mReadPos.load(std::memory_order_relaxed);
        const uint64_t wp = mWritePos.load(std::memory_order_acquire);
        const size_t avail = (wp >= rp) ? (size_t)(wp - rp) : 0;
        const uint32_t copied = (uint32_t)std::min<size_t>(neededFrames, avail);

        for (uint32_t i = 0; i < copied; ++i) {
            const size_t slot = (size_t)((rp + i) & kRingMask);
            dst[i * 2 + 0] = mRing[slot * 2 + 0];
            dst[i * 2 + 1] = mRing[slot * 2 + 1];
        }
        rp += copied;
        mReadPos.store(rp, std::memory_order_release);

        if (copied > 0) {
            mLastOutL = dst[(copied - 1) * 2 + 0];
            mLastOutR = dst[(copied - 1) * 2 + 1];
        }
        for (uint32_t i = copied; i < neededFrames; ++i) {
            mLastOutL = (int16_t)((int)mLastOutL * 15 / 16);
            mLastOutR = (int16_t)((int)mLastOutR * 15 / 16);
            dst[i * 2 + 0] = mLastOutL;
            dst[i * 2 + 1] = mLastOutR;
        }
        buffer->mAudioDataByteSize = neededFrames * kAudioChannels * sizeof(int16_t);
        mBuffered32k.store((uint32_t)(avail - copied), std::memory_order_relaxed);
    }

    std::mutex mControlMutex;
    AudioQueueRef mQueue = nullptr;
    std::atomic<bool> mStarted{false};
    std::atomic<bool> mPaused{true};
    std::atomic<bool> mDesiredActive{false};
    std::atomic<bool> mNeedsRecovery{false};
    std::atomic<uint64_t> mLastCallbackSteadyMsec{0};
    std::atomic<bool> mFlushRequested{false};
    std::atomic<bool> mResetResampler{false};

    alignas(64) std::atomic<uint64_t> mReadPos{0};
    alignas(64) std::atomic<uint64_t> mWritePos{0};
    std::array<int16_t, kRingCapacityFrames * 2> mRing{};
    int16_t mLastOutL = 0;
    int16_t mLastOutR = 0;
    std::atomic<uint32_t> mBuffered32k{0};

    // Resampler state (game audio thread only)
    bool mHasPrevSample = false;
    int16_t mPrevL = 0;
    int16_t mPrevR = 0;
    double mPhase = 0.0;
};

IOSAudioQueueOutput gAudioOutput;
std::atomic<xg2ios::MetalFast3DRenderer*> gActiveRenderer{nullptr};
std::atomic<bool> gTwoPlayerPortsEnabled{false};
std::atomic<int> gDrawDistanceSetting{3}; // 3x draw distance for crisp panoramic iOS Duo horizon
std::array<std::atomic<float>, 4> gRumbleLevels{};
std::array<std::atomic<uint8_t>, 4> gLastRawHeldPickupID{ 60, 60, 60, 60 };
std::mutex gHostPublishedTelemetryMutex;
bool gHostHasPublishedTelemetry = false;
uint32_t gHostMonotonicTelemetrySeq = 0;
std::array<XG2TelemetrySnapshot, 4> gHostPublishedTelemetry{};
std::array<uint32_t, 4> gHostPublishedLatchedPulses{ 0, 0, 0, 0 };
std::array<uint8_t, 4> gHostPublishedRawPickupID{ 60, 60, 60, 60 };
std::array<XG2BikeWorldPose, 4> gHostPublishedPoses{};
std::atomic<int> gActiveRaceHumanPlayerCount{0};
// 0 = none, 1 = exit any active non-demo race, 2 = exit active multiplayer race (>1 human), 3 = exit active solo race (<2 humans)
std::atomic<int> gPendingRaceExitMode{0};
uint8_t gLastObservedGameThreadTrackId = 0xFF;

struct HostCancellableQuickRaceReq {
    bool pending = false;
    bool triggeredRaceExit = false;
    uint8_t trackId = 0;
    uint8_t bikeId = 0;
    uint8_t laps = 1;
    uint64_t originEpoch = 0;
};
// Single synchronization point for scene activity changes, Watch Quick Race queueing/cancellation, and Quick Race launch commitment
std::mutex gHostQuickRaceMutex;
bool gHostSceneActive = true;
HostCancellableQuickRaceReq gHostQuickRaceReq{};
bool gRevertCancelledQuickRaceExit = false;
uint64_t gLastCommittedQuickRaceOriginEpoch = 0;
std::atomic<int32_t> gBoundedQuickRaceTargetLaps{0};

template <typename T>
T ReadAtOffset(const uint8_t* base, size_t off) {
    T val{};
    std::memcpy(&val, base + off, sizeof(T));
    return val;
}

template <typename T>
bool ReadN64Value(uint32_t n64Addr, T* outVal) {
    const void* ptr = xg2_n64_to_pc(n64Addr);
    if (!ptr || !outVal) return false;
    std::memcpy(outVal, ptr, sizeof(T));
    return true;
}

constexpr uint8_t kMaxSupportedStockLaps = 7; // Matches stock s32 f2B0[7] per-lap array in 800F3938.c:11,132

// Full multi-resolution flare Z-buffer (supports 192x144, 320x240, and 448x336 Expansion Pak Hi-Res mode
// where 800A85BC.c indexes zb[y * 320 + x] up to 335 * 320 + 447 = 107,647 < 448 * 336 = 150,528).
constexpr size_t kFlareZbufCapacity = 448u * 336u;
} // namespace

extern "C" uint16_t xg2_flare_zbuf[kFlareZbufCapacity];
uint16_t xg2_flare_zbuf[kFlareZbufCapacity];

namespace {
const bool gInitMultiResFlareZbuf = []() {
    for (size_t i = 0; i < kFlareZbufCapacity; ++i) {
        xg2_flare_zbuf[i] = 0xFFFCu;
    }
    return true;
}();
std::vector<int32_t> gPrevFlareWrittenIndices;

struct HostFlareEntryLayout {
    float x, y, z;
    uint8_t padC[8];
    int8_t on;
    uint8_t vis;
    uint8_t pad16[0x12];
};
struct HostFlareLayout {
    uint8_t pad0[0x24];
    HostFlareEntryLayout e[4];
    uint8_t padC4[0xF];
    uint8_t fD3;
};
struct HostFlareViewLayout {
    int32_t x, y, w, h;
    float sx, sy, cx, cy;
};
struct HostZDecodeEntry {
    int32_t shift, add;
};

uint16_t EncodeFlareZWord(double depth01, const HostZDecodeEntry zTable[8]) {
    double clamped = std::clamp(depth01, 0.0, 1.0);
    uint32_t v = static_cast<uint32_t>(clamped * static_cast<double>(0x3FFFFu));
    if (v > 0x3FFFFu) v = 0x3FFFFu;
    for (int e = 7; e >= 0; --e) {
        const uint32_t add = static_cast<uint32_t>(zTable[e].add);
        if (v < add) continue;
        const int sh = std::clamp<int>(zTable[e].shift, 0, 16);
        uint32_t m = (v - add) >> sh;
        if (m > 0x7FFu) m = 0x7FFu;
        return static_cast<uint16_t>((e << 13) | (m << 2));
    }
    return 0;
}

void UpdateMultiResFlareDepthBuffer(int drawn) {
    int32_t nativeW = 320, nativeH = 240;
    float scaleX = 1.0f, scaleY = 1.0f;
    ReadN64Value<int32_t>(0x8017CA44u, &nativeW);
    ReadN64Value<int32_t>(0x80173C18u, &nativeH);
    ReadN64Value<float>(0x80178694u, &scaleX);
    ReadN64Value<float>(0x8017869Cu, &scaleY);
    nativeW = std::clamp<int32_t>(nativeW > 0 ? nativeW : 320, 1, 448);
    nativeH = std::clamp<int32_t>(nativeH > 0 ? nativeH : 240, 1, 336);
    if (!(scaleX > 0.0f && scaleX <= 2.0f)) scaleX = static_cast<float>(nativeW) / 320.0f;
    if (!(scaleY > 0.0f && scaleY <= 2.0f)) scaleY = static_cast<float>(nativeH) / 240.0f;

    // Restore previously written flare indices back to far plane (0xFFFC) before any new writes
    for (int32_t oldIdx : gPrevFlareWrittenIndices) {
        if (oldIdx >= 0 && static_cast<size_t>(oldIdx) < kFlareZbufCapacity) {
            xg2_flare_zbuf[oldIdx] = 0xFFFCu;
        }
    }
    gPrevFlareWrittenIndices.clear();

    // Run stock 320x240 port hook only when nativeW == 320 (maintains flarez.cpp state & XG2_FLARE_CHECK without 320-stride collisions at 448x336)
    if (nativeW == 320 && nativeH <= 240) {
        xg2_flare_depth_update(drawn);
    }

    int32_t flareCount = 0, viewCount = 0;
    if (!ReadN64Value<int32_t>(0x8018D748u, &flareCount) ||
        !ReadN64Value<int32_t>(0x8017C950u, &viewCount)) {
        return;
    }
    if (flareCount <= 0 || flareCount > 32 || viewCount <= 0 || viewCount > 4) {
        return;
    }

    const auto* flarePtrArray = reinterpret_cast<const uint32_t*>(xg2_n64_to_pc(0x8018D750u));
    const auto* views = reinterpret_cast<const HostFlareViewLayout*>(xg2_n64_to_pc(0x8017C968u));
    const auto* zDecode = reinterpret_cast<const HostZDecodeEntry*>(xg2_n64_to_pc(0x800B3490u));
    if (!flarePtrArray || !views || !zDecode) {
        return;
    }

    const int32_t stride = nativeW;
    for (int i = 0; i < flareCount; ++i) {
        const uint32_t fP32 = flarePtrArray[i];
        if (fP32 == 0) continue;
        const auto* flare = reinterpret_cast<const HostFlareLayout*>(xg2_p32_decode(fP32));
        if (!flare) continue;
        for (int j = 0; j < viewCount; ++j) {
            const HostFlareEntryLayout& p = flare->e[j];
            if (!p.on) continue;
            const HostFlareViewLayout& v = views[j];
            const int32_t lx = static_cast<int32_t>(v.cx + p.x * v.sx);
            const int32_t ly = static_cast<int32_t>(v.cy - p.y * v.sy);
            if (lx < v.x || lx >= v.x + v.w || ly < v.y || ly >= v.y + v.h) continue;
            const int32_t zx = static_cast<int32_t>(lx * scaleX);
            const int32_t zy = static_cast<int32_t>(ly * scaleY);
            if (zx < 0 || zx >= nativeW || zy < 0 || zy >= nativeH) continue;
            const int32_t idx = zy * stride + zx;
            if (idx < 0 || static_cast<size_t>(idx) >= kFlareZbufCapacity) continue;

            const float depth = Fast::Xg2DepthAt(static_cast<float>(zx) + 0.5f, static_cast<float>(zy) + 0.5f, nullptr);
            xg2_flare_zbuf[idx] = EncodeFlareZWord(depth, zDecode);
            gPrevFlareWrittenIndices.push_back(idx);
        }
    }
}

// Runtime pickup ID (0..30) -> canonical 8-bay cockpit slot (0..7) and XG2WeaponType category (1..9).
void MapStockN64WeaponToCockpit(uint8_t heldType, uint8_t& outBay, uint8_t& outDisplayWeaponType) {
    switch (heldType) {
        case 7: case 8: case 9: case 10: case 11: case 23:
            outBay = 0;
            outDisplayWeaponType = 1;
            return;
        case 30:
            outBay = 1;
            outDisplayWeaponType = 2;
            return;
        case 18: case 24: case 29:
            outBay = 2;
            outDisplayWeaponType = 3;
            return;
        case 0: case 1: case 2: case 3: case 12: case 13: case 25:
            outBay = 3;
            outDisplayWeaponType = 4;
            return;
        case 4: case 5: case 6: case 15: case 16: case 21:
            outBay = 4;
            outDisplayWeaponType = 5;
            return;
        case 17: case 22:
            outBay = 5;
            outDisplayWeaponType = 6;
            return;
        case 19: case 26:
            outBay = 6;
            outDisplayWeaponType = 7;
            return;
        case 20: case 27:
            outBay = 7;
            outDisplayWeaponType = 8;
            return;
        case 14: case 28:
            outBay = 7;
            outDisplayWeaponType = 9;
            return;
        default:
            outBay = static_cast<uint8_t>(heldType % 8u);
            outDisplayWeaponType = 1;
            return;
    }
}

void SyncGameThreadProjectionAspect() {
    if (xg2_test_mode()) return;
    if (auto* renderer = gActiveRenderer.load(std::memory_order_acquire)) {
        const float desired = std::max(4.0f / 3.0f, renderer->desiredGameProjectionAspect());
        // Mutated once per game frame at the start of xg2_read_pads (before camera & HUD matrices are built)
        Fast::gXg2ScreenAspect = desired;
        renderer->notifyAppliedGameProjectionAspect(desired);
    }
}

} // namespace

struct HostXg2TaskEntry {
    int32_t a;
    uint32_t b;
    int32_t c;
};
extern "C" void func_8005FF44(int32_t);
extern "C" int32_t func_8006216C(int32_t);
extern "C" uint32_t D_80092CB8;
extern "C" int32_t D_800E1F74;
extern "C" HostXg2TaskEntry D_80182348[];
extern "C" uint8_t D_80092D20[];
extern "C" uint8_t D_80092CE0[];
extern "C" uint8_t D_80092BA0[];
extern "C" uint8_t D_800E1F30[];
extern "C" uint8_t D_801786C0[];

namespace {

bool IsColdBootOrTaskTransitionActive() {
    if (D_800E1F74 != 0) {
        return true; // Menu is actively fading out into a queued task (e.g. D_80092BA0 after func_8005FF44)
    }
    const int32_t bootTaskKey = static_cast<int32_t>(xg2_p32_encode(D_80092D20));
    const int32_t wiperTaskKey = static_cast<int32_t>(xg2_p32_encode(D_80092CE0));
    const int32_t preRaceTaskKey = static_cast<int32_t>(xg2_p32_encode(D_80092BA0));
    if ((func_8006216C(bootTaskKey) != 0) ||
        (func_8006216C(wiperTaskKey) != 0) ||
        (func_8006216C(preRaceTaskKey) != 0)) {
        return true;
    }
    // Wait until D_800E1F30 (Frontend Menu shell) is active and has completed its bit-2 init pass
    // (func_800C51D8 in 800625C0.c:1, which zeros D_800E1F74) and is not marked bit-8 pending kill.
    const int32_t menuTaskKey = static_cast<int32_t>(xg2_p32_encode(D_800E1F30));
    if (func_8006216C(menuTaskKey) == 0) {
        return true;
    }
    const uint32_t taskCount = std::min<uint32_t>(D_80092CB8, 32u);
    for (uint32_t i = 0; i < taskCount; ++i) {
        if (D_80182348[i].a == menuTaskKey && ((D_80182348[i].b & 0xAu) != 0u)) {
            return true;
        }
    }
    return false;
}

// Note: port/drafts/800C5C9C.c:363 sets D_80091E54 = 1 every frame on the Frontend Menu (`state == 4` in 800602A0.c),
// where frontend tasks are active in D_80182348 (`D_80092CB8 > 0`). A real race (`state != 4`) only runs when `D_80092CB8 == 0`.
bool IsTrulyInLoadedRace(int32_t rawInRaceFlag) {
    return (rawInRaceFlag != 0) && (D_80092CB8 == 0u);
}

void ProcessGameThreadRaceExitAndQuickRace() {
    if (xg2_test_mode() != 0) {
        gPendingRaceExitMode.store(0, std::memory_order_relaxed);
        gActiveRaceHumanPlayerCount.store(0, std::memory_order_relaxed);
        gBoundedQuickRaceTargetLaps.store(0, std::memory_order_release);
        std::lock_guard<std::mutex> lk(gHostQuickRaceMutex);
        gHostQuickRaceReq.pending = false;
        gHostQuickRaceReq.triggeredRaceExit = false;
        gRevertCancelledQuickRaceExit = false;
        return;
    }

    auto* pInRace = reinterpret_cast<int32_t*>(xg2_n64_to_pc(0x80091E54u));
    auto* pIsDemo = reinterpret_cast<int32_t*>(xg2_n64_to_pc(0x80092B80u));
    auto* pIsPaused = reinterpret_cast<int32_t*>(xg2_n64_to_pc(0x8017C940u));
    auto* pPauseSub = reinterpret_cast<int32_t*>(xg2_n64_to_pc(0x80093F04u));
    auto* pTextHandle = reinterpret_cast<uint16_t*>(xg2_n64_to_pc(0x80092B78u));
    auto* pTransition = reinterpret_cast<int32_t*>(xg2_n64_to_pc(0x80181E48u));
    auto* pEndRace = reinterpret_cast<int32_t*>(xg2_n64_to_pc(0x8017CDF0u));
    auto* pQuitToMenu = reinterpret_cast<int32_t*>(xg2_n64_to_pc(0x80174C28u));
    auto* pTotalLaps = reinterpret_cast<int32_t*>(xg2_n64_to_pc(0x80091E58u));
    auto* gs = reinterpret_cast<uint8_t*>(xg2_n64_to_pc(0x80182EA8u));

    auto clearPauseAndEndRace = [&]() {
        if (pIsPaused && *pIsPaused != 0) {
            *pIsPaused = 0;
        }
        if (pPauseSub && *pPauseSub != 0) {
            *pPauseSub = 0;
        }
        if (pQuitToMenu) {
            *pQuitToMenu = 1;
        }
        if (pEndRace) {
            *pEndRace = 1;
        }
    };

    // Continuous posture <-> human-player count invariant:
    // - When 2-player Tabletop ports are disabled, never allow a >1-human split-screen race to run with P2 stranded.
    // - When 2-player Tabletop ports are enabled, never allow a 1-human solo race to run with P2 given dead controls.
    const bool twoPlayerEnabled = gTwoPlayerPortsEnabled.load(std::memory_order_acquire);
    const int exitMode = gPendingRaceExitMode.exchange(0, std::memory_order_acq_rel);
    const bool trulyInRace = pInRace && IsTrulyInLoadedRace(*pInRace);
    if (trulyInRace && pIsDemo && pEndRace && *pIsDemo == 0) {
        int32_t humanPlayers = 1;
        if (gs) {
            std::memcpy(&humanPlayers, gs + 0x16E8, sizeof(int32_t));
        }
        const int clampedHumans = std::clamp<int32_t>(humanPlayers, 1, 4);
        gActiveRaceHumanPlayerCount.store(clampedHumans, std::memory_order_relaxed);
        const bool shouldExitMultiplayer = ((exitMode == 2 || !twoPlayerEnabled) && clampedHumans > 1);
        const bool shouldExitSoloFor2P = ((exitMode == 3 || twoPlayerEnabled) && clampedHumans < 2);
        if (exitMode == 1 || shouldExitMultiplayer || shouldExitSoloFor2P) {
            clearPauseAndEndRace();
        }
    } else {
        gActiveRaceHumanPlayerCount.store(0, std::memory_order_relaxed);
    }

    // Cancellable Quick Race execution (atomic under gHostQuickRaceMutex across race-exit & func_8005FF44)
    if (!pInRace || !pTextHandle || !pTransition || !pEndRace || !pTotalLaps || !gs || *pTextHandle == 0) {
        return;
    }

    std::lock_guard<std::mutex> lk(gHostQuickRaceMutex);
    if (gRevertCancelledQuickRaceExit) {
        gRevertCancelledQuickRaceExit = false;
        if (trulyInRace && pIsDemo && *pIsDemo != 0) {
            *pEndRace = 0;
        }
    }
    if (!gHostQuickRaceReq.pending) {
        return;
    }
    // Never allow a Watch-originated Quick Race (originEpoch != 0) to execute after the iOS scene deactivated
    // (serialized under gHostQuickRaceMutex alongside setSceneActive: so launch commitment cannot cross deactivation)
    if (gHostQuickRaceReq.originEpoch != 0 && !gHostSceneActive) {
        if (gHostQuickRaceReq.triggeredRaceExit && trulyInRace && pIsDemo && *pIsDemo != 0) {
            *pEndRace = 0;
        }
        gHostQuickRaceReq.pending = false;
        gHostQuickRaceReq.triggeredRaceExit = false;
        return;
    }
    if (trulyInRace) {
        // Watch-originated Quick Races (originEpoch != 0) never abort or unpause an in-progress human race;
        // they may only exit an attract-mode demo (*pIsDemo != 0), eliminating irreversible human-race teardown before unpair.
        if (gHostQuickRaceReq.originEpoch != 0 && pIsDemo && *pIsDemo == 0) {
            gHostQuickRaceReq.pending = false;
            gHostQuickRaceReq.triggeredRaceExit = false;
            return;
        }
        if (pIsDemo && *pIsDemo != 0) {
            *pEndRace = 1;
        } else {
            clearPauseAndEndRace();
        }
        gHostQuickRaceReq.triggeredRaceExit = true;
        return;
    }
    if (*pTransition != 0 || IsColdBootOrTaskTransitionActive()) {
        return;
    }
    const HostCancellableQuickRaceReq reqCopy = gHostQuickRaceReq;
    gHostQuickRaceReq.pending = false;
    gHostQuickRaceReq.triggeredRaceExit = false;

    auto writeI32 = [](uint8_t* base, size_t off, int32_t val) {
        std::memcpy(base + off, &val, sizeof(int32_t));
    };
    auto writeU32 = [](uint8_t* base, size_t off, uint32_t val) {
        std::memcpy(base + off, &val, sizeof(uint32_t));
    };
    auto writeF32 = [](uint8_t* base, size_t off, float val) {
        std::memcpy(base + off, &val, sizeof(float));
    };

    const int32_t clampedLaps = std::clamp<int32_t>(static_cast<int32_t>(reqCopy.laps), 1, kMaxSupportedStockLaps);
    writeI32(gs, 0x16D8, 1);                                  // mode = Time Trial
    if (auto* pMenuMode = reinterpret_cast<int32_t*>(xg2_n64_to_pc(0x80184580u))) {
        *pMenuMode = 1;                                       // Keep D_80184580 Time Trial mode variable consistent
    }
    writeI32(gs, 0x16DC, static_cast<int32_t>(reqCopy.trackId));
    writeI32(gs, 0x16E0, 0);
    writeI32(gs, 0x16E4, 1);                                  // 1 bike
    writeI32(gs, 0x16E8, 1);                                  // 1 human player
    writeI32(gs, 0x16EC, 1);
    writeI32(gs, 0x16F0, 1);
    writeI32(gs, 0x16F4, 0);
    writeF32(gs, 0x0B74, 1.0f);
    writeI32(gs, 0x0B18, clampedLaps);
    *pTotalLaps = clampedLaps;

    uint8_t* entry0 = gs + 0x0B88;
    writeI32(entry0, 0x00, 0);
    writeI32(entry0, 0x08, static_cast<int32_t>(reqCopy.bikeId));
    for (int i = 0; i < 4; ++i) {
        writeU32(gs, 0x16F8 + static_cast<size_t>(i) * 4u, xg2_p32_encode(gs + 0x0B88 + static_cast<size_t>(i) * 0x5Cu));
    }
    for (int i = 4; i < 8; ++i) {
        writeU32(gs, 0x16F8 + static_cast<size_t>(i) * 4u, xg2_p32_encode(gs + 0x0E68 + static_cast<size_t>(i - 4) * 0x5Cu));
    }
    for (int i = 0; i < 8; ++i) {
        writeI32(gs, 0x1718 + static_cast<size_t>(i) * 4u, i);
    }

    // Arm explicit bounded-lap finish condition so Time Trial timing finishes cleanly after clampedLaps
    gBoundedQuickRaceTargetLaps.store(clampedLaps, std::memory_order_release);
    if (reqCopy.originEpoch != 0) {
        gLastCommittedQuickRaceOriginEpoch = reqCopy.originEpoch;
    }
    func_8005FF44(0);
}

constexpr size_t kMaxRecordedTickQueue = 4096;
std::mutex gRecordedTickMutex;
std::deque<XG2RecordedGameTick> gRecordedTickQueue;
std::atomic<uint32_t> gSimTickSequence{0};
std::atomic<uint32_t> gPhysicsRaceInstanceId{0};
std::atomic<uint8_t> gLastRecordedPhaseState{0xFF};

// Physics-thread-exclusive state (accessed only on func_800541C0's physics worker thread)
int32_t gPhysicsLastRecordedClock = -1;
int32_t gStepOfficialCompletedLapTicks0 = 0;
bool gStepConsumedPad0Valid = false;
int32_t gStepConsumedPad0Btn = 0;
int32_t gStepConsumedPad0X = 0;
int32_t gStepConsumedPad0Y = 0;
int32_t gActiveBoundedQuickRaceTargetLaps = 0;
int32_t gActiveBoundedQuickRaceCompletedLaps = 0;
int32_t gActiveBoundedQuickRaceFinishedAtClock = -1;

inline const void* NormalizeAbiPtr64(const void* p) {
    const uintptr_t u = reinterpret_cast<uintptr_t>(p);
    if (u == 0) return nullptr;
#ifdef __aarch64__
#ifdef __clang__
    uintptr_t reg = u;
    __asm__("" : "+r"(reg));
#else
    const uintptr_t reg = u;
#endif
    const uint32_t hi = static_cast<uint32_t>(reg >> 32);
    if (hi == 0u || hi == 0xFFFFFFFFu) {
        return xg2_p32_decode(static_cast<uint32_t>(reg));
    }
    return reinterpret_cast<const void*>(reg);
#else
    return p;
#endif
}

inline uint32_t DecodeP32AbiAddr32(uintptr_t u) {
#ifdef __aarch64__
#ifdef __clang__
    __asm__("" : "+r"(u));
#endif
    const uint32_t hi = static_cast<uint32_t>(u >> 32);
    if (hi == 0u || hi == 0xFFFFFFFFu) return static_cast<uint32_t>(u);
    return xg2_p32_encode(reinterpret_cast<const void*>(u));
#else
    return static_cast<uint32_t>(u);
#endif
}

inline void ReadN64OsContPadAt(uint32_t baseN64Addr, int index, int32_t& outBtn, int32_t& outX, int32_t& outY) {
    outBtn = 0;
    outX = 0;
    outY = 0;
    const auto* base = reinterpret_cast<const uint8_t*>(xg2_n64_to_pc(baseN64Addr));
    if (!base || index < 0 || index >= 4) return;
    // Pad layout in 800541C0.c:2 & ultra.cpp:1567: { u16 btn; s8 x; s8 y; u8 err; u8 pad; } (stride 6 bytes)
    const uint8_t* p = base + static_cast<size_t>(index) * 6u;
    uint16_t btn = 0;
    std::memcpy(&btn, p + 0, sizeof(uint16_t));
    outBtn = static_cast<int32_t>(btn);
    outX = static_cast<int32_t>(static_cast<int8_t>(p[2]));
    outY = static_cast<int32_t>(static_cast<int8_t>(p[3]));
}

// Runs synchronously on the physics worker thread (func_800541C0) right at 800541C0.c:527 (`osSendMesg(out, &D_8017C898, 0)`),
// after D_80091E74, consumed pads, bike poses, and official lap completion (800F3938.c) have finished for this step
// and BEFORE osSendMesg unblocks the main scheduler thread for the next step.
void CaptureExactPhysicsStepOnPhysicsThread() {
    uint16_t textHandle = 0;
    int32_t inRace = 0;
    if (!ReadN64Value<uint16_t>(0x80092B78u, &textHandle) || !ReadN64Value<int32_t>(0x80091E54u, &inRace)) {
        return;
    }
    if (!IsTrulyInLoadedRace(inRace)) {
        return;
    }

    int32_t isDemo = 0, isPaused = 0, raceClock = 0, bikeCount = 0, totalLaps = 1, trackId = 0;
    int32_t countdownLock = 0, humanCount = 1;
    ReadN64Value<int32_t>(0x80092B80u, &isDemo);
    ReadN64Value<int32_t>(0x8017C940u, &isPaused);
    ReadN64Value<int32_t>(0x80091E74u, &raceClock);
    ReadN64Value<int32_t>(0x80091968u, &bikeCount);
    ReadN64Value<int32_t>(0x80091E58u, &totalLaps);
    ReadN64Value<int32_t>(0x80091E68u, &trackId);
    ReadN64Value<int32_t>(0x80173BC8u, &countdownLock);
    ReadN64Value<int32_t>(0x80173C28u, &humanCount);

    const auto* gs = reinterpret_cast<const uint8_t*>(xg2_n64_to_pc(0x80182EA8u));
    const auto* plBase = reinterpret_cast<const uint8_t*>(xg2_n64_to_pc(0x80170880u));
    if (gs && (trackId < 0 || trackId >= 32)) {
        trackId = ReadAtOffset<int32_t>(gs, 0x16DC);
    }
    const uint8_t clampedTrack = (trackId >= 0 && trackId < 256) ? static_cast<uint8_t>(trackId) : 0;
    const uint8_t clampedTotalLaps = static_cast<uint8_t>(std::clamp<int32_t>(totalLaps, 1, kMaxSupportedStockLaps));
    const int clampedBikes = plBase ? std::clamp<int32_t>(bikeCount, 0, 12) : 0;

    constexpr size_t kBikeStride = 0x668;
    std::array<XG2BikeWorldPose, 12> fieldPoses{};
    for (int i = 0; i < clampedBikes; i++) {
        const uint8_t* bi = plBase + static_cast<size_t>(i) * kBikeStride;
        const int32_t bDead = ReadAtOffset<int32_t>(bi, 0x558);
        const int32_t bElim = ReadAtOffset<int32_t>(bi, 0x588);
        const int32_t bBike = ReadAtOffset<int32_t>(bi, 0x054);
        XG2BikeWorldPose& fp = fieldPoses[static_cast<size_t>(i)];
        fp.pos_x = ReadAtOffset<float>(bi, 0x00);
        fp.pos_y = ReadAtOffset<float>(bi, 0x04);
        fp.pos_z = ReadAtOffset<float>(bi, 0x08);
        fp.fwd_x = ReadAtOffset<float>(bi, 0xF4);
        fp.fwd_y = ReadAtOffset<float>(bi, 0xF8);
        fp.fwd_z = ReadAtOffset<float>(bi, 0xFC);
        fp.up_x  = ReadAtOffset<float>(bi, 0xE8);
        fp.up_y  = ReadAtOffset<float>(bi, 0xEC);
        fp.up_z  = ReadAtOffset<float>(bi, 0xF0);
        fp.race_clock_ticks = raceClock > 0 ? static_cast<uint32_t>(raceClock) : 0;
        fp.bike_id = (bBike >= 0 && bBike < 32) ? static_cast<uint8_t>(bBike) : 0;
        fp.track_id = clampedTrack;
        fp.in_race = (isDemo == 0);
        fp.active = (bDead == 0 && bElim != 5) &&
                    std::isfinite(fp.pos_x) && std::isfinite(fp.pos_y) && std::isfinite(fp.pos_z);
    }

    if (textHandle == 0 || isDemo != 0 || !plBase || clampedBikes <= 0) {
        const uint8_t nonRacePhase = (textHandle == 0 || isDemo != 0)
            ? static_cast<uint8_t>(XG2_PHASE_BOOT_OR_ATTRACT)
            : static_cast<uint8_t>(XG2_PHASE_FRONTEND_MENU);
        if (auto* renderer = gActiveRenderer.load(std::memory_order_acquire)) {
            renderer->setPlayer0ActivelyRacing(false);
            renderer->setAllBikeWorldPoses(fieldPoses.data(), static_cast<uint32_t>(clampedBikes));
        }
        XG2BikeWorldPose clearedGhost = {};
        clearedGhost.active = false;
        xg2_bridge_set_ghost_pose(&clearedGhost);

        if (gLastRecordedPhaseState.exchange(nonRacePhase, std::memory_order_acq_rel) != nonRacePhase) {
            XG2RecordedGameTick rec = {};
            rec.frame_seq = ++gSimTickSequence;
            rec.race_instance_id = gPhysicsRaceInstanceId.load(std::memory_order_acquire);
            rec.lap_start_clock_60hz = -1;
            rec.completed_lap_ticks_60hz = 0;
            rec.track_id = clampedTrack;
            rec.total_laps = clampedTotalLaps;
            rec.phase = nonRacePhase;
            std::lock_guard<std::mutex> lk(gRecordedTickMutex);
            if (gRecordedTickQueue.size() >= kMaxRecordedTickQueue) {
                gRecordedTickQueue.pop_front();
            }
            gRecordedTickQueue.push_back(rec);
        }
        return;
    }

    const uint8_t* pl0 = plBase;
    const int32_t finishedFlag = ReadAtOffset<int32_t>(pl0, 0x450);
    const int32_t elimState0 = ReadAtOffset<int32_t>(pl0, 0x588);
    const int32_t curLapStartClock = ReadAtOffset<int32_t>(pl0, 0x2A4); // a->f2A4

    uint8_t bikeId0 = 0;
    const int32_t plBikeId = ReadAtOffset<int32_t>(pl0, 0x054);
    if (plBikeId >= 0 && plBikeId < 32) {
        bikeId0 = static_cast<uint8_t>(plBikeId);
    } else if (gs) {
        const int32_t menuBike = ReadAtOffset<int32_t>(gs, 0x0B88 + 0x08);
        if (menuBike >= 0 && menuBike < 32) bikeId0 = static_cast<uint8_t>(menuBike);
    }

    const uint32_t lapProgress = ReadAtOffset<uint32_t>(pl0, 0x430);
    int32_t rawLap = static_cast<int32_t>(static_cast<uint16_t>(lapProgress >> 16));
    if (rawLap <= 0) rawLap = 1;
    const uint8_t currentLap0 = static_cast<uint8_t>(std::clamp<int32_t>(rawLap, 1, clampedTotalLaps));
    const uint8_t raceFinished0 = (finishedFlag != 0 && elimState0 != 5) ? 1 : 0;

    // Official completed-lap ticks captured directly inside func_800F3938 at the stock elapsed-tick write (independent of HUD timer f5A0).
    // Note: 800541C0.c:199-228 can set D_8017C940 = 1 (isPaused) and still run func_800F3F74 -> func_800F3938 on that same step,
    // so never discard a completed-lap event that occurred on a pause-entry simulation step.
    const int32_t completedLapTicks = gStepOfficialCompletedLapTicks0;
    gStepOfficialCompletedLapTicks0 = 0;

    uint8_t phase = XG2_PHASE_RACING;
    if (isPaused != 0) {
        phase = XG2_PHASE_PAUSED;
    } else if (finishedFlag != 0 || elimState0 == 5) {
        phase = XG2_PHASE_RESULTS;
    } else if (countdownLock != 0) {
        phase = XG2_PHASE_COUNTDOWN;
    } else {
        phase = XG2_PHASE_RACING;
    }

    XG2BikeWorldPose pose0 = fieldPoses[0];
    pose0.bike_id = bikeId0;
    pose0.in_race = true;
    pose0.active = std::isfinite(pose0.pos_x) && std::isfinite(pose0.pos_y) && std::isfinite(pose0.pos_z);

    const bool activelyRacing = (phase == XG2_PHASE_RACING);
    if (auto* renderer = gActiveRenderer.load(std::memory_order_acquire)) {
        renderer->setPlayer0ActivelyRacing(activelyRacing);
        renderer->setAllBikeWorldPoses(fieldPoses.data(), static_cast<uint32_t>(clampedBikes));
    }

    if (!activelyRacing || clampedTrack != gLastObservedGameThreadTrackId) {
        gLastObservedGameThreadTrackId = clampedTrack;
        XG2BikeWorldPose clearedGhost = {};
        clearedGhost.active = false;
        xg2_bridge_set_ghost_pose(&clearedGhost);
    }

    const uint8_t phaseByte = static_cast<uint8_t>(phase);
    const bool newSimStep = (raceClock != gPhysicsLastRecordedClock);
    const uint8_t prevPhase = gLastRecordedPhaseState.exchange(phaseByte, std::memory_order_acq_rel);
    const bool phaseChanged = (phaseByte != prevPhase);

    if (newSimStep || phaseChanged || completedLapTicks > 0) {
        if (newSimStep) {
            gPhysicsLastRecordedClock = raceClock;
        }

        // Exact Pad consumed by func_800F3F74 during this step (captured after crash damping in 800F3F74.c:211-215).
        // Prefer gStepConsumedPad0Valid even if Start also set isPaused = 1 during this step (800541C0.c:199-228).
        int32_t consumedBtn = 0;
        int32_t consumedX = 0;
        int32_t consumedY = 0;
        if (gStepConsumedPad0Valid) {
            consumedBtn = gStepConsumedPad0Btn;
            consumedX = gStepConsumedPad0X;
            consumedY = gStepConsumedPad0Y;
        } else if (isPaused != 0) {
            if (0 < humanCount) {
                ReadN64Value<int32_t>(0x8016DF88u, &consumedBtn);
                ReadN64Value<int32_t>(0x8016DFB0u, &consumedX);
                ReadN64Value<int32_t>(0x8016DFD8u, &consumedY);
            }
        }
        gStepConsumedPad0Valid = false;

        XG2RecordedGameTick rec = {};
        rec.frame_seq = ++gSimTickSequence;
        rec.race_instance_id = gPhysicsRaceInstanceId.load(std::memory_order_acquire);
        rec.race_clock_60hz = raceClock > 0 ? static_cast<uint32_t>(raceClock) : 0u;
        rec.lap_start_clock_60hz = curLapStartClock;
        rec.completed_lap_ticks_60hz = completedLapTicks;
        rec.stick_x = static_cast<int8_t>(std::clamp<int32_t>(consumedX, -80, 80));
        rec.stick_y = static_cast<int8_t>(std::clamp<int32_t>(consumedY, -80, 80));
        rec.buttons = static_cast<uint16_t>(consumedBtn & 0xFFFF);
        rec.track_id = clampedTrack;
        rec.bike_id = bikeId0;
        rec.current_lap = currentLap0;
        rec.total_laps = clampedTotalLaps;
        rec.phase = phaseByte;
        rec.race_finished = raceFinished0;
        rec.pose = pose0;

        std::lock_guard<std::mutex> lk(gRecordedTickMutex);
        if (gRecordedTickQueue.size() >= kMaxRecordedTickQueue) {
            gRecordedTickQueue.pop_front();
        }
        gRecordedTickQueue.push_back(rec);
    } else {
        gStepConsumedPad0Valid = false;
    }
}

// Emits non-race (boot / frontend menu) phase transitions when the physics thread is idle (`D_80091E54 == 0`).
void CaptureNonRacePhaseOnFrontendThread() {
    uint16_t textHandle = 0;
    int32_t inRace = 0;
    if (!ReadN64Value<uint16_t>(0x80092B78u, &textHandle) || !ReadN64Value<int32_t>(0x80091E54u, &inRace)) {
        return;
    }
    if (IsTrulyInLoadedRace(inRace)) {
        return; // Active race ticks & poses are captured exclusively on the physics worker thread
    }

    // Clear bounded Quick Race target once back in the Frontend Menu with no pending Quick Race or transition,
    // so manually starting Time Trial from the stock menu preserves unbounded stock Time Trial behavior.
    const bool bootOrWiperActive = (textHandle == 0) || IsColdBootOrTaskTransitionActive();
    if (!bootOrWiperActive) {
        int32_t transition = 0;
        ReadN64Value<int32_t>(0x80181E48u, &transition);
        if (transition == 0) {
            std::lock_guard<std::mutex> lk(gHostQuickRaceMutex);
            if (!gHostQuickRaceReq.pending) {
                gBoundedQuickRaceTargetLaps.store(0, std::memory_order_release);
            }
        }
    }

    if (auto* renderer = gActiveRenderer.load(std::memory_order_acquire)) {
        renderer->setPlayer0ActivelyRacing(false);
        renderer->setAllBikeWorldPoses(nullptr, 0);
    }
    XG2BikeWorldPose clearedGhost = {};
    clearedGhost.active = false;
    xg2_bridge_set_ghost_pose(&clearedGhost);

    const uint8_t phaseByte = bootOrWiperActive
        ? static_cast<uint8_t>(XG2_PHASE_BOOT_OR_ATTRACT)
        : static_cast<uint8_t>(XG2_PHASE_FRONTEND_MENU);

    if (gLastRecordedPhaseState.exchange(phaseByte, std::memory_order_acq_rel) != phaseByte) {
        int32_t trackId = 0, totalLaps = 1;
        uint8_t bikeId0 = 0;
        if (const auto* gs = reinterpret_cast<const uint8_t*>(xg2_n64_to_pc(0x80182EA8u))) {
            trackId = ReadAtOffset<int32_t>(gs, 0x16DC);
            totalLaps = ReadAtOffset<int32_t>(gs, 0x0B18);
            const int32_t menuBike = ReadAtOffset<int32_t>(gs, 0x0B88 + 0x08);
            if (menuBike >= 0 && menuBike < 32) bikeId0 = static_cast<uint8_t>(menuBike);
        }
        XG2RecordedGameTick rec = {};
        rec.frame_seq = ++gSimTickSequence;
        rec.race_instance_id = gPhysicsRaceInstanceId.load(std::memory_order_acquire);
        rec.lap_start_clock_60hz = -1;
        rec.completed_lap_ticks_60hz = 0;
        rec.track_id = (trackId >= 0 && trackId < 256) ? static_cast<uint8_t>(trackId) : 0;
        rec.bike_id = bikeId0;
        rec.current_lap = 1;
        rec.total_laps = static_cast<uint8_t>(std::clamp<int32_t>(totalLaps, 1, kMaxSupportedStockLaps));
        rec.phase = phaseByte;

        std::lock_guard<std::mutex> lk(gRecordedTickMutex);
        if (gRecordedTickQueue.size() >= kMaxRecordedTickQueue) {
            gRecordedTickQueue.pop_front();
        }
        gRecordedTickQueue.push_back(rec);
    }
}

// Publishes a 100% coherent 4-player telemetry + pose snapshot exclusively from func_800602A0's own thread
// (800602A0.c:168 end-of-tick), so main-actor Swift readers never touch mutable N64 RAM or D_80182348 directly.
void PublishCoherentHostTelemetryOnFrontendThread() {
    int32_t rawInRace = 0;
    ReadN64Value<int32_t>(0x80091E54u, &rawInRace);
    const bool trulyInRace = IsTrulyInLoadedRace(rawInRace);
    const uint32_t monotonicSeq = ++gHostMonotonicTelemetrySeq;

    std::array<XG2TelemetrySnapshot, 4> nextSnaps{};
    std::array<uint32_t, 4> nextPulses{ 0, 0, 0, 0 };
    std::array<uint8_t, 4> nextRawPickups{ 60, 60, 60, 60 };
    std::array<XG2BikeWorldPose, 4> nextPoses{};

    if (!trulyInRace) {
        uint16_t textHandle = 0;
        ReadN64Value<uint16_t>(0x80092B78u, &textHandle);
        const bool bootOrTransition = (textHandle == 0) || IsColdBootOrTaskTransitionActive();
        const XG2GamePhase nonRacePhase = bootOrTransition ? XG2_PHASE_BOOT_OR_ATTRACT : XG2_PHASE_FRONTEND_MENU;
        const auto* gs = reinterpret_cast<const uint8_t*>(xg2_n64_to_pc(0x80182EA8u));
        int32_t menuTrack = 0;
        int32_t menuLaps = 3;
        if (gs) {
            menuTrack = ReadAtOffset<int32_t>(gs, 0x16DC);
            menuLaps = ReadAtOffset<int32_t>(gs, 0x0B18);
        }
        const uint8_t clampedTrack = (menuTrack >= 0 && menuTrack < 32) ? static_cast<uint8_t>(menuTrack) : 0;
        const uint8_t clampedLaps = static_cast<uint8_t>(std::clamp<int32_t>(menuLaps > 0 ? menuLaps : 3, 1, 99));

        for (size_t p = 0; p < 4; ++p) {
            XG2TelemetrySnapshot discardBridgeSnap = {};
            xg2_bridge_read_telemetry(static_cast<int>(p), &discardBridgeSnap);

            XG2TelemetrySnapshot& snap = nextSnaps[p];
            snap = {};
            snap.frame_seq = monotonicSeq;
            snap.phase = nonRacePhase;
            snap.track_id = clampedTrack;
            if (gs) {
                const int32_t menuBike = ReadAtOffset<int32_t>(gs, 0x0B88 + p * 0x5Cu + 0x08);
                if (menuBike >= 0 && menuBike < 32) {
                    snap.bike_id = static_cast<uint8_t>(menuBike);
                }
            }
            snap.total_laps = clampedLaps;
            snap.current_lap = 1;
            snap.race_position = 1;
            snap.shield_norm = 1.0f;
            snap.weapon_energy_norm = 1.0f;
            snap.nitros_remaining = 3;
            snap.active_weapon_slot = 0;
        }
    } else {
        for (size_t p = 0; p < 4; ++p) {
            XG2TelemetrySnapshot snap = {};
            xg2_bridge_read_telemetry(static_cast<int>(p), &snap);
            if (snap.phase == XG2_PHASE_FRONTEND_MENU) {
                snap.phase = XG2_PHASE_COUNTDOWN;
            }
            snap.frame_seq = monotonicSeq;
            nextPulses[p] = snap.pulse_flags;
            snap.pulse_flags = 0;

            const uint8_t srcSlot = snap.active_weapon_slot < 8 ? snap.active_weapon_slot : 0;
            const uint8_t heldAmmo = snap.weapon_ammo[srcSlot];
            const uint8_t heldType = snap.weapon_type[srcSlot];
            std::memset(snap.weapon_ammo, 0, sizeof(snap.weapon_ammo));
            std::memset(snap.weapon_type, 0, sizeof(snap.weapon_type)); // 0 == XG2WeaponType.empty
            if (heldAmmo > 0 && heldType < 60) {
                nextRawPickups[p] = heldType;
                uint8_t bay = 0;
                uint8_t displayWeaponType = 1;
                MapStockN64WeaponToCockpit(heldType, bay, displayWeaponType);
                snap.active_weapon_slot = bay;
                snap.weapon_type[bay] = displayWeaponType;
                snap.weapon_ammo[bay] = heldAmmo;
            } else {
                nextRawPickups[p] = 60;
                snap.active_weapon_slot = 0;
            }
            nextSnaps[p] = snap;
            xg2_bridge_read_player_pose(static_cast<int>(p), &nextPoses[p]);
        }
    }

    std::lock_guard<std::mutex> lk(gHostPublishedTelemetryMutex);
    gHostPublishedTelemetry = nextSnaps;
    gHostPublishedRawPickupID = nextRawPickups;
    gHostPublishedPoses = nextPoses;
    if (!trulyInRace) {
        gHostPublishedLatchedPulses.fill(0);
    } else {
        for (size_t p = 0; p < 4; ++p) {
            gHostPublishedLatchedPulses[p] |= nextPulses[p];
        }
    }
    gHostHasPublishedTelemetry = true;
}

} // namespace

// ---------------------------------------------------------------------------
// Required C Hooks for XG2 Decomp Runtime (ultra.cpp / assets.cpp / audio_*)
// ---------------------------------------------------------------------------
extern "C" {

volatile unsigned xg2_main_beats = 0;
void* xg2_main_thread = nullptr;
int xg2_frame_retraces = 2;
int xg2_hud_edges_on = 1;

void xg2_unimplemented(const char* name, unsigned int addr) {
    std::fprintf(stderr, "[xg2-ios] unimplemented N64 library call: %s (0x%08X)\n",
                 name ? name : "?", addr);
}

int CVarGetInteger(const char* name, int defaultValue) {
    if (name && std::strcmp(name, "gXg2.DrawDistance") == 0) {
        return xg2_test_mode() ? 0 : gDrawDistanceSetting.load(std::memory_order_relaxed);
    }
    return defaultValue;
}

int xg2_draw_dist(void) {
    return CVarGetInteger("gXg2.DrawDistance", 0);
}

// --- Audio Hooks ---
void xg2_audio_write(const short* pcm, int frames) {
    gAudioOutput.write32kHzFrames(reinterpret_cast<const int16_t*>(pcm), frames);
}

unsigned int xg2_audio_buffered(void) {
    return gAudioOutput.bufferedFramesAt22050Hz();
}

void xg2_audio_play(const void* buf, unsigned int len) {
    if (!buf || len < 4) return;
    const uint32_t stereoFrames = len / (2 * sizeof(int16_t));
    gAudioOutput.resampleAndWriteFromN64(static_cast<const int16_t*>(buf), stereoFrames);
}

// --- Controller & Rumble Hooks ---
void xg2_input_init(void) {}

int xg2_controller_ports(void) {
    int ports = gTwoPlayerPortsEnabled.load(std::memory_order_relaxed) ? 2 : 1;
    const int extPorts = xg2_bridge_external_ports();
    if (extPorts > ports) ports = extPorts;
    return xg2_test_ports(std::clamp(ports, 1, 4));
}

int xg2_input_ports(void) {
    return xg2_controller_ports();
}

void xg2_read_pads(uint8_t* pads) {
    if (!pads) return;
    if (xg2_test_replay(pads)) {
        xg2_test_read_done(pads);
        return;
    }
    SyncGameThreadProjectionAspect();
    std::memset(pads, 0, 4 * 6);
    const int ports = xg2_controller_ports();

    for (int i = 0; i < 4; ++i) {
        if (i >= ports) {
            pads[i * 6 + 4] = 8; // CONT_NO_RESPONSE_ERROR: port not connected
            continue;
        }
        uint16_t button = 0;
        int sx = 0;
        int sy = 0;
        if (!xg2_test_mode()) {
            xg2_bridge_apply_external_pad(i, &button, &sx, &sy);
        }
        const int8_t stickX = static_cast<int8_t>(std::clamp(sx, -80, 80));
        const int8_t stickY = static_cast<int8_t>(std::clamp(sy, -80, 80));

        // OSContPad layout in N64 game RAM: { u16 button; s8 stick_x; s8 stick_y; u8 errno; u8 pad; }
        std::memcpy(pads + i * 6 + 0, &button, sizeof(uint16_t));
        pads[i * 6 + 2] = static_cast<uint8_t>(stickX);
        pads[i * 6 + 3] = static_cast<uint8_t>(stickY);
        pads[i * 6 + 4] = 0;
        pads[i * 6 + 5] = 0;
    }

    xg2_test_read_done(pads);
}

void xg2_input_read(uint8_t* pads) {
    xg2_read_pads(pads);
}

int xg2_rumble_on(void) {
    return 1;
}

int32_t xg2_ultra_osSendMesg_real(void* mq_in, void* msg_in, int32_t flag);
void func_800A85BC_orig(void* zb_in);
void func_800F3938_orig(void* a_in, void* arg1_in);
void func_800F3F74_orig(void* pad_in, int32_t idx, int32_t unused, int32_t prev, void* map_in, int32_t ai, int32_t n);

// Resolution-strided lens-flare occlusion consumer matching UpdateMultiResFlareDepthBuffer (`zy * nativeW + zx`),
// preventing 448x336 Hi-Res sample index collisions while delegating non-PC buffers to stock func_800A85BC_orig.
void func_800A85BC(void* zb_in) {
    const auto* zb = reinterpret_cast<const uint16_t*>(NormalizeAbiPtr64(zb_in));
    if (zb != xg2_flare_zbuf) {
        func_800A85BC_orig(zb_in);
        return;
    }

    int32_t flareCount = 0, viewCount = 0;
    if (!ReadN64Value<int32_t>(0x8018D748u, &flareCount) ||
        !ReadN64Value<int32_t>(0x8017C950u, &viewCount)) {
        return;
    }
    if (flareCount <= 0 || flareCount > 32 || viewCount <= 0 || viewCount > 4) {
        return;
    }

    int32_t nativeW = 320, nativeH = 240;
    float scaleX = 1.0f, scaleY = 1.0f;
    ReadN64Value<int32_t>(0x8017CA44u, &nativeW);
    ReadN64Value<int32_t>(0x80173C18u, &nativeH);
    ReadN64Value<float>(0x80178694u, &scaleX);
    ReadN64Value<float>(0x8017869Cu, &scaleY);
    nativeW = std::clamp<int32_t>(nativeW > 0 ? nativeW : 320, 1, 448);
    nativeH = std::clamp<int32_t>(nativeH > 0 ? nativeH : 240, 1, 336);
    if (!(scaleX > 0.0f && scaleX <= 2.0f)) scaleX = static_cast<float>(nativeW) / 320.0f;
    if (!(scaleY > 0.0f && scaleY <= 2.0f)) scaleY = static_cast<float>(nativeH) / 240.0f;

    const auto* flarePtrArray = reinterpret_cast<const uint32_t*>(xg2_n64_to_pc(0x8018D750u));
    const auto* views = reinterpret_cast<const HostFlareViewLayout*>(xg2_n64_to_pc(0x8017C968u));
    const auto* zDecode = reinterpret_cast<const HostZDecodeEntry*>(xg2_n64_to_pc(0x800B3490u));
    if (!flarePtrArray || !views || !zDecode) {
        return;
    }

    const int32_t stride = nativeW;
    for (int i = 0; i < flareCount; ++i) {
        const uint32_t fP32 = flarePtrArray[i];
        if (fP32 == 0) continue;
        auto* flare = reinterpret_cast<HostFlareLayout*>(xg2_p32_decode(fP32));
        if (!flare) continue;
        for (int j = 0; j < viewCount; ++j) {
            HostFlareEntryLayout& p = flare->e[j];
            p.vis = 0;
            if (!p.on) continue;
            const HostFlareViewLayout& v = views[j];
            const int32_t lx = static_cast<int32_t>(v.cx + p.x * v.sx);
            const int32_t ly = static_cast<int32_t>(v.cy - p.y * v.sy);
            if (lx < v.x || lx >= v.x + v.w || ly < v.y || ly >= v.y + v.h) continue;
            const int32_t zx = static_cast<int32_t>(lx * scaleX);
            const int32_t zy = static_cast<int32_t>(ly * scaleY);
            if (zx < 0 || zx >= nativeW || zy < 0 || zy >= nativeH) continue;
            const int32_t idx = zy * stride + zx;
            if (idx < 0 || static_cast<size_t>(idx) >= kFlareZbufCapacity) continue;

            float lim = 0.0f;
            if (flare->fD3 != 0) {
                lim = 261120.0f;
            } else {
                const float clampedZ = std::min(p.z, 1.0f);
                lim = (clampedZ <= 0.0f) ? 0.0f : clampedZ * 259521.578f;
            }
            const uint16_t zWord = zb[idx];
            const uint32_t expIdx = static_cast<uint32_t>(zWord) >> 13;
            const int32_t decoded = (((static_cast<int32_t>(zWord) & 0x1FFC) >> 2) << zDecode[expIdx].shift) + zDecode[expIdx].add;
            if (static_cast<float>(decoded) < lim) {
                p.vis = 1;
            }
        }
    }
}

// Wraps stock lap-progression routine (port/drafts/800F3938.c) to capture official completed-lap ticks directly
// where stock code computes `t = D_80091E74 - a->f2A4` (100% independent of HUD flash timer `f5A0`),
// and applies an explicit finish condition when a host-launched bounded Quick Race (`HOT LAP` or Ghost Challenge)
// completes its requested lap count while retaining Time Trial timing.
void func_800F3938(void* a_in, void* arg1_in) {
    auto* pl = reinterpret_cast<uint8_t*>(const_cast<void*>(NormalizeAbiPtr64(a_in)));
    const auto* pl0 = reinterpret_cast<const uint8_t*>(xg2_n64_to_pc(0x80170880u));
    const bool isBike0 = (xg2_test_mode() == 0 && pl != nullptr && pl == pl0);

    int32_t beforeLapStart = -1;
    int32_t beforeReverseDebt = 0;
    uint32_t beforeLapHi16 = 0;
    int32_t beforeFinished = 0;
    if (isBike0) {
        beforeLapStart = ReadAtOffset<int32_t>(pl, 0x2A4);
        beforeReverseDebt = ReadAtOffset<int32_t>(pl, 0x2A8);
        beforeLapHi16 = ReadAtOffset<uint32_t>(pl, 0x430) & 0xFFFF0000u;
        beforeFinished = ReadAtOffset<int32_t>(pl, 0x450);
    }

    func_800F3938_orig(a_in, arg1_in);

    if (!isBike0) {
        return;
    }

    const uint32_t afterTrkF80 = ReadAtOffset<uint32_t>(pl, 0x430);
    const uint32_t afterLapHi16 = afterTrkF80 & 0xFFFF0000u;
    const int32_t d = static_cast<int32_t>(beforeLapHi16 - afterLapHi16);
    if (d >= 0 || (beforeReverseDebt + 1) != 1 || beforeLapStart == -1) {
        return;
    }

    int32_t totalLaps = 1, menuMode = 0, raceClock = 0;
    ReadN64Value<int32_t>(0x80091E58u, &totalLaps);
    ReadN64Value<int32_t>(0x80184580u, &menuMode);
    ReadN64Value<int32_t>(0x80091E74u, &raceClock);
    const int32_t afterLap = static_cast<int32_t>(static_cast<int16_t>(afterTrkF80 >> 16));

    // Exact stock branch from 800F3938.c:109-117
    if (!(totalLaps + 1 < afterLap) || menuMode == 1) {
        const int32_t officialTicks = raceClock - beforeLapStart;
        if (officialTicks > 0 && beforeFinished == 0) {
            gStepOfficialCompletedLapTicks0 = officialTicks;

            if (gActiveBoundedQuickRaceTargetLaps > 0 && gActiveBoundedQuickRaceFinishedAtClock < 0) {
                gActiveBoundedQuickRaceCompletedLaps += 1;
                if (gActiveBoundedQuickRaceCompletedLaps >= gActiveBoundedQuickRaceTargetLaps) {
                    const int32_t one = 1;
                    const int32_t coastTicks = 180;
                    std::memcpy(pl + 0x450, &one, sizeof(int32_t));           // a->f450 = 1 (finished)
                    std::memcpy(pl + 0x454, &raceClock, sizeof(int32_t));     // a->f454 = D_80091E74
                    std::memcpy(pl + 0x458, &one, sizeof(int32_t));           // a->f458 = 1st
                    std::memcpy(pl + 0x45C, &officialTicks, sizeof(int32_t)); // a->f45C = finish lap ticks
                    std::memcpy(pl + 0x5A4, &coastTicks, sizeof(int32_t));    // a->f5A4 = 180 (skippable via A/Start)
                    if (auto* finishList = reinterpret_cast<int32_t*>(xg2_n64_to_pc(0x80173D10u))) {
                        finishList[0] = 0;
                        finishList[1] = raceClock - 660;
                    }
                    if (auto* finishCount = reinterpret_cast<int32_t*>(xg2_n64_to_pc(0x801786C8u))) {
                        *finishCount = 1;
                    }
                    const uint32_t fxP32 = ReadAtOffset<uint32_t>(pl, 0x568);
                    if (fxP32 != 0) {
                        if (auto* fx = reinterpret_cast<uint8_t*>(xg2_p32_decode(fxP32))) {
                            const int32_t finishFx = 4;
                            std::memcpy(fx + 0x1DC, &finishFx, sizeof(int32_t));
                        }
                    }
                    gActiveBoundedQuickRaceFinishedAtClock = raceClock;
                }
            }
        }
    }
}

// Wraps stock rider physics step (port/drafts/800F3F74.c) to capture the exact `Pad*` consumed by bike 0's physics
// AFTER in-place crash damping (`800F3F74.c:211-215`: halves x/y and replaces btn when f588 == 4), and commits
// `D_8017CDF0 = 1` after a bounded Quick Race finishes its post-finish coast.
void func_800F3F74(void* pad_in, int32_t idx, int32_t unused, int32_t prev, void* map_in, int32_t ai, int32_t n) {
    func_800F3F74_orig(pad_in, idx, unused, prev, map_in, ai, n);

    if (idx == 0 && xg2_test_mode() == 0) {
        const auto* padPc = reinterpret_cast<const uint8_t*>(NormalizeAbiPtr64(pad_in));
        if (padPc != nullptr) {
            uint16_t rawBtn = 0;
            std::memcpy(&rawBtn, padPc + 0, sizeof(uint16_t));
            gStepConsumedPad0Btn = static_cast<int32_t>(rawBtn);
            gStepConsumedPad0X = static_cast<int32_t>(static_cast<int8_t>(padPc[2]));
            gStepConsumedPad0Y = static_cast<int32_t>(static_cast<int8_t>(padPc[3]));
            gStepConsumedPad0Valid = true;
        }
    }

    if (idx == 0 &&
        xg2_test_mode() == 0 &&
        gActiveBoundedQuickRaceTargetLaps > 0 &&
        gActiveBoundedQuickRaceFinishedAtClock >= 0) {
        int32_t raceClock = 0;
        ReadN64Value<int32_t>(0x80091E74u, &raceClock);
        int32_t coastTimer = 180;
        if (const auto* pl0 = reinterpret_cast<const uint8_t*>(xg2_n64_to_pc(0x80170880u))) {
            coastTimer = ReadAtOffset<int32_t>(pl0, 0x5A4);
        }
        const int32_t waitTicks = (coastTimer <= 1) ? 30 : 180;
        if (raceClock > gActiveBoundedQuickRaceFinishedAtClock + waitTicks) {
            if (auto* pEndRace = reinterpret_cast<int32_t*>(xg2_n64_to_pc(0x8017CDF0u))) {
                if (*pEndRace == 0) {
                    *pEndRace = 1;
                }
            }
            gBoundedQuickRaceTargetLaps.store(0, std::memory_order_release);
        }
    }
}

int32_t func_8007CE48(void* mq_in, void* msg_in, int32_t flag) {
    if (xg2_test_mode() == 0) {
        const void* msgPc = xg2_p32_decode(DecodeP32AbiAddr32(reinterpret_cast<uintptr_t>(msg_in)));
        if (msgPc == xg2_n64_to_pc(0x8017C898u)) {
            // Exact end of physics step (800541C0.c:527) on the physics worker thread before waking scheduler
            CaptureExactPhysicsStepOnPhysicsThread();
        } else if (msgPc == static_cast<const void*>(D_801786C0)) {
            // Exact end of every 60 Hz frontend/game-state tick (800602A0.c:168) on func_800602A0's own thread
            // (runs across boot, Frontend Menu `f2 == 1`, loading, racing, and fade-out).
            SyncGameThreadProjectionAspect();
            ProcessGameThreadRaceExitAndQuickRace();
            CaptureNonRacePhaseOnFrontendThread();
            PublishCoherentHostTelemetryOnFrontendThread();
        } else if (msgPc == xg2_n64_to_pc(0x801747C8u)) {
            const void* mqPc = xg2_p32_decode(DecodeP32AbiAddr32(reinterpret_cast<uintptr_t>(mq_in)));
            if (mqPc == xg2_n64_to_pc(0x80174708u)) {
                // Exact completion of func_80052F5C() race initialization (800541C0.c:145) on the physics thread:
                // atomically consume any armed bounded Quick Race lap target so manual stock Time Trial runs stay unbounded.
                gPhysicsRaceInstanceId.fetch_add(1u, std::memory_order_acq_rel);
                gPhysicsLastRecordedClock = -1;
                gStepOfficialCompletedLapTicks0 = 0;
                gStepConsumedPad0Valid = false;
                gActiveBoundedQuickRaceTargetLaps = gBoundedQuickRaceTargetLaps.exchange(0, std::memory_order_acq_rel);
                gActiveBoundedQuickRaceCompletedLaps = 0;
                gActiveBoundedQuickRaceFinishedAtClock = -1;
            }
        }
    }
    return xg2_ultra_osSendMesg_real(mq_in, msg_in, flag);
}

void xg2_rumble_set(int player, float amount) {
    if (player >= 0 && player < 4) {
        gRumbleLevels[(size_t)player].store(std::clamp(amount, 0.0f, 1.0f), std::memory_order_relaxed);
    }
}

void xg2_rumble(int player, float amount) {
    xg2_rumble_set(player, amount);
}

// --- HUD, Cheats, Camera & Gameplay Option Hooks ---
int xg2_cheats_entered(void) {
    int mask = 0;
    std::memcpy(&mask, D_80092B8C, sizeof(int));
    return mask;
}

int xg2_refill_count(void) { return 0; }
void xg2_cheat_pool_reset(void) {}
void xg2_refill_load(void) {}
int xg2_refill_weapon(int) { return 60; }
int16_t* xg2_pickup_mix(int16_t* list, uint8_t*) { return list; }

int xg2_hud_hidden(void) {
    // 0x4000 is XG2's native N64 "No HUD" bitmask (see menu.cpp:3113).
    if (xg2_test_mode()) return 0;
    return xg2_bridge_suppress_hud() ? 0x4000 : 0;
}

int xg2_wrong_way_hidden(void) { return 0; }
int xg2_no_lod(void) { return xg2_test_mode() ? 0 : 1; }
int xg2_improved_camera(void) { return 0; }
float xg2_cam_tune(int) { return 1.0f; }
float xg2_cam_extra(int) { return 0.0f; }
int xg2_cam_zoom(int, int) { return 0; }
int xg2_look_bits(void) { return 0; }

// --- PC Music / PC SFX Optional Replacement Hooks (N64 Synth Active) ---
void xg2_pcm_play(void) {}
void xg2_pcm_stop(void) {}
void xg2_pcm_vol(short) {}
int xg2_pcm_muted(void) { return 0; }
void xg2_pcm_voice(const void*, int) {}
int xg2_pcm_voice_muted(const void*) { return 0; }
void xg2_pcm_mix(short*, int, int) {}
void xg2_pcsfx_bank(uint8_t*) {}
int xg2_pcsfx_has(uint32_t) { return 0; }

// --- Frame Interpolation Tag Hooks (No-op when rendering pure native Metal frames) ---
void xg2_mtx_tag_src(void*, void*, const void*) {}
void xg2_mtx_tag(void*, void*) {}
void xg2_mtx_id(void*, void*, int) {}
void xg2_vtx_tag(void*, int, void*) {}
void xg2_trail_tag(void*, int, void*) {}
void xg2_lookat_tag(void*, void*) {}
void xg2_interp_submit(void) {}

} // extern "C"

// ---------------------------------------------------------------------------
// XG2MetalViewportView & Weak CADisplayLink Proxy Implementation
// ---------------------------------------------------------------------------
@interface XG2MetalViewportView ()
- (void)sampleCurrentScreenEDRHeadroomWithDisplayLink:(nullable CADisplayLink *)link;
@end

@interface XG2DisplayLinkWeakTarget : NSObject
@property (nonatomic, weak) XG2MetalViewportView *view;
- (instancetype)initWithView:(XG2MetalViewportView *)view;
- (void)handleDisplayLink:(CADisplayLink *)link;
@end

@implementation XG2DisplayLinkWeakTarget

- (instancetype)initWithView:(XG2MetalViewportView *)view {
    self = [super init];
    if (self) {
        _view = view;
    }
    return self;
}

- (void)handleDisplayLink:(CADisplayLink *)link {
    XG2MetalViewportView *strongView = self.view;
    if (!strongView) {
        [link invalidate];
        return;
    }
    [strongView sampleCurrentScreenEDRHeadroomWithDisplayLink:link];
}

@end

@implementation XG2MetalViewportView {
    CADisplayLink *_edrDisplayLink;
    __weak UIScreen *_observedScreen;
    id<NSObject> _brightnessObserver;
}

+ (Class)layerClass {
    return [CAMetalLayer class];
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        [self commonInit];
    }
    return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    self = [super initWithCoder:coder];
    if (self) {
        [self commonInit];
    }
    return self;
}

- (void)dealloc {
    [_edrDisplayLink invalidate];
    _edrDisplayLink = nil;
    if (_brightnessObserver) {
        [[NSNotificationCenter defaultCenter] removeObserver:_brightnessObserver];
        _brightnessObserver = nil;
    }
}

- (void)commonInit {
    self.opaque = YES;
    self.backgroundColor = [UIColor blackColor];
    self.userInteractionEnabled = NO;
    CGFloat scale = [UITraitCollection currentTraitCollection].displayScale;
    if (scale < 1.0) scale = 3.0;
    self.contentScaleFactor = scale;

    CAMetalLayer *ml = self.metalLayer;
    ml.opaque = YES;
    ml.contentsScale = scale;
    ml.pixelFormat = MTLPixelFormatBGRA8Unorm;
    ml.framebufferOnly = YES;
}

- (CAMetalLayer *)metalLayer {
    return (CAMetalLayer *)self.layer;
}

- (void)setPrefersEDR:(BOOL)prefersEDR {
    _prefersEDR = prefersEDR;
    self.metalLayer.wantsExtendedDynamicRangeContent = prefersEDR;
    [self sampleCurrentScreenEDRHeadroomWithDisplayLink:_edrDisplayLink];
}

- (void)stopEDRHeadroomTracking {
    if (_edrDisplayLink) {
        [_edrDisplayLink invalidate];
        _edrDisplayLink = nil;
    }
    if (_brightnessObserver) {
        [[NSNotificationCenter defaultCenter] removeObserver:_brightnessObserver];
        _brightnessObserver = nil;
    }
    _observedScreen = nil;
    [IOSXG2EngineHost.sharedHost notifyLayer:self.metalLayer didUpdateEDRHeadroom:1.0f leaseDuration:0.0];
}

- (void)configureEDRHeadroomTrackingForCurrentWindow {
    UIScreen *screen = self.window.screen;
    if (!screen) {
        [self stopEDRHeadroomTracking];
        return;
    }
    if (_edrDisplayLink && _observedScreen == screen) {
        [self sampleCurrentScreenEDRHeadroomWithDisplayLink:_edrDisplayLink];
        return;
    }

    [_edrDisplayLink invalidate];
    _edrDisplayLink = nil;
    if (_brightnessObserver) {
        [[NSNotificationCenter defaultCenter] removeObserver:_brightnessObserver];
        _brightnessObserver = nil;
    }
    _observedScreen = screen;

    XG2DisplayLinkWeakTarget *proxy = [[XG2DisplayLinkWeakTarget alloc] initWithView:self];
    CADisplayLink *link = [screen displayLinkWithTarget:proxy selector:@selector(handleDisplayLink:)];
    if (!link) {
        link = [CADisplayLink displayLinkWithTarget:proxy selector:@selector(handleDisplayLink:)];
    }
    [link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    _edrDisplayLink = link;

    __weak XG2MetalViewportView *weakSelf = self;
    _brightnessObserver = [[NSNotificationCenter defaultCenter]
        addObserverForName:UIScreenBrightnessDidChangeNotification
                    object:screen
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(__unused NSNotification *note) {
        XG2MetalViewportView *strongSelf = weakSelf;
        if (strongSelf) {
            [strongSelf sampleCurrentScreenEDRHeadroomWithDisplayLink:strongSelf->_edrDisplayLink];
        }
    }];

    [self sampleCurrentScreenEDRHeadroomWithDisplayLink:link];
}

- (void)sampleCurrentScreenEDRHeadroomWithDisplayLink:(nullable CADisplayLink *)link {
    UIScreen *screen = self.window.screen;
    if (!screen || !_prefersEDR) {
        [IOSXG2EngineHost.sharedHost notifyLayer:self.metalLayer didUpdateEDRHeadroom:1.0f leaseDuration:0.0];
        return;
    }
    double vsyncInterval = 1.0 / 60.0;
    if (link && link.targetTimestamp > link.timestamp) {
        vsyncInterval = link.targetTimestamp - link.timestamp;
    } else if (screen.maximumFramesPerSecond > 0) {
        vsyncInterval = 1.0 / (double)screen.maximumFramesPerSecond;
    }
    // Grant a ~1.35-VSync lease (clamped to [11 ms, 22 ms]) so missing even a single VSync tick during a main-actor stall
    // immediately drops the render thread's presentBlit clamp back to SDR 1.0.
    const double leaseSec = std::clamp(vsyncInterval * 1.35, 0.011, 0.022);
    const float headroom = (float)screen.currentEDRHeadroom;
    [IOSXG2EngineHost.sharedHost notifyLayer:self.metalLayer didUpdateEDRHeadroom:headroom leaseDuration:leaseSec];
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (self.window.screen) {
        CGFloat scale = self.window.screen.nativeScale;
        if (scale >= 1.0) {
            self.contentScaleFactor = scale;
            self.metalLayer.contentsScale = scale;
        }
    }
    [self configureEDRHeadroomTrackingForCurrentWindow];
    [self updateDrawableSize];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [self configureEDRHeadroomTrackingForCurrentWindow];
    [self updateDrawableSize];
}

- (void)updateDrawableSize {
    const CGSize boundsSize = self.bounds.size;
    const CGFloat scale = self.contentScaleFactor > 0.0 ? self.contentScaleFactor : 2.0;
    const CGFloat w = std::max<CGFloat>(64.0, std::round(boundsSize.width * scale));
    const CGFloat h = std::max<CGFloat>(64.0, std::round(boundsSize.height * scale));
    CAMetalLayer *ml = self.metalLayer;
    const CGSize newSize = CGSizeMake(w, h);
    if (std::abs(ml.drawableSize.width - w) > 0.5 || std::abs(ml.drawableSize.height - h) > 0.5) {
        ml.drawableSize = newSize;
    }
    [IOSXG2EngineHost.sharedHost notifyLayer:ml didUpdateDrawableSize:ml.drawableSize];
}

@end

// ---------------------------------------------------------------------------
// IOSXG2EngineHost Implementation
// ---------------------------------------------------------------------------
@implementation IOSXG2EngineHost {
    std::unique_ptr<xg2ios::MetalFast3DRenderer> _renderer;
    std::mutex _startMutex;
    std::atomic<bool> _running;
    std::atomic<uint64_t> _frameCount;
    std::atomic<double> _fps;
    std::thread _renderThread;
}

+ (IOSXG2EngineHost *)sharedHost {
    static IOSXG2EngineHost *sInstance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sInstance = [[IOSXG2EngineHost alloc] initPrivate];
    });
    return sInstance;
}

- (instancetype)initPrivate {
    self = [super init];
    if (self) {
        _renderer = std::make_unique<xg2ios::MetalFast3DRenderer>();
        if (!_renderer->initialize()) {
            std::fprintf(stderr, "[xg2-ios] error: MetalFast3DRenderer initialization failed\n");
        }
        gActiveRenderer.store(_renderer.get(), std::memory_order_release);
        _running.store(false, std::memory_order_relaxed);
        _frameCount.store(0, std::memory_order_relaxed);
        _fps.store(0.0, std::memory_order_relaxed);

        XG2ViewportConfig defaultCfg = {};
        defaultCfg.suppress_n64_hud = false;
        defaultCfg.enable_rear_mirror = false;
        defaultCfg.enable_edr_neon = true;
        defaultCfg.edr_headroom_peak = 2.0f;
        xg2_bridge_set_viewport_config(&defaultCfg);

        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserverForName:AVAudioSessionMediaServicesWereResetNotification
                        object:nil
                         queue:nil
                    usingBlock:^(__unused NSNotification *note) {
            gAudioOutput.markInvalidatedForRecovery();
            gAudioOutput.recoverIfNeeded();
        }];
        [nc addObserverForName:AVAudioSessionInterruptionNotification
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification *note) {
            NSNumber *typeVal = note.userInfo[AVAudioSessionInterruptionTypeKey];
            if (typeVal && typeVal.unsignedIntegerValue == AVAudioSessionInterruptionTypeEnded) {
                gAudioOutput.markInvalidatedForRecovery();
                gAudioOutput.recoverIfNeeded();
            }
        }];
    }
    return self;
}

- (BOOL)isEngineRunning {
    return _running.load(std::memory_order_acquire);
}

- (BOOL)isRendererReady {
    return (_renderer && _renderer->isReady()) ? YES : NO;
}

- (uint64_t)renderedFrameCount {
    return _frameCount.load(std::memory_order_relaxed);
}

- (double)currentFPS {
    return _fps.load(std::memory_order_relaxed);
}

- (NSInteger)activeRaceHumanPlayerCount {
    return (NSInteger)gActiveRaceHumanPlayerCount.load(std::memory_order_relaxed);
}

- (BOOL)hasPendingQuickRace {
    std::lock_guard<std::mutex> lk(gHostQuickRaceMutex);
    return gHostQuickRaceReq.pending ? YES : NO;
}

- (nullable NSString *)validateROMFileAtPath:(NSString *)path {
    if (path.length == 0) {
        return @"No ROM path selected.";
    }
    const std::filesystem::path srcFs(path.UTF8String);
    const std::string reason = ValidateAndExtractCanonicalZ64(srcFs, nullptr);
    if (reason.empty()) {
        return nil;
    }
    return [NSString stringWithUTF8String:reason.c_str()] ?: @"ROM validation failed.";
}

- (nullable NSString *)normalizeValidatedROMAtPath:(NSString *)sourcePath
                                 toCanonicalZ64Path:(NSString *)destinationPath {
    if (sourcePath.length == 0 || destinationPath.length == 0) {
        return @"Missing ROM source or destination path.";
    }
    const std::string srcStr(sourcePath.UTF8String);
    const std::string dstStr(destinationPath.UTF8String);
    const std::filesystem::path srcFs(srcStr);

    std::vector<uint8_t> canonicalRom;
    const std::string reason = ValidateAndExtractCanonicalZ64(srcFs, &canonicalRom);
    if (!reason.empty()) {
        return [NSString stringWithUTF8String:reason.c_str()] ?: @"ROM validation failed.";
    }
    if (canonicalRom.size() != kCanonicalUsaRomByteCount ||
        !MatchesCanonicalUsaRomSha256(canonicalRom.data(), canonicalRom.size())) {
        return @"ROM SHA-256 checksum mismatch.";
    }

    const std::filesystem::path dstFs(dstStr);
    const std::filesystem::path tmpFs(dstStr + ".canonical.tmp");
    std::error_code ec;
    std::filesystem::create_directories(dstFs.parent_path(), ec);
    std::filesystem::remove(tmpFs, ec);

    {
        std::ofstream out(tmpFs, std::ios::binary | std::ios::trunc);
        out.write(reinterpret_cast<const char*>(canonicalRom.data()), static_cast<std::streamsize>(canonicalRom.size()));
        out.flush();
        if (!out) {
            std::filesystem::remove(tmpFs, ec);
            return @"Could not save canonical .z64 ROM in Documents.";
        }
    }

    // Re-verify written canonical file on disk (both full SHA-256 and engine verifier) before atomic rename
    const std::string postShaReason = ValidateAndExtractCanonicalZ64(tmpFs, nullptr);
    if (!postShaReason.empty()) {
        std::filesystem::remove(tmpFs, ec);
        return [NSString stringWithUTF8String:postShaReason.c_str()] ?: @"Canonical ROM SHA-256 verification failed.";
    }
    const std::string postCheck = Xg2CheckRom(tmpFs.string());
    if (!postCheck.empty()) {
        std::filesystem::remove(tmpFs, ec);
        return [NSString stringWithUTF8String:postCheck.c_str()] ?: @"Canonical ROM verification failed.";
    }

    // POSIX rename atomically replaces an existing destination file without leaving a deletion window on failure.
    std::filesystem::rename(tmpFs, dstFs, ec);
    if (ec) {
        std::filesystem::remove(tmpFs, ec);
        return @"Could not finalize canonical .z64 ROM in Documents.";
    }
    return nil;
}

- (BOOL)startEngineWithROMPath:(NSString *)romPath
                 dataDirectory:(NSString *)dataDir
                         error:(NSError * _Nullable * _Nullable)outError {
    std::lock_guard<std::mutex> lk(_startMutex);
    if (_running.load(std::memory_order_acquire)) {
        return YES;
    }

    if (!_renderer || !_renderer->isReady()) {
        if (outError) {
            *outError = [NSError errorWithDomain:@"com.machveil.engine"
                                            code:3
                                        userInfo:@{NSLocalizedDescriptionKey: @"Metal Fast3D renderer failed to initialize required GPU pipelines."}];
        }
        return NO;
    }

    if (romPath.length == 0 || dataDir.length == 0) {
        if (outError) {
            *outError = [NSError errorWithDomain:@"com.machveil.engine"
                                            code:1
                                        userInfo:@{NSLocalizedDescriptionKey: @"Missing ROM or data directory."}];
        }
        return NO;
    }

    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *logsDir = [dataDir stringByAppendingPathComponent:@"logs"];
    NSString *savesDir = [dataDir stringByAppendingPathComponent:@"saves"];
    [fm createDirectoryAtPath:logsDir withIntermediateDirectories:YES attributes:nil error:nil];
    [fm createDirectoryAtPath:savesDir withIntermediateDirectories:YES attributes:nil error:nil];

    // Read and SHA-256-verify the full 12,582,912-byte canonical big-endian .z64 ROM once in memory, then stage
    // those exact verified bytes inside an exclusive 0700 private temp directory (outside UIFileSharingEnabled
    // Documents/) so Xg2LoadRomData consumes the exact verified buffer with zero TOCTOU race on Documents/ or rom/xg2.z64.
    const std::filesystem::path verifiedRomFs(romPath.UTF8String);
    std::vector<uint8_t> verifiedRomBytes;
    const std::string bootShaReason = ValidateAndExtractCanonicalZ64(verifiedRomFs, &verifiedRomBytes);
    if (!bootShaReason.empty() ||
        verifiedRomBytes.size() != kCanonicalUsaRomByteCount ||
        !MatchesCanonicalUsaRomSha256(verifiedRomBytes.data(), verifiedRomBytes.size())) {
        NSString *msg = (!bootShaReason.empty() ? [NSString stringWithUTF8String:bootShaReason.c_str()] : nil)
            ?: @"ROM SHA-256 verification failed.";
        if (outError) {
            *outError = [NSError errorWithDomain:@"com.machveil.engine"
                                            code:4
                                        userInfo:@{NSLocalizedDescriptionKey: msg}];
        }
        return NO;
    }

    NSString *stageDirNs = [NSTemporaryDirectory()
        stringByAppendingPathComponent:[NSString stringWithFormat:@"xg2-verified-boot-%@", [NSUUID UUID].UUIDString]];
    NSString *stageRomNs = [stageDirNs stringByAppendingPathComponent:@"verified.z64"];
    const std::string stageDirStr(stageDirNs.UTF8String);
    const std::string stageRomStr(stageRomNs.UTF8String);
    const std::filesystem::path stageDirFs(stageDirStr);

    if (::mkdir(stageDirStr.c_str(), 0700) != 0) {
        if (outError) {
            *outError = [NSError errorWithDomain:@"com.machveil.engine"
                                            code:5
                                        userInfo:@{NSLocalizedDescriptionKey: @"Could not create private verified ROM staging directory."}];
        }
        return NO;
    }

    bool stagedOk = false;
    const int stageFd = ::open(stageRomStr.c_str(), O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
    if (stageFd >= 0) {
        size_t writtenTotal = 0;
        while (writtenTotal < verifiedRomBytes.size()) {
            const ssize_t n = ::write(stageFd,
                                      verifiedRomBytes.data() + writtenTotal,
                                      verifiedRomBytes.size() - writtenTotal);
            if (n < 0) {
                if (errno == EINTR) continue;
                break;
            }
            if (n == 0) break;
            writtenTotal += static_cast<size_t>(n);
        }
        const int closeRc = ::close(stageFd);
        stagedOk = (writtenTotal == verifiedRomBytes.size() && closeRc == 0);
    }

    // Zero out temporary vector memory immediately after writing the private 0600 staged copy
    verifiedRomBytes.clear();
    verifiedRomBytes.shrink_to_fit();

    if (!stagedOk || ::chdir(stageDirStr.c_str()) != 0) {
        std::error_code cleanEc;
        (void)::chdir(dataDir.UTF8String);
        std::filesystem::remove_all(stageDirFs, cleanEc);
        if (outError) {
            *outError = [NSError errorWithDomain:@"com.machveil.engine"
                                            code:5
                                        userInfo:@{NSLocalizedDescriptionKey: @"Could not stage verified ROM bytes for boot."}];
        }
        return NO;
    }

    // While cwd == stageDirStr: relative "rom/xg2.z64" does not exist, romPathHint == stageRomStr, and
    // directory_iterator(stageDirStr) contains only the exclusive 0600 verified.z64 file.
    const std::string loadErr = Xg2LoadRomData(stageDirStr, stageRomStr);
    const int dataChdirRc = ::chdir(dataDir.UTF8String);
    {
        std::error_code cleanEc;
        std::filesystem::remove_all(stageDirFs, cleanEc);
    }

    if (dataChdirRc != 0) {
        if (outError) {
            *outError = [NSError errorWithDomain:@"com.machveil.engine"
                                            code:5
                                        userInfo:@{NSLocalizedDescriptionKey: @"Could not switch working directory to data container."}];
        }
        return NO;
    }
    if (!loadErr.empty()) {
        NSString *msg = [NSString stringWithUTF8String:loadErr.c_str()] ?: @"ROM validation failed.";
        if (outError) {
            *outError = [NSError errorWithDomain:@"com.machveil.engine"
                                            code:2
                                        userInfo:@{NSLocalizedDescriptionKey: msg}];
        }
        return NO;
    }

    xg2_test_prestart();
    xg2_open_log(logsDir.UTF8String);
    xg2_install_crash_handler();
    xg2_log_system_info();

    Fast::gXg2WidePerspective = true;
    const float initialAspect = std::max(4.0f / 3.0f, _renderer->desiredGameProjectionAspect());
    Fast::gXg2ScreenAspect = initialAspect;
    _renderer->notifyAppliedGameProjectionAspect(initialAspect);

    gAudioOutput.start();
    _running.store(true, std::memory_order_release);

    // Boot scheduler & runtime game threads
    xg2_start_game();

    // High-QoS Metal F3DEX2 display-list render thread
    IOSXG2EngineHost *hostSelf = self;
    _renderThread = std::thread([hostSelf]() {
        @autoreleasepool {
            pthread_setname_np("com.machveil.metal-render");
        }
        using Clock = std::chrono::steady_clock;
        auto fpsWindowStart = Clock::now();
        uint64_t framesInWindow = 0;

        while (hostSelf->_running.load(std::memory_order_relaxed)) {
            @autoreleasepool {
                xg2_main_beats = xg2_main_beats + 1;
                void *dl = xg2_take_gfx(16);
                if (!dl) {
                    continue;
                }

                XG2ViewportConfig cfg = {};
                xg2_bridge_get_viewport_config(&cfg);

                const bool drawn = hostSelf->_renderer->renderDisplayList(dl, cfg);
                UpdateMultiResFlareDepthBuffer(drawn ? 1 : 0);
                xg2_gfx_done();

                hostSelf->_frameCount.fetch_add(1, std::memory_order_relaxed);
                framesInWindow++;

                const auto now = Clock::now();
                const double elapsed = std::chrono::duration<double>(now - fpsWindowStart).count();
                if (elapsed >= 0.5) {
                    hostSelf->_fps.store((double)framesInWindow / elapsed, std::memory_order_relaxed);
                    framesInWindow = 0;
                    fpsWindowStart = now;
                }
            }
        }
    });

    return YES;
}

- (void)attachPrimaryMetalLayer:(nullable CAMetalLayer *)layer drawableSize:(CGSize)drawableSize {
    if (_renderer) {
        const uint32_t w = (drawableSize.width >= 16.0) ? (uint32_t)std::lround(drawableSize.width) : 0;
        const uint32_t h = (drawableSize.height >= 16.0) ? (uint32_t)std::lround(drawableSize.height) : 0;
        _renderer->setPrimaryLayer(layer, w, h);
        if ([layer.delegate isKindOfClass:[XG2MetalViewportView class]]) {
            [(XG2MetalViewportView *)layer.delegate sampleCurrentScreenEDRHeadroomWithDisplayLink:nil];
        }
    }
}

- (void)attachSecondaryMetalLayer:(nullable CAMetalLayer *)layer drawableSize:(CGSize)drawableSize {
    if (_renderer) {
        const uint32_t w = (drawableSize.width >= 16.0) ? (uint32_t)std::lround(drawableSize.width) : 0;
        const uint32_t h = (drawableSize.height >= 16.0) ? (uint32_t)std::lround(drawableSize.height) : 0;
        _renderer->setSecondaryLayer(layer, w, h);
        if ([layer.delegate isKindOfClass:[XG2MetalViewportView class]]) {
            [(XG2MetalViewportView *)layer.delegate sampleCurrentScreenEDRHeadroomWithDisplayLink:nil];
        }
    }
}

- (void)detachMetalLayer:(nullable CAMetalLayer *)layer {
    if (_renderer && layer) {
        _renderer->detachLayer(layer);
    }
}

- (void)setSecondaryViewportActive:(BOOL)active {
    if (_renderer) {
        _renderer->setSecondaryLayerActive(active ? true : false);
    }
}

- (void)notifyLayer:(CAMetalLayer *)layer didUpdateDrawableSize:(CGSize)drawableSize {
    if (_renderer && layer && drawableSize.width >= 16.0 && drawableSize.height >= 16.0) {
        _renderer->updateLayerDrawableSize(
            layer,
            (uint32_t)std::lround(drawableSize.width),
            (uint32_t)std::lround(drawableSize.height)
        );
    }
}

- (void)notifyLayer:(CAMetalLayer *)layer didUpdateEDRHeadroom:(float)headroom leaseDuration:(NSTimeInterval)leaseSeconds {
    if (_renderer && layer) {
        _renderer->updateLayerEDRHeadroom(layer, headroom, (double)leaseSeconds);
    }
}

- (void)setTwoPlayerPortsEnabled:(BOOL)enabled {
    gTwoPlayerPortsEnabled.store(enabled ? true : false, std::memory_order_relaxed);
}

- (void)setSceneActive:(BOOL)active {
    const bool isActive = active ? true : false;
    std::lock_guard<std::mutex> lk(gHostQuickRaceMutex);
    gHostSceneActive = isActive;
    if (!isActive && gHostQuickRaceReq.pending && gHostQuickRaceReq.originEpoch != 0) {
        if (gHostQuickRaceReq.triggeredRaceExit) {
            gRevertCancelledQuickRaceExit = true;
        }
        gHostQuickRaceReq.pending = false;
        gHostQuickRaceReq.triggeredRaceExit = false;
    }
}

- (void)setAudioPaused:(BOOL)paused {
    gAudioOutput.setPaused(paused ? true : false);
}

- (void)recoverAudioIfNeeded {
    if (_running.load(std::memory_order_acquire)) {
        gAudioOutput.recoverIfNeeded();
    }
}

- (void)updateDisplayEDRHeadroom:(float)headroom {
    if (_renderer) {
        _renderer->setDisplayEDRHeadroom(headroom);
    }
}

- (void)requestExitActiveRaceToFrontend:(BOOL)onlyIfMultiplayer {
    const int wanted = onlyIfMultiplayer ? 2 : 1;
    int cur = gPendingRaceExitMode.load(std::memory_order_relaxed);
    // Mode 1 (exit any active race) supersedes mode 2 (exit multiplayer only) and mode 3 (exit solo only)
    while (cur != 1) {
        if (gPendingRaceExitMode.compare_exchange_weak(cur, wanted, std::memory_order_acq_rel)) {
            break;
        }
    }
}

- (void)requestExitSoloRaceToFrontendForTwoPlayer {
    int cur = gPendingRaceExitMode.load(std::memory_order_relaxed);
    while (cur != 1) {
        if (gPendingRaceExitMode.compare_exchange_weak(cur, 3, std::memory_order_acq_rel)) {
            break;
        }
    }
}

- (nullable CGImageRef)copyLatestRearMirrorCGImage {
    if (!_renderer) return nullptr;
    return _renderer->copyLatestRearMirrorImage(0);
}

- (nullable CGImageRef)copyLatestRearMirrorCGImageForPlayer:(NSInteger)playerIndex {
    if (!_renderer || playerIndex < 0 || playerIndex >= 2) return nullptr;
    return _renderer->copyLatestRearMirrorImage((int)playerIndex);
}

- (void)clearRearMirrorImage {
    if (_renderer) {
        _renderer->clearLatestRearMirrorImage(-1);
    }
}

- (void)setTabletopRearMirrorEnabled:(BOOL)p1Enabled player2:(BOOL)p2Enabled {
    if (_renderer) {
        _renderer->setExtraRearMirrorEnabled(0, p1Enabled ? true : false);
        _renderer->setExtraRearMirrorEnabled(1, p2Enabled ? true : false);
    }
}

- (void)applyViewportConfig:(XG2ViewportConfig)config {
    xg2_bridge_set_viewport_config(&config);
}

- (XG2ViewportConfig)currentViewportConfig {
    XG2ViewportConfig cfg = {};
    xg2_bridge_get_viewport_config(&cfg);
    return cfg;
}

- (void)setExternalPad:(XG2ExternalPad)pad forPlayer:(NSInteger)playerIndex {
    if (playerIndex < 0 || playerIndex >= 4) return;
    // Never forward `select_slot >= 0` to `apple_bridge.cpp` (which injects stock C-Up Reverse View);
    // weapon bay arming/firing is mapped deterministically to the real N64 pickup state.
    pad.select_slot = -1;
    xg2_bridge_set_external_pad((int)playerIndex, &pad);
}

- (XG2TelemetrySnapshot)readTelemetryForPlayer:(NSInteger)playerIndex {
    XG2TelemetrySnapshot snap = {};
    if (playerIndex >= 0 && playerIndex < 4) {
        const size_t idx = static_cast<size_t>(playerIndex);
        std::lock_guard<std::mutex> lk(gHostPublishedTelemetryMutex);
        if (!gHostHasPublishedTelemetry) {
            snap.phase = XG2_PHASE_BOOT_OR_ATTRACT;
            snap.total_laps = 3;
            snap.current_lap = 1;
            snap.race_position = 1;
            snap.shield_norm = 1.0f;
            snap.weapon_energy_norm = 1.0f;
            snap.nitros_remaining = 3;
            gLastRawHeldPickupID[idx].store(60, std::memory_order_release);
            return snap;
        }
        snap = gHostPublishedTelemetry[idx];
        snap.pulse_flags = gHostPublishedLatchedPulses[idx];
        gHostPublishedLatchedPulses[idx] = 0;
        gLastRawHeldPickupID[idx].store(gHostPublishedRawPickupID[idx], std::memory_order_release);
    }
    return snap;
}

- (uint8_t)lastRawHeldPickupIDForPlayer:(NSInteger)playerIndex {
    if (playerIndex < 0 || playerIndex >= 4) return 60;
    return gLastRawHeldPickupID[static_cast<size_t>(playerIndex)].load(std::memory_order_acquire);
}

- (XG2BikeWorldPose)readPlayerPose:(NSInteger)playerIndex {
    XG2BikeWorldPose pose = {};
    if (playerIndex >= 0 && playerIndex < 4) {
        std::lock_guard<std::mutex> lk(gHostPublishedTelemetryMutex);
        if (gHostHasPublishedTelemetry) {
            pose = gHostPublishedPoses[static_cast<size_t>(playerIndex)];
        }
    }
    return pose;
}

- (NSUInteger)drainRecordedGameTicks:(XG2RecordedGameTick *)outBuffer maxCount:(NSUInteger)maxCount {
    if (!outBuffer || maxCount == 0) return 0;
    std::lock_guard<std::mutex> lk(gRecordedTickMutex);
    NSUInteger copied = 0;
    while (copied < maxCount && !gRecordedTickQueue.empty()) {
        outBuffer[copied++] = gRecordedTickQueue.front();
        gRecordedTickQueue.pop_front();
    }
    return copied;
}

- (void)setGhostPose:(XG2BikeWorldPose)pose {
    xg2_bridge_set_ghost_pose(&pose);
}

- (void)clearGhostPose {
    XG2BikeWorldPose empty = {};
    empty.active = false;
    xg2_bridge_set_ghost_pose(&empty);
}

- (BOOL)requestQuickRaceWithTrack:(uint8_t)trackID bike:(uint8_t)bikeID laps:(uint8_t)laps {
    return [self requestQuickRaceWithTrack:trackID bike:bikeID laps:laps originEpoch:0];
}

- (BOOL)requestQuickRaceWithTrack:(uint8_t)trackID
                             bike:(uint8_t)bikeID
                             laps:(uint8_t)laps
                      originEpoch:(uint64_t)originEpoch {
    if (xg2_test_mode() != 0) return NO;
    if (trackID >= 19 || bikeID >= 16 || laps == 0 || laps > kMaxSupportedStockLaps) return NO;
    std::lock_guard<std::mutex> lk(gHostQuickRaceMutex);
    if (originEpoch != 0 && !gHostSceneActive) return NO;
    gRevertCancelledQuickRaceExit = false;
    gHostQuickRaceReq.pending = true;
    gHostQuickRaceReq.triggeredRaceExit = false;
    gHostQuickRaceReq.trackId = trackID;
    gHostQuickRaceReq.bikeId = bikeID;
    gHostQuickRaceReq.laps = laps;
    gHostQuickRaceReq.originEpoch = originEpoch;
    return YES;
}

- (BOOL)cancelPendingQuickRaceForOriginEpoch:(uint64_t)originEpoch {
    std::lock_guard<std::mutex> lk(gHostQuickRaceMutex);
    if (gHostQuickRaceReq.pending &&
        (originEpoch == 0 || gHostQuickRaceReq.originEpoch == originEpoch)) {
        if (gHostQuickRaceReq.triggeredRaceExit) {
            gRevertCancelledQuickRaceExit = true;
        }
        gHostQuickRaceReq.pending = false;
        gHostQuickRaceReq.triggeredRaceExit = false;
        return YES;
    }
    return NO;
}

- (BOOL)didCommitQuickRaceForOriginEpoch:(uint64_t)originEpoch {
    if (originEpoch == 0) return NO;
    std::lock_guard<std::mutex> lk(gHostQuickRaceMutex);
    return (gLastCommittedQuickRaceOriginEpoch == originEpoch) ? YES : NO;
}

@end
