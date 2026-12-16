/* apps/iOS-Duo/NativeBridge/IOSXG2EngineHost.h
 * Pure Objective-C / C bridging header imported by MachVeilDuo Swift sources.
 * Exposes the Metal CAMetalLayer UIView, XG2Core engine lifecycle, live 256x96 Rear-View Mirror CGImage feed,
 * audio/pad/telemetry/quick-race/ghost pose C ABI wrappers, and Tabletop 2-Player dual-layer support.
 */
#ifndef IOS_XG2_ENGINE_HOST_H
#define IOS_XG2_ENGINE_HOST_H

#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/CAMetalLayer.h>
#import <UIKit/UIKit.h>

#include "xg2_apple_bridge.h"

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

/// Feeds synthesized stereo 16-bit PCM frames into the 32,000 Hz iOS AudioQueue output ring.
void xg2_audio_write(const short * _Nullable pcm, int frames);

#ifdef __cplusplus
}
#endif

/// Deterministic per-game-tick record pairing the exact controller pad consumed by XG2 on that tick
/// with the resulting telemetry snapshot and world pose published at the end of that tick.
typedef struct XG2RecordedGameTick {
    uint32_t frame_seq;
    uint32_t race_instance_id;
    uint32_t race_clock_60hz;
    int32_t lap_start_clock_60hz;
    int32_t completed_lap_ticks_60hz;
    int8_t stick_x;
    int8_t stick_y;
    uint16_t buttons;
    uint8_t track_id;
    uint8_t bike_id;
    uint8_t current_lap;
    uint8_t total_laps;
    uint8_t phase;
    uint8_t race_finished;
    XG2BikeWorldPose pose;
} XG2RecordedGameTick;

/// UIKit view backed directly by CAMetalLayer for zero-overhead EDR / ProMotion presentation.
@interface XG2MetalViewportView : UIView
@property (nonatomic, readonly) CAMetalLayer *metalLayer;
@property (nonatomic, assign) BOOL prefersEDR;
@end

/// Singleton coordinator managing the bootstrapped C/C++ game runtime threads,
/// 32 kHz stereo AudioQueue output, and native Metal + EDR Fast3D display-list renderer.
@interface IOSXG2EngineHost : NSObject

@property (class, nonatomic, readonly) IOSXG2EngineHost *sharedHost;

@property (nonatomic, readonly) BOOL isEngineRunning;
@property (nonatomic, readonly) BOOL isRendererReady;
@property (nonatomic, readonly) uint64_t renderedFrameCount;
@property (nonatomic, readonly) double currentFPS;
/// Number of human players in the currently loaded non-demo race (0 when in menus/attract, 1 in solo race, 2..4 in multiplayer).
@property (nonatomic, readonly) NSInteger activeRaceHumanPlayerCount;
@property (nonatomic, readonly) BOOL hasPendingQuickRace;

/// Validates a user-supplied 64-bit ROM (.z64 / .n64 / .v64 / .zip) against the supported USA SHA-256 digest.
/// Returns nil if valid, or a user-facing explanation string on mismatch.
- (nullable NSString *)validateROMFileAtPath:(NSString *)path;

/// Extracts or normalizes a validated ROM (.z64 / .n64 / .v64 / .zip) into big-endian .z64 bytes at destinationPath.
/// Returns nil on success, or an explanation string on failure.
- (nullable NSString *)normalizeValidatedROMAtPath:(NSString *)sourcePath
                                 toCanonicalZ64Path:(NSString *)destinationPath;

/// Unpacks ROM data into the relocated N64 RAM image, starts 32 kHz audio, and launches the XG2 game & Metal render threads.
- (BOOL)startEngineWithROMPath:(NSString *)romPath
                 dataDirectory:(NSString *)dataDir
                         error:(NSError * _Nullable * _Nullable)outError;

- (void)attachPrimaryMetalLayer:(nullable CAMetalLayer *)layer drawableSize:(CGSize)drawableSize;
- (void)attachSecondaryMetalLayer:(nullable CAMetalLayer *)layer drawableSize:(CGSize)drawableSize;
- (void)detachMetalLayer:(nullable CAMetalLayer *)layer;
- (void)setSecondaryViewportActive:(BOOL)active;
- (void)notifyLayer:(CAMetalLayer *)layer didUpdateDrawableSize:(CGSize)drawableSize;
- (void)notifyLayer:(CAMetalLayer *)layer didUpdateEDRHeadroom:(float)headroom leaseDuration:(NSTimeInterval)leaseSeconds;

