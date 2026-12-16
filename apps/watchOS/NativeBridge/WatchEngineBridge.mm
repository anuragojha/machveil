/* apps/watchOS/NativeBridge/WatchEngineBridge.mm
 * Runs XG2Core + SoftFast3D (320x240 ARM NEON software Fast3D rasterizer) + AVAudioEngine
 * inside MachVeilWatch.app with zero Metal/OpenGL/GameController dependencies.
 */
#import "WatchEngineBridge.h"

#import <AVFAudio/AVFAudio.h>

#include <atomic>
#include <chrono>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <mutex>
#include <string>
#include <thread>

#include "gfx_soft_neon.h"
#include "xg2_pure_runtime.h"

extern "C" void xg2_init_ptr_base(void);
std::string Xg2LoadRomData(const std::string& appDir, const std::string& romPathHint);
std::string Xg2CheckRom(const std::string& path);

static NSString *ComputeFileFingerprint(NSString *path) {
    NSDictionary<NSFileAttributeKey, id> *attrs =
        [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
    if (!attrs) return nil;
    unsigned long long size = [attrs fileSize];
    unsigned long long ino = [attrs fileSystemFileNumber];
    NSDate *mtime = [attrs fileModificationDate];
    NSTimeInterval ts = mtime ? [mtime timeIntervalSince1970] : 0.0;
    return [NSString stringWithFormat:@"%llu:%llu:%.3f", ino, size, ts];
}

@implementation WatchEngineBridge {
    /* Serial worker queue for heavy ROM boot and AVAudioEngine start/pause so UI transitions never block on boot. */
    dispatch_queue_t _lifecycleQueue;
    std::mutex _bootMutex;

    std::unique_ptr<xg2::soft_fast3d::SoftFast3D> _rasterizer;
    std::thread _renderThread;
    std::atomic<bool> _engineBooted;
    std::atomic<bool> _paused;
    std::atomic<bool> _stopRequested;
    std::atomic<bool> _muted;
    std::atomic<bool> _audioFlushPending;

    /* Fast non-blocking session ownership + coalesced frame mailbox */
    std::mutex _stateMutex;
    uint64_t _nextSessionToken;
    uint64_t _activeSessionToken;
    XG2WatchFrameHandler _frameHandler;
    CGImageRef _pendingImage;
    XG2TelemetrySnapshot _pendingTelemetry;
    uint32_t _accumulatedPulseFlags;
    double _pendingRasterMs;
    uint64_t _pendingSessionToken;
    bool _deliveryScheduled;
    NSString *_loadedRomFingerprint;

    AVAudioEngine *_audioEngine;
    AVAudioSourceNode *_sourceNode;
    CGColorSpaceRef _colorSpace;
}

+ (instancetype)sharedBridge {
    static WatchEngineBridge *sInstance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sInstance = [[WatchEngineBridge alloc] init];
    });
    return sInstance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _lifecycleQueue = dispatch_queue_create("com.machveil.watch.engine-lifecycle", DISPATCH_QUEUE_SERIAL);
        _engineBooted.store(false);
        _paused.store(true);
        _stopRequested.store(false);
        _muted.store(false);
        _audioFlushPending.store(true);
        _nextSessionToken = 0;
        _activeSessionToken = 0;
        _pendingImage = nullptr;
        _pendingTelemetry = {};
        _accumulatedPulseFlags = 0;
        _pendingRasterMs = 0.0;
        _pendingSessionToken = 0;
        _deliveryScheduled = false;
        _colorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    }
    return self;
}

- (void)dealloc {
    _stopRequested.store(true);
    if (_renderThread.joinable()) {
        _renderThread.join();
    }
    {
        std::lock_guard<std::mutex> lk(_stateMutex);
        if (_pendingImage) {
            CGImageRelease(_pendingImage);
            _pendingImage = nullptr;
        }
        _frameHandler = nil;
    }
    if (_colorSpace) {
        CGColorSpaceRelease(_colorSpace);
        _colorSpace = nullptr;
    }
}

- (BOOL)isEngineStarted {
    return _engineBooted.load(std::memory_order_acquire);
}

- (BOOL)isRunning {
    return _engineBooted.load(std::memory_order_acquire) && !_paused.load(std::memory_order_acquire);
}

- (nullable NSString *)loadedRomFingerprint {
    std::lock_guard<std::mutex> lk(_stateMutex);
    return _loadedRomFingerprint;
}

- (BOOL)isAudioMuted {
    return _muted.load(std::memory_order_acquire);
}

