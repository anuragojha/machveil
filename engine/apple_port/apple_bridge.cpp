// port/src/apple_bridge.cpp: Clean C ABI boundary between XG2Core (xg2-decomp C/C++ runtime) and Apple platform
// layers (macOS App, iOS / iPhone Duo Cockpit, watchOS Paired & Standalone modes, and XG2AppleKit).
// Zero dependencies on SDL3, ImGui, UIKit, AppKit, or libultraship headers.
#if __has_include("xg2_apple_bridge.h")
#include "xg2_apple_bridge.h"
#else
#error "Missing xg2_apple_bridge.h in include path (run ./scripts/bootstrap_engine.sh)"
#endif

#include "p32.h"
#include "romdata.h"

#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <thread>

#ifdef __APPLE__
#include <arpa/inet.h>
#include <cerrno>
#include <dns_sd.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <sys/socket.h>
#include <unistd.h>
#endif

extern "C" int xg2_test_mode(void);

namespace {

// Standard 64-bit profile button layout (11 race actions at profile + 0x28):
//   0: Accelerate (Z)        1: Quick Turn (R)         2: Camera Closer (D-Up)   3: Camera Farther (D-Down)
//   4: Brake (B)             5: Super Nitro (C-Down)   6: Primary Laser (A)      7: Use Pick-Up (C-Right)
//   8: Drop Pick-Up (C-Left) 9: Rear-View Window (L)  10: Reverse View (C-Up)
enum ActionSlot : int {
    kActAccelerate = 0,
    kActQuickTurn = 1,
    kActCamCloser = 2,
    kActCamFarther = 3,
    kActBrake = 4,
    kActNitro = 5,
    kActFirePrimaryLaser = 6,
    kActUsePickUp = 7,
    kActDropPickUp = 8,
    kActRearWindow = 9,
    kActReverseView = 10,
    kActionSlotCount = 11
};

constexpr uint16_t kLayoutAllowedButtons = 0x8000u | 0x4000u | 0x2000u | 0x0020u | 0x0010u | 0x0F00u | 0x000Fu;
constexpr std::array<uint16_t, kActionSlotCount> kStandardLayout = {
    (uint16_t)XG2_BTN_Z,       // 0: Accelerate
    (uint16_t)XG2_BTN_R,       // 1: Quick Turn
    (uint16_t)XG2_BTN_DUP,     // 2: Camera Closer
    (uint16_t)XG2_BTN_DDOWN,   // 3: Camera Farther
    (uint16_t)XG2_BTN_B,       // 4: Brake
    (uint16_t)XG2_BTN_CDOWN,   // 5: Nitro
    (uint16_t)XG2_BTN_A,       // 6: Primary Laser
    (uint16_t)XG2_BTN_CRIGHT,  // 7: Use Pick-Up
    (uint16_t)XG2_BTN_CLEFT,   // 8: Drop Pick-Up
    (uint16_t)XG2_BTN_L,       // 9: Rear-View Window
    (uint16_t)XG2_BTN_CUP      // 10: Reverse View
};

constexpr int32_t kMaxSupportedQuickRaceLaps = 7;

std::mutex gBridgeMutex;
XG2ExternalPad gExtPads[4] = {
    { 0, 0, 0, -1, 0, 0 },
    { 0, 0, 0, -1, 0, 0 },
    { 0, 0, 0, -1, 0, 0 },
    { 0, 0, 0, -1, 0, 0 },
};
std::array<std::array<uint16_t, kActionSlotCount>, 4> gPlayerLayouts = {
    kStandardLayout, kStandardLayout, kStandardLayout, kStandardLayout
};

XG2ViewportConfig gViewportCfg = {
    false,  // suppress_n64_hud
    false,  // enable_rear_mirror
    false,  // enable_edr_neon
    1.0f    // edr_headroom_peak
};
std::atomic<bool> gSuppressHudAtomic{ false };
std::atomic<bool> gBridgeEdrOverrideSet{ false };
std::atomic<bool> gBridgeEdrEnabled{ false };
std::atomic<float> gBridgeEdrHeadroom{ 1.0f };

struct QuickRaceReq {
    uint8_t track_id = 0;
    uint8_t bike_id = 0;
    uint8_t laps = 1;
};
QuickRaceReq gQuickRaceReq;
bool gQuickRacePending = false;  // Guarded exclusively by gBridgeMutex for atomic publish & consume
std::atomic<bool> gInActiveNonDemoRace{ false };

struct PulseTracker {
    bool initialized = false;
    bool prev_in_race = false;
    bool prev_supersonic = false;
    float prev_shield = 1.0f;
    float prev_energy = 1.0f;
    uint8_t prev_nitros = 0;
    int32_t prev_weapon = 60;
    int32_t prev_fire_tick = 0;
};
PulseTracker gPulseTrackers[4];
XG2TelemetrySnapshot gPublishedSnapshots[4] = {};
XG2BikeWorldPose gPublishedPlayerPoses[4] = {};
XG2BikeWorldPose gGhostPose = {};
uint32_t gLatchedPulses[4] = { 0, 0, 0, 0 };
uint32_t gWristLinkPulses = 0;
bool gHasPublishedSnapshots = false;
uint32_t gTelemetryTickSeq = 0;

uint16_t PlayerActionButtonLocked(int player_index, ActionSlot slot) {
    if (player_index < 0 || player_index >= 4) player_index = 0;
    return gPlayerLayouts[(size_t)player_index][(size_t)slot];
}

uint16_t PlayerActionButton(int player_index, ActionSlot slot) {
    std::lock_guard<std::mutex> lk(gBridgeMutex);
    return PlayerActionButtonLocked(player_index, slot);
}

// Maps runtime pickup IDs (0..30 at bike + 0x324) onto the 8 cockpit weapon bays and XG2WeaponType categories (1..9).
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
            outBay = (uint8_t)(heldType % 8u);
            outDisplayWeaponType = 1;
            return;
    }
}

#ifdef __APPLE__
std::mutex gWristLifecycleMutex;  // Serializes start/stop lifecycle transitions and gWristThread join
std::mutex gWristMutex;           // Guards gWristSock, gWristPeerAddr, gWristPeerLen, and gWristTxSeq
std::atomic<bool> gWristRunning{ false };
std::atomic<uint16_t> gWristBoundPort{ 0 };
int gWristSock = -1;
int gWristWakePipe[2] = { -1, -1 };
DNSServiceRef gWristBonjourRef = nullptr;
std::thread gWristThread;
sockaddr_storage gWristPeerAddr = {};
socklen_t gWristPeerLen = 0;
uint32_t gWristTxSeq = 0;

bool SetFdCloexecNonblock(int fd) {
    if (fd < 0) return false;
    const int df = ::fcntl(fd, F_GETFD, 0);
    if (df < 0 || ::fcntl(fd, F_SETFD, df | FD_CLOEXEC) != 0) return false;
    const int sf = ::fcntl(fd, F_GETFL, 0);
    if (sf < 0 || ::fcntl(fd, F_SETFL, sf | O_NONBLOCK) != 0) return false;
    return true;
}

