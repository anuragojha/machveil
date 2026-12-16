#pragma once
/* apps/watchOS/NativeBridge/watchos_compat.h
 * Public-API POSIX compatibility layer injected via `-include` when compiling
 * `engine/xg2-decomp/port/src/posix.cpp` for watchOS / watchSimulator SDKs,
 * without modifying any file inside `engine/xg2-decomp/`.
 */
#include <TargetConditionals.h>

#if defined(__APPLE__) && TARGET_OS_WATCH
#include <mach/mach.h>
#include <pthread.h>
#include <signal.h>
#include <sys/ucontext.h>

#ifdef __cplusplus
extern "C" {
#endif

mach_port_t xg2_watchos_register_thread(pthread_t th);
kern_return_t xg2_watchos_thread_suspend(mach_port_t slot);
kern_return_t xg2_watchos_thread_get_state(mach_port_t slot,
                                           thread_state_flavor_t flavor,
                                           thread_state_t old_state,
                                           mach_msg_type_number_t* old_stateCnt);
kern_return_t xg2_watchos_thread_set_state(mach_port_t slot,
                                           thread_state_flavor_t flavor,
                                           thread_state_t new_state,
                                           mach_msg_type_number_t new_stateCnt);
kern_return_t xg2_watchos_thread_resume(mach_port_t slot);

static inline int xg2_watchos_sigaltstack(const stack_t* ss, stack_t* oss) {
    (void)ss;
    (void)oss;
    return 0;
}

#ifdef __cplusplus
}
#endif

#define pthread_mach_thread_np(th) xg2_watchos_register_thread(th)
#define thread_suspend(port) xg2_watchos_thread_suspend(port)
#define thread_get_state(port, flavor, state, cnt) xg2_watchos_thread_get_state((port), (flavor), (state), (cnt))
#define thread_set_state(port, flavor, state, cnt) xg2_watchos_thread_set_state((port), (flavor), (state), (cnt))
#define thread_resume(port) xg2_watchos_thread_resume(port)
#define sigaltstack(ss, oss) xg2_watchos_sigaltstack((ss), (oss))

#ifdef SA_ONSTACK
#undef SA_ONSTACK
#endif
#define SA_ONSTACK 0

#endif /* defined(__APPLE__) && TARGET_OS_WATCH */
