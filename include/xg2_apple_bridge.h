/* include/xg2_apple_bridge.h
 * Clean C ABI boundary between XG2Core (xg2-decomp C/C++ runtime) and Apple platform layers
 * (macOS App, iOS / iPhone Duo Cockpit, watchOS Paired & Standalone modes, and XG2AppleKit).
 * Zero dependencies on SDL3, ImGui, UIKit, AppKit, or libultraship headers.
 */
#ifndef XG2_APPLE_BRIDGE_H
#define XG2_APPLE_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* N64 controller button bitmask (matches OSContPad / libultra) */
enum {
    XG2_BTN_CRIGHT = 0x0001, /* Use Pick-Up (standard secondary weapon / missile) */
    XG2_BTN_CLEFT  = 0x0002, /* Drop Pick-Up */
    XG2_BTN_CDOWN  = 0x0004, /* Super Nitro boost */
    XG2_BTN_CUP    = 0x0008, /* Reverse View (look behind) */
    XG2_BTN_R      = 0x0010, /* Quick Turn (drift / air-brake) */
    XG2_BTN_L      = 0x0020, /* Rear-View Window */
    XG2_BTN_DRIGHT = 0x0100,
    XG2_BTN_DLEFT  = 0x0200,
    XG2_BTN_DDOWN  = 0x0400, /* Camera Farther */
    XG2_BTN_DUP    = 0x0800, /* Camera Closer */
    XG2_BTN_START  = 0x1000, /* Pause / Start */
    XG2_BTN_Z      = 0x2000, /* Accelerate (standard main turbine throttle) */
    XG2_BTN_B      = 0x4000, /* Brake / menu back */
    XG2_BTN_A      = 0x8000  /* Fire primary twin pulse laser / menu confirm */
};

/* Haptic / event pulse flags emitted per game tick */
enum {
    XG2_PULSE_NONE          = 0,
    XG2_PULSE_MACH1_BOOM    = 1 << 0, /* Crossed ~750 mph sonic barrier this tick */
    XG2_PULSE_MISSILE_FIRED = 1 << 1, /* Heavy secondary weapon fired */
    XG2_PULSE_SHIELD_HIT    = 1 << 2, /* Took weapon or wall damage */
    XG2_PULSE_NITRO_BOOST   = 1 << 3, /* Super Nitro activated */
    XG2_PULSE_ENERGY_POOL   = 1 << 4  /* Recharging over shield/weapon pool */
};

/* Game screen / mode phase for context-aware mobile & Duo Cockpit controls */
typedef enum {
    XG2_PHASE_BOOT_OR_ATTRACT = 0,
    XG2_PHASE_FRONTEND_MENU   = 1,
    XG2_PHASE_COUNTDOWN       = 2,
    XG2_PHASE_RACING          = 3,
    XG2_PHASE_PAUSED          = 4,
    XG2_PHASE_RESULTS         = 5
} XG2GamePhase;

/* External controller state injected by iOS touch/gyro, Duo Cockpit, or WristLink UDP */
typedef struct {
    int8_t   stick_x;      /* [-80, +80] N64 range */
    int8_t   stick_y;      /* [-80, +80] N64 range */
    uint16_t buttons;      /* XG2_BTN_* bitmask */
    int8_t   select_slot;  /* -1 = none; 0..7 = optional UI bay selection hint (does not fire; use XG2_BTN_CRIGHT to fire pickup) */
    uint8_t  active;       /* 1 if external pad is currently driving this player port */
    uint16_t reserved;
} XG2ExternalPad;

/* Per-rival or player 2D radar dot (normalized track bounding coordinates [-1.0, +1.0]) */
typedef struct {
    float   norm_x;
    float   norm_y;
    float   heading_rad;
    uint8_t bike_id;
    uint8_t rank;
    uint8_t is_player;
    uint8_t alive;
} XG2RadarBlip;

/* Live telemetry snapshot read once per rendered frame by XG2AppleKit / Duo Cockpit / WristLink */
typedef struct {
    uint32_t     frame_seq;
    XG2GamePhase phase;
    float        speed_mph;          /* Current bike speed in MPH (~750+ = Mach 1) */
    bool         is_supersonic;      /* True while above Mach-1 audio-cutout threshold */
    float        shield_norm;        /* [0.0, 1.0] shield integrity */
    float        weapon_energy_norm; /* [0.0, 1.0] primary laser energy */
    uint8_t      active_weapon_slot; /* Currently armed secondary weapon slot */
    uint8_t      weapon_ammo[8];     /* Ammo counts per held secondary weapon slot */
    uint8_t      weapon_type[8];     /* Weapon type IDs in slots */
    uint8_t      nitros_remaining;   /* Remaining Super Nitros */
    uint8_t      current_lap;        /* 1-based current lap */
    uint8_t      total_laps;
    uint8_t      race_position;      /* 1..12 */
    uint8_t      bike_id;            /* Selected bike index (for bike-themed Duo Cockpit palette) */
    uint8_t      track_id;
    uint32_t     pulse_flags;        /* Edge-triggered XG2_PULSE_* events since last snapshot */
    uint8_t      radar_count;
    XG2RadarBlip radar[12];
} XG2TelemetrySnapshot;

/* Display / HUD overrides controlled by iPhone Duo Cockpit & EDR settings */
typedef struct {
    bool  suppress_n64_hud;      /* True in Duo 3DS Cockpit mode (top screen = 100% clean windshield) */
    bool  enable_rear_mirror;    /* True in Duo Cockpit mode to render secondary rear-facing camera */
    bool  enable_edr_neon;       /* True on XDR / OLED displays for >1.0 HDR emissive neon bloom */
    float edr_headroom_peak;     /* Target peak EDR multiplier (e.g. 2.2f) */
} XG2ViewportConfig;

/* Bridge API implemented by XG2Core and mockable in Swift unit tests */
void xg2_bridge_set_external_pad(int player_index, const XG2ExternalPad *pad);
void xg2_bridge_read_telemetry(int player_index, XG2TelemetrySnapshot *out_snapshot);
void xg2_bridge_set_viewport_config(const XG2ViewportConfig *cfg);
void xg2_bridge_get_viewport_config(XG2ViewportConfig *out_cfg);

/* Instant 1-Lap Hot-Lap grid boot (used by Apple Watch standalone sprint & Ghost challenges) */
bool xg2_bridge_request_quick_race(uint8_t track_id, uint8_t bike_id, uint8_t laps);

/* 3D world-space pose of a bike for Ghost Bike hologram overlays and Duo rear-view camera */
typedef struct {
    float    pos_x, pos_y, pos_z;
    float    fwd_x, fwd_y, fwd_z;
    float    up_x, up_y, up_z;
    uint32_t race_clock_ticks;
    uint8_t  bike_id;
    uint8_t  track_id;
    bool     in_race;
    bool     active;
} XG2BikeWorldPose;

void xg2_bridge_read_player_pose(int player_index, XG2BikeWorldPose *out_pose);
void xg2_bridge_set_ghost_pose(const XG2BikeWorldPose *pose);
bool xg2_bridge_read_ghost_pose(XG2BikeWorldPose *out_pose);

/* Native C++ WristLink UDP + Bonjour (_xg2wrist._udp) host for macOS MachVeil.app */
uint16_t xg2_bridge_start_wristlink_host(uint16_t preferred_port);
void     xg2_bridge_stop_wristlink_host(void);
uint16_t xg2_bridge_wristlink_port(void);

#ifdef __cplusplus
}
#endif

#endif /* XG2_APPLE_BRIDGE_H */