bool SameSockAddr(const sockaddr_storage& a, socklen_t aLen, const sockaddr_storage& b, socklen_t bLen) {
    if (aLen == 0 || bLen == 0 || a.ss_family != b.ss_family) return false;
    if (a.ss_family == AF_INET) {
        if (aLen < (socklen_t)sizeof(sockaddr_in) || bLen < (socklen_t)sizeof(sockaddr_in)) return false;
        const auto* ia = (const sockaddr_in*)&a;
        const auto* ib = (const sockaddr_in*)&b;
        return ia->sin_port == ib->sin_port && ia->sin_addr.s_addr == ib->sin_addr.s_addr;
    }
    if (a.ss_family == AF_INET6) {
        if (aLen < (socklen_t)sizeof(sockaddr_in6) || bLen < (socklen_t)sizeof(sockaddr_in6)) return false;
        const auto* ia = (const sockaddr_in6*)&a;
        const auto* ib = (const sockaddr_in6*)&b;
        return ia->sin6_port == ib->sin6_port && ia->sin6_scope_id == ib->sin6_scope_id &&
               std::memcmp(&ia->sin6_addr, &ib->sin6_addr, sizeof(in6_addr)) == 0;
    }
    return false;
}

uint16_t WristCrc16(const uint8_t* bytes, size_t count) {
    uint16_t crc = 0xFFFFu;
    for (size_t i = 0; i < count; i++) {
        crc ^= (uint16_t)bytes[i] << 8;
        for (int b = 0; b < 8; b++) {
            crc = (crc & 0x8000u) ? (uint16_t)((crc << 1) ^ 0x1021u) : (uint16_t)(crc << 1);
        }
    }
    return crc;
}

uint16_t ReadLE16(const uint8_t* p) { return (uint16_t)p[0] | ((uint16_t)p[1] << 8); }
uint32_t ReadLE32(const uint8_t* p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}
void WriteLE16(uint8_t* p, uint16_t v) { p[0] = (uint8_t)v; p[1] = (uint8_t)(v >> 8); }
void WriteLE32(uint8_t* p, uint32_t v) {
    p[0] = (uint8_t)v; p[1] = (uint8_t)(v >> 8); p[2] = (uint8_t)(v >> 16); p[3] = (uint8_t)(v >> 24);
}

void SendWristTelemetryIfPaired(const XG2TelemetrySnapshot& snap, uint32_t pulses) {
    if (!gWristRunning.load(std::memory_order_acquire)) return;

    uint8_t pkt[32] = {};
    WriteLE16(pkt + 0, 0x5753u);
    pkt[2] = 1;  // protocolVersion = 1
    pkt[3] = 2;  // PacketKind.telemetry = 2
    uint32_t spBits = 0, shBits = 0, enBits = 0;
    std::memcpy(&spBits, &snap.speed_mph, 4);
    std::memcpy(&shBits, &snap.shield_norm, 4);
    std::memcpy(&enBits, &snap.weapon_energy_norm, 4);
    WriteLE32(pkt + 8, spBits);
    WriteLE32(pkt + 12, shBits);
    WriteLE32(pkt + 16, enBits);
    WriteLE32(pkt + 20, pulses);
    pkt[24] = snap.current_lap;
    pkt[25] = snap.total_laps;
    pkt[26] = snap.race_position;
    pkt[27] = snap.is_supersonic ? 1 : 0;
    WriteLE16(pkt + 28, 0);

    // Perform non-blocking sendto while holding gWristMutex so gWristSock cannot be closed or recycled mid-send.
    std::lock_guard<std::mutex> lk(gWristMutex);
    if (gWristSock < 0 || gWristPeerLen == 0) return;
    const uint32_t seq = ++gWristTxSeq;
    WriteLE32(pkt + 4, seq);
    WriteLE16(pkt + 30, WristCrc16(pkt, 30));
    (void)::sendto(gWristSock, pkt, sizeof(pkt), 0, (const sockaddr*)&gWristPeerAddr, gWristPeerLen);
}
#endif

struct RadarBounds {
    int32_t track_id = -1;
    float min_x = -1000.0f;
    float max_x = 1000.0f;
    float min_z = -1000.0f;
    float max_z = 1000.0f;
    bool seeded = false;
};
RadarBounds gRadarBounds;

template <typename T>
bool ReadN64(uint32_t n64Addr, T* out) {
    const void* p = xg2_n64_to_pc(n64Addr);
    if (!p) return false;
    std::memcpy(out, p, sizeof(T));
    return true;
}

template <typename T>
T ReadAt(const uint8_t* base, size_t off) {
    T v{};
    std::memcpy(&v, base + off, sizeof(T));
    return v;
}

template <typename T>
void WriteAt(uint8_t* base, size_t off, T v) {
    std::memcpy(base + off, &v, sizeof(T));
}

int ClampStick(int v) {
    return v < -80 ? -80 : (v > 80 ? 80 : v);
}

float Clamp01(float v) {
    if (!(v >= 0.0f)) return 0.0f;  // handles NaN safely
    return v > 1.0f ? 1.0f : v;
}

// Note: port/drafts/800C5C9C.c:363 sets D_80091E54 = 1 every frame on the Frontend Menu (state == 4 in 800602A0.c),
// where frontend tasks are active in D_80182348 (D_80092CB8 > 0). A loaded race only runs when D_80092CB8 == 0.
bool IsTrulyInLoadedRace(int32_t rawInRaceFlag, uint32_t frontendTaskCount) {
    return (rawInRaceFlag != 0) && (frontendTaskCount == 0u);
}

std::array<uint16_t, kActionSlotCount> SamplePlayerLayoutOnGameThread(int player, const uint8_t* gs) {
    if (player < 0 || player >= 4 || !gs) return kStandardLayout;
    uint32_t prof = 0;
    if (const auto* selBase = (const uint8_t*)xg2_n64_to_pc(0x800E4448u)) {
        std::memcpy(&prof, selBase + (size_t)player * 120u, sizeof(uint32_t));
    }
    if (!prof) {
        std::memcpy(&prof, gs + 0x16F8u + (size_t)player * 4u, sizeof(uint32_t));
    }
    if (prof < 0x10000u) return kStandardLayout;
    const uintptr_t profAddr = (uintptr_t)xg2_p32_decode(prof);
    const uintptr_t first = (uintptr_t)(gs + 0x0B88u);
    if (profAddr < first || profAddr >= first + 8u * 0x5Cu || ((profAddr - first) % 0x5Cu) != 0u) {
        return kStandardLayout;
    }

    std::array<uint16_t, kActionSlotCount> out{};
    uint16_t seen = 0;
    for (size_t i = 0; i < kActionSlotCount; i++) {
        int32_t v = 0;
        std::memcpy(&v, (const uint8_t*)profAddr + 0x28u + i * 4u, sizeof(int32_t));
        if (v <= 0 || (v & (v - 1)) != 0 || ((uint32_t)v & ~kLayoutAllowedButtons) != 0u || (seen & (uint16_t)v) != 0u) {
            return kStandardLayout;
        }
        seen |= (uint16_t)v;
        out[i] = (uint16_t)v;
    }
    return out;
}

