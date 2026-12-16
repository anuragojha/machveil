/* apps/iOS-Duo/NativeBridge/include/libultraship/bridge/gfxbridge.h
 * Lightweight compatibility shim so engine/xg2-decomp/port/src/flarez.cpp compiles untouched
 * against MachVeilDuo's self-contained iOS Metal Fast3D renderer with zero libultraship dependency.
 */
#ifndef XG2_IOS_GFXBRIDGE_SHIM_H
#define XG2_IOS_GFXBRIDGE_SHIM_H

#include <stdint.h>
#include <stdio.h>

#ifdef __cplusplus
namespace Fast {
float Xg2DepthAt(float px, float py, FILE* explain);
}
extern "C" {
#endif

void GfxGetPixelDepthPrepare(float x, float y);
uint16_t GfxGetPixelDepth(float x, float y);

#ifdef __cplusplus
}
#endif

#endif /* XG2_IOS_GFXBRIDGE_SHIM_H */
