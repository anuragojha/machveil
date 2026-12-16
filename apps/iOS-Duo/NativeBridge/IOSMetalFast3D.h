/* apps/iOS-Duo/NativeBridge/IOSMetalFast3D.h
 * Internal C++ / Objective-C++ interface for the self-contained iOS Metal + EDR F3DEX2 renderer.
 */
#ifndef IOS_METAL_FAST3D_H
#define IOS_METAL_FAST3D_H

#import <CoreGraphics/CoreGraphics.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>

#include <cstdint>
#include <memory>
#include "xg2_apple_bridge.h"

namespace xg2ios {

class MetalFast3DRenderer {
public:
    MetalFast3DRenderer();
    ~MetalFast3DRenderer();

    MetalFast3DRenderer(const MetalFast3DRenderer&) = delete;
    MetalFast3DRenderer& operator=(const MetalFast3DRenderer&) = delete;
    MetalFast3DRenderer(MetalFast3DRenderer&&) = delete;
    MetalFast3DRenderer& operator=(MetalFast3DRenderer&&) = delete;

    bool initialize();
    bool isReady() const;

    void setPrimaryLayer(CAMetalLayer* layer, uint32_t drawableW, uint32_t drawableH);
    void setSecondaryLayer(CAMetalLayer* layer, uint32_t drawableW, uint32_t drawableH);
    void detachLayer(CAMetalLayer* layer);
    void setSecondaryLayerActive(bool active);
    void updateLayerDrawableSize(CAMetalLayer* layer, uint32_t drawableW, uint32_t drawableH);

    /// Renders one converted F3DEX2 display list to the attached CAMetalLayer(s),
    /// populates CPU triangle depth records for Fast::Xg2DepthAt (lens flares),
    /// overlays any active Ghost Bike hologram in 3D world space, and optionally renders
    /// the 256x96 backward-facing 3D Rear Threat Corridor texture.
    bool renderDisplayList(const void* dlCommands, const XG2ViewportConfig& viewportCfg);

    /// Thread-safe copy of the latest 256x96 Rear-View Mirror CGImageRef for playerIndex (0 or 1; caller owns reference).
    CGImageRef copyLatestRearMirrorImage(int playerIndex = 0);
    void clearLatestRearMirrorImage(int playerIndex = -1);
    void setExtraRearMirrorEnabled(int playerIndex, bool enabled);

    float currentScreenAspect() const;
    float desiredGameProjectionAspect() const;
    void notifyAppliedGameProjectionAspect(float appliedAspect);
    void setDisplayEDRHeadroom(float availableHeadroom);
    void updateLayerEDRHeadroom(CAMetalLayer* layer, float availableHeadroom, double leaseDurationSeconds);
    void setPlayer0ActivelyRacing(bool activelyRacing);
    void setAllBikeWorldPoses(const XG2BikeWorldPose* poses, uint32_t count);
    void setFallbackAspect(float aspect);

private:
    struct Impl;
    std::shared_ptr<Impl> mImpl;
};

} // namespace xg2ios

#endif /* IOS_METAL_FAST3D_H */