void InitDefaultSnapshot(int player_index, uint32_t seq, XG2TelemetrySnapshot* out_snapshot) {
    std::memset(out_snapshot, 0, sizeof(*out_snapshot));
    out_snapshot->frame_seq = seq;
    out_snapshot->phase = XG2_PHASE_BOOT_OR_ATTRACT;
    out_snapshot->race_position = 1;
    out_snapshot->current_lap = 1;
    out_snapshot->total_laps = 1;
    out_snapshot->active_weapon_slot = 0;
    (void)player_index;
}

// Runs exclusively on func_800602A0's game thread inside xg2_bridge_on_game_tick() when !xg2_test_mode(),
// so N64 RAM is never read concurrently by UI/network threads.
void CaptureTelemetryOnGameThread() {
    const uint32_t seq = ++gTelemetryTickSeq;

    XG2TelemetrySnapshot snaps[4];
    XG2BikeWorldPose poses[4] = {};
    for (int p = 0; p < 4; p++) {
        InitDefaultSnapshot(p, seq, &snaps[p]);
    }

    uint16_t textHandle = 0;
    int32_t inRace = 0, isDemo = 0, isPaused = 0, raceClock = 0;
    int32_t bikeCount = 0, totalLaps = 1, trackId = 0;
    uint32_t frontendTaskCount = 0;
    const bool haveCore = ReadN64<uint16_t>(0x80092B78u, &textHandle) && ReadN64<int32_t>(0x80091E54u, &inRace);
    if (!haveCore) {
        gInActiveNonDemoRace.store(false, std::memory_order_release);
        std::lock_guard<std::mutex> lk(gBridgeMutex);
        for (int p = 0; p < 4; p++) {
            gPublishedSnapshots[p] = snaps[p];
            gPublishedPlayerPoses[p] = {};
        }
        gHasPublishedSnapshots = true;
        return;
    }

    ReadN64<uint32_t>(0x80092CB8u, &frontendTaskCount);
    ReadN64<int32_t>(0x80092B80u, &isDemo);
    ReadN64<int32_t>(0x8017C940u, &isPaused);
    ReadN64<int32_t>(0x80091E74u, &raceClock);
    ReadN64<int32_t>(0x80091968u, &bikeCount);
    ReadN64<int32_t>(0x80091E58u, &totalLaps);
    ReadN64<int32_t>(0x80091E68u, &trackId);

    const auto* gs = (const uint8_t*)xg2_n64_to_pc(0x80182EA8u);
    const auto* plBase = (const uint8_t*)xg2_n64_to_pc(0x80170880u);

    std::array<std::array<uint16_t, kActionSlotCount>, 4> sampledLayouts;
    for (int p = 0; p < 4; p++) {
        sampledLayouts[(size_t)p] = SamplePlayerLayoutOnGameThread(p, gs);
    }

    const bool trulyInRace = IsTrulyInLoadedRace(inRace, frontendTaskCount);
    gInActiveNonDemoRace.store(trulyInRace && isDemo == 0, std::memory_order_release);

    if (gs && (!trulyInRace || trackId < 0 || trackId >= 32)) {
        const int32_t menuTrack = ReadAt<int32_t>(gs, 0x16DC);
        if (!trulyInRace || trackId < 0 || trackId >= 32) trackId = menuTrack;
        if (!trulyInRace) {
            const int32_t menuLaps = ReadAt<int32_t>(gs, 0x0B18);
            if (menuLaps > 0) totalLaps = menuLaps;
        }
    }
    const uint8_t clampedTrack = (trackId >= 0 && trackId < 256) ? (uint8_t)trackId : 0;
    const uint8_t clampedTotalLaps = (uint8_t)std::clamp<int32_t>(totalLaps, 1, 99);

    for (int p = 0; p < 4; p++) {
        snaps[p].track_id = clampedTrack;
        snaps[p].total_laps = clampedTotalLaps;
        if (gs) {
            const int32_t menuBike = ReadAt<int32_t>(gs, 0x0B88 + (size_t)p * 0x5C + 0x08);
            if (menuBike >= 0 && menuBike < 32) snaps[p].bike_id = (uint8_t)menuBike;
        }
        if (textHandle == 0 || (trulyInRace && isDemo != 0)) {
            snaps[p].phase = XG2_PHASE_BOOT_OR_ATTRACT;
        } else if (!trulyInRace) {
            snaps[p].phase = XG2_PHASE_FRONTEND_MENU;
        }
    }

    constexpr size_t kBikeStride = 0x668;
    const int clampedBikes = std::clamp<int32_t>(bikeCount, 0, 12);
    if (!trulyInRace || !plBase || clampedBikes <= 0) {
        XG2TelemetrySnapshot p0Snap = snaps[0];
        {
            std::lock_guard<std::mutex> lk(gBridgeMutex);
            gPlayerLayouts = sampledLayouts;
            for (int p = 0; p < 4; p++) {
                gPulseTrackers[p].prev_in_race = false;
                snaps[p].pulse_flags = gLatchedPulses[p];
                gPublishedSnapshots[p] = snaps[p];
                gPublishedPlayerPoses[p] = {};
            }
            p0Snap = snaps[0];
            gWristLinkPulses = 0;
            gHasPublishedSnapshots = true;
        }
#ifdef __APPLE__
        SendWristTelemetryIfPaired(p0Snap, 0);
#endif
        return;
    }

    // Update 2D Radar normalized bounds [-1.0, +1.0] once per game tick across all active bikes on track
    if (gRadarBounds.track_id != trackId || !gRadarBounds.seeded) {
        gRadarBounds.track_id = trackId;
        gRadarBounds.seeded = false;
    }
    for (int i = 0; i < clampedBikes; i++) {
        const uint8_t* bi = plBase + (size_t)i * kBikeStride;
        const float bx = ReadAt<float>(bi, 0x00);
        const float bz = ReadAt<float>(bi, 0x08);
        if (!std::isfinite(bx) || !std::isfinite(bz)) continue;
        if (!gRadarBounds.seeded) {
            gRadarBounds.min_x = bx - 500.0f;
            gRadarBounds.max_x = bx + 500.0f;
            gRadarBounds.min_z = bz - 500.0f;
            gRadarBounds.max_z = bz + 500.0f;
            gRadarBounds.seeded = true;
        } else {
            if (bx < gRadarBounds.min_x) gRadarBounds.min_x = bx;
            if (bx > gRadarBounds.max_x) gRadarBounds.max_x = bx;
            if (bz < gRadarBounds.min_z) gRadarBounds.min_z = bz;
            if (bz > gRadarBounds.max_z) gRadarBounds.max_z = bz;
        }
    }
    const float midX = 0.5f * (gRadarBounds.min_x + gRadarBounds.max_x);
    const float midZ = 0.5f * (gRadarBounds.min_z + gRadarBounds.max_z);
    const float halfSpan = std::max({ 500.0f, 0.5f * (gRadarBounds.max_x - gRadarBounds.min_x),
                                      0.5f * (gRadarBounds.max_z - gRadarBounds.min_z) });

    XG2RadarBlip baseRadar[12] = {};
    for (int i = 0; i < clampedBikes; i++) {
        const uint8_t* bi = plBase + (size_t)i * kBikeStride;
        const float bx = ReadAt<float>(bi, 0x00);
        const float bz = ReadAt<float>(bi, 0x08);
        const float fx = ReadAt<float>(bi, 0xF4);
        const float fz = ReadAt<float>(bi, 0xFC);
        const int32_t bFin = ReadAt<int32_t>(bi, 0x450);
        const int32_t bRank = bFin == 0 ? ReadAt<int32_t>(bi, 0x440) : ReadAt<int32_t>(bi, 0x458);
        const int32_t bDead = ReadAt<int32_t>(bi, 0x558);
        const int32_t bElim = ReadAt<int32_t>(bi, 0x588);
        const int32_t bBike = ReadAt<int32_t>(bi, 0x054);

        XG2RadarBlip& blip = baseRadar[i];
        blip.norm_x = std::isfinite(bx) ? std::clamp((bx - midX) / halfSpan, -1.0f, 1.0f) : 0.0f;
        blip.norm_y = std::isfinite(bz) ? std::clamp((bz - midZ) / halfSpan, -1.0f, 1.0f) : 0.0f;
        blip.heading_rad = (std::isfinite(fx) && std::isfinite(fz)) ? std::atan2(fx, fz) : 0.0f;
        blip.bike_id = (bBike >= 0 && bBike < 32) ? (uint8_t)bBike : 0;
        blip.rank = (uint8_t)std::clamp<int32_t>(bRank > 0 ? bRank : (i + 1), 1, 12);
        blip.is_player = 0;
        blip.alive = (uint8_t)((bDead == 0 && bElim != 5) ? 1 : 0);
    }

    const int32_t raceStarted = gs ? ReadAt<int32_t>(gs, 0x0B70) : 1;
    int32_t armedTypes[4] = { 60, 60, 60, 60 };
    int32_t fireTicks[4] = { 0, 0, 0, 0 };

    for (int p = 0; p < 4; p++) {
        XG2TelemetrySnapshot& snap = snaps[p];
        const int pIdx = p < clampedBikes ? p : 0;
        const uint8_t* pl = plBase + (size_t)pIdx * kBikeStride;

        const int32_t finishedFlag = ReadAt<int32_t>(pl, 0x450);
        const int32_t elimState = ReadAt<int32_t>(pl, 0x588);

        if (isDemo != 0) {
            snap.phase = XG2_PHASE_BOOT_OR_ATTRACT;
        } else if (isPaused != 0) {
            snap.phase = XG2_PHASE_PAUSED;
        } else if (finishedFlag != 0 || elimState == 5) {
            snap.phase = XG2_PHASE_RESULTS;
        } else if (raceStarted == 0 && raceClock < 660) {
            snap.phase = XG2_PHASE_COUNTDOWN;
        } else {
            snap.phase = XG2_PHASE_RACING;
        }

        // Speed & Mach-1 shockwave (func_80109CE8: speed_mph = |vel| * 7.0f; f648 = Mach-1 audio-cutout envelope 0..1)
        const float vx = ReadAt<float>(pl, 0x398);
        const float vy = ReadAt<float>(pl, 0x39C);
        const float vz = ReadAt<float>(pl, 0x3A0);
        const float speedMph = std::sqrt(vx * vx + vy * vy + vz * vz) * 7.0f;
        const float machEnv = ReadAt<float>(pl, 0x648);
        snap.speed_mph = (speedMph >= 0.0f && speedMph < 10000.0f) ? speedMph : 0.0f;
        snap.is_supersonic = (machEnv > 0.2f) || (snap.speed_mph >= 750.0f);

        // Shield & primary laser energy (func_801049EC / func_80105D88: 0..100 float)
        snap.shield_norm = Clamp01(ReadAt<float>(pl, 0x30C) * 0.01f);
        snap.weapon_energy_norm = Clamp01(ReadAt<float>(pl, 0x318) * 0.01f);

        // Secondary weapon state (func_80100A04: f324 == 60 when empty, 0..30 when armed; f308 holds multi-shot count)
        const int32_t armedType = ReadAt<int32_t>(pl, 0x324);
        const int32_t multiShots = ReadAt<int32_t>(pl, 0x308);
        armedTypes[p] = armedType;
        fireTicks[p] = ReadAt<int32_t>(pl, 0x5AC);

        // Super Nitros remaining (func_8010513C: f2E4 total slots, s16 f2E8[i] == -1 when unused)
        const int32_t nitroSlots = std::clamp<int32_t>(ReadAt<int32_t>(pl, 0x2E4), 0, 8);
        uint8_t nitrosLeft = 0;
        for (int32_t i = 0; i < nitroSlots; i++) {
            if (ReadAt<int16_t>(pl, 0x2E8 + (size_t)i * 2) == -1) nitrosLeft++;
        }
        snap.nitros_remaining = nitrosLeft;

        // Lap & race position (func_80109CE8: upper 16 bits of f430 hold lap; f440 / f458 hold 1-based position)
        const uint32_t lapProgress = ReadAt<uint32_t>(pl, 0x430);
        int32_t rawLap = (int32_t)(uint16_t)(lapProgress >> 16);
        if (rawLap <= 0) rawLap = 1;
        snap.current_lap = (uint8_t)std::clamp<int32_t>(rawLap, 1, snap.total_laps);

        const int32_t rawRank = finishedFlag == 0 ? ReadAt<int32_t>(pl, 0x440) : ReadAt<int32_t>(pl, 0x458);
        snap.race_position = (uint8_t)std::clamp<int32_t>(rawRank > 0 ? rawRank : 1, 1, 12);

        const int32_t plBikeId = ReadAt<int32_t>(pl, 0x054);
        if (plBikeId >= 0 && plBikeId < 32) snap.bike_id = (uint8_t)plBikeId;

        // Report actual weapon bay & ordinance state applied by the game (never an unverified client slot request).
        std::memset(snap.weapon_type, 0, sizeof(snap.weapon_type));
        std::memset(snap.weapon_ammo, 0, sizeof(snap.weapon_ammo));
        if (armedType >= 0 && armedType < 60) {
            uint8_t bay = 0;
            uint8_t dispType = 1;
            MapStockN64WeaponToCockpit((uint8_t)armedType, bay, dispType);
            snap.active_weapon_slot = bay;
            snap.weapon_type[bay] = dispType;
            snap.weapon_ammo[bay] = (uint8_t)std::clamp<int32_t>(multiShots > 0 ? multiShots : 1, 1, 99);
        } else {
            snap.active_weapon_slot = 0;
        }

        snap.radar_count = (uint8_t)clampedBikes;
        std::memcpy(snap.radar, baseRadar, (size_t)clampedBikes * sizeof(XG2RadarBlip));
        snap.radar[pIdx].is_player = 1;

        XG2BikeWorldPose& pose = poses[p];
        pose.pos_x = ReadAt<float>(pl, 0x00);
        pose.pos_y = ReadAt<float>(pl, 0x04);
        pose.pos_z = ReadAt<float>(pl, 0x08);
        pose.fwd_x = ReadAt<float>(pl, 0xF4);
        pose.fwd_y = ReadAt<float>(pl, 0xF8);
        pose.fwd_z = ReadAt<float>(pl, 0xFC);
        pose.up_x = ReadAt<float>(pl, 0xE8);
        pose.up_y = ReadAt<float>(pl, 0xEC);
        pose.up_z = ReadAt<float>(pl, 0xF0);
        pose.race_clock_ticks = raceClock > 0 ? (uint32_t)raceClock : 0;
        pose.bike_id = snap.bike_id;
        pose.track_id = snap.track_id;
        pose.in_race = true;
        pose.active = std::isfinite(pose.pos_x) && std::isfinite(pose.pos_y) && std::isfinite(pose.pos_z);
    }

    // Publish snapshots and accumulate edge-triggered pulses atomically under gBridgeMutex
    XG2TelemetrySnapshot p0Snap = {};
    uint32_t p0WristPulses = 0;
    {
        std::lock_guard<std::mutex> lk(gBridgeMutex);
        gPlayerLayouts = sampledLayouts;
        for (int p = 0; p < 4; p++) {
            XG2TelemetrySnapshot& snap = snaps[p];
            PulseTracker& tr = gPulseTrackers[p];
            uint32_t pulses = XG2_PULSE_NONE;
            if (tr.initialized && tr.prev_in_race && snap.phase == XG2_PHASE_RACING) {
                if (snap.is_supersonic && !tr.prev_supersonic) {
                    pulses |= XG2_PULSE_MACH1_BOOM;
                }
                if ((fireTicks[p] != 0 && fireTicks[p] != tr.prev_fire_tick) ||
                    (tr.prev_weapon >= 0 && tr.prev_weapon < 60 && armedTypes[p] == 60)) {
                    pulses |= XG2_PULSE_MISSILE_FIRED;
                }
                if (snap.shield_norm + 0.01f < tr.prev_shield) {
                    pulses |= XG2_PULSE_SHIELD_HIT;
                }
                if (snap.nitros_remaining < tr.prev_nitros) {
                    pulses |= XG2_PULSE_NITRO_BOOST;
                }
                if (snap.shield_norm > tr.prev_shield + 0.005f ||
                    snap.weapon_energy_norm > tr.prev_energy + 0.025f) {
                    pulses |= XG2_PULSE_ENERGY_POOL;
                }
            }
            tr.initialized = true;
            tr.prev_in_race = true;
            tr.prev_supersonic = snap.is_supersonic;
            tr.prev_shield = snap.shield_norm;
            tr.prev_energy = snap.weapon_energy_norm;
            tr.prev_nitros = snap.nitros_remaining;
            tr.prev_weapon = armedTypes[p];
            tr.prev_fire_tick = fireTicks[p];

            gLatchedPulses[p] |= pulses;
            if (p == 0) {
                gWristLinkPulses |= pulses;
                p0WristPulses = gWristLinkPulses;
                gWristLinkPulses = 0;
                p0Snap = snap;
            }
            snap.pulse_flags = gLatchedPulses[p];
            gPublishedSnapshots[p] = snap;
            gPublishedPlayerPoses[p] = poses[p];
        }
        gHasPublishedSnapshots = true;
    }
#ifdef __APPLE__
    SendWristTelemetryIfPaired(p0Snap, p0WristPulses);
#endif
}

}  // namespace

