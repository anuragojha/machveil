/* engine/soft_fast3d/src/xg2_pure_runtime_glue.cpp
 * Standalone glue replacing SDL3 / ImGui / libultraship symbols for headless macOS verification
 * and native watchOS standalone execution.
 */
#include "xg2_pure_runtime.h"

#include <algorithm>
#include <atomic>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <vector>

extern "C" {

/* Game global referenced by xg2_cheats_entered */
extern unsigned char D_80092B8C[];

/* Hooks into port/src/testmode.cpp, pcmusic.cpp, interp.cpp, and apple_bridge.cpp */
int  xg2_test_ports(int real);
int  xg2_test_rumble(int real);
int  xg2_test_replay(uint8_t* pads);
void xg2_test_read_done(const uint8_t* pads);
void xg2_test_scrub(void);
void xg2_pcm_mix(int16_t* stereo, int frames, int rate);

__attribute__((weak)) int xg2_bridge_external_ports(void) { return 0; }
__attribute__((weak)) int xg2_bridge_apply_external_pad(int, uint16_t*, int*, int*) { return 0; }
__attribute__((weak)) int xg2_bridge_suppress_hud(void) { return 0; }

/* Globals expected by port/src/ultra.cpp */
volatile unsigned xg2_main_beats = 0;
void* xg2_main_thread = nullptr;
int xg2_frame_retraces = 2;
int xg2_hud_edges_on = 0;

void xg2_unimplemented(const char* name, unsigned int addr) {
    std::fprintf(stderr, "[xg2] unimplemented N64 library call: %s (0x%08X)\n", name ? name : "?", addr);
}

int CVarGetInteger(const char* name, int defaultValue) {
    (void)name;
    return defaultValue;
}

} // extern "C"

/* C++ linkage hook called by port/src/pcmusic.cpp */
bool Xg2PcMusicFullRate() {
    return false;
}

namespace {

/* Wait-free single-producer / single-consumer (SPSC) stereo 22050 Hz ring buffer.
 * Producer (xg2_audio_play) writes ONLY gAudioWriteIdx; real-time consumer
 * (xg2_pure_pop_audio_frames / AVAudioSourceNode) writes ONLY gAudioReadIdx.
 */
constexpr uint32_t kAudioRingCapacityFrames = 16384u; /* power of two (~743 ms at 22050 Hz) */
constexpr uint32_t kAudioRingMask = kAudioRingCapacityFrames - 1u;

alignas(64) uint32_t gAudioRing[kAudioRingCapacityFrames] = {};
alignas(64) std::atomic<uint32_t> gAudioReadIdx{ 0 };
alignas(64) std::atomic<uint32_t> gAudioWriteIdx{ 0 };
std::atomic<bool> gAudioPaused{ false };

std::atomic<XG2AudioSinkCallback> gAudioCallback{ nullptr };
std::atomic<void*> gAudioUserData{ nullptr };

} // namespace