- (void)setAudioMuted:(BOOL)audioMuted {
    _muted.store(audioMuted, std::memory_order_release);
    dispatch_async(_lifecycleQueue, ^{
        if (self->_audioEngine) {
            self->_audioEngine.mainMixerNode.outputVolume = audioMuted ? 0.0f : 1.0f;
        }
    });
}

- (uint64_t)acquireSessionToken {
    std::lock_guard<std::mutex> lk(_stateMutex);
    _nextSessionToken++;
    _activeSessionToken = _nextSessionToken;
    return _activeSessionToken;
}

- (BOOL)validateRomAtPath:(NSString *)romPath
             errorMessage:(NSString * _Nullable * _Nullable)outError {
    if (romPath.length == 0) {
        if (outError) *outError = @"Missing ROM path";
        return NO;
    }
    xg2_init_ptr_base();
    const std::string err = Xg2CheckRom(std::string(romPath.UTF8String));
    if (!err.empty()) {
        if (outError) *outError = [NSString stringWithUTF8String:err.c_str()];
        return NO;
    }
    return YES;
}

- (void)_deliverLatestFrameOnMainQueue {
    CGImageRef imgToDeliver = nullptr;
    XG2TelemetrySnapshot snap = {};
    double ms = 0.0;
    XG2WatchFrameHandler handler = nil;

    {
        std::lock_guard<std::mutex> lk(_stateMutex);
        _deliveryScheduled = false;
        if (_pendingImage && _frameHandler && _pendingSessionToken == _activeSessionToken &&
            !_paused.load(std::memory_order_acquire)) {
            imgToDeliver = _pendingImage;
            _pendingImage = nullptr;
            snap = _pendingTelemetry;
            snap.pulse_flags = _accumulatedPulseFlags;
            _accumulatedPulseFlags = 0;
            ms = _pendingRasterMs;
            handler = _frameHandler;
        } else if (_pendingImage) {
            imgToDeliver = _pendingImage;
            _pendingImage = nullptr;
            _accumulatedPulseFlags = 0;
        }
    }

    if (imgToDeliver) {
        if (handler) {
            handler(imgToDeliver, snap, ms);
        }
        CGImageRelease(imgToDeliver);
    }
}

- (void)_enqueueCoalescedFrame:(CGImageRef)newImage
                     telemetry:(const XG2TelemetrySnapshot &)snap
                      rasterMs:(double)rasterMs {
    if (!newImage) return;
    CGImageRef droppedImg = nullptr;
    bool needDispatch = false;
    {
        std::lock_guard<std::mutex> lk(_stateMutex);
        if (!_frameHandler || _paused.load(std::memory_order_acquire) || _activeSessionToken == 0) {
            droppedImg = newImage;
            _accumulatedPulseFlags = 0;
        } else {
            if (_pendingSessionToken != _activeSessionToken) {
                _accumulatedPulseFlags = 0;
            }
            droppedImg = _pendingImage;
            _pendingImage = newImage;
            _pendingTelemetry = snap;
            _accumulatedPulseFlags |= snap.pulse_flags;
            _pendingRasterMs = rasterMs;
            _pendingSessionToken = _activeSessionToken;
            if (!_deliveryScheduled) {
                _deliveryScheduled = true;
                needDispatch = true;
            }
        }
    }
    if (droppedImg) {
        CGImageRelease(droppedImg);
    }
    if (needDispatch) {
        __weak WatchEngineBridge *weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf _deliverLatestFrameOnMainQueue];
        });
    }
}