extern "C" {

void xg2_bridge_set_external_pad(int player_index, const XG2ExternalPad* pad) {
    if (player_index < 0 || player_index >= 4) return;
    std::lock_guard<std::mutex> lk(gBridgeMutex);
    if (!pad) {
        gExtPads[player_index] = { 0, 0, 0, -1, 0, 0 };
        return;
    }
    gExtPads[player_index] = *pad;
}

// Internal hook for input.cpp: returns highest active external controller port (1..4), or 0 when none are active.
int xg2_bridge_external_ports(void) {
    std::lock_guard<std::mutex> lk(gBridgeMutex);
    int top = 0;
    for (int i = 0; i < 4; i++) {
        if (gExtPads[i].active) top = i + 1;
    }
    return top;
}

// Internal hook for input.cpp: merges active external pad state into N64 OSContPad fields. Never runs in test mode.
int xg2_bridge_apply_external_pad(int player_index, uint16_t* inout_buttons, int* inout_stick_x, int* inout_stick_y) {
    if (player_index < 0 || player_index >= 4 || xg2_test_mode() != 0) return 0;
    std::lock_guard<std::mutex> lk(gBridgeMutex);
    const XG2ExternalPad& pad = gExtPads[player_index];
    if (!pad.active) return 0;

    if (inout_buttons) {
        *inout_buttons |= pad.buttons;
    }
    if (inout_stick_x) {
        const int sx = ClampStick(pad.stick_x);
        if (sx != 0 || *inout_stick_x == 0) *inout_stick_x = sx;
    }
    if (inout_stick_y) {
        const int sy = ClampStick(pad.stick_y);
        if (sy != 0 || *inout_stick_y == 0) *inout_stick_y = sy;
    }
    return 1;
}

void xg2_bridge_set_viewport_config(const XG2ViewportConfig* cfg) {
    std::lock_guard<std::mutex> lk(gBridgeMutex);
    if (!cfg) {
        gViewportCfg = { false, false, false, 1.0f };
        gSuppressHudAtomic.store(false, std::memory_order_relaxed);
        gBridgeEdrEnabled.store(false, std::memory_order_relaxed);
        gBridgeEdrHeadroom.store(1.0f, std::memory_order_relaxed);
        gBridgeEdrOverrideSet.store(false, std::memory_order_release);
        return;
    }

    gViewportCfg = *cfg;
    if (!(gViewportCfg.edr_headroom_peak >= 1.0f) || !std::isfinite(gViewportCfg.edr_headroom_peak)) {
        gViewportCfg.edr_headroom_peak = 1.0f;
    }
    const float targetHeadroom =
        gViewportCfg.enable_edr_neon
            ? (gViewportCfg.edr_headroom_peak > 1.0f ? gViewportCfg.edr_headroom_peak : 1.75f)
            : 1.0f;
    if (gViewportCfg.enable_edr_neon) {
        gViewportCfg.edr_headroom_peak = targetHeadroom;
    }

    gSuppressHudAtomic.store(gViewportCfg.suppress_n64_hud, std::memory_order_relaxed);
    gBridgeEdrEnabled.store(gViewportCfg.enable_edr_neon, std::memory_order_relaxed);
    gBridgeEdrHeadroom.store(targetHeadroom, std::memory_order_relaxed);
    gBridgeEdrOverrideSet.store(true, std::memory_order_release);
}

void xg2_bridge_get_viewport_config(XG2ViewportConfig* out_cfg) {
    if (!out_cfg) return;
    std::lock_guard<std::mutex> lk(gBridgeMutex);
    *out_cfg = gViewportCfg;
}

// Internal fast-path hook for menu.cpp's xg2_hud_hidden().
int xg2_bridge_suppress_hud(void) {
    return gSuppressHudAtomic.load(std::memory_order_relaxed) ? 1 : 0;
}

// Internal fast-path hook for gfx_metal.cpp's GfxRenderingAPIMetal::ResolveEdrHeadroom().
int xg2_bridge_edr_override(float* out_headroom) {
    if (!gBridgeEdrOverrideSet.load(std::memory_order_acquire)) return 0;
    if (out_headroom) {
        *out_headroom = gBridgeEdrEnabled.load(std::memory_order_relaxed)
                            ? gBridgeEdrHeadroom.load(std::memory_order_relaxed)
                            : 1.0f;
    }
    return 1;
}

bool xg2_bridge_request_quick_race(uint8_t track_id, uint8_t bike_id, uint8_t laps) {
    if (xg2_test_mode() != 0) return false;
    if (track_id >= 19 || bike_id >= 16 || laps == 0 || laps > kMaxSupportedQuickRaceLaps) return false;
    std::lock_guard<std::mutex> lk(gBridgeMutex);
    if (gQuickRacePending) return false;
    gQuickRaceReq = { track_id, bike_id, laps };
    gQuickRacePending = true;
    return true;
}

// Internal hook called once per 60 Hz game tick on func_800602A0's thread (from osSendMesg on D_801786C0 when !TestOn()).
void xg2_bridge_on_game_tick(void) {
    if (xg2_test_mode() != 0) {
        std::lock_guard<std::mutex> lk(gBridgeMutex);
        gQuickRacePending = false;
        return;
    }

    bool hasPending = false;
    {
        std::lock_guard<std::mutex> lk(gBridgeMutex);
        hasPending = gQuickRacePending;
    }
    if (hasPending) {
        auto* pInRace = (int32_t*)xg2_n64_to_pc(0x80091E54u);
        auto* pFrontendTasks = (uint32_t*)xg2_n64_to_pc(0x80092CB8u);
        auto* pMenuFade = (int32_t*)xg2_n64_to_pc(0x800E1F74u);
        auto* pIsPaused = (int32_t*)xg2_n64_to_pc(0x8017C940u);
        auto* pPauseSub = (int32_t*)xg2_n64_to_pc(0x80093F04u);
        auto* pQuitToMenu = (int32_t*)xg2_n64_to_pc(0x80174C28u);
        auto* pTextHandle = (uint16_t*)xg2_n64_to_pc(0x80092B78u);
        auto* pTransition = (int32_t*)xg2_n64_to_pc(0x80181E48u);
        auto* pEndRace = (int32_t*)xg2_n64_to_pc(0x8017CDF0u);
        auto* pTotalLaps = (int32_t*)xg2_n64_to_pc(0x80091E58u);
        auto* pMenuMode = (int32_t*)xg2_n64_to_pc(0x80184580u);
        auto* gs = (uint8_t*)xg2_n64_to_pc(0x80182EA8u);
        auto fnStartTransition = (void (*)(int32_t))xg2_n64_to_pc(0x8005FF44u);
        if (pInRace && pFrontendTasks && pTextHandle && pTransition && pEndRace && pTotalLaps && gs &&
            fnStartTransition && *pTextHandle != 0) {
            const bool trulyInRace = IsTrulyInLoadedRace(*pInRace, *pFrontendTasks);
            if (trulyInRace) {
                // Exit active race or attract demo cleanly back to frontend state 4 first.
                if (pIsPaused && *pIsPaused != 0) *pIsPaused = 0;
                if (pPauseSub && *pPauseSub != 0) *pPauseSub = 0;
                if (pQuitToMenu) *pQuitToMenu = 1;
                *pEndRace = 1;
            } else if (*pTransition == 0 && (!pMenuFade || *pMenuFade == 0) && *pFrontendTasks > 0) {
                QuickRaceReq req;
                bool consumed = false;
                {
                    // Atomically copy and clear gQuickRacePending so a concurrent request B cannot be lost.
                    std::lock_guard<std::mutex> lk(gBridgeMutex);
                    if (gQuickRacePending) {
                        req = gQuickRaceReq;
                        gQuickRacePending = false;
                        consumed = true;
                    }
                }
                if (consumed) {
                    const int32_t clampedLaps = std::clamp<int32_t>((int32_t)req.laps, 1, kMaxSupportedQuickRaceLaps);
                    // Configure D_80182EA8 & D_80184580 for solo Time Trial / Hot-Lap (mode 1, func_800DE4B0).
                    WriteAt<int32_t>(gs, 0x16D8, 1);
                    if (pMenuMode) *pMenuMode = 1;
                    WriteAt<int32_t>(gs, 0x16DC, (int32_t)req.track_id);
                    WriteAt<int32_t>(gs, 0x16E0, 0);
                    WriteAt<int32_t>(gs, 0x16E4, 1);  // 1 bike
                    WriteAt<int32_t>(gs, 0x16E8, 1);  // 1 human player
                    WriteAt<int32_t>(gs, 0x16EC, 1);
                    WriteAt<int32_t>(gs, 0x16F0, 1);
                    WriteAt<int32_t>(gs, 0x16F4, 0);
                    WriteAt<float>(gs, 0x0B74, 1.0f);
                    WriteAt<int32_t>(gs, 0x0B18, clampedLaps);
                    *pTotalLaps = clampedLaps;

                    uint8_t* entry0 = gs + 0x0B88;
                    WriteAt<int32_t>(entry0, 0x00, 0);
                    WriteAt<int32_t>(entry0, 0x08, (int32_t)req.bike_id);
                    for (int i = 0; i < 4; i++) {
                        WriteAt<uint32_t>(gs, 0x16F8 + (size_t)i * 4u, xg2_p32_encode(gs + 0x0B88 + (size_t)i * 0x5Cu));
                    }
                    for (int i = 4; i < 8; i++) {
                        WriteAt<uint32_t>(gs, 0x16F8 + (size_t)i * 4u,
                                          xg2_p32_encode(gs + 0x0E68 + (size_t)(i - 4) * 0x5Cu));
                    }
                    for (int i = 0; i < 8; i++) {
                        WriteAt<int32_t>(gs, 0x1718 + (size_t)i * 4u, i);
                    }

                    fnStartTransition(0);
                }
            }
        }
    }

    CaptureTelemetryOnGameThread();
}

void xg2_bridge_read_telemetry(int player_index, XG2TelemetrySnapshot* out_snapshot) {
    if (!out_snapshot) return;
    if (player_index < 0 || player_index >= 4) player_index = 0;

    std::lock_guard<std::mutex> lk(gBridgeMutex);
    if (!gHasPublishedSnapshots) {
        InitDefaultSnapshot(player_index, 0, out_snapshot);
        return;
    }
    *out_snapshot = gPublishedSnapshots[player_index];
    out_snapshot->pulse_flags = gLatchedPulses[player_index];
    gLatchedPulses[player_index] = 0;
    gPublishedSnapshots[player_index].pulse_flags = 0;
}

void xg2_bridge_read_player_pose(int player_index, XG2BikeWorldPose* out_pose) {
    if (!out_pose) return;
    if (player_index < 0 || player_index >= 4) player_index = 0;
    std::lock_guard<std::mutex> lk(gBridgeMutex);
    *out_pose = gPublishedPlayerPoses[player_index];
}

void xg2_bridge_set_ghost_pose(const XG2BikeWorldPose* pose) {
    std::lock_guard<std::mutex> lk(gBridgeMutex);
    if (!pose) {
        gGhostPose = {};
    } else {
        gGhostPose = *pose;
    }
}

bool xg2_bridge_read_ghost_pose(XG2BikeWorldPose* out_pose) {
    std::lock_guard<std::mutex> lk(gBridgeMutex);
    if (out_pose) *out_pose = gGhostPose;
    return gGhostPose.active;
}

uint16_t xg2_bridge_start_wristlink_host(uint16_t preferred_port) {
#ifdef __APPLE__
    if (xg2_test_mode() != 0) return 0;
    std::lock_guard<std::mutex> lifeLk(gWristLifecycleMutex);
    if (gWristRunning.load(std::memory_order_acquire)) {
        return gWristBoundPort.load(std::memory_order_relaxed);
    }
    if (gWristThread.joinable()) {
        gWristThread.join();
    }

    if (preferred_port == 0) {
        if (const char* envP = std::getenv("XG2_WRISTLINK_PORT")) {
            const long parsed = std::strtol(envP, nullptr, 10);
            if (parsed > 0 && parsed <= 65535) preferred_port = (uint16_t)parsed;
        }
        if (preferred_port == 0) preferred_port = 51964;
    }

    int wakePipe[2] = { -1, -1 };
    if (::pipe(wakePipe) != 0) {
        return 0;
    }
    if (!SetFdCloexecNonblock(wakePipe[0]) || !SetFdCloexecNonblock(wakePipe[1])) {
        ::close(wakePipe[0]);
        ::close(wakePipe[1]);
        return 0;
    }

    int sock = ::socket(AF_INET6, SOCK_DGRAM, 0);
    bool isV6 = true;
    if (sock >= 0) {
        int v6only = 0;
        (void)::setsockopt(sock, IPPROTO_IPV6, IPV6_V6ONLY, &v6only, sizeof(v6only));
    } else {
        sock = ::socket(AF_INET, SOCK_DGRAM, 0);
        isV6 = false;
    }
    if (sock < 0 || !SetFdCloexecNonblock(sock)) {
        if (sock >= 0) ::close(sock);
        ::close(wakePipe[0]);
        ::close(wakePipe[1]);
        return 0;
    }

    int reuse = 1;
    (void)::setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof(reuse));

    const char* bindModeEnv = std::getenv("XG2_WRISTLINK_BIND");
    const bool loopbackOnly = bindModeEnv && std::strcmp(bindModeEnv, "loopback") == 0;

    auto tryBind = [&](uint16_t port) -> bool {
        if (isV6) {
            sockaddr_in6 addr6 = {};
            addr6.sin6_len = sizeof(addr6);
            addr6.sin6_family = AF_INET6;
            addr6.sin6_port = htons(port);
            addr6.sin6_addr = loopbackOnly ? in6addr_loopback : in6addr_any;
            return ::bind(sock, (const sockaddr*)&addr6, sizeof(addr6)) == 0;
        }
        sockaddr_in addr4 = {};
        addr4.sin_len = sizeof(addr4);
        addr4.sin_family = AF_INET;
        addr4.sin_port = htons(port);
        addr4.sin_addr.s_addr = htonl(loopbackOnly ? INADDR_LOOPBACK : INADDR_ANY);
        return ::bind(sock, (const sockaddr*)&addr4, sizeof(addr4)) == 0;
    };

    if (!tryBind(preferred_port) && !tryBind(0)) {
        ::close(sock);
        ::close(wakePipe[0]);
        ::close(wakePipe[1]);
        return 0;
    }

    sockaddr_storage bound = {};
    socklen_t boundLen = sizeof(bound);
    uint16_t actualPort = preferred_port;
    if (::getsockname(sock, (sockaddr*)&bound, &boundLen) == 0) {
        if (bound.ss_family == AF_INET6) {
            actualPort = ntohs(((const sockaddr_in6*)&bound)->sin6_port);
        } else if (bound.ss_family == AF_INET) {
            actualPort = ntohs(((const sockaddr_in*)&bound)->sin_port);
        }
    }

    DNSServiceRef bonjourRef = nullptr;
    if (!loopbackOnly) {
        (void)DNSServiceRegister(&bonjourRef, 0, 0, "MachVeil", "_xg2wrist._udp", nullptr, nullptr,
                                 htons(actualPort), 0, nullptr, nullptr, nullptr);
    }

    {
        std::lock_guard<std::mutex> lk(gWristMutex);
        gWristSock = sock;
        gWristWakePipe[0] = wakePipe[0];
        gWristWakePipe[1] = wakePipe[1];
        gWristBonjourRef = bonjourRef;
        gWristPeerLen = 0;
        gWristTxSeq = 0;
    }
    gWristBoundPort.store(actualPort, std::memory_order_release);
    gWristRunning.store(true, std::memory_order_release);

    std::fprintf(stderr, "[xg2] WristLink UDP host listening on port %u (_xg2wrist._udp)\n", actualPort);

    const int workerSock = sock;
    const int workerWakeRd = wakePipe[0];
    gWristThread = std::thread([workerSock, workerWakeRd] {
        constexpr auto kSessionTimeout = std::chrono::milliseconds(500);
        uint32_t lastSeq = 0;
        bool haveSession = false;
        sockaddr_storage boundPeer = {};
        socklen_t boundPeerLen = 0;
        auto lastPacketAt = std::chrono::steady_clock::now();

        auto expireSession = [&] {
            if (!haveSession) return;
            haveSession = false;
            lastSeq = 0;
            boundPeerLen = 0;
            {
                std::lock_guard<std::mutex> lk(gWristMutex);
                gWristPeerLen = 0;
            }
            xg2_bridge_set_external_pad(0, nullptr);
        };

        while (gWristRunning.load(std::memory_order_acquire)) {
            pollfd pfds[2] = {
                { workerSock, POLLIN, 0 },
                { workerWakeRd, POLLIN, 0 }
            };
            const int pr = ::poll(pfds, 2, 100);
            if (!gWristRunning.load(std::memory_order_acquire) || (pfds[1].revents & POLLIN)) {
                break;
            }

            const auto now = std::chrono::steady_clock::now();
            if (haveSession && (now - lastPacketAt) > kSessionTimeout) {
                expireSession();
            }

            if (pr <= 0 || !(pfds[0].revents & POLLIN)) {
                continue;
            }

            // Drain up to a bounded batch of queued UDP packets per poll wakeup so shutdown remains responsive
            // even under continuous traffic.
            constexpr int kMaxDrainPerPoll = 64;
            for (int drained = 0; drained < kMaxDrainPerPoll && gWristRunning.load(std::memory_order_acquire);
                 drained++) {
                uint8_t buf[64] = {};
                sockaddr_storage sender = {};
                socklen_t senderLen = sizeof(sender);
                const ssize_t n = ::recvfrom(workerSock, buf, sizeof(buf), 0, (sockaddr*)&sender, &senderLen);
                if (n < 0) {
                    if (errno == EINTR) continue;
                    break;
                }
                if (n != 32) continue;
                if (ReadLE16(buf + 0) != 0x5753u || buf[2] != 1 || buf[3] != 1) continue;
                if (WristCrc16(buf, 30) != ReadLE16(buf + 30)) continue;

                const auto pktNow = std::chrono::steady_clock::now();
                if (haveSession && (pktNow - lastPacketAt) > kSessionTimeout) {
                    expireSession();
                }

                // Pin controller ownership to the bound peer for the lifetime of the active session.
                if (haveSession && !SameSockAddr(sender, senderLen, boundPeer, boundPeerLen)) {
                    continue;
                }

                const uint32_t seq = ReadLE32(buf + 4);
                if (haveSession) {
                    if ((int32_t)(seq - lastSeq) <= 0) {
                        continue;
                    }
                } else {
                    haveSession = true;
                    boundPeer = sender;
                    boundPeerLen = senderLen;
                    std::lock_guard<std::mutex> lk(gWristMutex);
                    gWristPeerAddr = sender;
                    gWristPeerLen = senderLen;
                }
                lastSeq = seq;
                lastPacketAt = pktNow;

                const int8_t sx = (int8_t)buf[8];
                const int8_t sy = (int8_t)buf[9];
                const uint16_t wireBtns = ReadLE16(buf + 10);
                const int8_t slot = (int8_t)buf[12];
                const uint8_t flags = buf[13];

                // Map canonical wire actions through Player 1's active N64 profile button layout.
                uint16_t btns = wireBtns & ~(uint16_t)(XG2_BTN_Z | XG2_BTN_A | XG2_BTN_B | XG2_BTN_CRIGHT | XG2_BTN_R);
                if (wireBtns & (uint16_t)XG2_BTN_Z) {
                    btns |= PlayerActionButton(0, kActAccelerate);
                }
                if (wireBtns & (uint16_t)XG2_BTN_A) {
                    btns |= PlayerActionButton(0, kActFirePrimaryLaser);
                }
                if (wireBtns & (uint16_t)XG2_BTN_B) {
                    btns |= PlayerActionButton(0, kActBrake);
                }
                if ((wireBtns & (uint16_t)XG2_BTN_CRIGHT) || (flags & (1u << 0))) {
                    // recoilImpulseFired or explicit pickup fire -> Use Pick-Up (standard C-Right)
                    btns |= PlayerActionButton(0, kActUsePickUp);
                }
                if ((wireBtns & (uint16_t)XG2_BTN_R) || (flags & ((1u << 2) | (1u << 3)))) {
                    // driftLeft / driftRight -> Quick Turn (standard R)
                    btns |= PlayerActionButton(0, kActQuickTurn);
                }
                if ((flags & (1u << 4)) && !gInActiveNonDemoRace.load(std::memory_order_acquire)) {
                    (void)xg2_bridge_request_quick_race(0, 0, 1);
                }

                const XG2ExternalPad pad = { sx, sy, btns, slot, 1, 0 };
                xg2_bridge_set_external_pad(0, &pad);
            }
        }
    });
    return actualPort;
#else
    (void)preferred_port;
    return 0;
#endif
}