/// Enables 2 controller ports for Tabletop 180° 2-Player Face-to-Face posture.
- (void)setTwoPlayerPortsEnabled:(BOOL)enabled;

/// Updates iOS scene activity state and immediately cancels any pending Watch-originated Quick Race on deactivation.
- (void)setSceneActive:(BOOL)active;

/// Pauses or resumes audio output across iOS scene lifecycle transitions.
- (void)setAudioPaused:(BOOL)paused;
/// Retries 32 kHz AudioQueue initialization if a transient route/session error left audio unstarted while active.
- (void)recoverAudioIfNeeded;

/// Updates the active UIScreen's live EDR headroom multiplier (1.0 on SDR or zero-headroom displays).
- (void)updateDisplayEDRHeadroom:(float)headroom;

/// Requests the XG2 game thread to cleanly exit an active race to the Frontend Menu (used when leaving 2P Tabletop mid-race or cancelling into a new Quick Race).
- (void)requestExitActiveRaceToFrontend:(BOOL)onlyIfMultiplayer
    NS_SWIFT_NAME(requestExitActiveRaceToFrontend(onlyIfMultiplayer:));
/// Exits an active 1-player solo race back to the 2-port Frontend Menu when entering 2-Player Tabletop so Player 2 is never shown dead controls.
- (void)requestExitSoloRaceToFrontendForTwoPlayer;

/// Returns the latest 256x96 offscreen Metal backward-facing Rear-View Mirror frame (caller releases via ARC/CGImage).
- (nullable CGImageRef)copyLatestRearMirrorCGImage CF_RETURNS_RETAINED;
- (nullable CGImageRef)copyLatestRearMirrorCGImageForPlayer:(NSInteger)playerIndex CF_RETURNS_RETAINED
    NS_SWIFT_NAME(copyLatestRearMirrorCGImage(forPlayer:));
- (void)clearRearMirrorImage;
- (void)setTabletopRearMirrorEnabled:(BOOL)p1Enabled
                             player2:(BOOL)p2Enabled
    NS_SWIFT_NAME(setTabletopRearMirrorEnabled(player1:player2:));

- (void)applyViewportConfig:(XG2ViewportConfig)config;
- (XG2ViewportConfig)currentViewportConfig;

- (void)setExternalPad:(XG2ExternalPad)pad forPlayer:(NSInteger)playerIndex;
- (XG2TelemetrySnapshot)readTelemetryForPlayer:(NSInteger)playerIndex;
/// Returns the raw stock N64 pickup weapon ID (`0..30`, or `60` when empty) from the last readTelemetryForPlayer: call.
- (uint8_t)lastRawHeldPickupIDForPlayer:(NSInteger)playerIndex;
- (XG2BikeWorldPose)readPlayerPose:(NSInteger)playerIndex;
- (NSUInteger)drainRecordedGameTicks:(XG2RecordedGameTick *)outBuffer maxCount:(NSUInteger)maxCount;

- (void)setGhostPose:(XG2BikeWorldPose)pose;
- (void)clearGhostPose;

- (BOOL)requestQuickRaceWithTrack:(uint8_t)trackID bike:(uint8_t)bikeID laps:(uint8_t)laps;
- (BOOL)requestQuickRaceWithTrack:(uint8_t)trackID
                             bike:(uint8_t)bikeID
                             laps:(uint8_t)laps
                      originEpoch:(uint64_t)originEpoch
    NS_SWIFT_NAME(requestQuickRace(withTrack:bike:laps:originEpoch:));
- (BOOL)cancelPendingQuickRaceForOriginEpoch:(uint64_t)originEpoch
    NS_SWIFT_NAME(cancelPendingQuickRace(forOriginEpoch:));
- (BOOL)didCommitQuickRaceForOriginEpoch:(uint64_t)originEpoch
    NS_SWIFT_NAME(didCommitQuickRace(forOriginEpoch:));

@end

NS_ASSUME_NONNULL_END

#endif /* IOS_XG2_ENGINE_HOST_H */