- (void)_syncAudioEngineOnLifecycleQueue {
    const bool shouldPlay = _engineBooted.load(std::memory_order_acquire) && !_paused.load(std::memory_order_acquire);
    if (!shouldPlay) {
        if (_audioEngine && _audioEngine.isRunning) {
            [_audioEngine pause];
        }
        return;
    }

    if (_audioEngine != nil) {
        if (!_audioEngine.isRunning) {
            NSError *err = nil;
            [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryPlayback error:nil];
            [[AVAudioSession sharedInstance] setActive:YES error:nil];
            _audioEngine.mainMixerNode.outputVolume = _muted.load(std::memory_order_acquire) ? 0.0f : 1.0f;
            [_audioEngine startAndReturnError:&err];
        }
        return;
    }

    AVAudioSession *session = [AVAudioSession sharedInstance];
    [session setCategory:AVAudioSessionCategoryPlayback error:nil];
    [session setActive:YES error:nil];

    AVAudioEngine *engine = [[AVAudioEngine alloc] init];
    AVAudioFormat *sourceFormat = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:22050.0 channels:2];
    if (!sourceFormat) {
        return;
    }

    std::atomic<bool> *mutedPtr = &_muted;
    std::atomic<bool> *flushPtr = &_audioFlushPending;
    AVAudioSourceNode *node = [[AVAudioSourceNode alloc]
        initWithFormat:sourceFormat
           renderBlock:^OSStatus(BOOL *isSilence,
                                 const AudioTimeStamp *timestamp,
                                 AVAudioFrameCount frameCount,
                                 AudioBufferList *outputData) {
               (void)timestamp;
               if (!outputData || outputData->mNumberBuffers < 2) {
                   *isSilence = YES;
                   return noErr;
               }
               float *leftOut = static_cast<float *>(outputData->mBuffers[0].mData);
               float *rightOut = static_cast<float *>(outputData->mBuffers[1].mData);
               if (!leftOut || !rightOut) {
                   *isSilence = YES;
                   return noErr;
               }

               int16_t scratch[1024 * 2];
               /* Sole SPSC consumer flushes any pre-pause samples cleanly on resume. */
               if (flushPtr->exchange(false, std::memory_order_acq_rel)) {
                   while (xg2_pure_pop_audio_frames(scratch, 1024) > 0) {
                   }
               }

               AVAudioFrameCount remaining = frameCount;
               AVAudioFrameCount written = 0;
               const bool muted = mutedPtr->load(std::memory_order_relaxed);

               while (remaining > 0) {
                   const int chunk = remaining > 1024 ? 1024 : (int)remaining;
                   const int got = xg2_pure_pop_audio_frames(scratch, chunk);
                   if (got <= 0) {
                       break;
                   }
                   if (!muted) {
                       constexpr float kScale = 1.0f / 32768.0f;
                       for (int i = 0; i < got; i++) {
                           leftOut[written + (AVAudioFrameCount)i] = (float)scratch[i * 2] * kScale;
                           rightOut[written + (AVAudioFrameCount)i] = (float)scratch[i * 2 + 1] * kScale;
                       }
                   } else {
                       std::memset(leftOut + written, 0, (size_t)got * sizeof(float));
                       std::memset(rightOut + written, 0, (size_t)got * sizeof(float));
                   }
                   written += (AVAudioFrameCount)got;
                   remaining -= (AVAudioFrameCount)got;
               }

               if (written < frameCount) {
                   const size_t tail = (size_t)(frameCount - written) * sizeof(float);
                   std::memset(leftOut + written, 0, tail);
                   std::memset(rightOut + written, 0, tail);
               }
               *isSilence = (written == 0 || muted) ? YES : NO;
               return noErr;
           }];

    [engine attachNode:node];
    [engine connect:node to:engine.mainMixerNode format:sourceFormat];
    engine.mainMixerNode.outputVolume = _muted.load(std::memory_order_acquire) ? 0.0f : 1.0f;

    NSError *startErr = nil;
    if ([engine startAndReturnError:&startErr]) {
        _audioEngine = engine;
        _sourceNode = node;
    }
}

- (void)_scheduleAudioSync {
    dispatch_async(_lifecycleQueue, ^{
        [self _syncAudioEngineOnLifecycleQueue];
    });
}