extern "C" {

void xg2_pure_set_audio_sink(XG2AudioSinkCallback cb, void* userData) {
    gAudioUserData.store(userData, std::memory_order_release);
    gAudioCallback.store(cb, std::memory_order_release);
}

void xg2_pure_set_audio_paused(int paused) {
    gAudioPaused.store(paused != 0, std::memory_order_release);
}

int xg2_pure_buffered_audio_frames(void) {
    const uint32_t r = gAudioReadIdx.load(std::memory_order_acquire);
    const uint32_t w = gAudioWriteIdx.load(std::memory_order_acquire);
    const uint32_t used = w - r;
    return (int)std::min<uint32_t>(used, kAudioRingCapacityFrames);
}

int xg2_pure_pop_audio_frames(int16_t* outStereoInterleaved, int maxFrames) {
    if (!outStereoInterleaved || maxFrames <= 0) return 0;
    const uint32_t r = gAudioReadIdx.load(std::memory_order_relaxed);
    const uint32_t w = gAudioWriteIdx.load(std::memory_order_acquire);
    const uint32_t used = std::min<uint32_t>(w - r, kAudioRingCapacityFrames);
    const uint32_t toRead = std::min<uint32_t>((uint32_t)maxFrames, used);
    for (uint32_t i = 0; i < toRead; i++) {
        const uint32_t packed = gAudioRing[(r + i) & kAudioRingMask];
        outStereoInterleaved[i * 2u + 0u] = (int16_t)(uint16_t)(packed & 0xFFFFu);
        outStereoInterleaved[i * 2u + 1u] = (int16_t)(uint16_t)(packed >> 16);
    }
    gAudioReadIdx.store(r + toRead, std::memory_order_release);
    return (int)toRead;
}

int xg2_audio_buffered(void) {
    return xg2_pure_buffered_audio_frames();
}

void xg2_audio_play(const void* buf, unsigned int len) {
    if (!buf || len < 4u) return;
    if (gAudioPaused.load(std::memory_order_acquire)) return;
    const uint32_t frames = len / 4u;
    static thread_local std::vector<int16_t> tlMixed;
    if (tlMixed.size() < (size_t)frames * 2u) {
        tlMixed.resize((size_t)frames * 2u);
    }
    std::memcpy(tlMixed.data(), buf, (size_t)frames * 4u);
    xg2_pcm_mix(tlMixed.data(), (int)frames, 22050);

    const uint32_t w = gAudioWriteIdx.load(std::memory_order_relaxed);
    const uint32_t r = gAudioReadIdx.load(std::memory_order_acquire);
    const uint32_t used = std::min<uint32_t>(w - r, kAudioRingCapacityFrames);
    const uint32_t freeSlots = kAudioRingCapacityFrames - used;
    const uint32_t toWrite = std::min<uint32_t>(frames, freeSlots);
    for (uint32_t i = 0; i < toWrite; i++) {
        const uint16_t l = (uint16_t)tlMixed[(size_t)i * 2u + 0u];
        const uint16_t rt = (uint16_t)tlMixed[(size_t)i * 2u + 1u];
        gAudioRing[(w + i) & kAudioRingMask] = (uint32_t)l | ((uint32_t)rt << 16);
    }
    gAudioWriteIdx.store(w + toWrite, std::memory_order_release);

    XG2AudioSinkCallback cb = gAudioCallback.load(std::memory_order_acquire);
    if (cb) {
        cb(tlMixed.data(), (size_t)frames, gAudioUserData.load(std::memory_order_acquire));
    }
}

/* Input hooks replacing port/src/input.cpp (supports deterministic XG2_REPLAY & live Apple bridge pads) */
void xg2_input_init(void) {}

int xg2_rumble_on(void) {
    xg2_test_scrub();
    return xg2_test_rumble(0);
}

void xg2_rumble(int player, float amount) {
    (void)player;
    (void)amount;
}

int xg2_input_ports(void) {
    const int extPorts = xg2_test_mode() ? 0 : xg2_bridge_external_ports();
    const int active = std::max(1, extPorts);
    return xg2_test_ports(active);
}

void xg2_input_read(uint8_t* pads) {
    if (xg2_test_replay(pads)) {
        xg2_test_read_done(pads);
        return;
    }
    std::memset(pads, 0, 6 * 4);
    const int ports = xg2_input_ports();
    for (int i = 0; i < 4; i++) {
        if (i >= ports) {
            pads[i * 6 + 4] = 8; /* CONT_NO_RESPONSE_ERROR */
            continue;
        }
        int stickX = 0;
        int stickY = 0;
        uint16_t button = 0;
        if (!xg2_test_mode()) {
            xg2_bridge_apply_external_pad(i, &button, &stickX, &stickY);
        }
        std::memcpy(pads + i * 6, &button, 2);
        pads[i * 6 + 2] = (uint8_t)(int8_t)stickX;
        pads[i * 6 + 3] = (uint8_t)(int8_t)stickY;
    }
    xg2_test_read_done(pads);
}

/* N64-faithful menu/camera/cheat defaults replacing port/src/menu.cpp */
int xg2_cheats_entered(void) {
    int v = 0;
    std::memcpy(&v, D_80092B8C, 4);
    return v;
}
int xg2_refill_count(void) { return 0; }
void xg2_cheat_pool_reset(void) {}
void xg2_refill_load(void) {}
int xg2_refill_weapon(int i) { (void)i; return 60; }
int16_t* xg2_pickup_mix(int16_t* list, uint8_t* start) { (void)start; return list; }
int xg2_hud_hidden(void) { return (xg2_bridge_suppress_hud() && !xg2_test_mode()) ? 0x4000 : 0; }
int xg2_wrong_way_hidden(void) { return 0; }
int xg2_no_lod(void) { return 0; }
int xg2_improved_camera(void) { return 0; }
float xg2_cam_tune(int which) { (void)which; return 1.0f; }
float xg2_cam_extra(int player) { (void)player; return 0.0f; }
int xg2_cam_zoom(int player, int dir) { (void)player; (void)dir; return 0; }
int xg2_look_bits(void) { return 0; }

} // extern "C"