void xg2_bridge_stop_wristlink_host(void) {
#ifdef __APPLE__
    std::lock_guard<std::mutex> lifeLk(gWristLifecycleMutex);
    if (!gWristRunning.exchange(false, std::memory_order_acq_rel)) {
        if (gWristThread.joinable()) gWristThread.join();
        return;
    }

    // Wake poll() via self-pipe BEFORE joining worker thread; keep gWristSock open until worker exits!
    {
        std::lock_guard<std::mutex> lk(gWristMutex);
        if (gWristWakePipe[1] >= 0) {
            const uint8_t wakeByte = 1;
            (void)::write(gWristWakePipe[1], &wakeByte, 1);
        }
    }

    if (gWristThread.joinable()) {
        gWristThread.join();
    }

    int sock = -1;
    int wakeRd = -1;
    int wakeWr = -1;
    DNSServiceRef bonjourRef = nullptr;
    {
        std::lock_guard<std::mutex> lk(gWristMutex);
        sock = gWristSock;
        gWristSock = -1;
        wakeRd = gWristWakePipe[0];
        wakeWr = gWristWakePipe[1];
        gWristWakePipe[0] = -1;
        gWristWakePipe[1] = -1;
        bonjourRef = gWristBonjourRef;
        gWristBonjourRef = nullptr;
        gWristPeerLen = 0;
    }
    if (bonjourRef) DNSServiceRefDeallocate(bonjourRef);
    if (sock >= 0) ::close(sock);
    if (wakeRd >= 0) ::close(wakeRd);
    if (wakeWr >= 0) ::close(wakeWr);
    gWristBoundPort.store(0, std::memory_order_release);
    xg2_bridge_set_external_pad(0, nullptr);
#endif
}

uint16_t xg2_bridge_wristlink_port(void) {
#ifdef __APPLE__
    return gWristBoundPort.load(std::memory_order_acquire);
#else
    return 0;
#endif
}

}  // extern "C"
