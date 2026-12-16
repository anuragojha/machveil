/* apps/watchOS/NativeBridge/WatchEngineBridge.h
 * Objective-C bridge between SwiftUI watchOS app and XG2Core + SoftFast3D ARM NEON rasterizer.
 */
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

#include "xg2_apple_bridge.h"

NS_ASSUME_NONNULL_BEGIN

typedef void (^XG2WatchFrameHandler)(CGImageRef frameImage,
                                     XG2TelemetrySnapshot telemetry,
                                     double rasterMs);

@interface WatchEngineBridge : NSObject

+ (instancetype)sharedBridge;

@property (nonatomic, readonly, getter=isEngineStarted) BOOL engineStarted;
@property (nonatomic, readonly, getter=isRunning) BOOL running;
@property (nonatomic, readonly, nullable) NSString *loadedRomFingerprint;
@property (nonatomic, assign, getter=isAudioMuted) BOOL audioMuted;

/// Claims an exclusive monotonic session ownership token for Solo playback lifecycle transitions.
- (uint64_t)acquireSessionToken;

/// Validates a user-supplied `.z64` / `.n64` / `.v64` ROM file using XG2Core's ROM verifier (thread-safe).
- (BOOL)validateRomAtPath:(NSString *)romPath
             errorMessage:(NSString * _Nullable * _Nullable)outError;

/// Boots XG2Core once from `Documents/baserom.us.z64` (or resumes if already booted) only while `sessionToken`
/// remains the active owner; coalesces frames and accumulates pulse flags for main-queue delivery.
- (BOOL)startWithRomPath:(NSString *)romPath
        documentsDirPath:(NSString *)documentsDirPath
            sessionToken:(uint64_t)sessionToken
            frameHandler:(XG2WatchFrameHandler)frameHandler
            errorMessage:(NSString * _Nullable * _Nullable)outError;

/// Non-blocking pause/resume gated on `sessionToken` (never stalls MainActor while a background boot is running).
- (void)setPaused:(BOOL)paused forSessionToken:(uint64_t)sessionToken;

/// Non-blocking session teardown gated on `sessionToken` (pauses output and releases the session's frame handler).
- (void)teardownSessionToken:(uint64_t)sessionToken;

/// Injects live wrist-tilt / Digital Crown + Watch button state into player 1's N64 controller port.
- (void)setExternalPadStickX:(int8_t)stickX
                      stickY:(int8_t)stickY
                     buttons:(uint16_t)buttons
                      active:(BOOL)active;

/// Triggers the 45-second 1-Lap Hot Lap direct-grid sprint (`xg2_bridge_request_quick_race`).
- (BOOL)requestQuickRaceWithTrack:(uint8_t)trackId
                             bike:(uint8_t)bikeId
                             laps:(uint8_t)laps;

@end

NS_ASSUME_NONNULL_END