- (BOOL)startWithRomPath:(NSString *)romPath
        documentsDirPath:(NSString *)documentsDirPath
            sessionToken:(uint64_t)sessionToken
            frameHandler:(XG2WatchFrameHandler)frameHandler
            errorMessage:(NSString * _Nullable * _Nullable)outError {
    std::lock_guard<std::mutex> bootLock(_bootMutex);

    {
        std::lock_guard<std::mutex> lk(_stateMutex);
        if (sessionToken == 0 || sessionToken != _activeSessionToken) {
            return NO;
        }
    }

    if (romPath.length == 0 || ![[NSFileManager defaultManager] fileExistsAtPath:romPath]) {
        if (outError) *outError = @"Transfer baserom.us.z64 from iPhone";
        return NO;
    }

    XG2WatchFrameHandler copiedHandler = [frameHandler copy];

    if (_engineBooted.load(std::memory_order_acquire)) {
        CGImageRef staleImg = nullptr;
        XG2WatchFrameHandler oldHandler = nil;
        bool stillOwner = false;
        {
            std::lock_guard<std::mutex> lk(_stateMutex);
            if (sessionToken == _activeSessionToken) {
                stillOwner = true;
                oldHandler = _frameHandler;
                _frameHandler = copiedHandler;
                staleImg = _pendingImage;
                _pendingImage = nullptr;
                _accumulatedPulseFlags = 0;
                _audioFlushPending.store(true, std::memory_order_release);
                _paused.store(false, std::memory_order_release);
                xg2_pure_set_audio_paused(0);
            }
        }
        if (staleImg) CGImageRelease(staleImg);
        (void)oldHandler;
        if (stillOwner) {
            [self _scheduleAudioSync];
            return YES;
        }
        return NO;
    }

    xg2_init_ptr_base();

    const std::string docsStr =
        documentsDirPath.length > 0 ? std::string(documentsDirPath.UTF8String) : std::string("/tmp");
    const std::string pakPath = docsStr + "/xg2_watch.mpk";
    setenv("XG2_PAK", pakPath.c_str(), 1);

    /* Snapshot the exact ROM file (APFS COW clone via NSFileManager copyItemAtPath) and fingerprint BEFORE loading
     * so an overlapping WatchConnectivity replacement during boot cannot swap bytes under Xg2LoadRomData or mask divergence. */
    NSString *bootSnapPath = [NSString stringWithUTF8String:(docsStr + "/.xg2_boot_snapshot.tmp").c_str()];
    [[NSFileManager defaultManager] removeItemAtPath:bootSnapPath error:nil];
    NSString *fp = ComputeFileFingerprint(romPath);
    NSError *snapErr = nil;
    if (![[NSFileManager defaultManager] copyItemAtPath:romPath toPath:bootSnapPath error:&snapErr]) {
        if (outError) *outError = @"Unable to snapshot ROM";
        return NO;
    }

    const std::string romStr(bootSnapPath.UTF8String);
    const std::string checkErr = Xg2CheckRom(romStr);
    if (!checkErr.empty()) {
        [[NSFileManager defaultManager] removeItemAtPath:bootSnapPath error:nil];
        if (outError) *outError = [NSString stringWithUTF8String:checkErr.c_str()];
        return NO;
    }

    const std::string loadErr = Xg2LoadRomData(docsStr, romStr);
    [[NSFileManager defaultManager] removeItemAtPath:bootSnapPath error:nil];
    if (!loadErr.empty()) {
        if (outError) *outError = [NSString stringWithUTF8String:loadErr.c_str()];
        return NO;
    }

    _rasterizer = std::make_unique<xg2::soft_fast3d::SoftFast3D>();
    _rasterizer->SetN64ToPcResolver(&xg2_n64_to_pc);
    _rasterizer->SetNative16Predicate([](const void *p) -> bool { return xg2_is_native16(p) != 0; });
    xg2::soft_fast3d::SetActiveSoftFast3D(_rasterizer.get());

    bool shouldUnpause = false;
    {
        std::lock_guard<std::mutex> lk(_stateMutex);
        _loadedRomFingerprint = fp;
        if (sessionToken == _activeSessionToken) {
            _frameHandler = copiedHandler;
            _accumulatedPulseFlags = 0;
            _audioFlushPending.store(true, std::memory_order_release);
            _paused.store(false, std::memory_order_release);
            xg2_pure_set_audio_paused(0);
            shouldUnpause = true;
        } else {
            _paused.store(true, std::memory_order_release);
            xg2_pure_set_audio_paused(1);
        }
    }

    _stopRequested.store(false, std::memory_order_release);
    xg2_start_game();
    _engineBooted.store(true, std::memory_order_release);

    if (shouldUnpause) {
        [self _scheduleAudioSync];
    }

    __weak WatchEngineBridge *weakSelf = self;
    _renderThread = std::thread([weakSelf]() {
        pthread_setname_np("com.machveil.watch.softfast3d");
        WatchEngineBridge *strongSelfInit = weakSelf;
        if (!strongSelfInit) return;

        constexpr int kW = xg2::soft_fast3d::SoftFast3D::kWidth;
        constexpr int kH = xg2::soft_fast3d::SoftFast3D::kHeight;
        CGContextRef bitmapCtx = CGBitmapContextCreate(
            nullptr,
            kW,
            kH,
            8,
            kW * 4,
            strongSelfInit->_colorSpace,
            (uint32_t)kCGImageAlphaNoneSkipLast | (uint32_t)kCGBitmapByteOrder32Big);
        strongSelfInit = nil;

        if (!bitmapCtx) return;
        void *ctxData = CGBitmapContextGetData(bitmapCtx);

        while (true) {
            WatchEngineBridge *selfObj = weakSelf;
            if (!selfObj || selfObj->_stopRequested.load(std::memory_order_acquire)) {
                break;
            }

            if (selfObj->_paused.load(std::memory_order_acquire)) {
                void *pendingDl = xg2_take_gfx(15);
                if (pendingDl) {
                    xg2_flare_depth_update(0);
                    xg2_gfx_done();
                }
                std::this_thread::sleep_for(std::chrono::milliseconds(25));
                continue;
            }

            void *dl = xg2_take_gfx(45);
            if (!dl) {
                continue;
            }

            const auto t0 = std::chrono::steady_clock::now();
            selfObj->_rasterizer->RunDisplayList(dl);
            xg2_flare_depth_update(1);
            xg2_gfx_done();
            xg2_main_beats = xg2_main_beats + 1u;
            const auto t1 = std::chrono::steady_clock::now();
            const double rasterMs = std::chrono::duration<double, std::milli>(t1 - t0).count();

            std::memcpy(ctxData, selfObj->_rasterizer->ColorBuffer(), (size_t)kW * kH * 4u);
            CGImageRef cgImg = CGBitmapContextCreateImage(bitmapCtx);

            XG2TelemetrySnapshot snap = {};
            xg2_bridge_read_telemetry(0, &snap);

            [selfObj _enqueueCoalescedFrame:cgImg telemetry:snap rasterMs:rasterMs];
        }

        CGContextRelease(bitmapCtx);
    });

    return shouldUnpause ? YES : NO;
}

