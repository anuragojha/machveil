/* apps/watchOS/NativeBridge/watchos_posix_preempt.cpp
 * Public POSIX signal + pipe thread-pause helper for XG2's N64 thread scheduler on watchOS
 * with generation-tagged handles, thread-exit cleanup, sequence-matched suspend/resume
 * acknowledgments, and bounded poll timeouts.
 */
#include <TargetConditionals.h>

#if defined(__APPLE__) && TARGET_OS_WATCH

#include <errno.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <poll.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <sys/ucontext.h>
#include <unistd.h>

#include <atomic>
#include <chrono>
#include <cstring>
#include <mutex>
#include <thread>

namespace {

struct WatchThreadSlot {
    std::mutex opMutex;
    std::atomic<bool> used{ false };
    std::atomic<bool> selfReady{ false };
    std::atomic<uint32_t> generation{ 1 };
    std::atomic<pthread_t> th{ nullptr };
    std::atomic<int> pipeRd{ -1 };
    std::atomic<int> pipeWr{ -1 };
    std::atomic<uint64_t> suspendReqSeq{ 0 };
    std::atomic<uint64_t> resumeSeq{ 0 };
    std::atomic<uint64_t> exitedSeq{ 0 };
    uint64_t activeSuspendedSeq = 0;
    bool isSuspended = false;
    std::atomic<bool> applySavedStateOnResume{ false };
    arm_thread_state64_t savedState = {};
};

constexpr uint32_t kMaxWatchThreads = 64;
WatchThreadSlot gSlots[kMaxWatchThreads];
std::mutex gSlotMutex;
pthread_once_t gInstallOnce = PTHREAD_ONCE_INIT;
pthread_key_t gThreadExitKey = 0;
bool gHasExitKey = false;
thread_local uint32_t tMySlot = 0;

inline mach_port_t EncodeSlotHandle(uint32_t idx, uint32_t gen) {
    return (mach_port_t)(((gen & 0xFFFFFu) << 8) | (idx & 0xFFu));
}

inline bool DecodeSlotHandle(mach_port_t handle, uint32_t& outIdx, uint32_t& outGen) {
    outIdx = (uint32_t)handle & 0xFFu;
    outGen = ((uint32_t)handle >> 8) & 0xFFFFFu;
    return outIdx > 0 && outIdx < kMaxWatchThreads && outGen != 0;
}

void RetireSlotOnThreadExit(void* rawHandle) {
    const mach_port_t handle = (mach_port_t)(uintptr_t)rawHandle;
    uint32_t idx = 0, gen = 0;
    if (!DecodeSlotHandle(handle, idx, gen)) return;

    WatchThreadSlot& slot = gSlots[idx];
    std::lock_guard<std::mutex> opLock(slot.opMutex);
    std::lock_guard<std::mutex> tableLock(gSlotMutex);

    if (!slot.used.load(std::memory_order_acquire) || slot.generation.load(std::memory_order_relaxed) != gen) {
        return;
    }

    const uint64_t finalSeq = slot.suspendReqSeq.load(std::memory_order_relaxed);
    slot.selfReady.store(false, std::memory_order_release);
    slot.used.store(false, std::memory_order_release);
    slot.isSuspended = false;
    slot.activeSuspendedSeq = 0;
    slot.resumeSeq.store(finalSeq, std::memory_order_release);
    slot.exitedSeq.store(finalSeq, std::memory_order_release);
    slot.th.store(nullptr, std::memory_order_relaxed);

    const int rd = slot.pipeRd.exchange(-1, std::memory_order_acq_rel);
    const int wr = slot.pipeWr.exchange(-1, std::memory_order_acq_rel);
    if (rd >= 0) close(rd);
    if (wr >= 0) close(wr);

    uint32_t nextGen = (gen + 1u) & 0xFFFFFu;
    if (nextGen == 0) nextGen = 1u;
    slot.generation.store(nextGen, std::memory_order_release);
    tMySlot = 0;
}

void OnWatchStop(int, siginfo_t*, void* ucRaw) {
    const int savedErrno = errno;
    uint32_t idx = tMySlot;
    if (idx == 0 || idx >= kMaxWatchThreads) {
        const pthread_t me = pthread_self();
        for (uint32_t i = 1; i < kMaxWatchThreads; i++) {
            if (gSlots[i].used.load(std::memory_order_acquire)) {
                const pthread_t owner = gSlots[i].th.load(std::memory_order_acquire);
                if (owner && pthread_equal(owner, me)) {
                    idx = i;
                    tMySlot = i;
                    break;
                }
            }
        }
    }
    if (idx == 0 || idx >= kMaxWatchThreads) {
        errno = savedErrno;
        return;
    }

    WatchThreadSlot& slot = gSlots[idx];
    if (!slot.used.load(std::memory_order_acquire)) {
        errno = savedErrno;
        return;
    }

    const uint64_t mySeq = slot.suspendReqSeq.load(std::memory_order_acquire);
    if (mySeq == 0 || slot.resumeSeq.load(std::memory_order_acquire) >= mySeq) {
        /* Request was already cancelled/timed out before this signal handler ran; do not park. */
        if (mySeq > 0) {
            uint64_t prevExit = slot.exitedSeq.load(std::memory_order_relaxed);
            while (prevExit < mySeq &&
                   !slot.exitedSeq.compare_exchange_weak(prevExit, mySeq, std::memory_order_release)) {
            }
        }
        errno = savedErrno;
        return;
    }

    if (ucRaw) {
        const auto* uc = static_cast<const ucontext_t*>(ucRaw);
        if (uc->uc_mcontext) {
            std::memcpy(&slot.savedState, &uc->uc_mcontext->__ss, sizeof(arm_thread_state64_t));
        }
    }

    const int wr = slot.pipeWr.load(std::memory_order_acquire);
    if (wr >= 0) {
        const uint8_t* bytes = reinterpret_cast<const uint8_t*>(&mySeq);
        size_t sent = 0;
        while (sent < sizeof(mySeq)) {
            const ssize_t nw = write(wr, bytes + sent, sizeof(mySeq) - sent);
            if (nw > 0) {
                sent += (size_t)nw;
            } else if (nw < 0 && errno == EINTR) {
                continue;
            } else {
                break;
            }
        }
    }

    sigset_t waitMask;
    pthread_sigmask(SIG_SETMASK, nullptr, &waitMask);
    sigdelset(&waitMask, SIGUSR2);
    while (slot.resumeSeq.load(std::memory_order_acquire) < mySeq &&
           slot.used.load(std::memory_order_acquire)) {
        sigsuspend(&waitMask);
    }

    if (slot.applySavedStateOnResume.exchange(false, std::memory_order_acq_rel) && ucRaw) {
        auto* uc = static_cast<ucontext_t*>(ucRaw);
        if (uc->uc_mcontext) {
            std::memcpy(&uc->uc_mcontext->__ss, &slot.savedState, sizeof(arm_thread_state64_t));
        }
    }

    uint64_t prevExit = slot.exitedSeq.load(std::memory_order_relaxed);
    while (prevExit < mySeq &&
           !slot.exitedSeq.compare_exchange_weak(prevExit, mySeq, std::memory_order_release)) {
    }
    errno = savedErrno;
}

void OnWatchGo(int) {}

void InstallWatchPauseSignalsOnce() {
    if (pthread_key_create(&gThreadExitKey, RetireSlotOnThreadExit) == 0) {
        gHasExitKey = true;
    }

    struct sigaction saGo = {};
    saGo.sa_handler = OnWatchGo;
    saGo.sa_flags = SA_RESTART;
    sigemptyset(&saGo.sa_mask);
    sigaction(SIGUSR2, &saGo, nullptr);

    struct sigaction saStop = {};
    saStop.sa_sigaction = OnWatchStop;
    saStop.sa_flags = SA_SIGINFO | SA_RESTART;
    sigemptyset(&saStop.sa_mask);
    sigaddset(&saStop.sa_mask, SIGUSR2);
    sigaction(SIGUSR1, &saStop, nullptr);
}

} // namespace

