/* Minimal standalone gfxbridge.h shim for compiling port/src/flarez.cpp without libultraship. */
#ifndef XG2_SOFT_SHIM_GFXBRIDGE_H
#define XG2_SOFT_SHIM_GFXBRIDGE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

void GfxGetPixelDepthPrepare(float x, float y);
uint16_t GfxGetPixelDepth(float x, float y);

#ifdef __cplusplus
}
#endif

#endif /* XG2_SOFT_SHIM_GFXBRIDGE_H */