- (void)setPaused:(BOOL)paused forSessionToken:(uint64_t)sessionToken {
    CGImageRef staleImg = nullptr;
    bool accepted = false;
    {
        std::lock_guard<std::mutex> lk(_stateMutex);
        if (sessionToken != 0 && sessionToken == _activeSessionToken) {
            accepted = true;
            _paused.store(paused, std::memory_order_release);
            xg2_pure_set_audio_paused(paused ? 1 : 0);
            _audioFlushPending.store(true, std::memory_order_release);
            if (paused) {
                staleImg = _pendingImage;
                _pendingImage = nullptr;
                _accumulatedPulseFlags = 0;
            }
        }
    }
    if (staleImg) {
        CGImageRelease(staleImg);
    }
    if (!accepted) return;

    if (paused) {
        XG2ExternalPad neutral = {};
        neutral.select_slot = -1;
        neutral.active = 0;
        xg2_bridge_set_external_pad(0, &neutral);
    }
    [self _scheduleAudioSync];
}

- (void)teardownSessionToken:(uint64_t)sessionToken {
    CGImageRef staleImg = nullptr;
    XG2WatchFrameHandler oldHandler = nil;
    bool accepted = false;
    {
        std::lock_guard<std::mutex> lk(_stateMutex);
        if (sessionToken != 0 && sessionToken == _activeSessionToken) {
            accepted = true;
            _activeSessionToken = 0;
            _paused.store(true, std::memory_order_release);
            xg2_pure_set_audio_paused(1);
            _audioFlushPending.store(true, std::memory_order_release);
            oldHandler = _frameHandler;
            _frameHandler = nil;
            staleImg = _pendingImage;
            _pendingImage = nullptr;
            _accumulatedPulseFlags = 0;
        }
    }
    if (staleImg) {
        CGImageRelease(staleImg);
    }
    (void)oldHandler;
    if (!accepted) return;

    XG2ExternalPad neutral = {};
    neutral.select_slot = -1;
    neutral.active = 0;
    xg2_bridge_set_external_pad(0, &neutral);
    [self _scheduleAudioSync];
}

- (void)setExternalPadStickX:(int8_t)stickX
                      stickY:(int8_t)stickY
                     buttons:(uint16_t)buttons
                      active:(BOOL)active {
    XG2ExternalPad pad = {};
    pad.stick_x = stickX;
    pad.stick_y = stickY;
    pad.buttons = buttons;
    pad.select_slot = -1;
    pad.active = active ? 1 : 0;
    xg2_bridge_set_external_pad(0, &pad);
}

- (BOOL)requestQuickRaceWithTrack:(uint8_t)trackId
                             bike:(uint8_t)bikeId
                             laps:(uint8_t)laps {
    return xg2_bridge_request_quick_race(trackId, bikeId, laps) ? YES : NO;
}

@end