extern "C" {

mach_port_t xg2_watchos_register_thread(pthread_t th) {
    if (!th) return MACH_PORT_NULL;
    pthread_once(&gInstallOnce, InstallWatchPauseSignalsOnce);

    const bool isSelf = pthread_equal(th, pthread_self()) != 0;
    if (isSelf && tMySlot > 0 && tMySlot < kMaxWatchThreads) {
        WatchThreadSlot& s = gSlots[tMySlot];
        const pthread_t owner = s.th.load(std::memory_order_acquire);
        if (s.used.load(std::memory_order_acquire) && owner && pthread_equal(owner, th)) {
            s.selfReady.store(true, std::memory_order_release);
            return EncodeSlotHandle(tMySlot, s.generation.load(std::memory_order_acquire));
        }
    }

    std::lock_guard<std::mutex> lock(gSlotMutex);
    for (uint32_t i = 1; i < kMaxWatchThreads; i++) {
        if (gSlots[i].used.load(std::memory_order_acquire)) {
            const pthread_t owner = gSlots[i].th.load(std::memory_order_acquire);
            if (owner && pthread_equal(owner, th)) {
                const uint32_t gen = gSlots[i].generation.load(std::memory_order_acquire);
                const mach_port_t h = EncodeSlotHandle(i, gen);
                if (isSelf) {
                    tMySlot = i;
                    gSlots[i].selfReady.store(true, std::memory_order_release);
                    if (gHasExitKey) {
                        pthread_setspecific(gThreadExitKey, (void*)(uintptr_t)h);
                    }
                }
                return h;
            }
        }
    }

    for (uint32_t i = 1; i < kMaxWatchThreads; i++) {
        if (!gSlots[i].used.load(std::memory_order_relaxed)) {
            int fds[2] = { -1, -1 };
            if (pipe(fds) != 0) {
                return MACH_PORT_NULL;
            }
            fcntl(fds[0], F_SETFD, FD_CLOEXEC);
            fcntl(fds[1], F_SETFD, FD_CLOEXEC);
            fcntl(fds[0], F_SETFL, fcntl(fds[0], F_GETFL, 0) | O_NONBLOCK);

            WatchThreadSlot& slot = gSlots[i];
            const uint32_t gen = slot.generation.load(std::memory_order_relaxed);
            slot.th.store(th, std::memory_order_release);
            slot.pipeRd.store(fds[0], std::memory_order_release);
            slot.pipeWr.store(fds[1], std::memory_order_release);
            slot.suspendReqSeq.store(0, std::memory_order_relaxed);
            slot.resumeSeq.store(0, std::memory_order_relaxed);
            slot.exitedSeq.store(0, std::memory_order_relaxed);
            slot.activeSuspendedSeq = 0;
            slot.isSuspended = false;
            slot.applySavedStateOnResume.store(false, std::memory_order_relaxed);
            std::memset(&slot.savedState, 0, sizeof(slot.savedState));
            slot.selfReady.store(isSelf, std::memory_order_release);
            slot.used.store(true, std::memory_order_release);

            const mach_port_t h = EncodeSlotHandle(i, gen);
            if (isSelf) {
                tMySlot = i;
                if (gHasExitKey) {
                    pthread_setspecific(gThreadExitKey, (void*)(uintptr_t)h);
                }
            }
            return h;
        }
    }
    return MACH_PORT_NULL;
}

kern_return_t xg2_watchos_thread_suspend(mach_port_t handle) {
    uint32_t idx = 0, gen = 0;
    if (!DecodeSlotHandle(handle, idx, gen) || idx == tMySlot) {
        return KERN_INVALID_ARGUMENT;
    }

    WatchThreadSlot& slot = gSlots[idx];
    std::lock_guard<std::mutex> opLock(slot.opMutex);

    if (!slot.used.load(std::memory_order_acquire) ||
        slot.generation.load(std::memory_order_acquire) != gen ||
        !slot.selfReady.load(std::memory_order_acquire) ||
        slot.isSuspended) {
        return KERN_FAILURE;
    }

    const pthread_t target = slot.th.load(std::memory_order_acquire);
    const int rd = slot.pipeRd.load(std::memory_order_acquire);
    if (!target || pthread_equal(target, pthread_self()) || rd < 0) {
        return KERN_INVALID_ARGUMENT;
    }

    /* Ensure the previous SIGUSR1 handler has exited its sigsuspend loop before issuing a new request sequence. */
    const auto prevExitDeadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(250);
    while (slot.exitedSeq.load(std::memory_order_acquire) < slot.resumeSeq.load(std::memory_order_acquire)) {
        if (!slot.used.load(std::memory_order_acquire) ||
            std::chrono::steady_clock::now() >= prevExitDeadline) {
            return KERN_FAILURE;
        }
        pthread_kill(target, SIGUSR2);
        sched_yield();
    }

    const uint64_t reqSeq = slot.suspendReqSeq.fetch_add(1ULL, std::memory_order_acq_rel) + 1ULL;
    if (pthread_kill(target, SIGUSR1) != 0) {
        slot.resumeSeq.store(reqSeq, std::memory_order_release);
        slot.exitedSeq.store(reqSeq, std::memory_order_release);
        return KERN_FAILURE;
    }

    uint8_t ackBytes[sizeof(uint64_t)] = {};
    size_t ackFilled = 0;
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(1500);

    while (true) {
        const auto now = std::chrono::steady_clock::now();
        if (now >= deadline) {
            slot.resumeSeq.store(reqSeq, std::memory_order_release);
            pthread_kill(target, SIGUSR2);
            return KERN_OPERATION_TIMED_OUT;
        }
        const int remainMs =
            (int)std::chrono::duration_cast<std::chrono::milliseconds>(deadline - now).count();
        struct pollfd pfd = {};
        pfd.fd = rd;
        pfd.events = POLLIN;
        const int pr = poll(&pfd, 1, remainMs > 0 ? remainMs : 1);
        if (pr < 0) {
            if (errno == EINTR) continue;
            slot.resumeSeq.store(reqSeq, std::memory_order_release);
            pthread_kill(target, SIGUSR2);
            return KERN_FAILURE;
        }
        if (pr == 0) {
            continue;
        }

        const ssize_t nr = read(rd, ackBytes + ackFilled, sizeof(uint64_t) - ackFilled);
        if (nr > 0) {
            ackFilled += (size_t)nr;
            if (ackFilled == sizeof(uint64_t)) {
                uint64_t ackSeq = 0;
                std::memcpy(&ackSeq, ackBytes, sizeof(uint64_t));
                ackFilled = 0;
                if (ackSeq < reqSeq) {
                    /* Discard stale acknowledgment from an earlier timed-out request. */
                    continue;
                }
                if (ackSeq == reqSeq) {
                    slot.isSuspended = true;
                    slot.activeSuspendedSeq = reqSeq;
                    return KERN_SUCCESS;
                }
            }
            continue;
        }
        if (nr < 0 && (errno == EINTR || errno == EAGAIN)) {
            continue;
        }
        slot.resumeSeq.store(reqSeq, std::memory_order_release);
        pthread_kill(target, SIGUSR2);
        return KERN_FAILURE;
    }
}

kern_return_t xg2_watchos_thread_get_state(mach_port_t handle,
                                           thread_state_flavor_t flavor,
                                           thread_state_t old_state,
                                           mach_msg_type_number_t* old_stateCnt) {
    uint32_t idx = 0, gen = 0;
    if (!DecodeSlotHandle(handle, idx, gen) || !old_state || !old_stateCnt) {
        return KERN_INVALID_ARGUMENT;
    }
    if (flavor != ARM_THREAD_STATE64 || *old_stateCnt < ARM_THREAD_STATE64_COUNT) {
        return KERN_INVALID_ARGUMENT;
    }
    WatchThreadSlot& slot = gSlots[idx];
    std::lock_guard<std::mutex> opLock(slot.opMutex);
    if (!slot.used.load(std::memory_order_acquire) ||
        slot.generation.load(std::memory_order_acquire) != gen ||
        !slot.isSuspended) {
        return KERN_INVALID_ARGUMENT;
    }
    std::memcpy(old_state, &slot.savedState, sizeof(arm_thread_state64_t));
    *old_stateCnt = ARM_THREAD_STATE64_COUNT;
    return KERN_SUCCESS;
}

kern_return_t xg2_watchos_thread_set_state(mach_port_t handle,
                                           thread_state_flavor_t flavor,
                                           thread_state_t new_state,
                                           mach_msg_type_number_t new_stateCnt) {
    uint32_t idx = 0, gen = 0;
    if (!DecodeSlotHandle(handle, idx, gen) || !new_state) {
        return KERN_INVALID_ARGUMENT;
    }
    if (flavor != ARM_THREAD_STATE64 || new_stateCnt < ARM_THREAD_STATE64_COUNT) {
        return KERN_INVALID_ARGUMENT;
    }
    WatchThreadSlot& slot = gSlots[idx];
    std::lock_guard<std::mutex> opLock(slot.opMutex);
    if (!slot.used.load(std::memory_order_acquire) ||
        slot.generation.load(std::memory_order_acquire) != gen ||
        !slot.isSuspended) {
        return KERN_INVALID_ARGUMENT;
    }
    std::memcpy(&slot.savedState, new_state, sizeof(arm_thread_state64_t));
    slot.applySavedStateOnResume.store(true, std::memory_order_release);
    return KERN_SUCCESS;
}

kern_return_t xg2_watchos_thread_resume(mach_port_t handle) {
    uint32_t idx = 0, gen = 0;
    if (!DecodeSlotHandle(handle, idx, gen)) {
        return KERN_INVALID_ARGUMENT;
    }
    WatchThreadSlot& slot = gSlots[idx];
    std::lock_guard<std::mutex> opLock(slot.opMutex);
    if (!slot.used.load(std::memory_order_acquire) ||
        slot.generation.load(std::memory_order_acquire) != gen ||
        !slot.isSuspended) {
        return KERN_INVALID_ARGUMENT;
    }
    const pthread_t target = slot.th.load(std::memory_order_acquire);
    if (!target) {
        return KERN_INVALID_ARGUMENT;
    }
    const uint64_t seqToResume = slot.activeSuspendedSeq;
    slot.isSuspended = false;
    slot.activeSuspendedSeq = 0;
    slot.resumeSeq.store(seqToResume, std::memory_order_release);
    if (pthread_kill(target, SIGUSR2) != 0) {
        return KERN_FAILURE;
    }
    return KERN_SUCCESS;
}

} // extern "C"

#endif /* defined(__APPLE__) && TARGET_OS_WATCH */
