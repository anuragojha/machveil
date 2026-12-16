/* engine/soft_fast3d/include/xg2_pure_runtime.h
 * Pure-C/C++ runtime glue declarations for linking XG2Core + libxg2game.a
 * without libultraship, SDL3, or Dear ImGui (used by macOS soft_fast3d harness and watchOS app).
 */
#ifndef XG2_PURE_RUNTIME_H
#define XG2_PURE_RUNTIME_H

#include <cstddef>
#include <cstdint>

#ifdef __cplusplus
extern "C" {
#endif

typedef void (*XG2AudioSinkCallback)(const int16_t* stereoInterleaved22050, size_t stereoFrameCount, void* userData);

void xg2_pure_set_audio_sink(XG2AudioSinkCallback cb, void* userData);
void xg2_pure_set_audio_paused(int paused);
int  xg2_pure_pop_audio_frames(int16_t* outStereoInterleaved, int maxFrames);
int  xg2_pure_buffered_audio_frames(void);

/* Core lifecycle entry points from port/src/ultra.cpp, testmode.cpp, flarez.cpp, romdata.cpp */
extern volatile unsigned xg2_main_beats;
void xg2_test_prestart(void);
int  xg2_test_mode(void);
void xg2_install_crash_handler(void);
void xg2_start_game(void);
void* xg2_take_gfx(unsigned int timeoutMs);
void xg2_gfx_done(void);
void xg2_flare_depth_update(int drawn);
int  xg2_is_native16(const void* p);
void* xg2_n64_to_pc(unsigned int addr);

#ifdef __cplusplus
}
#endif

#endif /* XG2_PURE_RUNTIME_H */
